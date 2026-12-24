set shell := ["bash", "-euo", "pipefail", "-c"]

registry := env("REGISTRY", "ghcr.io/defrostediceman")
image := registry + "/novatron/fedora/server"
version := "45"
export TEST_IMAGE := env("TEST_IMAGE", "localhost/fedora-bootc:" + version)
workstation := registry + "/novatron/fedora/workstation"
export WORKSTATION_IMAGE := env("WORKSTATION_IMAGE", "localhost/fedora-bootc-workstation:" + version)
# Only the sealed images are published, as VERSION: this is their local tag, beside the unsealed build they come from
sealed_tag := version + "-sealed"
sysexts := registry + "/novatron/fedora/sysext"

# The actions' branch the nvidia sysext is packed & signed with: main, once its ext recipes are merged
actions_ref := "main"
# root's podman keeps its state out of this user's XDG_RUNTIME_DIR, which sudo keeps on GitHub's runners, so this
# user's podman can still run its containers after it
podman := if `id -u` == "0" { "podman" } else { "sudo env -u XDG_RUNTIME_DIR podman" }

[private]
default:
    @just --list --unsorted

# Build for this machine's architecture; ARGS go to podman
build *args:
    {{ podman }} build --pull=newer --cap-add=all --device /dev/fuse --security-opt label=disable {{ args }} \
        -t {{ TEST_IMAGE }} -f fedora/Containerfile fedora

# Build the workstation on the built image; ARGS go to podman
build-workstation *args:
    {{ podman }} build --security-opt label=disable --build-arg BASE={{ TEST_IMAGE }} {{ args }} \
        -t {{ WORKSTATION_IMAGE }} -f fedora-workstation/Containerfile fedora-workstation

# The built image NAME, fedora or workstation, then the repository it is published to, sealed with a UKI
[private]
_uki name:
    #!/usr/bin/env bash
    case {{ name }} in
        fedora) echo "{{ TEST_IMAGE }} {{ image }}" ;;
        workstation) echo "{{ WORKSTATION_IMAGE }} {{ workstation }}" ;;
        *) echo "no sealed UKI image for {{ name }}: fedora or workstation" >&2; exit 1 ;;
    esac

