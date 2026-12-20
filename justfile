set shell := ["bash", "-euo", "pipefail", "-c"]

registry := env("REGISTRY", "ghcr.io/defrostediceman")
image := registry + "/fedora-bootc"
version := "45"
podman := if `id -u` == "0" { "podman" } else { "sudo podman" }

[private]
default:
    @just --list --unsorted

# Build for this machine's architecture; ARGS go to podman
build *args:
    {{ podman }} build --pull=newer --cap-add=all --device /dev/fuse --security-opt label=disable {{ args }} \
        -t localhost/fedora-bootc:{{ version }} -f fedora/Containerfile fedora

# Boot the built image in a VM & check it
test:
    tests/boot.sh localhost/fedora-bootc:{{ version }}

lint:
    {{ podman }} run --rm --security-opt label=disable -v "$PWD:/src:ro" -w /src docker.io/koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d tests/*.sh fedora/system-files/usr/libexec/shim-update fedora/system-files/usr/bin/shim-enrol

# Push this architecture's build as VERSION-COMMIT-ARCH
push commit arch:
    {{ podman }} push localhost/fedora-bootc:{{ version }} {{ image }}:{{ version }}-{{ commit }}-{{ arch }}

# Join a commit's architectures, sign them with KEY & then move VERSION to them
publish commit key:
    #!/usr/bin/env bash
    set -euo pipefail
    list=localhost/fedora-bootc-list staged=docker://{{ image }}:{{ version }}-staged
    podman manifest rm "$list" 2>/dev/null || true
    podman manifest create "$list"
    for arch in amd64 arm64; do podman manifest add "$list" "docker://{{ image }}:{{ version }}-{{ commit }}-$arch"; done
    podman manifest push --all "$list" "$staged"
    conf=$(mktemp -d)
    trap 'rm -rf "$conf"' EXIT
    printf 'docker:\n  {{ image }}:\n    use-sigstore-attachments: true\n' > "$conf/r.yaml"
    : > "$conf/pass"
    # Signed as VERSION while still -staged, so VERSION never points at anything unsigned.
    skopeo --registries.d "$conf" copy --all --sign-by-sigstore-private-key "{{ key }}" --sign-passphrase-file "$conf/pass" \
        --sign-identity "{{ image }}:{{ version }}" "$staged" "$staged"
    skopeo copy --all "$staged" "docker://{{ image }}:{{ version }}"
