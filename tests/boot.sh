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

ssh-keygen -q -t ed25519 -N '' -f "$work/key"
truncate -s 10G "$work/disk.raw"
sudo podman run --rm --privileged --pid=host --security-opt label=type:unconfined_t \
    -v /var/lib/containers:/var/lib/containers -v /dev:/dev -v "$work:/work" "$image" \
    bootc install to-disk --composefs-backend --allow-missing-verity --generic-image --skip-fetch-check \
    --root-ssh-authorized-keys /work/key.pub --karg console=ttyS0,115200n8 --via-loopback /work/disk.raw
sudo chown "$(id -u)" "$work/disk.raw"

for dir in /usr/share/edk2/ovmf /usr/share/OVMF; do
    for s in "" _4M; do [[ ! -e $dir/OVMF_CODE$s.fd ]] || fw=("$dir/OVMF_CODE$s.fd" "$dir/OVMF_VARS$s.fd"); done
done
cp "${fw[1]}" "$work/vars.fd"
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 2048 -display none -serial "file:$work/console" \
    -drive if=pflash,format=raw,readonly=on,file="${fw[0]}" -drive if=pflash,format=raw,file="$work/vars.fd" \
    -drive if=virtio,format=raw,file="$work/disk.raw" -device virtio-rng-pci \
    -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" &
vm=$!

run() {
    ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
        -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 "$@"
}
for ((i = 0; i < 60; i++)); do
    run true 2> /dev/null && break
    kill -0 "$vm" && sleep 2
done
run true || {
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
checks checks.sh
reboot
checks confext.sh
run 'head -c 1M /dev/urandom > /var/lib/confexts/broken.raw'
reboot
echo "ok   boots with a broken confext"
