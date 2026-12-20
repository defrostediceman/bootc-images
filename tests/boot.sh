#!/usr/bin/env bash
# Install an image to a disk, boot it in a VM & check the machine over SSH: boot.sh IMAGE
set -euo pipefail
image=$1 port=${PORT:-2222}
work=$(mktemp -d -p "${TMPDIR:-/var/tmp}" boot.XXXXXX)
vm=
cleanup() {
    [[ -z $vm ]] || kill "$vm" 2> /dev/null || true
    sudo rm -rf "${work:?}"
}
trap cleanup EXIT

# shellcheck disable=SC2016,SC2024 # awk's variables; $work is ours to write
# The image is public: nobody's account, key or login may be in it.
sudo podman run --rm "$image" bash -c '
    awk -F: "\$3 >= 1000 && \$3 < 60000" /etc/passwd /usr/lib/passwd
    grep -rshE "^u.? +[^ ]+ +[1-9][0-9]{3}([ :]|$)" /usr/lib/sysusers.d /etc/sysusers.d
    find /etc/ssh /usr/lib/ostree /etc/ostree /root/ -name "ssh_host_*" -o -name auth.json -o -name authorized_keys 2> /dev/null
    true' > "$work/personal"
[[ ! -s $work/personal ]] || {
    cat "$work/personal" >&2
    echo "boot: the image holds an account, key or login" >&2
    exit 1
}

tools=localhost/bootc-images-test
sudo podman build -q -t "$tools" - > /dev/null << 'EOT'
FROM quay.io/fedora/fedora:45
RUN dnf -y install --setopt=install_weak_deps=False python3-virt-firmware qemu-img
EOT
# shellcheck disable=SC2024 # $work is ours to write
sudo podman run --rm "$image" cat /usr/share/secure-boot/fedora-systemd-boot.der > "$work/fedora.der"
ssh-keygen -q -t ed25519 -N '' -f "$work/key"
truncate -s 10G "$work/disk.raw"
sudo podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
    -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$image" \
    bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
    --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
sudo chown "$(id -u)" "$work/disk.raw"

# Firmware that can do Secure Boot, & its settings with Microsoft's keys in them: Fedora's files or Ubuntu's.
code=/usr/share/edk2/ovmf/OVMF_CODE_4M.secboot.qcow2 vars=/usr/share/edk2/ovmf/OVMF_VARS_4M.secboot.qcow2 format=qcow2
[[ -e $code ]] || code=/usr/share/OVMF/OVMF_CODE_4M.ms.fd vars=/usr/share/OVMF/OVMF_VARS_4M.ms.fd format=raw
start() { # start SECURE_BOOT
    # Fedora's certificate is added to the settings here. On a machine, someone approves it on the screen.
    sudo podman run --rm --security-opt label=disable -v "$(dirname "$vars"):/fw:ro" -v "$work:/work" "$tools" \
        virt-fw-vars -i "/fw/${vars##*/}" -o /work/vars --set-"$([[ $1 = on ]] && echo true || echo false)" SecureBootEnable \
        --add-mok 605dab50-e046-4300-abb6-3dd810dd8b23 /work/fedora.der > /dev/null
    sudo chown "$(id -u)" "$work/vars"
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
    cat "$(dirname "$0")/lib.sh" "$(dirname "$0")/$1" | run bash -s || {
        run journalctl -b -p warning --no-pager | tail -n 40
        exit 1
    }
}
reboot() {
    local before now
    before=$(run cat /proc/sys/kernel/random/boot_id)
    run systemctl reboot || true # the connection may just go quiet; ServerAlive ends it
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
checks checks.sh
run systemctl poweroff || true
wait "$vm"
start on
up
checks secure-boot.sh
checks confext.sh
run 'head -c 1M /dev/urandom > /var/lib/confexts/broken.raw'
reboot
echo "ok   boots with a broken confext"
