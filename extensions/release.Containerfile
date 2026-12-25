# What a release of one of our own projects holds: its RPMs for ARCH, which rpm takes only if our key signed them.
# extendah.toml has the VERSION. What they need, such as QEMU, isn't in here: cockpit has it as packages, & crampon &
# spawnah use the machine's
FROM --platform=$BUILDPLATFORM quay.io/fedora/fedora:45 AS build
ARG NAME VERSION ARCH
COPY extensions/RPM-GPG-KEY-defrostediceman /key
RUN <<'EOF'
set -euo pipefail
[ "$NAME" != cockpit ] || NAME=cockpit-machined # its machined & nftables pages
case $ARCH in x86-64) cpu=x86_64 ;; arm64) cpu=aarch64 ;; esac
url=https://github.com/defrostediceman/$NAME/releases/download/v$VERSION
rpms=$(curl -fsSL --retry 3 "$url/SHA256SUMS" | grep -oE "[^ ]+\.(noarch|$cpu)\.rpm$" | sed "s|^|$url/|")
# a database of its own, so that our key is the only one it knows
rpm --root /tree --dbpath /db --import /key
rpm --root /tree --dbpath /db --define '_pkgverify_level all' -i --nodeps --noscripts --ignorearch $rpms
# those of an older release are signed too
other=$(rpm --root /tree --dbpath /db -qa --qf '%{NAME} %{VERSION}\n' | grep -v -e '^gpg-pubkey ' -e " $VERSION$" || true)
[ -z "$other" ] || { echo "the release $VERSION holds $other" >&2; exit 1; }
EOF

FROM scratch
COPY --from=build /tree/usr /usr
