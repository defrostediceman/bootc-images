# shellcheck shell=bash disable=SC2016,SC2154
# What the tests that boot a VM share. Each sets $work, a folder with the SSH key & the console's log, $port, which reaches
# the machine's SSH, & $vm, the process of its QEMU

# as USER COMMAND: run COMMAND on the machine
as() {
    ssh -i "$work/key" -p "$port" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=3 \
        -o ServerAliveInterval=2 -o ServerAliveCountMax=3 -o LogLevel=ERROR \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "$1@127.0.0.1" "${@:2}"
}
run() { as root "$@"; }

# checks TEXT: run TEXT, a list of `check` lines, on the machine
checks() {
    printf '%s\n' "$(< tests/on-machine.sh)" "$1" 'exit "$fail"' | run bash -s || {
        run journalctl -b -p warning --no-pager | tail -n 40
        exit 1
    }
}

# up [BOOT]: wait until the machine answers over SSH, in another boot than BOOT, an id of boot_id's
up() {
    local now
    for _ in {1..90}; do
        now=$(boot_id 2> /dev/null) && [[ $now != "${1:-}" ]] && return
        kill -0 "$vm" 2> /dev/null || break
        sleep 2
    done
    tail -n 60 "$work/console"
    echo "boot: no SSH after three minutes, or QEMU stopped: the end of the machine's console is above" >&2
    exit 1
}
boot_id() { run cat /proc/sys/kernel/random/boot_id; }
# reboot_vm: restart the machine, & wait until it answers again
reboot_vm() {
    local before
    before=$(boot_id)
    run systemctl reboot || true
    up "$before"
}