# Seal the built image NAME, fedora or workstation, as its VERSION-uki: shim, then systemd-boot, the UKI add-ons of
# fedora/uki-addons.conf & a UKI, all signed with MOK_PRIVATE_KEY & MOK_CERT_DER (base64), else a test key made for this
# build, whose certificate goes to OUT/mok.der. The UKI's PCR 11 is signed with PCR_PRIVATE_KEY (base64 PEM), so secrets
# sealed to it unlock under any UKI that key signed; a test build signs it with a test key, & a build signed with the MOK
# but without PCR_PRIVATE_KEY not at all, as a key that changed at every build would lock secrets out at every update.
# A first install learns the image's composefs digest, which the UKI's command line carries; machines install &
# update the sealed image.
seal-uki name out="output/uki":
    #!/usr/bin/env bash
    set -euo pipefail
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    read -r built _ <<< "$uki"
    sealed=${built%:*}:{{ sealed_tag }} signed=${built%:*}-signed-boot:{{ version }}
    out=$(realpath -m "{{ out }}") keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"; sudo rm -f "$out/pass1.raw"' EXIT
    mkdir -p "$out" "$keys/EFI/Linux" "$keys/shim"
    if [[ -n ${MOK_PRIVATE_KEY:-} && -n ${MOK_CERT_DER:-} ]]; then
        base64 -d <<< "$MOK_PRIVATE_KEY" > "$keys/key"
        base64 -d <<< "$MOK_CERT_DER" > "$keys/cert.der"
    else
        echo "signing the UKI with a test key made for this build"
        (umask 077 && openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test UKI signing" \
            -addext extendedKeyUsage=codeSigning -keyout "$keys/key" -outform DER -out "$keys/cert.der" 2> /dev/null)
    fi
    openssl x509 -inform DER -in "$keys/cert.der" -out "$keys/cert.pem"
    cp "$keys/cert.der" "$out/mok.der"
    pcr=()
    if [[ -n ${PCR_PRIVATE_KEY:-} ]]; then
        (umask 077 && base64 -d <<< "$PCR_PRIVATE_KEY" > "$keys/pcr.key")
    elif [[ -z ${MOK_PRIVATE_KEY:-} ]]; then
        echo "signing the UKI's PCR 11 with a test key made for this build"
        (umask 077 && openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$keys/pcr.key" 2> /dev/null)
    else
        echo "::warning::the UKI's PCR 11 is not signed: the PCR_PRIVATE_KEY secret is not set"
    fi
    if [[ -e $keys/pcr.key ]]; then
        openssl pkey -in "$keys/pcr.key" -pubout -out "$keys/pcr.pem"
        cp "$keys/pcr.pem" "$out/pcr.pem"
        pcr=(COPY pcr.pem /usr/lib/systemd/tpm2-pcr-public-key.pem)
    fi
    mkdir -p "$keys/addons"
    cp fedora/uki-addons.conf "$keys/addons.conf"

    # shim starts systemd-boot by the MOK, as it does the UKI, & shim-update puts shim in front of it at install. They &
    # the add-ons go in /usr before the first install, which learns the digest of /usr
    {{ podman }} run --rm --security-opt label=disable -v "$keys:/keys" "$built" bash -euo pipefail -c '
        dnf -yq install --setopt=install_weak_deps=False sbsigntools systemd-ukify > /dev/null
        case $(uname -m) in x86_64) arch=x64 ;; aarch64) arch=aa64 ;; esac
        sbsign --key /keys/key --cert /keys/cert.pem --output "/keys/shim/systemd-boot$arch.efi" \
            "/usr/lib/systemd/boot/efi/systemd-boot$arch.efi"
        sbverify --cert /keys/cert.pem "/keys/shim/systemd-boot$arch.efi"
        while read -r name args; do
            [[ -z $name || $name == \#* ]] && continue
            ukify build --cmdline "$args" --signtool sbsign --secureboot-private-key /keys/key \
                --secureboot-certificate /keys/cert.pem --output "/keys/addons/$name.addon.efi" > /dev/null
            sbverify --cert /keys/cert.pem "/keys/addons/$name.addon.efi" > /dev/null
            echo "the add-on $name: $args"
        done < /keys/addons.conf
        # the workstation has its microcode in the UKI
        [[ $1 == fedora && $arch == x64 ]] || exit 0
        dnf -yq install --setopt=install_weak_deps=False amd-ucode-firmware cpio microcode_ctl > /dev/null
        early=$(mktemp -d)
        mkdir -p "$early/kernel/x86/microcode"
        cat /usr/lib/firmware/amd-ucode/microcode_amd*.bin > "$early/kernel/x86/microcode/AuthenticAMD.bin"
        cat /usr/lib/firmware/intel-ucode/??-??-?? > "$early/kernel/x86/microcode/GenuineIntel.bin"
        (cd "$early" && find kernel | LC_ALL=C sort | cpio -o -H newc --quiet -R 0:0) > /tmp/ucode.cpio
        ukify build --microcode /tmp/ucode.cpio --signtool sbsign --secureboot-private-key /keys/key \
            --secureboot-certificate /keys/cert.pem --output /keys/addons/microcode.addon.efi > /dev/null
        sbverify --cert /keys/cert.pem /keys/addons/microcode.addon.efi > /dev/null
        echo "the add-on microcode: Intel & AMD CPU microcode"' - "{{ name }}"
    printf '%s\n' "FROM $built" "COPY shim/ /usr/lib/shim/" "COPY addons/ /usr/lib/novatron/uki-addons/" "${pcr[*]}" \
        > "$keys/Containerfile"
    {{ podman }} build --security-opt label=disable -t "$signed" -f "$keys/Containerfile" "$keys"

    # no kargs: what this install writes is the UKI's command line
    truncate -s 12G "$out/pass1.raw"
    {{ podman }} run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$out:/out" "$signed" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check --via-loopback /out/pass1.raw
    {{ podman }} run --rm --privileged --security-opt label=disable -v /dev:/dev -v "$out:/out" -v "$keys:/keys" \
        "$signed" bash -euo pipefail -c '
        dnf -yq install --setopt=install_weak_deps=False sbsigntools systemd-ukify > /dev/null
        dev=$(losetup -fP --show /out/pass1.raw)
        mkdir /run/p
        trap "umount /run/p 2> /dev/null || true; losetup -d $dev" EXIT
        shopt -s nullglob
        # the host makes the partition nodes after losetup returns
        for _ in $(seq 50); do
            parts=("$dev"p*)
            (( ${#parts[@]} )) && break
            sleep 0.2
        done
        (( ${#parts[@]} )) || { partx -u "$dev" || true; parts=("$dev"p*); }
        (( ${#parts[@]} )) || { echo "no partitions on $dev:" >&2; lsblk "$dev" >&2; exit 1; }
        entries=()
        for p in "$dev"p*; do
            mount -o ro "$p" /run/p 2> /dev/null || continue
            entries=(/run/p/boot/loader/entries/*.conf /run/p/loader/entries/*.conf)
            (( ${#entries[@]} )) && break
            umount /run/p
        done
        (( ${#entries[@]} == 1 )) || { echo "not one boot entry in the first install: ${entries[*]}" >&2; exit 1; }
        options=$(sed -n "s/^options //p" "${entries[0]}")
        umount /run/p
        digest=$(grep -oE "composefs(\.digest)?=[?]?[0-9A-Za-z:_-]*[0-9a-f]{64,128}" <<< "$options")
        [[ -n $digest ]] || { echo "no composefs digest in: $options" >&2; exit 1; }
        # root=UUID= is the disk'"'"'s: the root partition is found by its type
        extra=$(tr " " "\n" <<< "$options" | grep -vE "^(rw|root=.*|composefs.*|)$" || true)
        echo rw "$digest" $extra > /keys/cmdline
        echo "the UKI'"'"'s command line: $(< /keys/cmdline)"
        kver=$(ls /usr/lib/modules)
        ukify build --linux "/usr/lib/modules/$kver/vmlinuz" --initrd "/usr/lib/modules/$kver/initramfs.img" \
            --uname "$kver" --cmdline @/keys/cmdline --os-release @/usr/lib/os-release \
            $([[ -e /keys/pcr.key ]] && echo --pcr-private-key /keys/pcr.key --pcr-public-key /keys/pcr.pem) \
            --signtool sbsign --secureboot-private-key /keys/key --secureboot-certificate /keys/cert.pem \
            --output "/keys/EFI/Linux/$kver.efi"
        sbverify --cert /keys/cert.pem "/keys/EFI/Linux/$kver.efi"'
    printf '%s\n' "FROM $signed" "COPY EFI /boot/EFI" > "$keys/Containerfile"
    {{ podman }} build --security-opt label=disable -t "$sealed" -f "$keys/Containerfile" "$keys"
    {{ podman }} run --rm "$sealed" bash -c 'ls /boot/EFI/Linux/*.efi'

# Install NAME's sealed image, following its published tag, boot it in a VM with Secure Boot & CERT (DER) enrolled
# as a MOK, & check over SSH that shim, systemd-boot & the signed UKI booted it, with the composefs digest from the UKI
test-uki name cert confext="" confext_cert="":
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    set -euo pipefail
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    read -r built repo <<< "$uki"
    port=${PORT:-2222} work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    vm= tpm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        [[ -z $tpm ]] || {{ podman }} rm -f "$tpm" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT
    cp "{{ cert }}" "$work/mok.der"
    confext=
    if [[ -n "{{ confext }}" ]]; then
        confext=$(basename "{{ confext }}")
        cp "{{ confext }}" "$work/$confext"
        openssl x509 -in "{{ confext_cert }}" -outform DER -out "$work/ext.der"
    fi
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 16G "$work/disk.raw"
    # the machine's user, its password & SSH key, its hostname & files, as novatron-provision gives any machine: from
    # a machine file, its paths relative to it, & options that override it (the hostname) or add to it (a file, bootc's)
    openssl passwd -6 -salt novatrontest provision1234 > "$work/hash"
    printf 'provisioned\n' > "$work/file"
    printf 'debugfs-off\n' > "$work/addons"
    [[ "{{ name }}" != fedora ]] || printf 'microcode\n' >> "$work/addons"
    printf '{"auths":{"registry.example":{"auth":"dGVzdDp0ZXN0"}}}' > "$work/registry"
    mkdir -p "$work/tree/lib/provision-test" && printf 'kept\n' > "$work/tree/lib/provision-test/state"
    cat > "$work/machine.toml" << EOT
    hostname = "overridden"
    var_tree = "tree"
    [user]
    name = "provtest"
    uid = 1101
    groups = ["wheel"]
    password_hash_file = "hash"
    ssh_key_files = ["key.pub"]
    [[file]]
    path = "/etc/provision-test"
    source = "file"
    mode = "0640"
    [bootc]
    args = [
        "--allow-missing-verity", "--skip-fetch-check",
        "--target-imgref", "$repo:{{ version }}",
    ]
    EOT
    ext=()
    [[ -z $confext ]] || ext=(--confext "/work/$confext")
    {{ podman }} run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "${built%:*}:{{ sealed_tag }}" \
        novatron-provision disk /work/disk.raw --machine /work/machine.toml --hostname novatron-test \
        --file /etc/novatron/uki-addons=/work/addons:0644 \
        --file /etc/credstore/stowah.registry=/work/registry:0600 "${ext[@]}" -- --root-ssh-authorized-keys /work/key.pub
    [[ -O $work/disk.raw ]] || { echo "boot: bootc replaced $work/disk.raw" >&2; exit 1; }
    # as if copied onto a bigger disk: the root partition grows into the rest at boot
    truncate -s 20G "$work/disk.raw"

    tools=localhost/novatron-uki-test
    {{ podman }} build -q -t "$tools" - > /dev/null << 'EOT'
    FROM quay.io/fedora/fedora:45
    RUN dnf -y install --setopt=install_weak_deps=False python3-virt-firmware qemu-img swtpm
    EOT
    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.secboot.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.secboot.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.ms.fd vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd format=raw
    {{ podman }} run --rm --security-opt label=disable -v "$(dirname "$vars"):/fw:ro" -v "$work/mok.der:/mok.der:ro" \
        -v "$work:/work:ro" "$tools" bash -c 'ext=(); [[ ! -e /work/ext.der ]] || ext=(--add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /work/ext.der)
            virt-fw-vars -i "/fw/$1" -o /tmp/vars --set-true SecureBootEnable \
            --add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /mok.der "${ext[@]}" > /dev/null && cat /tmp/vars' - "${vars##*/}" > "$work/vars"
    # in the tools' container, out of reach of the AppArmor profile some hosts give swtpm
    mkdir "$work/tpm"
    tpm=$({{ podman }} run -d --rm --security-opt label=disable -v "$work/tpm:/tpm" "$tools" \
        swtpm socket --tpm2 --tpmstate dir=/tpm --ctrl "type=unixio,path=/tpm/sock,uid=$(id -u),gid=$(id -g),mode=0600")
    for ((i = 0; i < 50; i++)); do [[ -S $work/tpm/sock ]] && break; sleep 0.1; done
    [[ -S $work/tpm/sock ]] || { echo "boot: swtpm did not start" >&2; exit 1; }
    qemu-system-x86_64 -machine q35,accel=kvm,smm=on -global driver=cfi.pflash01,property=secure,value=on \
        -cpu host -smp 2 -m 4096 -display none -serial "file:$work/console" \
        -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
        -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
        -chardev socket,id=tpm,path="$work/tpm/sock" -tpmdev emulator,id=tpm0,chardev=tpm -device tpm-tis,tpmdev=tpm0 \
        -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
    vm=$!
    run() {
        ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
            -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 "$@"
    }
    for ((i = 0; i < 90; i++)); do
        run true 2> /dev/null && break
        kill -0 "$vm" && sleep 2
    done
    run true || { tail -n 60 "$work/console"; echo "boot: no SSH after three minutes" >&2; exit 1; }
    ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null provtest@127.0.0.1 true || { echo "boot: provtest cannot log in with its key" >&2; exit 1; }
    echo "ok   the provisioned user logs in with its SSH key"
    ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null provtest@127.0.0.1 'cat "$XDG_RUNTIME_DIR/containers/auth.json"' |
        cmp -s - "$work/registry" || { echo "boot: wheel's podman did not get the registry login" >&2; exit 1; }
    echo "ok   wheel's podman gets the registry login, in /run"
    { echo "TARGET=$repo:{{ version }} NAME={{ name }} CONFEXT=$confext HASH='$(cat "$work/hash")'"; cat; } << 'EOF' | run bash -s
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    check "no failed units" bash -c 'systemctl is-system-running --wait; [ -z "$(systemctl --failed --no-legend --plain | tee /dev/stderr)" ]'
    check "Secure Boot is on" bash -c 'mokutil --sb-state | grep -qx "SecureBoot enabled"'
    check "the root grew to fill a bigger disk" bash -c '[ "$(systemctl show -P Result novatron-growroot)" = success ] && df -BG --output=size /sysroot | tail -1 | tee /dev/stderr | awk "{exit !(\$1+0 >= 18)}" || { journalctl -b -o cat -u novatron-growroot >&2; lsblk -b -o NAME,SIZE,PTTYPE,MOUNTPOINTS >&2; exit 1; }'
    check "the kernel is hardened from its command line" bash -c 'for a in init_on_alloc=1 slab_nomerge randomize_kstack_offset=on vsyscall=none page_alloc.shuffle=1; do grep -qw -- "$a" /proc/cmdline || { echo "missing $a" >&2; exit 1; }; done; journalctl -k -b -o cat | grep -q "heap alloc:on"'
    check "the UKI's command line has the composefs digest & no root" bash -c 'cat /proc/cmdline; grep -qE "composefs(\.digest)?=[^ ]*[0-9a-f]{64}" /proc/cmdline && ! grep -q "root=" /proc/cmdline'
    check "the UKI's stub started it, from systemd-boot" bash -c 'v=/sys/firmware/efi/efivars; tr -d "\\0" < $v/StubInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tee /dev/stderr | grep -aq systemd-stub && echo && tr -d "\\0" < $v/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tee /dev/stderr | grep -aq systemd-boot'
    check "it follows the sealed tag" bash -c 'bootc status --format=json | tee /dev/stderr | grep -qF "\"$0\"" ' "$TARGET"
    check "shim starts the MOK's systemd-boot" bash -c 'f=$(bootctl --print-esp-path)/EFI/BOOT; cmp /usr/lib/shim/shimx64.efi $f/BOOTX64.EFI && cmp /usr/lib/shim/systemd-bootx64.efi $f/grubx64.efi'
    [[ $NAME != workstation ]] || check "GDM shows its greeter" pgrep -x gnome-shell
    check "the provisioned hostname" bash -c '[ "$(hostname)" = novatron-test ]'
    check "the provisioned user, in wheel, with its password" bash -c 'id provtest | grep -q wheel && [ "$(getent shadow provtest | cut -d: -f2)" = "$0" ]' "$HASH"
    check "its home & SSH key, owned & labelled" bash -c 'stat -c "%U %a %C" /var/home/provtest/.ssh/authorized_keys | tee /dev/stderr | grep -qE "^provtest 600 .*:ssh_home_t:"'
    check "a user with a password asks for it in run0: no rule lets it in without" bash -c '[ ! -e /etc/polkit-1/rules.d/49-novatron-provision.rules ]'
    check "importd may log, mark images immutable & read /proc/net" bash -c 'semodule -l | grep -qx importd'
    check "the provisioned /var tree, labelled" bash -c 'ls -Z /var/lib/provision-test/state | tee /dev/stderr | grep -q ":var_lib_t:" && grep -qx kept /var/lib/provision-test/state'
    check "root's podman gets the registry login, in /run" bash -c 'cmp /etc/credstore/stowah.registry /run/containers/0/auth.json && stat -c %a /run/containers/0/auth.json | grep -qx 600'
    check "the provisioned file" bash -c '[ "$(cat /etc/provision-test)" = provisioned ] && stat -c %a /etc/provision-test | grep -qx 640'
    check "the UKI add-on it turns on is on the ESP, for the next boot" bash -c 'cmp /usr/lib/novatron/uki-addons/debugfs-off.addon.efi "$(bootctl --print-esp-path)/loader/addons/novatron-debugfs-off.addon.efi"'
    check "novatron-audit finds nothing failing, & Secure Boot, the UKI, the TPM, the arguments & the update's signature ok" bash -c 'novatron-audit --json > /tmp/audit.json; rc=$?; jq -r ".[] | \"\(.status) \(.check) \(.detail)\"" /tmp/audit.json >&2; [ "$rc" = 0 ] || exit 1; for c in secure-boot boot-loader tpm2 kargs image-signature; do jq -e --arg c "$c" "any(.[]; .check == \$c and .status == \"ok\")" /tmp/audit.json > /dev/null || { echo "$c is not ok" >&2; exit 1; }; done'
    check "a secret sealed to the signed PCR 11 & PCR 7 unlocks" bash -c '[ -e /usr/lib/systemd/tpm2-pcr-public-key.pem ] || { echo "the UKI has no signed PCR 11"; exit 0; }; echo s3cret | systemd-creds encrypt --with-key=tpm2 --tpm2-public-key=/usr/lib/systemd/tpm2-pcr-public-key.pem --tpm2-pcrs=7 --name=t - /var/tmp/t.cred && systemd-creds decrypt --name=t /var/tmp/t.cred - | grep -qx s3cret'
    check "systemd-tpm2-setup ran & may write the TPM measure log" bash -c 'systemctl is-active -q systemd-tpm2-setup && ! journalctl -b --no-pager -o cat _TRANSPORT=audit + _TRANSPORT=kernel | grep "avc:  denied.*tpm2-measure.log"'
    if [[ -n $CONFEXT ]]; then
        check "the machine's confext merged in the initramfs" bash -c 'journalctl -b -o cat -u systemd-confext-sysroot.service | grep -q "^Finished" && systemd-confext status | grep -q "${0%.raw}"' "$CONFEXT"
        check "its user exists, with the password from its credential" bash -c 'getent passwd confuser && [ "$(getent shadow confuser | cut -d: -f2)" = "$(cat /etc/credstore/passwd.hashed-password.confuser)" ]'
    fi
    exit "$fail"
    EOF

    boot=$(run cat /proc/sys/kernel/random/boot_id)
    run systemctl reboot || true
    for ((i = 0; i < 90; i++)); do
        now=$(run cat /proc/sys/kernel/random/boot_id 2> /dev/null) && [[ $now != "$boot" ]] && break
        kill -0 "$vm" && sleep 2
    done
    [[ ${now:-} && $now != "$boot" ]] || { tail -n 60 "$work/console"; echo "boot: no new boot after three minutes" >&2; exit 1; }
    run bash -s << 'EOF'
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    check "it boots again, with no failed units" bash -c 'systemctl is-system-running --wait; [ -z "$(systemctl --failed --no-legend --plain | tee /dev/stderr)" ]'
    check "the add-on's argument is on the signed command line" bash -c 'cat /proc/cmdline; grep -qw debugfs=off /proc/cmdline'
    # the stub measures microcode it takes by the add-on's file name, in UTF-16; shim logs its whole path, so not after a \
    # backslash. A VM's kernel loads none
    check "the stub took the microcode add-on, where it is turned on" bash -c 'grep -qx microcode /etc/novatron/uki-addons || exit 0; tr -d "\\0" < /sys/kernel/security/tpm0/binary_bios_measurements | LC_ALL=C grep -aq "[^\\]novatron-microcode[.]addon[.]efi"'
    check "the secret sealed last boot still unlocks" bash -c '[ -e /var/tmp/t.cred ] || exit 0; systemd-creds decrypt --name=t /var/tmp/t.cred - | grep -qx s3cret'
    check "the root is not grown twice" bash -c '! journalctl -b -o cat -u novatron-growroot | grep "^growing"'
    exit "$fail"
    EOF

# Install the built image to a disk, boot it in a VM with & without Secure Boot, & check it over SSH
test:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016,SC2024
    set -euo pipefail

    read -r -d '' lib << 'EOF' || true
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    settled() {
        systemctl is-system-running --wait
        local failed
        failed=$(systemctl --failed --no-legend --plain)
        echo "$failed"
        [[ -z $failed ]]
    }
    label() { [[ $(stat -c %C "$1") == *":$2:"* ]]; }
    EOF

    read -r -d '' on_first_boot << 'EOF' || true
    check "no failed units" settled
    check "SELinux enforces" test "$(getenforce)" = Enforcing
    check "root is composefs, from an image bootc knows" bash -c 'bootc status --format=json | jq -e .status.booted.composefs'
    check "systemd-boot started it" bash -c 'bootctl status | grep -q "systemd-boot"'
    enrol() {
        local h
        h=$(mktemp)
        mokutil --generate-hash=test1234 > "$h"
        ! shim-enrol --help || return 1
        shim-enrol --hash-file "$h" && [[ $(mokutil --list-new) == *fedora-signer-20250530* ]] || return 1
        shim-enrol | grep "Already waiting" && mokutil --revoke-import
    }
    check "shim-enrol asks for approval at the next start" enrol
    check "/usr is read-only" bash -c '! touch /usr/x'
    check "/etc & /var are writable" touch /etc/x /var/x
    useradd -m tester && install -d -o tester -m 700 /var/home/tester/.ssh && restorecon -R /var/home/tester
    check "home is labelled" label /var/home/tester user_home_dir_t
    check ".ssh is labelled" label /var/home/tester/.ssh ssh_home_t
    check "names resolve through resolved" bash -c 'systemctl is-active systemd-resolved && resolvectl query localhost'
    check "no LLMNR, & zram swap" bash -c 'resolvectl status | grep -q -- "-LLMNR" && swapon --show=NAME --noheadings | grep -q zram0'
    check "no su or other setuid programs run0 replaces" bash -c '! command -v su && test ! -e /usr/bin/newgrp -a ! -e /usr/bin/chsh'
    check "the new kernel arguments & sysctls are in force" bash -c 'grep -q "proc_mem.force_override=ptrace" /proc/cmdline && [ "$(sysctl -n kernel.io_uring_disabled)" = 1 ] && [ "$(sysctl -n net.ipv4.tcp_rfc1337)" = 1 ]'
    check "timesyncd keeps the time" bash -c 'systemctl is-active systemd-timesyncd && ! rpm -q chrony'
    check "no NetworkManager, firewalld or sudo" bash -c '! rpm -q NetworkManager && ! rpm -q firewalld && ! rpm -q sudo'
    useradd -m -G wheel admin
    check "run0 asks wheel for a password" bash -c 'runuser -l admin -c "run0 --no-ask-password true" 2>&1 | grep "requires interactive authentication"'
    cat > /etc/polkit-1/rules.d/49-test.rules <<'RULE'
    polkit.addRule(function(action, subject) {
        if (subject.isInGroup("wheel") && action.id === "org.freedesktop.systemd1.manage-units") { return polkit.Result.YES; }
    });
    RULE
    systemctl restart polkit
    check "wheel can use run0 once a rule allows it" bash -c '[ "$(runuser -l admin -c "run0 --no-ask-password id -u")" = 0 ]'
    run0_files() {
        local f
        for f in /var/home/admin/f /tmp/admin-f; do
            runuser -l admin -c "run0 id -u > $f && run0 id -u >> $f && [ \"\$(run0 cat < $f)\" = \$'0\\n0' ] && run0 ls /none 2> $f.err; grep -q none $f.err" || return 1
        done
        run0 id -u > /root/f && [[ $(< /root/f) == 0 ]]
    }
    check "run0 reads & writes files" run0_files
    check "networkd reads a WireGuard key in its state folder" bash -c 'k=/var/lib/systemd/network/check.key n=/run/systemd/network/90-check.netdev; install -m 0640 -g systemd-network /dev/null $k && head -c 32 /dev/urandom | base64 > $k; mkdir -p ${n%/*}; printf "[NetDev]\nName=wgcheck\nKind=wireguard\n[WireGuard]\nPrivateKeyFile=%s\n" $k > $n; networkctl reload; for i in {1..20}; do ip link show wgcheck > /dev/null 2>&1 && break; sleep 0.5; done; ip link show wgcheck; r=$?; rm $k $n; networkctl reload; ip link del wgcheck; exit $r'
    check "run0 runs bootc, with or without a shell" bash -c 'runuser -l admin -c "run0 bootc status" | grep -q BootcHost && runuser -l admin -c "run0 --via-shell bootc status" | grep -q BootcHost'
    key_is_safe() {
        runuser -l admin -c 'mkdir -m 700 .ssh && restorecon .ssh && echo key > .ssh/id && ! run0 true > .ssh/id' && label /var/home/admin/.ssh/id ssh_home_t
    }
    check "but not ~/.ssh" key_is_safe
    check "others cannot" bash -c 'runuser -l tester -c "run0 --no-ask-password true" 2>&1 | grep -i "authentication required\|access denied"'
    check "the update timer is not skipped" bash -c 'systemctl start bootc-fetch-apply-updates.timer && systemctl is-active bootc-fetch-apply-updates.timer; rc=$?; systemctl stop bootc-fetch-apply-updates.timer; exit $rc'
    check "nor is its service" bash -c '! systemctl show -P Conditions bootc-fetch-apply-updates.service | grep ostree-booted'
    check "SSH takes no passwords" bash -c 'sshd -T | grep -iqx "passwordauthentication no"'
    check "SSH takes keys only, root's too" bash -c 'sshd -T | grep -iqx "authenticationmethods publickey" && sshd -T | grep -iqx "permitrootlogin prohibit-password"'
    check "the firewall drops inbound but SSH" bash -c 'systemctl is-active novatron-firewall && nft list chain inet novatron input | grep -q "policy drop" && nft list chain inet novatron input | grep -q "tcp dport 22 accept"'
    check "a confext file opens a port" bash -c 'mkdir -p /etc/novatron/firewall.d && echo "add rule inet novatron machine tcp dport 8123 accept" > /etc/novatron/firewall.d/t.nft && systemctl reload novatron-firewall && nft list chain inet novatron machine | grep -q "dport 8123"; rc=$?; rm -r /etc/novatron && systemctl reload novatron-firewall; exit $rc'
    check "the kernel is hardened" bash -c '[ "$(sysctl -n kernel.kptr_restrict kernel.dmesg_restrict kernel.sysrq fs.protected_regular | tr "\n" " ")" = "2 1 0 2 " ]'
    check "rare protocols & filesystems do not load" bash -c 'modprobe -c | grep -qx "install sctp /bin/false" && modprobe -c | grep -qx "install hfsplus /bin/false" && ! modprobe hfsplus 2> /dev/null'
    check "no core dumps are kept" bash -c 'systemd-analyze cat-config systemd/coredump.conf | grep -qx "Storage=none"'
    check "fstrim trims the root partition beneath composefs" bash -c 'systemctl -q is-enabled fstrim.timer && systemctl start fstrim.service && dev=$(findmnt -no SOURCE /var | sed "s/\[.*//") && if [ "$(lsblk -dno DISC-GRAN "$dev" | tr -d " ")" = 0B ]; then echo "$dev cannot discard"; else fstrim --listed-in /proc/self/mountinfo --dry-run --verbose | tee /dev/stderr | grep -q " trimmed on $dev$"; fi'
    check "one port online is enough" bash -c 'systemctl show -P ExecStart systemd-networkd-wait-online | grep -q -- --any && systemctl start systemd-networkd-wait-online'
    check "the merge in the initramfs needs the labelled folder" bash -c 'grep -q ConditionPathIsDirectory /usr/lib/systemd/system/systemd-confext-sysroot.service.d/10-bootc.conf && lsinitrd "/usr/lib/modules/$(uname -r)/initramfs.img" | grep -q systemd-confext-sysroot.service.d/10-bootc.conf'

    EOF

    read -r -d '' with_secure_boot << 'EOF' || true
    check "boots with Secure Boot on" bash -c 'bootctl status 2> /dev/null | grep -F "Secure Boot: enabled (user)"'
    check "through shim" bash -c '[[ $(mokutil --list-enrolled) == *fedora-signer-20250530* ]]'
    check "shim-enrol knows it is approved" bash -c 'shim-enrol | grep -F "Already approved"'
    check "the kernel is locked down" grep -F '[integrity]' /sys/kernel/security/lockdown
    check "units settle" settled
    repair() {
        local f=/boot/EFI/BOOT/grubx64.efi
        echo broken > "$f"
        systemctl restart shim-update
        cmp "$f" /usr/lib/shim/systemd-bootx64.efi && cmp /boot/EFI/BOOT/BOOTX64.EFI /usr/lib/shim/shimx64.efi
    }
    check "an outdated boot file is replaced" repair
    check "and left alone once current" bash -c 'out=$(/usr/libexec/shim-update) && [[ -z $out ]]'
    rollback() {
        local v=/boot/EFI/shim.version f=/boot/EFI/BOOT/mmx64.efi
        echo "99-1 1-1" > "$v"
        echo newer > "$f"
        /usr/libexec/shim-update
        [[ $(< "$f") == newer ]] || return 1
        cp /usr/lib/shim/version "$v"
        /usr/libexec/shim-update && cmp "$f" /usr/lib/shim/mmx64.efi
    }
    check "an older OS does not put older boot files back" rollback
    EOF

    read -r -d '' with_confext << 'EOF' || true
    check "no failed units with a confext" settled
    check "the confext merged before the boot began" test "$(hostnamectl hostname)" = probe-host
    check "its user exists" id probe
    check "its service started by itself" systemctl is-active probe
    check "/etc is writable" bash -c 'echo kept > /etc/kept && useradd kept'
    check "sshd & passwd keep their labels" bash -c 'stat -c %C /etc/passwd /etc/shadow | tr "\n" " " | grep "passwd_file_t.*shadow_t"'
    systemd-confext refresh --always-refresh=yes
    check "changes outlive a refresh" bash -c 'grep kept /etc/kept && id kept'
    unmerged() {
        systemctl show -P After confext-unmerge | grep -qw bootc-finalize-staged.service && ! journalctl -b | grep "ordering cycle" &&
            systemctl stop confext-unmerge && ! mountpoint -q /etc/.systemd-confext && systemctl start confext-unmerge
    }
    check "an OS update copies /etc without the confext" unmerged
    systemd-confext refresh
    check "stowah is ready, & idle without a config" bash -c 'stowah version && systemctl is-enabled stowah.timer && [ "$(systemctl show -P ConditionResult stowah)" = no ]'
    EOF

    read -r -d '' with_signed_extensions << 'EOF' || true
    check "the confext is signed for a trusted certificate" bash -c 'systemd-dissect /var/lib/confexts/probe.raw | grep -E "^ *ro root .* signed "'
    check "its units are labelled" label /etc/systemd/system/probe.service systemd_unit_file_t
    check "a signed sysext merged in the initramfs" bash -c '[ "$(probe-ext)" = probe-ext-ok ] && journalctl -b -o cat -u systemd-sysext-sysroot.service | grep -q probe-ext'
    check "its files are labelled" label /usr/bin/probe-ext bin_t
    check "/usr takes a write while it is merged, & a refresh drops it" bash -c 'touch /usr/bin/probe-ephemeral && systemd-sysext refresh --always-refresh=yes && test ! -e /usr/bin/probe-ephemeral && [ "$(probe-ext)" = probe-ext-ok ]'
    check "a sysext of this kernel's level merged" test -e /usr/share/ext-test/level-ok
    check "one of another kernel's did not" test ! -e /usr/share/ext-test/level-bad
    check "one of this VERSION_ID still merges" test -e /usr/share/ext-test/vid
    check "the os-release names the kernel as its SYSEXT_LEVEL" grep -qx "SYSEXT_LEVEL=$(uname -r)" /usr/lib/os-release
    check "of two kernels' sysexts side by side, only this kernel's merged" test "$(cat /usr/share/kprobe/kernel)" = "$(uname -r)"
    check "& in the initramfs" bash -c 'journalctl -b -o cat -u systemd-sysext-sysroot.service | grep "kprobe-$(uname -r)" | grep -v kprobe-0.0.0'
    audited=0
    novatron-audit > /tmp/audit || audited=$?
    sed 's/^/       /' /tmp/audit
    check "novatron-audit finds nothing failing" test "$audited" = 0
    check "& reports as JSON" bash -c 'novatron-audit --json | jq -e length'
    # what is merged: the good sysexts & the confext, or less
    merged() {
        local m=
        [[ $(probe-ext 2> /dev/null) != probe-ext-ok ]] || m+=" probe-ext"
        [[ ! -e /usr/share/ext-test/level-ok ]] || m+=" level-ok"
        [[ $(hostnamectl hostname) != probe-host ]] || m+=" probe-confext"
        echo "${m:- nothing}"
    }
    all=" probe-ext level-ok probe-confext"
    # refresh beside a refused image: RC is what it exits, 0 or failed; it never merges, & the good ones stay merged
    refused() {
        local kind=$1 file=$2 marker=$3 want=$4 rc=0
        install -D -m 0644 "/var/tmp/ext/$file" "/run/${kind}s/$file"
        "systemd-$kind" refresh --always-refresh=yes || rc=$?
        echo "exit $rc, merged:$(merged)"
        rm -f "/run/${kind}s/$file"
        [[ ! -e $marker && $(merged) == "$all" ]] || return 1
        if [[ $want == 0 ]]; then [[ $rc == 0 ]]; else [[ $rc != 0 ]]; fi || return 1
        "systemd-$kind" refresh --always-refresh=yes && [[ $(merged) == "$all" ]]
    }
    for f in bad-unsigned bad-other bad-plain; do
        check "a sysext refresh leaves $f out & merges the rest" refused sysext "$f.raw" "/usr/share/ext-test/$f" 0
    done
    check "a confext refresh beside one signed for another certificate fails, & keeps what was merged" refused confext bad-conf.raw /etc/bad-conf failed
    check "a certificate in /run/verity.d is trusted too" bash -c 'install -D -m 0644 /var/tmp/ext/ext-two.crt /run/verity.d/two.crt && install -m 0644 /var/tmp/ext/bad-conf.raw /run/confexts/ && systemd-confext refresh && test -e /etc/bad-conf; rc=$?; rm -f /run/confexts/bad-conf.raw /run/verity.d/two.crt; systemd-confext refresh --always-refresh=yes; exit $rc'
    anyarch() {
        install -D -m 0644 /var/tmp/ext/anyarch.raw /run/extensions/anyarch.raw
        systemd-sysext refresh --always-refresh=yes > /dev/null 2>&1 || true
        if [[ -e /usr/share/ext-test/anyarch ]]; then echo "note an image typed for arm64 merges here" >> /tmp/notes; else echo "note an image typed for arm64 does not merge here" >> /tmp/notes; fi
        rm -f /run/extensions/anyarch.raw
        systemd-sysext refresh --always-refresh=yes > /dev/null 2>&1
    }
    check "an image typed for another architecture: noted" anyarch
    cat /tmp/notes
    install -m 0644 /var/tmp/ext/bad-other.raw /var/lib/extensions/bad-other.raw
    EOF

    # each boot with one refused image in place ($kind, in /var/lib): no image of that kind merges, the other kind does
    read -r -d '' at_boot << 'EOF' || true
    merged() {
        local m=
        [[ $(probe-ext 2> /dev/null) != probe-ext-ok ]] || m+=" probe-ext"
        [[ ! -e /usr/share/ext-test/level-ok ]] || m+=" level-ok"
        [[ $(hostnamectl hostname) != probe-host ]] || m+=" probe-confext"
        echo "${m:- nothing}"
    }
    initrd() { journalctl -b -o cat -u "systemd-$1-sysroot.service" | grep -iE "fail|refus|signature|polic|merg" | tail -n 2 | tr "\n" " "; }
    systemctl is-system-running --wait > /dev/null || true
    check "the refused image is not merged" bash -c '! test -e /usr/share/ext-test/bad-other && ! test -e /etc/bad-conf'
    want=" probe-confext" other=confext
    [[ $kind == sysext ]] || want=" probe-ext level-ok" other=sysext
    check "no $kind merged, & every $other did:$want" test "$(merged)" = "$want"
    check "the initramfs merge of ${kind}s failed" systemctl is-failed -q "systemd-$kind-sysroot.service"
    check "& only the merges of ${kind}s failed" test "$(systemctl --failed --no-legend --plain | cut -d" " -f1 | LC_ALL=C sort | tr "\n" " ")" = "systemd-$kind-sysroot.service systemd-$kind.service "
    echo "note initramfs: $(initrd "$kind")"
    EOF

    read -r -d '' recovered << 'EOF' || true
    check "with the refused images gone, every good one merges again" bash -c '[ "$(probe-ext)" = probe-ext-ok ] && test -e /usr/share/ext-test/level-ok && [ "$(hostnamectl hostname)" = probe-host ] && id probe'
    check "no failed units" settled
    EOF

    image=$TEST_IMAGE port=${PORT:-2222}
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo env -u XDG_RUNTIME_DIR podman rmi -f "${TEST_IMAGE%:*}-signed-test:${TEST_IMAGE##*:}" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    sudo env -u XDG_RUNTIME_DIR podman run --rm "$image" bash -c '
        awk -F: "\$3 >= 1000 && \$3 < 60000" /etc/passwd /usr/lib/passwd
        grep -rshE "^u.? +[^ ]+ +[1-9][0-9]{3}([ :]|$)" /usr/lib/sysusers.d /etc/sysusers.d
        find /etc/ssh /usr/lib/ostree /etc/ostree /root/ -name "ssh_host_*" -o -name auth.json -o -name authorized_keys 2> /dev/null
        true' > "$work/personal"
    [[ ! -s $work/personal ]] || {
        cat "$work/personal" >&2
        echo "boot: the image holds an account, key or login" >&2
        exit 1
    }

    tools=localhost/novatron-test
    sudo env -u XDG_RUNTIME_DIR podman build -q -t "$tools" - > /dev/null << 'EOT'
    FROM quay.io/fedora/fedora:45
    RUN dnf -y install --setopt=install_weak_deps=False python3-virt-firmware qemu-img \
        systemd-repart cryptsetup-libs erofs-utils openssl selinux-policy-targeted
    EOT
    sudo env -u XDG_RUNTIME_DIR podman run --rm "$image" cat /usr/share/secure-boot/fedora-systemd-boot.der > "$work/fedora.der"

    # Extensions signed for a certificate made for the test (one), for another (two), unsigned & with no verity
    kver=$(sudo env -u XDG_RUNTIME_DIR podman run --rm "$image" ls /usr/lib/modules)
    sudo env -u XDG_RUNTIME_DIR podman run --rm --security-opt label=disable -v "$work:/work" -e KVER="$kver" "$tools" bash -euo pipefail -c '
        cd /work
        mkdir ext trees
        for k in one two; do
            openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -keyout "ext-$k.key" -out "ext/ext-$k.crt" -days 1 \
                -subj "/CN=test extensions $k" 2> /dev/null
        done
        fc=/etc/selinux/targeted/contexts/files/file_contexts
        # mk NAME KIND SIGNER|unsigned|plain ARCH: trees/NAME as ext/NAME.raw
        mk() {
            local name=$1 kind=$2 sign=$3 arch=$4 top=usr d args=()
            [[ $kind == sysext ]] || top=etc
            if [[ $sign == plain ]]; then mkfs.erofs --quiet --file-contexts="$fc" "ext/$name.raw" "trees/$name"; return; fi
            d=$(mktemp -d)
            printf "%s\n" "[Partition]" "Type=root" "Format=erofs" "CopyFiles=/$top/" "Verity=data" "VerityMatchKey=root" "Minimize=best" > "$d/10.conf"
            printf "%s\n" "[Partition]" "Type=root-verity" "Verity=hash" "VerityMatchKey=root" "Minimize=best" > "$d/20.conf"
            if [[ $sign != unsigned ]]; then
                printf "%s\n" "[Partition]" "Type=root-verity-sig" "Verity=signature" "VerityMatchKey=root" > "$d/30.conf"
                args=(--private-key="ext-$sign.key" --certificate="ext/ext-$sign.crt")
            fi
            SYSTEMD_REPART_MKFS_OPTIONS_EROFS="--file-contexts=$fc" systemd-repart --empty=create --size=auto --dry-run=no \
                --offline=yes --root="trees/$name" --definitions="$d" --architecture="$arch" "${args[@]}" "ext/$name.raw" > /dev/null 2>&1
        }
        sx() {
            local name=$1 t=trees/$1
            shift
            mkdir -p "$t/usr/lib/extension-release.d" "$t/usr/share/ext-test"
            printf "%s\n" "$@" SYSEXT_SCOPE=system > "$t/usr/lib/extension-release.d/extension-release.$name"
            echo "$name" > "$t/usr/share/ext-test/$name"
        }
        sx probe-ext ID=_any
        install -D -m 0755 /dev/stdin trees/probe-ext/usr/bin/probe-ext <<< $'"'"'#!/bin/sh\necho probe-ext-ok'"'"'
        sx level-ok ID=fedora "SYSEXT_LEVEL=$KVER"
        sx level-bad ID=fedora SYSEXT_LEVEL=0.0
        sx vid ID=fedora VERSION_ID=45
        for b in bad-unsigned bad-other bad-plain anyarch; do sx "$b" ID=_any; done
        # sysexts for two kernels, as after an update fetched its own: both hold the same file
        for k in "$KVER" 0.0.0-1.fc45.x86_64; do
            sx "kprobe-$k" ID=fedora "SYSEXT_LEVEL=$k"
            mkdir -p "trees/kprobe-$k/usr/share/kprobe" && echo "$k" > "trees/kprobe-$k/usr/share/kprobe/kernel"
            mk "kprobe-$k" sysext one x86-64
        done
        mk probe-ext sysext one x86-64; mk level-ok sysext one x86-64; mk level-bad sysext one x86-64; mk vid sysext one x86-64
        mk bad-unsigned sysext unsigned x86-64; mk bad-other sysext two x86-64; mk bad-plain sysext plain x86-64
        mk anyarch sysext one arm64
        c=trees/probe/etc
        mkdir -p "$c"/{extension-release.d,sysusers.d,systemd/system/multi-user.target.wants}
        echo ID=_any > "$c"/extension-release.d/extension-release.probe
        echo probe-host > "$c"/hostname
        echo '"'"'u probe - "Probe"'"'"' > "$c"/sysusers.d/probe.conf
        printf "[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/bin/id probe\n" > "$c"/systemd/system/probe.service
        ln -s ../probe.service "$c"/systemd/system/multi-user.target.wants/
        mk probe confext one x86-64
        mkdir -p trees/bad-conf/etc/extension-release.d
        echo ID=_any > trees/bad-conf/etc/extension-release.d/extension-release.bad-conf
        echo bad > trees/bad-conf/etc/bad-conf
        mk bad-conf confext two x86-64
        ls ext'
    # The image, trusting certificate one, in the initramfs too, as a machine's image adds its own
    tested=${TEST_IMAGE%:*}-signed-test:${TEST_IMAGE##*:}
    mkdir "$work/derived" && cp "$work/ext/ext-one.crt" "$work/derived/"
    printf '%s\n' "FROM $image" "COPY ext-one.crt /usr/lib/verity.d/test.crt" "RUN <<'X'" "set -euo pipefail" \
        'kver=$(ls /usr/lib/modules)' 'dracut --force --no-hostonly --kver "$kver" "/usr/lib/modules/$kver/initramfs.img"' \
        'lsinitrd "/usr/lib/modules/$kver/initramfs.img" > /tmp/initrd' 'grep -q " usr/lib/verity.d/test.crt$" /tmp/initrd' X > "$work/derived/Containerfile"
    sudo env -u XDG_RUNTIME_DIR podman build -q --cap-add=all --device /dev/fuse --security-opt label=disable -t "$tested" "$work/derived" > /dev/null
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 10G "$work/disk.raw"
    sudo env -u XDG_RUNTIME_DIR podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$tested" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    # bootc writes into the file made above, which stays this user's, for qemu
    [[ -O $work/disk.raw ]] || { echo "boot: bootc replaced $work/disk.raw" >&2; exit 1; }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.secboot.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.secboot.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.ms.fd vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd format=raw
    start() {
        # written out through this user's shell, so the file is this user's, for qemu
        sudo env -u XDG_RUNTIME_DIR podman run --rm --security-opt label=disable -v "$(dirname "$vars"):/fw:ro" -v "$work/fedora.der:/fedora.der:ro" "$tools" \
            bash -c 'virt-fw-vars -i "/fw/$1" -o /tmp/vars --set-"$2" SecureBootEnable \
                --add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /fedora.der > /dev/null && cat /tmp/vars' - \
            "${vars##*/}" "$([[ $1 = on ]] && echo true || echo false)" > "$work/vars"
        qemu-system-x86_64 -machine q35,accel=kvm,smm=on -global driver=cfi.pflash01,property=secure,value=on \
            -cpu host -smp 2 -m 2048 -display none -serial "file:$work/console" \
            -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
            -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
            -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
        vm=$!
    }

    run() {
        ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
            -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 "$@"
    }
    up() {
        for ((i = 0; i < 60; i++)); do
            run true 2> /dev/null && return
            kill -0 "$vm" && sleep 2
        done
        tail -n 60 "$work/console"
        echo "boot: no SSH after two minutes" >&2
        exit 1
    }
    checks() {
        printf '%s\n' "$lib" "$1" 'exit "$fail"' | run bash -s || {
            run journalctl -b -p warning --no-pager | tail -n 40
            exit 1
        }
    }
    reboot() {
        local before now
        before=$(run cat /proc/sys/kernel/random/boot_id)
        run systemctl reboot || true
        for ((i = 0; i < 60; i++)); do
            now=$(run cat /proc/sys/kernel/random/boot_id 2> /dev/null) && [[ $now != "$before" ]] && return
            sleep 2
        done
        tail -n 60 "$work/console"
        echo "boot: no SSH two minutes after a reboot" >&2
        exit 1
    }
    start off
    up
    checks "$on_first_boot"
    run 'mkdir -p /var/tmp/ext /var/lib/confexts /var/lib/extensions'
    for f in "$work"/ext/*; do run "cat > /var/tmp/ext/${f##*/}" < "$f"; done
    run 'cp /var/tmp/ext/probe.raw /var/lib/confexts/ && cp /var/tmp/ext/{probe-ext,level-ok,level-bad,vid,kprobe-*}.raw /var/lib/extensions/'
    run systemctl poweroff || true
    wait "$vm"
    start on
    up
    checks "$with_secure_boot"
    checks "$with_confext"
    checks "$with_signed_extensions"
    reboot
    echo "ok   boots with a sysext signed for another certificate in /var/lib/extensions"
    checks "kind=sysext
    $at_boot"
    run 'rm /var/lib/extensions/bad-other.raw && install -m 0644 /var/tmp/ext/bad-conf.raw /var/lib/confexts/'
    reboot
    echo "ok   boots with a confext signed for another certificate in /var/lib/confexts"
    checks "kind=confext
    $at_boot"
    run 'rm /var/lib/confexts/bad-conf.raw && head -c 1M /dev/urandom > /var/lib/confexts/broken.raw'
    reboot
    echo "ok   boots with a confext that is no image at all"
    checks "kind=confext
    $at_boot"
    run 'rm /var/lib/confexts/broken.raw'
    reboot
    checks "$recovered"

# Check the built workstation against the built image, with no VM: it has the same kernel, modules, os-release &
# extension policy, so what merges on the base, such as its kernel's nvidia sysext, merges on the workstation too. Its
# initramfs is its own, with graphics firmware, but holds all that the base's does.
workstation-check:
    #!/usr/bin/env bash
    set -euo pipefail
    same() {
        {{ podman }} run --rm "$1" bash -c 'shopt -s nullglob; ls /usr/lib/modules; rpm -qa "kernel*" | sort
            find /usr/lib/modules -type f ! -name initramfs.img -print0 | sort -z | xargs -0 sha256sum
            grep -vE "^(ID_LIKE|VARIANT|VARIANT_ID)=" /usr/lib/os-release | sha256sum - /usr/lib/systemd/{sysext,confext}.conf.d/* /usr/lib/verity.d/*'
    }
    initrd() {
        {{ podman }} run --rm "$1" bash -c 'lsinitrd /usr/lib/modules/*/initramfs.img' | awk '/^[-dlcbps][-rwxsStT]{9} / { print $9 }' | sort -u
    }
    {{ podman }} run --rm {{ WORKSTATION_IMAGE }} grep -qx ID_LIKE=novatron-workstation /usr/lib/os-release ||
        { echo "the workstation's os-release is not like novatron-workstation, which its sysexts need" >&2; exit 1; }
    diff <(same {{ TEST_IMAGE }}) <(same {{ WORKSTATION_IMAGE }}) ||
        { echo "the workstation's kernel, modules, os-release or extension policy is not its base's" >&2; exit 1; }
    lost=$(comm -23 <(initrd {{ TEST_IMAGE }}) <(initrd {{ WORKSTATION_IMAGE }}))
    [[ -z $lost ]] || { echo "the workstation's initramfs lacks what the base's has: $lost" >&2; exit 1; }
    echo "ok   the workstation has its base's kernel, modules, os-release & extension policy, & its initramfs all the base's has"
    {{ podman }} image inspect -f '{{{{.Size}}' {{ TEST_IMAGE }} {{ WORKSTATION_IMAGE }} |
        { read -r base; read -r ws; echo "note size: the base $((base >> 20)) MiB, the workstation $((ws >> 20)) MiB"; }

# Install the built workstation to a disk, boot it in a VM & check it over SSH. Each RAW CERT given, such as the
# nvidia sysext of the base's kernel or the workstation sysext, is refused until CERT is trusted, & then merges & runs.
[positional-arguments]
test-workstation *exts:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    set -euo pipefail

    read -r -d '' lib << 'EOF' || true
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    settled() {
        systemctl is-system-running --wait
        local failed
        failed=$(systemctl --failed --no-legend --plain)
        echo "$failed"
        [[ -z $failed ]]
    }
    EOF

    read -r -d '' booted << 'EOF' || true
    check "no failed units" settled
    check "SELinux enforces" test "$(getenforce)" = Enforcing
    check "the kernel is the base's" test "$(uname -r)" = "$KVER"
    check "& the os-release names it as its SYSEXT_LEVEL" grep -qx "SYSEXT_LEVEL=$KVER" /usr/lib/os-release
    check "it boots to the graphical target" bash -c '[ "$(systemctl get-default)" = graphical.target ] && systemctl is-active graphical.target'
    # GDM's greeter runs as gdm, or as a gdm-greeter user of its own
    greeter() {
        systemctl is-active gdm || return 1
        local pid
        for _ in {1..60}; do
            for pid in $(pgrep -x gnome-shell); do [[ $(ps -o user= -p "$pid") == gdm* ]] && return; done
            sleep 2
        done
        pgrep -a -f 'gdm|gnome|mutter|wayland' | while read -r p _; do ps -o user:20=,args= -p "$p"; done
        journalctl -b -o cat --no-pager -u gdm _COMM=gnome-shell _COMM=gdm-wayland-session | tail -n 30
        return 1
    }
    check "GDM shows its greeter" greeter
    check "fingerprint & FIDO key login are on" bash -c '[ "$(systemctl show -P Result novatron-authselect)" = success ] && authselect current | grep -qx -- "- with-fingerprint" && authselect current | grep -qx -- "- with-pam-u2f"'
    check "the dconf databases are compiled from their keyfiles at boot" bash -c '[ "$(systemctl show -P Result novatron-dconf)" = success ] && journalctl -b -o cat -u novatron-dconf | grep -qx "compiled distro"'
    check "a machine missing them gets them back at boot" bash -c 'authselect disable-feature with-pam-u2f > /dev/null && /usr/libexec/novatron-authselect | grep -qx "enabled with-pam-u2f" && authselect current | grep -qx -- "- with-pam-u2f"'
    dev=$(nmcli -g DEVICE,TYPE device | awk -F: '$2 == "ethernet" { print $1; exit }')
    check "NetworkManager owns the wired link" bash -c "systemctl is-active NetworkManager && [ \"\$(nmcli -g GENERAL.STATE device show '$dev')\" = '100 (connected)' ]"
    check "networkd does not run" bash -c '! systemctl is-active systemd-networkd.service systemd-networkd-resolve-hook.socket systemd-networkd-varlink.socket && ! pgrep -x systemd-networkd'
    check "resolved has NetworkManager's DNS" bash -c "resolvectl dns '$dev' | grep -q '[0-9]' && resolvectl query dl.flathub.org"
    check "oomd watches the sessions, & failed logins lock" bash -c 'systemctl is-active systemd-oomd && authselect current | grep -q with-faillock'
    check "Flathub is a remote" bash -c 'flatpak remotes --system --columns=name | grep -qx flathub'
    check "& Flatpak reads it" bash -c 'flatpak remote-ls --system flathub --app --columns=application | grep -qx org.mozilla.firefox'
    check "FlatPark is a remote too, with its signing key" bash -c 'flatpak remotes --system --columns=name,url | grep -qP "^flatpark\thttps://dl.flatpark.org/" && flatpak remote-ls --system flatpark --app --columns=application | grep -q .'
    check "& filters out Flathub's apps, also for sandboxed stores" bash -c 'grep -q "^deny app/" /usr/share/flatpak/flatpark.filter && ! flatpak remote-ls --system flatpark --app --columns=application | grep -qxF -f <(sed -n "s|^deny app/\(.*\)/\*$|\1|p" /usr/share/flatpak/flatpark.filter) && systemctl start novatron-flatpark.service && grep -q "^deny app/" /var/lib/flatpak/repo/flatpark.filter'
    check "flatpak-preinstall waits for a preinstall file" bash -c '[ "$(systemctl show -P ConditionResult novatron-flatpak-preinstall)" = no ]'
    check "& runs flatpak preinstall once there is one" bash -c 'mkdir -p /etc/flatpak/preinstall.d && printf "[Flatpak Preinstall org.example.Absent]\nInstall=false\n" > /etc/flatpak/preinstall.d/t.preinstall && systemctl start novatron-flatpak-preinstall && for _ in {1..60}; do systemctl -q is-active novatron-flatpak-preinstall || break; sleep 1; done; [ "$(systemctl show -P Result novatron-flatpak-preinstall)" = success ] && ! systemctl -q is-active novatron-flatpak-preinstall; rc=$?; rm /etc/flatpak/preinstall.d/t.preinstall; journalctl -b -o cat -u novatron-flatpak-preinstall | tail -n 5; exit $rc'
    check "& the boot does not wait for it" bash -c '[ "$(systemctl show -P Type novatron-flatpak-preinstall)" = exec ]'
    check "fwupd finds the boot partition" bash -c 'systemctl -q is-enabled fwupd-refresh.timer && fwupdtool esp-list | tee /dev/stderr | grep -q "/EFI/systemd/"'
    check "GNOME's defaults are novatron's" bash -c '[ "$(GSETTINGS_BACKEND=memory gsettings get org.gnome.mutter center-new-windows)" = true ]'
    check "only signed sysexts merge" grep -qx 'ImagePolicy=root=signed+absent:usr=signed+absent' /usr/lib/systemd/sysext.conf.d/60-signed.conf
    check "& confexts" grep -qx 'ImagePolicy=root=signed+absent' /usr/lib/systemd/confext.conf.d/60-signed.conf
    check "no extension is trusted that the base does not trust" test ! -e /etc/verity.d -a ! -e /run/verity.d
    EOF

    # each image in /var/tmp/ext, with its certificate beside it as NAME.crt: one the image already trusts, as on main,
    # merges at once
    read -r -d '' with_exts << 'EOF' || true
    merged() { test -e "/usr/lib/extension-release.d/extension-release.$1"; }
    trusted() { local c; for c in /usr/lib/verity.d/*.crt; do cmp -s "$c" "$1" && return; done; return 1; }
    # on the greeter's Wayland display, as its user: Nautilus needs a display even for --version
    nautilus_runs() {
        local pid user run sock
        for pid in $(pgrep -x gnome-shell); do user=$(ps -o user= -p "$pid"); [[ $user != gdm* ]] || break; done
        [[ $user == gdm* ]] || return 1
        run=/run/user/$(id -u "$user")
        sock=$(find "$run" -maxdepth 1 -type s -name 'wayland-[0-9]' -printf '%f\n' | head -1)
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$run" WAYLAND_DISPLAY="$sock" DBUS_SESSION_BUS_ADDRESS="unix:path=$run/bus" \
            GSETTINGS_SCHEMA_DIR=/usr/share/workstation-sysext/glib-2.0/schemas nautilus --version | grep -i 'nautilus [0-9]'
    }
    for raw in /var/tmp/ext/*.raw; do
        f=${raw##*/} rel=$(systemd-dissect --image-policy='*' --list "$raw" | grep -m1 'extension-release\.d/extension-release\.')
        name=${rel##*/extension-release.}
        # linked, not copied: /run is small
        mkdir -p /run/extensions && ln -sf "$raw" "/run/extensions/$f"
        systemd-sysext refresh
        if trusted "${raw%.raw}.crt"; then echo "note $name is signed for a certificate the image trusts"; else
            check "$name is refused while its certificate is not trusted" bash -c "! test -e /usr/lib/extension-release.d/extension-release.$name"
        fi
        install -D -m 0644 "${raw%.raw}.crt" "/run/verity.d/${f%.raw}.crt"
        systemd-sysext refresh
        check "& merges once it is" merged "$name"
        case $name in
            nvidia-*)
                check "its modules are this kernel's" bash -c 'modinfo -n nvidia_rs | tee /dev/stderr | grep -q "/modules/$(uname -r)/extra/nvdriver/nvidia_rs.ko"'
                check "suspend & hibernate want its sleep hooks" bash -c 'systemctl show -p Wants --value systemd-suspend.service | grep -w nvidia-suspend.service &&
                    systemctl show -p Wants --value systemd-hibernate.service | grep -w nvidia-hibernate.service'
                check "the open modules keep video memory across suspend" bash -c 'mkdir -p /run/modprobe.d
                    ln -sf /usr/share/nvidia-sysext/nvidia-open.conf /run/modprobe.d/nvidia-driver.conf
                    modprobe -n -v nvidia | grep "nvidia.ko NVreg_UseKernelSuspendNotifiers=1 NVreg_PreserveVideoMemoryAllocations=1"; r=$?
                    rm /run/modprobe.d/nvidia-driver.conf
                    exit $r'
                ;;
            workstation)
                check "Ghostty runs" bash -c 'ghostty --version | grep "^Ghostty "'
                check "Firefox Beta runs" bash -c 'firefox-beta --version | grep -E "^Mozilla Firefox [0-9.]+b[0-9]+$"'
                check "Nautilus runs" nautilus_runs
                check "GNOME Disks is there" test -x /usr/bin/gnome-disks
                ;;
        esac
        rm -f "/run/extensions/$f" "/run/verity.d/${f%.raw}.crt"
        systemd-sysext refresh
    done
    check "no failed units after" settled
    EOF

    exts=("$@")
    (( ${#exts[@]} % 2 == 0 )) || { echo "test-workstation: give each RAW with its CERT" >&2; exit 1; }
    image=$WORKSTATION_IMAGE port=${PORT:-2222}
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    kver=$(sudo env -u XDG_RUNTIME_DIR podman run --rm "$TEST_IMAGE" ls /usr/lib/modules)
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 16G "$work/disk.raw"
    sudo env -u XDG_RUNTIME_DIR podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$image" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    [[ -O $work/disk.raw ]] || { echo "boot: bootc replaced $work/disk.raw" >&2; exit 1; }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.fd vars=/usr/share/OVMF/OVMF_VARS_4M.fd format=raw
    cp "$vars" "$work/vars"
    qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 4096 -display none -serial "file:$work/console" \
        -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
        -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
        -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
    vm=$!

    run() {
        ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
            -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 "$@"
    }
    for ((i = 0; i < 90; i++)); do
        run true 2> /dev/null && break
        kill -0 "$vm" && sleep 2
    done
    run true || { tail -n 60 "$work/console"; echo "boot: no SSH after three minutes" >&2; exit 1; }
    checks() {
        printf '%s\n' "$lib" "$1" 'exit "$fail"' | run bash -s || {
            run journalctl -b -p warning --no-pager | tail -n 40
            exit 1
        }
    }
    checks "KVER=$kver
    $booted"
    (( ${#exts[@]} )) || exit 0
    run 'mkdir -p /var/tmp/ext'
    for ((i = 0; i < ${#exts[@]}; i += 2)); do
        f=${exts[i]##*/}
        run "cat > /var/tmp/ext/$f" < "${exts[i]}"
        run "cat > /var/tmp/ext/${f%.raw}.crt" < "${exts[i + 1]}"
    done
    checks "$with_exts"

# The nvidia sysext's version, for the built image: its kernel, then a hash of sysexts/nvidia/
nvidia-version:
    #!/usr/bin/env bash
    set -euo pipefail
    kver=$({{ podman }} run --rm {{ TEST_IMAGE }} ls /usr/lib/modules)
    [[ $kver != *$'\n'* ]] || { echo "the image holds more than one kernel" >&2; exit 1; }
    hash=$(cd sysexts/nvidia && find . \( -type f -o -type l \) | LC_ALL=C sort | while read -r f; do
        stat -c '%n %a' "$f"
        if [[ -L $f ]]; then readlink "$f"; else cat "$f"; fi
    done | sha256sum | cut -c1-12)
    echo "$kver-$hash"

# Build the nvidia sysext's tree into OUT/tree; MOK_PRIVATE_KEY & MOK_CERT_DER (base64) sign it, else a test key
nvidia-tree out:
    #!/usr/bin/env bash
    set -euo pipefail
    version=$({{ just_executable() }} --justfile {{ justfile() }} nvidia-version)
    keys=$(mktemp -d) built=$(mktemp -d -p "${TMPDIR:-/var/tmp}")
    trap 'rm -rf -- "$keys"; {{ podman }} run --rm -v "$built:/b" --security-opt label=disable quay.io/fedora/fedora:45 rm -rf /b/usr; rmdir -- "$built"' EXIT
    if [[ -n ${MOK_PRIVATE_KEY:-} && -n ${MOK_CERT_DER:-} ]]; then
        base64 -d <<< "$MOK_PRIVATE_KEY" > "$keys/key"
        base64 -d <<< "$MOK_CERT_DER" > "$keys/cert"
    else
        echo "signing the modules with a test key made for this build"
        (umask 077 && openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test module signing" \
            -addext extendedKeyUsage=codeSigning -keyout "$keys/key" -outform DER -out "$keys/cert" 2> /dev/null)
    fi
    rm -rf -- "{{ out }}/tree"
    mkdir -p "{{ out }}/tree"
    {{ podman }} build --pull=newer --build-arg BASE={{ TEST_IMAGE }} --build-arg KVER="${version%-*}" \
        --build-arg MOK_FPR="$(sha256sum < "$keys/cert" | cut -d' ' -f1)" --secret id=MOK_PRIVATE_KEY,src="$keys/key" --secret id=MOK_CERT_DER,src="$keys/cert" \
        --output type=local,dest="$built" -f sysexts/nvidia/Containerfile .
    # through tar, so the tree is the caller's, as the packer reads it
    {{ podman }} run --rm -v "$built:/b:ro" --security-opt label=disable quay.io/fedora/fedora:45 tar -C /b -c usr | tar -x -C "{{ out }}/tree"
    echo "$version" > "{{ out }}/version"

# Pack OUT/tree as OUT/nvidia-<version>-x86-64.raw, signed for EXTENSION_CERT (default: the one certificate in
# fedora/system-files/usr/lib/verity.d) with EXT_SIGNING_KEY (PEM), or else for a certificate made for this
# build; the certificate goes to OUT/verity.crt
nvidia-pack out:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    v=$(< "{{ out }}/version") keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"' EXIT
    rm -f "{{ out }}"/nvidia-*.raw
    # named & levelled for its kernel: one per kernel sits in /var/lib/extensions, & each merges only on its own
    EXT_NAME=nvidia-${v%-*} EXT_VERSION=${v##*-} EXT_LEVEL=${v%-*} EXT_TREE="{{ out }}/tree" EXT_ARCH=x86-64 \
        EXT_ID=fedora EXT_RELOAD_MANAGER=1 \
        {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . ext-build "{{ out }}"
    if [[ -n ${EXT_SIGNING_KEY:-} ]]; then
        cert=${EXTENSION_CERT:-$(ls fedora/system-files/usr/lib/verity.d/*.crt)}
        [[ $cert != *$'\n'* && -s $cert ]] || { echo "one certificate is needed, not: $cert" >&2; exit 1; }
        key=$EXT_SIGNING_KEY
    else
        echo "signing the sysext for a certificate made for this build"
        cert=$keys/cert
        (umask 077 && openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test extensions" \
            -keyout "$keys/key" -out "$cert" 2> /dev/null)
        key=$(< "$keys/key")
    fi
    EXT_SIGNING_KEY=$key EXT_CERT=$cert {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . \
        ext-sign "{{ out }}/nvidia-$v-x86-64.raw"
    cp "$cert" "{{ out }}/verity.crt"

# Check RAW against the built image: it mounts only as signed for CERT, is labelled, its modules are signed & built
# for the image's kernel, & each driver choice loads its own modules
nvidia-test raw cert:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}") cert=$(realpath -e -- "{{ cert }}")
    {{ podman }} run --rm --privileged --security-opt label=disable -v /dev:/dev -v "$raw:/nvidia.raw:ro" \
        -v "$cert:/verity.crt:ro" {{ TEST_IMAGE }} bash -euo pipefail -c '
        fail() { echo "FAIL $*" >&2; exit 1; }
        kver=$(ls /usr/lib/modules) policy=root=signed+absent:usr=signed+absent
        mnt=$(mktemp -d)
        # only the certificate it is signed for is trusted: hide those the image ships, such as the real one
        for d in /usr/lib/verity.d /etc/verity.d; do [[ ! -d $d ]] || mount -t tmpfs none "$d"; done
        ! systemd-dissect --image-policy=$policy --mount --read-only /nvidia.raw "$mnt" > /dev/null 2>&1 || fail "it mounts with no certificate trusted"
        install -D -m 0644 /verity.crt /run/verity.d/test.crt
        systemd-dissect --image-policy=$policy --mount --read-only /nvidia.raw "$mnt" || fail "it is not signed for the certificate"
        trap "systemd-dissect --umount $mnt" EXIT
        rel=$mnt/usr/lib/extension-release.d/extension-release.nvidia-$kver
        [[ -f $rel ]] || fail "it is not named for its kernel, nvidia-$kver"
        grep -qx "SYSEXT_LEVEL=$kver" "$rel" && grep -qx ID=fedora "$rel" || fail "it does not merge on its kernel only"
        grep -qx "SYSEXT_LEVEL=$kver" /usr/lib/os-release || fail "the image does not name its kernel as its SYSEXT_LEVEL"
        bad=$(find "$mnt" -printf "%Z %P\n" | grep -m1 -E "^\?|:unlabeled_t:" || true)
        [[ -z $bad ]] || fail "unlabelled: $bad"
        [[ $(stat -c %C "$mnt/usr/lib/modules/$kver/extra/nvdriver/nvidia_rs.ko") == *:modules_object_t:* ]] || fail "modules are not modules_object_t"
        [[ $(stat -L -c %C "$mnt/usr/lib64/libcuda.so.1") =~ :(lib_t|textrel_shlib_t): ]] || fail "libcuda is not labelled as a library"
        for ko in "$mnt"/usr/lib/modules/"$kver"/extra/*/*.ko; do
            [[ -n $(modinfo -F signer "$ko") ]] || fail "$ko is unsigned"
            modinfo -F vermagic "$ko" | grep -q "^$kver " || fail "$ko is not built for $kver"
        done
        [[ -s $mnt/usr/share/doc/nvidia-sysext/LICENSE.nvidia ]] || fail "NVIDIA'"'"'s licence is missing"
        [[ $(readlink "$mnt/usr/lib/modprobe.d/nvidia-driver.conf") == ../../share/nvidia-sysext/nvdriver.conf ]] || fail "nvdriver is not the default"
        root=$(mktemp -d)
        mkdir "$root/lib"
        cp -a /usr/lib/modules "$root/lib/"
        cp -a "$mnt/usr/lib/modules/." "$root/lib/modules/"
        conf=$mnt/usr/share/nvidia-sysext
        modprobe -C "$conf/nvdriver.conf" -d "$root" -S "$kver" -n -v nvidia-gpu > /tmp/chain
        grep -q "extra/nvdriver/nvidia_rs_drm.ko modeset=1" /tmp/chain || fail "nvdriver.conf does not load nvdriver"
        ! grep -q "extra/nvidia/" /tmp/chain || fail "nvdriver.conf loads NVIDIA modules too"
        modprobe -C "$conf/nvidia-open.conf" -d "$root" -S "$kver" -n -v nvidia-gpu > /tmp/chain
        grep -q "extra/nvidia/nvidia-drm.ko modeset=1 fbdev=1" /tmp/chain || fail "nvidia-open.conf does not load the open modules"
        ! grep -q "extra/nvdriver/" /tmp/chain || fail "nvidia-open.conf loads nvdriver too"
        grep -q "extra/nvidia/nvidia.ko NVreg_UseKernelSuspendNotifiers=1 NVreg_PreserveVideoMemoryAllocations=1" /tmp/chain ||
            fail "nvidia-open.conf does not keep video memory across suspend"
        ! grep -rqE "^options .*TemporaryFilePath" "$mnt/usr/lib/modprobe.d" "$conf" || fail "a TemporaryFilePath is set: systemd-sleep may not write it"
        sd=$mnt/usr/lib/systemd
        for w in suspend/nvidia-suspend suspend/nvidia-resume hibernate/nvidia-hibernate hibernate/nvidia-resume; do
            [[ -L $sd/system/systemd-${w%/*}.service.wants/${w#*/}.service && -f $sd/system/${w#*/}.service ]] || fail "systemd-${w%/*} does not want ${w#*/}"
        done
        [[ -x $sd/system-sleep/nvidia && -x $mnt/usr/bin/nvidia-sleep.sh ]] || fail "the sleep hooks are missing"
        echo "ok   nvidia sysext: signed, merges on its kernel only, labelled, modules signed & built for it, both driver choices resolve, suspend set up"
    '

# Build, pack & check the nvidia sysext for the built image into OUT
nvidia out="output/nvidia":
    {{ just_executable() }} --justfile {{ justfile() }} nvidia-tree "{{ out }}"
    {{ just_executable() }} --justfile {{ justfile() }} nvidia-pack "{{ out }}"
    {{ just_executable() }} --justfile {{ justfile() }} nvidia-test "{{ out }}/nvidia-$(< "{{ out }}/version")-x86-64.raw" "{{ out }}/verity.crt"

# The image the sysext NAME of packages is built on, & merges on: the workstation's is the workstation, the others' the base
_sysext-base name:
    @if [[ "{{ name }}" == workstation ]]; then echo {{ WORKSTATION_IMAGE }}; else echo {{ TEST_IMAGE }}; fi

# Build the tree of sysexts/NAME, a sysext of packages, for its built base into OUT/tree, its version into OUT/version
# & the base's SELinux file contexts into OUT/file_contexts:
# a hash of its packages, its base's & sysexts/NAME/
sysext-tree name out:
    #!/usr/bin/env bash
    set -euo pipefail
    base=$({{ just_executable() }} --justfile {{ justfile() }} _sysext-base "{{ name }}")
    built=$(mktemp -d -p "${TMPDIR:-/var/tmp}")
    trap '{{ podman }} run --rm -v "$built:/b" --security-opt label=disable quay.io/fedora/fedora:45 rm -rf /b/usr /b/packages; rmdir -- "$built"' EXIT
    rm -rf -- "{{ out }}/tree"
    mkdir -p "{{ out }}/tree"
    # a sysext of Fedora packages alone is a list of them, built by the shared recipe
    if [[ -e sysexts/{{ name }}/packages ]]; then file=sysexts/packages.Containerfile; else file=sysexts/{{ name }}/Containerfile; fi
    {{ podman }} build --pull=newer --build-arg BASE="$base" --build-arg NAME="{{ name }}" --output type=local,dest="$built" \
        -f "$file" .
    # through tar, so the tree is the caller's, as the packer reads it
    {{ podman }} run --rm -v "$built:/b:ro" --security-opt label=disable quay.io/fedora/fedora:45 tar -C /b -c usr | tar -x -C "{{ out }}/tree"
    src=$({ (cd "sysexts/{{ name }}" && find . \( -type f -o -type l \) | LC_ALL=C sort | while read -r f; do
        stat -c '%n %a' "$f"
        if [[ -L $f ]]; then readlink "$f"; else cat "$f"; fi
    done); [[ ! -e sysexts/{{ name }}/packages ]] || cat sysexts/packages.Containerfile; } | sha256sum)
    # the base's SELinux file contexts label it, with any module the base carries for it (cockpit's, say)
    {{ podman }} run --rm "$base" cat /etc/selinux/targeted/contexts/files/file_contexts > "{{ out }}/file_contexts"
    # its base's packages too: one built on another base is another version
    { echo "$src"; {{ podman }} run --rm -v "$built:/b:ro" --security-opt label=disable quay.io/fedora/fedora:45 cat /b/packages
        {{ podman }} run --rm "$base" rpm -qa | LC_ALL=C sort; } |
        sha256sum | cut -c1-12 > "{{ out }}/version"

# Pack OUT/tree as OUT/NAME-<version>-<arch>.raw, signed as nvidia-pack signs
sysext-pack name out:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    v=$(< "{{ out }}/version") keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"' EXIT
    case $(uname -m) in x86_64) arch=x86-64 ;; aarch64) arch=arm64 ;; *) echo "no sysext for $(uname -m)" >&2; exit 1 ;; esac
    rm -f "{{ out }}/{{ name }}"-*.raw
    # userspace only: it merges on any Fedora 45 base, whatever its kernel, or, for the workstation's, on the workstation
    id=fedora reload= restart=
    [[ {{ name }} != workstation ]] || id=novatron-workstation
    # its units start on a merge at runtime, & homebrew-setup.service makes the prefix there & then
    [[ {{ name }} != homebrew ]] || reload=1 restart=homebrew-setup.service
    # its sockets & services are there for systemctl at once
    [[ {{ name }} != cockpit && {{ name }} != network && {{ name }} != hardware ]] || reload=1
    EXT_NAME={{ name }} EXT_VERSION=$v EXT_TREE="{{ out }}/tree" EXT_ARCH=$arch EXT_ID=$id EXT_VERSION_ID=45 \
        EXT_RELOAD_MANAGER=$reload EXT_RESTART_UNITS=$restart EXT_FILE_CONTEXTS="{{ out }}/file_contexts" \
        {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . ext-build "{{ out }}"
    if [[ -n ${EXT_SIGNING_KEY:-} ]]; then
        cert=${EXTENSION_CERT:-$(ls fedora/system-files/usr/lib/verity.d/*.crt)}
        [[ $cert != *$'\n'* && -s $cert ]] || { echo "one certificate is needed, not: $cert" >&2; exit 1; }
        key=$EXT_SIGNING_KEY
    else
        echo "signing the sysext for a certificate made for this build"
        cert=$keys/cert
        (umask 077 && openssl req -quiet -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test extensions" \
            -keyout "$keys/key" -out "$cert" 2> /dev/null)
        key=$(< "$keys/key")
    fi
    EXT_SIGNING_KEY=$key EXT_CERT=$cert {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . \
        ext-sign "{{ out }}/{{ name }}-$v-$arch.raw"
    cp "$cert" "{{ out }}/verity.crt"

# Check RAW on the built workstation: it merges only once CERT is trusted, on any Fedora 45 kernel, & what it holds runs;
# & that the plain base refuses it
workstation-sysext-test raw cert:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}") cert=$(realpath -e -- "{{ cert }}")
    {{ podman }} run --rm --privileged --security-opt label=disable --tmpfs /run -v /dev:/dev -v "$raw:/ext.raw:ro" \
        -v "$cert:/verity.crt:ro" {{ WORKSTATION_IMAGE }} bash -euo pipefail -c '
        fail() { echo "FAIL $*" >&2; exit 1; }
        # systemd-sysext mounts in a namespace of its own, & its /usr must reach this one
        mount --make-rshared /
        # only the certificate it is signed for is trusted: hide those the image ships, such as the real one
        for d in /usr/lib/verity.d /etc/verity.d; do [[ ! -d $d ]] || mount -t tmpfs none "$d"; done
        rel=/usr/lib/extension-release.d/extension-release.workstation
        mkdir -p /run/extensions
        ln -s /ext.raw /run/extensions/workstation.raw
        systemd-sysext merge > /dev/null 2>&1 || true
        [[ ! -e $rel ]] || fail "it merges with no certificate trusted"
        install -D -m 0644 /verity.crt /run/verity.d/test.crt
        systemd-sysext refresh
        [[ -e $rel ]] || fail "it does not merge once its certificate is trusted"
        mnt=$(mktemp -d)
        systemd-dissect --image-policy=root=signed+absent:usr=signed+absent --mount --read-only /ext.raw "$mnt"
        bad=$(find "$mnt" -printf "%Z %P\n" | grep -m1 -E "^\?|:unlabeled_t:" || true)
        systemd-dissect --umount "$mnt"
        [[ -z $bad ]] || fail "unlabelled: $bad"
        grep -qx ID=novatron-workstation "$rel" && grep -qx VERSION_ID=45 "$rel" && ! grep -q ^SYSEXT_LEVEL= "$rel" ||
            fail "it is not for the workstation of every Fedora 45 kernel: $(tr "\n" " " < "$rel")"
        missing=$(systemd-dissect --image-policy="*" --list /ext.raw | sed "s|^/||" | grep -E "^(usr|opt)/" | while read -r f; do
            [[ -f /$f && ! -L /$f && $(head -c4 "/$f" | od -An -c | tr -d " ") == 177ELF ]] || continue
            # a program'"'"'s own libraries, in its directory under /usr/lib, are found there
            app=$(sed -nE "s|^(usr/lib(64)?/[^/]+)/.+|/\1|p" <<< "$f")
            LD_LIBRARY_PATH=$app ldd "/$f" 2> /dev/null | sed -n "s|^\t*\(.*\) => not found|/$f: \1|p"
        done)
        [[ -z $missing ]] || fail "libraries not found: $missing"
        [[ $(ghostty --version | head -1) == Ghostty\ * ]] || fail "ghostty does not run"
        [[ $(firefox-beta --version) =~ ^Mozilla\ Firefox\ [0-9.]+b[0-9]+$ ]] || fail "firefox-beta does not run, or is no beta"
        env=$(/usr/lib/systemd/user-environment-generators/30-systemd-environment-d-generator)
        schemas=$(sed -n "s/^GSETTINGS_SCHEMA_DIR=//p" <<< "$env")
        [[ $schemas == /usr/share/workstation-sysext/glib-2.0/schemas* ]] || fail "sessions do not get its GSettings schemas"
        XDG_DATA_DIRS=/none GSETTINGS_SCHEMA_DIR=$schemas gsettings list-keys org.gnome.nautilus.preferences > /dev/null ||
            fail "Nautilus has no schemas"
        echo "ok   workstation sysext: signed, labelled, merges on the workstation of any Fedora 45 kernel, its programs find their libraries & run"
    '
    # & not on the plain base, though its certificate is trusted
    {{ podman }} run --rm --privileged --security-opt label=disable --tmpfs /run -v /dev:/dev -v "$raw:/ext.raw:ro" \
        -v "$cert:/verity.crt:ro" {{ TEST_IMAGE }} bash -euo pipefail -c '
        mount --make-rshared /
        mkdir -p /run/extensions
        ln -s /ext.raw /run/extensions/workstation.raw
        install -D -m 0644 /verity.crt /run/verity.d/test.crt
        out=$(systemd-sysext merge --no-reload 2>&1 || true)
        if [[ -e /usr/lib/extension-release.d/extension-release.workstation ]]; then echo "FAIL it merges on the plain base" >&2; exit 1; fi
        grep -qE "incompatible|No extensions found" <<< "$out" || { echo "FAIL not refused as incompatible: $out" >&2; exit 1; }
        echo "ok   workstation sysext: refused on the plain base"
    '

# Build, pack & check the workstation sysext for the built workstation into OUT
workstation-sysext out="output/workstation":
    {{ just_executable() }} --justfile {{ justfile() }} sysext-tree workstation "{{ out }}"
    {{ just_executable() }} --justfile {{ justfile() }} sysext-pack workstation "{{ out }}"
    {{ just_executable() }} --justfile {{ justfile() }} workstation-sysext-test "{{ out }}"/workstation-*.raw "{{ out }}/verity.crt"

# Check RAW on the built image, in a container: it merges only once CERT is trusted, on any Fedora 45 kernel, its git
# & tar run, & its Homebrew is the pinned one
homebrew-sysext-test raw cert:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}") cert=$(realpath -e -- "{{ cert }}")
    commit=$(sed -n 's/^ARG BREW_COMMIT=//p' sysexts/homebrew/Containerfile)
    {{ podman }} run --rm --privileged --security-opt label=disable --tmpfs /run -v /dev:/dev -v "$raw:/ext.raw:ro" \
        -v "$cert:/verity.crt:ro" -e COMMIT="$commit" {{ TEST_IMAGE }} bash -euo pipefail -c '
        fail() { echo "FAIL $*" >&2; exit 1; }
        mount --make-rshared /
        for d in /usr/lib/verity.d /etc/verity.d; do [[ ! -d $d ]] || mount -t tmpfs none "$d"; done
        rel=/usr/lib/extension-release.d/extension-release.homebrew
        mkdir -p /run/extensions
        ln -s /ext.raw /run/extensions/homebrew.raw
        systemd-sysext merge --no-reload > /dev/null 2>&1 || true
        [[ ! -e $rel ]] || fail "it merges with no certificate trusted"
        install -D -m 0644 /verity.crt /run/verity.d/test.crt
        # no manager to reload in a container
        systemd-sysext refresh --no-reload
        [[ -e $rel ]] || fail "it does not merge once its certificate is trusted"
        grep -qx ID=fedora "$rel" && grep -qx VERSION_ID=45 "$rel" && ! grep -q ^SYSEXT_LEVEL= "$rel" ||
            fail "it is not for every Fedora 45 kernel: $(tr "\n" " " < "$rel")"
        git --version && tar --version | head -1 || fail "git or tar does not run"
        [[ $(git -C /usr/share/homebrew/brew.git rev-parse stable) == "$COMMIT" ]] || fail "its Homebrew is not $COMMIT"
        git clone -q --branch stable file:///usr/share/homebrew/brew.git /tmp/brew || fail "its Homebrew does not clone"
        echo "ok   homebrew sysext: signed, merges on any Fedora 45 kernel, git & tar run, Homebrew $COMMIT clones"
    '

# Install the built image, trusting CERT, to a disk & boot it in a VM. Put RAW, the homebrew sysext, in /var/lib/extensions
# & check over SSH that it merges at runtime, with Homebrew in place before the refresh returns, that brew updates &
# stowah installs a formula with it; then that it merges at boot & all still runs.
test-homebrew raw cert:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    set -euo pipefail

    read -r -d '' lib << 'EOF' || true
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    settled() {
        systemctl is-system-running --wait
        local failed
        failed=$(systemctl --failed --no-legend --plain)
        echo "$failed"
        [[ -z $failed ]]
    }
    EOF

    read -r -d '' runtime << 'EOF' || true
    check "no failed units before" settled
    check "it merges at runtime, & Homebrew is in place when the refresh returns" bash -c 'systemd-sysext refresh && test -e /usr/lib/extension-release.d/extension-release.homebrew && [ "$(cd / && runuser -u linuxbrew -- git -C /home/linuxbrew/.linuxbrew/Homebrew rev-parse HEAD)" = "$COMMIT" ]'
    check "homebrew-setup made its user & prefix" bash -c '[ "$(systemctl show -P Result homebrew-setup)" = success ] && [ "$(stat -c "%U %G %a" /home/linuxbrew/.linuxbrew)" = "linuxbrew linuxbrew 755" ]'
    useradd -m tester
    check "brew runs for a user, from a login shell" bash -c 'runuser -l tester -c "brew --version" | grep "^Homebrew "'
    check "& as linuxbrew" bash -c 'cd / && runuser -u linuxbrew -- /home/linuxbrew/.linuxbrew/bin/brew --version | grep "^Homebrew "'
    check "root's brew updates it, as linuxbrew" bash -c 'cd /root && /usr/bin/brew update'
    printf '%s\n' 'brew "hello"' > /etc/Brewfile
    mkdir -p /etc/stowah
    printf '%s\n' '[brew.tools]' 'file = "/etc/Brewfile"' 'user = "linuxbrew"' > /etc/stowah/config.toml
    check "stowah installs a formula" stowah sync
    check "every user finds it, after the system's tools" bash -c 'runuser -l tester -c "command -v hello && hello" | tee /dev/stderr | grep -qx "Hello, world!" && runuser -l tester -c "echo \$PATH" | grep -q ":/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin$"'
    check "& root, from a login shell, as run0 --via-shell gives it" bash -c 'bash -lc "hello" | grep -qx "Hello, world!"'
    check "it was poured from a bottle" bash -c 'cd / && runuser -u linuxbrew -- /home/linuxbrew/.linuxbrew/bin/brew info --json=v2 hello | grep -q "\"poured_from_bottle\": *true"'
    check "a user looks things up from linuxbrew's index, with no lock of the prefix" bash -c 'out=$(runuser -l tester -c "cd ~ && brew search hello && brew list && brew desc hello && brew outdated" 2>&1); echo "$out" >&2; ! grep -q "Permission denied" <<< "$out" && grep -qx hello <<< "$out"'
    check "no failed units after" settled
    EOF

    read -r -d '' at_boot << 'EOF' || true
    check "no failed units" settled
    check "the sysext merged in the initramfs" bash -c 'journalctl -b -o cat -u systemd-sysext-sysroot.service | grep -q homebrew && test -e /usr/lib/extension-release.d/extension-release.homebrew'
    check "homebrew-setup skips the Homebrew already in place" bash -c '[ "$(systemctl show -P ConditionResult homebrew-setup)" = no ] && cd / && runuser -u linuxbrew -- git -C /home/linuxbrew/.linuxbrew/Homebrew describe --tags'
    check "brew & what it installed still run" bash -c 'runuser -l tester -c "brew --version && hello" | grep -qx "Hello, world!"'
    EOF

    image=$TEST_IMAGE port=${PORT:-2222}
    commit=$(sed -n 's/^ARG BREW_COMMIT=//p' sysexts/homebrew/Containerfile)
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    tested=${TEST_IMAGE%:*}-homebrew-test:${TEST_IMAGE##*:}
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo env -u XDG_RUNTIME_DIR podman rmi -f "$tested" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    # the image, trusting CERT, in the initramfs too, as a machine's image adds its own
    mkdir "$work/derived" && cp "{{ cert }}" "$work/derived/test.crt"
    printf '%s\n' "FROM $image" "COPY test.crt /usr/lib/verity.d/test.crt" "RUN <<'X'" "set -euo pipefail" \
        'kver=$(ls /usr/lib/modules)' 'dracut --force --no-hostonly --kver "$kver" "/usr/lib/modules/$kver/initramfs.img"' X > "$work/derived/Containerfile"
    sudo env -u XDG_RUNTIME_DIR podman build -q --cap-add=all --device /dev/fuse --security-opt label=disable -t "$tested" "$work/derived" > /dev/null
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 10G "$work/disk.raw"
    sudo env -u XDG_RUNTIME_DIR podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$tested" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    [[ -O $work/disk.raw ]] || { echo "boot: bootc replaced $work/disk.raw" >&2; exit 1; }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.fd vars=/usr/share/OVMF/OVMF_VARS_4M.fd format=raw
    cp "$vars" "$work/vars"
    start() {
        qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 2048 -display none -serial "file:$work/console" \
            -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
            -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
            -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
        vm=$!
    }
    run() {
        ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
            -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 "$@"
    }
    up() {
        for ((i = 0; i < 90; i++)); do
            run true 2> /dev/null && return
            kill -0 "$vm" && sleep 2
        done
        tail -n 60 "$work/console"
        echo "boot: no SSH after three minutes" >&2
        exit 1
    }
    checks() {
        printf '%s\n' "$lib" "export COMMIT=$commit" "$1" 'exit "$fail"' | run bash -s || {
            run journalctl -b -p warning --no-pager | tail -n 40
            exit 1
        }
    }
    start
    up
    run 'mkdir -p /var/lib/extensions && cat > /var/lib/extensions/homebrew.raw' < "{{ raw }}"
    checks "$runtime"
    run systemctl poweroff || true
    wait "$vm"
    start
    up
    checks "$at_boot"

# Check RAW on the built image, in a container: it merges only once CERT is trusted, on any Fedora 45 kernel, its
# programs find their libraries, & Cockpit finds its pages, the machined & nftables ones too
cockpit-sysext-test raw cert:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}") cert=$(realpath -e -- "{{ cert }}")
    {{ podman }} run --rm --privileged --security-opt label=disable --tmpfs /run -v /dev:/dev -v "$raw:/ext.raw:ro" \
        -v "$cert:/verity.crt:ro" {{ TEST_IMAGE }} bash -euo pipefail -c '
        fail() { echo "FAIL $*" >&2; exit 1; }
        mount --make-rshared /
        for d in /usr/lib/verity.d /etc/verity.d; do [[ ! -d $d ]] || mount -t tmpfs none "$d"; done
        rel=/usr/lib/extension-release.d/extension-release.cockpit
        mkdir -p /run/extensions
        ln -s /ext.raw /run/extensions/cockpit.raw
        systemd-sysext merge --no-reload > /dev/null 2>&1 || true
        [[ ! -e $rel ]] || fail "it merges with no certificate trusted"
        install -D -m 0644 /verity.crt /run/verity.d/test.crt
        systemd-sysext refresh --no-reload
        [[ -e $rel ]] || fail "it does not merge once its certificate is trusted"
        grep -qx ID=fedora "$rel" && grep -qx VERSION_ID=45 "$rel" && ! grep -q ^SYSEXT_LEVEL= "$rel" ||
            fail "it is not for every Fedora 45 kernel: $(tr "\n" " " < "$rel")"
        missing=$(systemd-dissect --image-policy="*" --list /ext.raw | sed "s|^/||" | grep "^usr/" | while read -r f; do
            [[ -f /$f && ! -L /$f && $(head -c4 "/$f" | od -An -c | tr -d " ") == 177ELF ]] || continue
            ldd "/$f" 2> /dev/null | sed -n "s|^\t*\(.*\) => not found|/$f: \1|p"
        done)
        [[ -z $missing ]] || fail "libraries not found: $missing"
        packages=$(cockpit-bridge --packages)
        for p in machined:machined nftables:nftables podman:podman storage:storaged system:systemd; do
            grep -qE "^${p%:*} .* /usr/share/cockpit/${p#*:}\$" <<< "$packages" || fail "Cockpit does not find its ${p%:*} page: $packages"
        done
        [[ -L /usr/lib/systemd/system/sockets.target.wants/cockpit.socket ]] || fail "cockpit.socket is not enabled"
        # as vmspawn makes a guest its TPM, with a configuration of its own & none in /etc
        t=$(mktemp -d)
        printf "statedir = %s\nsigningkey = %s/ca.key\nissuercert = %s/ca.pem\ncertserial = %s/serial\n" "$t" "$t" "$t" "$t" > "$t/ca.conf"
        printf "%s\n" "--platform-manufacturer test" "--platform-version 1" "--platform-model test" > "$t/ca.options"
        printf "create_certs_tool = %s\ncreate_certs_tool_config = %s/ca.conf\ncreate_certs_tool_options = %s/ca.options\n" /usr/bin/swtpm_localca "$t" "$t" > "$t/setup.conf"
        out=$(swtpm_setup --tpm-state "$t" --tpm2 --pcr-banks sha256 --ecc --createek --create-ek-cert --create-platform-cert --lock-nvram --config "$t/setup.conf" 2>&1) &&
            [[ -s $t/tpm2-00.permall ]] || fail "vmspawn cannot give a guest a TPM: $out"
        [[ -x /usr/libexec/virtiofsd ]] || fail "vmspawn cannot give a guest a shared folder"
        grep -q "file=/usr/share/cockpit-sysext/disallowed-users onerr=fail" /usr/lib/pam.d/cockpit && grep -qx root /usr/share/cockpit-sysext/disallowed-users ||
            fail "its PAM service does not refuse root"
        echo "ok   cockpit sysext: signed, merges on any Fedora 45 kernel, its programs find their libraries, Cockpit finds every page, guests get TPMs & shared folders"
    '

# Check RAW, the sysext of Fedora packages NAME, on the built image, in a container: it merges only once CERT is trusted,
# on any Fedora 45 kernel, its programs find their libraries, & sysexts/NAME/test passes
packages-sysext-test name raw cert:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}") cert=$(realpath -e -- "{{ cert }}") t=$(realpath -e -- "sysexts/{{ name }}/test")
    {{ podman }} run --rm --privileged --security-opt label=disable --tmpfs /run -v /dev:/dev -v "$raw:/ext.raw:ro" \
        -v "$cert:/verity.crt:ro" -v "$t:/test:ro" -e NAME={{ name }} {{ TEST_IMAGE }} bash -euo pipefail -c '
        fail() { echo "FAIL $*" >&2; exit 1; }
        mount --make-rshared /
        for d in /usr/lib/verity.d /etc/verity.d; do [[ ! -d $d ]] || mount -t tmpfs none "$d"; done
        rel=/usr/lib/extension-release.d/extension-release.$NAME
        mkdir -p /run/extensions
        ln -s /ext.raw "/run/extensions/$NAME.raw"
        systemd-sysext merge --no-reload > /dev/null 2>&1 || true
        [[ ! -e $rel ]] || fail "it merges with no certificate trusted"
        install -D -m 0644 /verity.crt /run/verity.d/test.crt
        systemd-sysext refresh --no-reload
        [[ -e $rel ]] || fail "it does not merge once its certificate is trusted"
        grep -qx ID=fedora "$rel" && grep -qx VERSION_ID=45 "$rel" && ! grep -q ^SYSEXT_LEVEL= "$rel" ||
            fail "it is not for every Fedora 45 kernel: $(tr "\n" " " < "$rel")"
        missing=$(systemd-dissect --image-policy="*" --list /ext.raw | sed "s|^/||" | grep "^usr/" | while read -r f; do
            [[ -f /$f && ! -L /$f && $(head -c4 "/$f" | od -An -c | tr -d " ") == 177ELF ]] || continue
            ldd "/$f" 2> /dev/null | sed -n "s|^\t*\(.*\) => not found|/$f: \1|p"
        done)
        [[ -z $missing ]] || fail "libraries not found: $missing"
        bash -euo pipefail -x /test || fail "sysexts/$NAME/test"
        echo "ok   $NAME sysext: signed, merges on any Fedora 45 kernel, its programs find their libraries & run"
    '

# Install the built image, trusting CERT, to a disk & boot it in a VM. Put RAW, the cockpit sysext, in /var/lib/extensions
# & check over SSH that it merges at runtime & Cockpit answers; then that it merges at boot, Cockpit listens from the
# start & logs a user in but not root, & that the novatron firewall still keeps port 9090 shut, with cockpit-nftables'
# table beside it too, until a machine's rule opens it.
test-cockpit raw cert:
    #!/usr/bin/env bash
    # shellcheck disable=SC2016
    set -euo pipefail

    read -r -d '' lib << 'EOF' || true
    fail=0
    check() {
        local what=$1
        shift
        if "$@" < /dev/null > /tmp/out 2>&1; then echo "ok   $what"; else
            echo "FAIL $what"
            sed 's/^/       /' /tmp/out
            fail=1
        fi
    }
    settled() {
        systemctl is-system-running --wait
        local failed
        failed=$(systemctl --failed --no-legend --plain)
        echo "$failed"
        [[ -z $failed ]]
    }
    login() {
        curl -sk -o /dev/null -w '%{http_code}' -u "$1:$2" https://localhost:9090/cockpit/login
    }
    # for the checks' own shells
    export -f login
    EOF

    read -r -d '' runtime << 'EOF' || true
    check "no failed units before" settled
    check "it merges at runtime" bash -c 'systemd-sysext refresh && test -e /usr/lib/extension-release.d/extension-release.cockpit'
    check "cockpit.socket starts & Cockpit answers" bash -c 'systemctl start cockpit.socket && curl -sfk https://localhost:9090/ | grep -qi cockpit'
    EOF

    read -r -d '' at_boot << 'EOF' || true
    check "no failed units" settled
    check "the sysext merged in the initramfs" bash -c 'journalctl -b -o cat -u systemd-sysext-sysroot.service | grep -q cockpit && test -e /usr/lib/extension-release.d/extension-release.cockpit'
    check "cockpit.socket is active from the start" systemctl is-active cockpit.socket
    check "Cockpit answers on 9090 with its login page" bash -c '[ "$(curl -sk -o /tmp/page -w "%{http_code}" https://localhost:9090/)" = 200 ] && grep -qi cockpit /tmp/page'
    check "the machined & nftables pages are there" test -s /usr/share/cockpit/machined/manifest.json -a -s /usr/share/cockpit/nftables/manifest.json
    useradd -m -G wheel tester
    echo 'tester:Cockpit-test-1' | chpasswd
    echo 'root:Cockpit-test-1' | chpasswd
    check "Cockpit logs a user in, through PAM" bash -c 'code=$(login tester Cockpit-test-1); echo "$code"; [ "$code" = 200 ] || { journalctl -b --no-pager -o cat -t cockpit-session -t cockpit-ws -u "cockpit*" | tail -n 20; ausearch -m avc -ts recent 2> /dev/null | tail -n 20; journalctl -b --no-pager -o cat -k -g avc | tail -n 10; false; }'
    check "& not with a wrong password" bash -c '[ "$(login tester wrong)" != 200 ]'
    check "& refuses root" bash -c 'code=$(login root Cockpit-test-1); echo "$code"; [ "$code" != 200 ]'
    check "Cockpit runs confined, & the session in its user's context" bash -c 'ps -eZ | tee /dev/stderr | grep -E "cockpit_ws_t.* cockpit-ws$" > /dev/null && ! ps -eZ | grep -E "cockpit-(ws|session)$" | grep -q unconfined_service_t'
    check "the novatron firewall drops what it does not let in, & 9090 is not let in" bash -c 'nft list chain inet novatron input | grep -q "policy drop;" && ! nft list table inet novatron | grep -q 9090'
    mkdir -p /etc/nftables
    printf '%s\n' 'table inet cockpit_nftables' 'delete table inet cockpit_nftables' \
        'table inet cockpit_nftables {' '    chain input {' '        type filter hook input priority filter; policy accept;' \
        '        tcp dport 9090 accept' '    }' '}' \
        > /etc/nftables/cockpit-nftables.nft
    check "cockpit-nftables loads its table beside novatron's" bash -c 'systemctl start cockpit-nftables || { journalctl -b --no-pager -o cat -u cockpit-nftables | tail -n 20; journalctl -b --no-pager -o cat -k -g avc | tail -n 10; false; }; nft list table inet cockpit_nftables && nft list chain inet novatron input | grep -q "policy drop;"'
    check "& a reload of the novatron firewall leaves it" bash -c 'systemctl reload novatron-firewall && nft list table inet cockpit_nftables > /dev/null && systemctl reload cockpit-nftables && nft list chain inet novatron input | grep -q "policy drop;"'
    EOF

    image=$TEST_IMAGE port=${PORT:-2222} web=${WEB_PORT:-9092}
    work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
    tested=${TEST_IMAGE%:*}-cockpit-test:${TEST_IMAGE##*:}
    vm=
    cleanup() {
        [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
        sudo env -u XDG_RUNTIME_DIR podman rmi -f "$tested" > /dev/null 2>&1 || true
        sudo rm -rf "${work:?}"
    }
    trap cleanup EXIT

    # the image, trusting CERT, in the initramfs too, as a machine's image adds its own
    mkdir "$work/derived" && cp "{{ cert }}" "$work/derived/test.crt"
    printf '%s\n' "FROM $image" "COPY test.crt /usr/lib/verity.d/test.crt" "RUN <<'X'" "set -euo pipefail" \
        'kver=$(ls /usr/lib/modules)' 'dracut --force --no-hostonly --kver "$kver" "/usr/lib/modules/$kver/initramfs.img"' X > "$work/derived/Containerfile"
    sudo env -u XDG_RUNTIME_DIR podman build -q --cap-add=all --device /dev/fuse --security-opt label=disable -t "$tested" "$work/derived" > /dev/null
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    truncate -s 10G "$work/disk.raw"
    sudo env -u XDG_RUNTIME_DIR podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
        -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$tested" \
        bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
        --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
    [[ -O $work/disk.raw ]] || { echo "boot: bootc replaced $work/disk.raw" >&2; exit 1; }

    code=/usr/share/edk2/ovmf/OVMF_CODE_4M.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2 format=qcow2
    [[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.fd vars=/usr/share/OVMF/OVMF_VARS_4M.fd format=raw
    cp "$vars" "$work/vars"
    start() {
        qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 2048 -display none -serial "file:$work/console" \
            -drive "if=pflash,format=$format,readonly=on,file=$code" -drive "if=pflash,format=$format,file=$work/vars" \
            -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
            -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22,hostfwd=tcp:127.0.0.1:$web-:9090" &
        vm=$!
    }
    run() {
        ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
            -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 "$@"
    }
    up() {
        for ((i = 0; i < 90; i++)); do
            run true 2> /dev/null && return
            kill -0 "$vm" && sleep 2
        done
        tail -n 60 "$work/console"
        echo "boot: no SSH after three minutes" >&2
        exit 1
    }
    checks() {
        printf '%s\n' "$lib" "$1" 'exit "$fail"' | run bash -s || {
            run journalctl -b -p warning --no-pager | tail -n 40
            exit 1
        }
    }
    # from outside the machine, through its firewall
    reach() { [[ $(curl -sk -m 5 -o /dev/null -w '%{http_code}' "https://127.0.0.1:$web/" || true) == 200 ]]; }
    start
    up
    run 'mkdir -p /var/lib/extensions && cat > /var/lib/extensions/cockpit.raw' < "{{ raw }}"
    checks "$runtime"
    run systemctl poweroff || true
    wait "$vm"
    start
    up
    checks "$at_boot"
    if reach; then echo "FAIL Cockpit is reachable from outside before a machine's rule lets it in" >&2; exit 1; fi
    echo "ok   from outside, the novatron firewall keeps 9090 shut, though cockpit-nftables' table accepts it"
    run 'mkdir -p /etc/novatron/firewall.d && echo "add rule inet novatron machine tcp dport 9090 accept" > /etc/novatron/firewall.d/cockpit.nft && systemctl reload novatron-firewall'
    reach || { echo "FAIL a machine's rule in /etc/novatron/firewall.d does not let Cockpit in" >&2; exit 1; }
    echo "ok   a machine's rule in /etc/novatron/firewall.d lets Cockpit in from outside"

# The shared actions: the copy ACTIONS names, or main, cached
_actions:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -n ${ACTIONS:-} ]]; then realpath -e -- "$ACTIONS"; exit 0; fi
    d=${XDG_CACHE_HOME:-$HOME/.cache}/defrostediceman-actions/repo
    if [[ ! -d "$d/.git" ]]; then
        rm -rf "$d.new"
        git clone -q https://github.com/defrostediceman/actions "$d.new"
        git -C "$d.new" checkout -q --detach "origin/${ACTIONS_REF:-{{ actions_ref }}}"
        rm -rf "$d" && mv "$d.new" "$d"
    elif git -C "$d" fetch -q origin "${ACTIONS_REF:-{{ actions_ref }}}"; then
        git -C "$d" checkout -q --force --detach FETCH_HEAD && git -C "$d" clean -qfdx
    else
        echo "offline: using the cached actions at $(git -C "$d" rev-parse --short HEAD)" >&2
    fi
    echo "$d"

lint:
    #!/usr/bin/env bash
    set -euo pipefail
    trap 'rm -f .test.sh .test-workstation.sh .test-homebrew.sh .test-cockpit.sh .checks-*.sh' EXIT
    cmp cosign.pub fedora/system-files/usr/share/pki/sigstore/novatron.pub || { echo "the image's novatron.pub is not cosign.pub" >&2; exit 1; }
    {{ just_executable() }} --show test | sed '1,/^test:$/d; s/^    //' > .test.sh
    {{ just_executable() }} --show test-workstation | sed '1,/^test-workstation /d; s/^    //' > .test-workstation.sh
    {{ just_executable() }} --show test-homebrew | sed '1,/^test-homebrew /d; s/^    //' > .test-homebrew.sh
    {{ just_executable() }} --show test-cockpit | sed '1,/^test-cockpit /d; s/^    //' > .test-cockpit.sh
    # The checks run on the machine, so lint each as the script it becomes there.
    bash -c "$(sed '/^image=/,$d' .test.sh)"'
        for v in on_first_boot with_secure_boot with_confext with_signed_extensions at_boot recovered; do
            printf "%s\n" "#!/usr/bin/env bash" "$lib" "${!v}" "exit \"\$fail\"" > ".checks-$v.sh"
        done'
    bash -c "$(sed '/^exts=/,$d' .test-workstation.sh)"'
        for v in booted with_exts; do
            printf "%s\n" "#!/usr/bin/env bash" "$lib" "${!v}" "exit \"\$fail\"" > ".checks-workstation-$v.sh"
        done'
    bash -c "$(sed '/^image=/,$d' .test-homebrew.sh)"'
        for v in runtime at_boot; do
            printf "%s\n" "#!/usr/bin/env bash" "$lib" "${!v}" "exit \"\$fail\"" > ".checks-homebrew-$v.sh"
        done'
    bash -c "$(sed '/^image=/,$d' .test-cockpit.sh)"'
        for v in runtime at_boot; do
            printf "%s\n" "#!/usr/bin/env bash" "$lib" "${!v}" "exit \"\$fail\"" > ".checks-cockpit-$v.sh"
        done'
    shellcheck="{{ podman }} run --rm --security-opt label=disable -v $PWD:/src:ro -w /src
        docker.io/koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d"
    $shellcheck .test.sh .test-workstation.sh .test-homebrew.sh .test-cockpit.sh fedora/system-files/usr/libexec/shim-update fedora/system-files/usr/bin/shim-enrol \
        fedora/system-files/usr/bin/novatron-provision fedora/system-files/usr/bin/novatron-audit \
        fedora/system-files/usr/libexec/novatron-growroot fedora/system-files/usr/libexec/novatron-uki-addons \
        sysexts/nvidia/usr/libexec/nvidia-cdi-generate sysexts/homebrew/usr/libexec/homebrew-setup sysexts/homebrew/usr/lib/profile.d/homebrew.sh \
        fedora/system-files/etc/profile.d/usr-lib-profile.sh
    $shellcheck -e SC2016,SC2154,SC2329 .checks-*.sh

# Push NAME's sealed image as the commit's for ARCH, unsigned, for the publish job; only if its UKI is signed by
# MOK_CERT_DER (base64)
push name commit arch:
    #!/usr/bin/env bash
    set -euo pipefail
    uki=$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})
    read -r built repo <<< "$uki"
    cert=$(mktemp)
    trap 'rm -f "$cert"' EXIT
    base64 -d <<< "${MOK_CERT_DER:?the UKI signing certificate}" | openssl x509 -inform DER -out "$cert"
    {{ podman }} run --rm -v "$cert:/cert.pem:ro" --security-opt label=disable "${built%:*}:{{ sealed_tag }}" bash -euo pipefail -c '
        dnf -yq install sbsigntools > /dev/null
        set -- /boot/EFI/Linux/*.efi
        (( $# == 1 )) && sbverify --cert /cert.pem "$1"'
    {{ podman }} push "${built%:*}:{{ sealed_tag }}" "$repo:{{ version }}-{{ commit }}-{{ arch }}"

# Join the architectures of NAME's sealed image a commit has, sign them with KEY & then move VERSION to them
publish name commit key:
    #!/usr/bin/env bash
    set -euo pipefail
    read -r _ repo <<< "$({{ just_executable() }} --justfile {{ justfile() }} _uki {{ name }})"
    conf=$(mktemp -d) list=localhost/${repo##*/}-list
    trap 'rm -rf "$conf"' EXIT
    podman manifest rm "$list" 2> /dev/null || true
    podman manifest create "$list"
    n=0
    for arch in amd64 arm64; do
        if skopeo inspect --raw "docker://$repo:{{ version }}-{{ commit }}-$arch" > /dev/null 2>&1; then
            podman manifest add "$list" "docker://$repo:{{ version }}-{{ commit }}-$arch"
            n=$((n + 1))
        else
            echo "::warning::{{ name }}'s sealed image for $arch is not published: MOK_PRIVATE_KEY or MOK_CERT_DER is not set, or its build failed"
        fi
    done
    (( n )) || exit 0
    staged=docker://$repo:{{ version }}-staged
    podman manifest push --all "$list" "$staged"
    : > "$conf/pass"
    printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' "$repo" > "$conf/r.yaml"
    skopeo --registries.d "$conf" copy --all --sign-by-sigstore-private-key "{{ key }}" --sign-passphrase-file "$conf/pass" \
        --sign-identity "$repo:{{ version }}" "$staged" "$staged"
    skopeo copy --all "$staged" "docker://$repo:{{ version }}"

# Push the nvidia sysext RAW, unsigned, as an OCI artifact tagged with the commit
# Push RAW as the commit's nvidia sysext, unsigned, for the publish job; only if every module in it is signed by
# MOK_CERT_DER (base64), so a test key's layer from the cache is never published
nvidia-push raw commit:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}") cert=$(mktemp)
    trap 'rm -f -- "$cert"' EXIT
    base64 -d <<< "${MOK_CERT_DER:?the module signing certificate}" > "$cert"
    hex() { tr -d ":" | tr a-f A-F | sed "s/^0*//"; }
    signer=$(openssl x509 -inform DER -in "$cert" -noout -subject -nameopt multiline | sed -n "s/^ *commonName *= *//p")
    serial=$(openssl x509 -inform DER -in "$cert" -noout -serial | cut -d= -f2 | hex)
    {{ podman }} run --rm --privileged --security-opt label=disable -v /dev:/dev -v "$raw:/nvidia.raw:ro" \
        -e signer="$signer" -e serial="$serial" {{ TEST_IMAGE }} bash -euo pipefail -c '
        hex() { tr -d ":" | tr a-f A-F | sed "s/^0*//"; }
        mnt=$(mktemp -d)
        systemd-dissect --image-policy="*" --mount --read-only /nvidia.raw "$mnt"
        trap "systemd-dissect --umount $mnt" EXIT
        n=0
        for ko in "$mnt"/usr/lib/modules/*/extra/*/*.ko; do
            [[ $(modinfo -F signer "$ko") == "$signer" && $(modinfo -F sig_key "$ko" | hex) == "$serial" ]] ||
                { echo "$ko is not signed by the module signing key" >&2; exit 1; }
            n=$((n + 1))
        done
        (( n > 0 ))'
    artifact={{ sysexts }}/nvidia:{{ commit }}
    {{ podman }} artifact rm "$artifact" 2> /dev/null || true
    {{ podman }} artifact add "$artifact" "{{ raw }}"
    {{ podman }} artifact push "$artifact"

# Sign a commit's nvidia sysext with KEY, then tag it with its kernel & its version
nvidia-publish commit key:
    #!/usr/bin/env bash
    set -euo pipefail
    repo={{ sysexts }}/nvidia
    file=$(skopeo inspect --raw "docker://$repo:{{ commit }}" | jq -er '.layers[0].annotations["org.opencontainers.image.title"]')
    [[ $file =~ ^nvidia-(.+)-x86-64\.raw$ ]] || { echo "unexpected file in the artifact: $file" >&2; exit 1; }
    version=${BASH_REMATCH[1]} kver=${BASH_REMATCH[1]%-*}
    conf=$(mktemp -d)
    trap 'rm -rf "$conf"' EXIT
    printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' "$repo" > "$conf/r.yaml"
    : > "$conf/pass"
    # Each tag is signed while still -staged, so neither ever points at anything unsigned. A version, the kernel & a
    # hash of its sources, is published once & never moved; the kernel's tag follows the newest.
    sign() {
        skopeo --registries.d "$conf" copy --sign-by-sigstore-private-key "{{ key }}" --sign-passphrase-file "$conf/pass" \
            --sign-identity "$repo:$2" "docker://$repo:$1" "docker://$repo:$2-staged"
        skopeo --registries.d "$conf" copy "docker://$repo:$2-staged" "docker://$repo:$2"
    }
    if skopeo inspect --raw "docker://$repo:$version" > /dev/null 2>&1; then
        echo "$version is published already: kept, & $kver moved to it"
    else
        sign "{{ commit }}" "$version"
    fi
    sign "$version" "$kver"

# Push RAW, a sysext of packages, as the commit's for its architecture, unsigned, for the publish job
sysext-push raw commit:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "{{ raw }}" =~ ([a-z]+)-[0-9a-f]+-(x86-64|arm64)\.raw$ ]] || { echo "not a sysext of packages: {{ raw }}" >&2; exit 1; }
    artifact={{ sysexts }}/${BASH_REMATCH[1]}:{{ commit }}-${BASH_REMATCH[2]}
    {{ podman }} artifact rm "$artifact" 2> /dev/null || true
    {{ podman }} artifact add "$artifact" "{{ raw }}"
    {{ podman }} artifact push "$artifact"

# Sign a commit's sysexts NAME with KEY, then tag each with its version & move 45 to it, by architecture:
# VERSION-ARCH & 45-ARCH
sysext-publish name commit key:
    #!/usr/bin/env bash
    set -euo pipefail
    repo={{ sysexts }}/{{ name }}
    conf=$(mktemp -d)
    trap 'rm -rf "$conf"' EXIT
    printf 'docker:\n  %s:\n    use-sigstore-attachments: true\n' "$repo" > "$conf/r.yaml"
    : > "$conf/pass"
    sign() {
        skopeo --registries.d "$conf" copy --sign-by-sigstore-private-key "{{ key }}" --sign-passphrase-file "$conf/pass" \
            --sign-identity "$repo:$2" "docker://$repo:$1" "docker://$repo:$2-staged"
        skopeo --registries.d "$conf" copy "docker://$repo:$2-staged" "docker://$repo:$2"
    }
    for arch in x86-64 arm64; do
        if ! manifest=$(skopeo inspect --raw "docker://$repo:{{ commit }}-$arch" 2> /dev/null); then
            echo "::warning::the {{ name }} sysext for $arch is not published: EXT_SIGNING_KEY is not set, or its build failed"
            continue
        fi
        file=$(jq -er '.layers[0].annotations["org.opencontainers.image.title"]' <<< "$manifest")
        [[ $file =~ ^{{ name }}-([0-9a-f]+)-$arch\.raw$ ]] || { echo "unexpected file in the artifact: $file" >&2; exit 1; }
        version=${BASH_REMATCH[1]}-$arch
        # a version is published once & never moved; 45 follows the newest
        if skopeo inspect --raw "docker://$repo:$version" > /dev/null 2>&1; then
            echo "$version is published already: kept, & 45-$arch moved to it"
        else
            sign "{{ commit }}-$arch" "$version"
        fi
        sign "$version" "{{ version }}-$arch"
    done
