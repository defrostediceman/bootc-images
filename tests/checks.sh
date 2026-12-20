#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329 # awk programs; functions called through check
# Run on the booted machine by boot.sh.
fail=0
check() {
    local what=$1
    shift
    if "$@" > /tmp/out 2>&1; then echo "ok   $what"; else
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
check "no failed units" settled
check "SELinux enforces" test "$(getenforce)" = Enforcing
check "root is composefs, from an image bootc knows" bash -c 'bootc status --format=json | jq -e .status.booted.composefs'
check "systemd-boot started it" bash -c 'bootctl status | grep -q "systemd-boot"'
check "/usr is read-only" bash -c '! touch /usr/x'
check "/etc & /var are writable" touch /etc/x /var/x
useradd -m tester && install -d -o tester -m 700 /var/home/tester/.ssh && restorecon -R /var/home/tester
check "home is labelled" label /var/home/tester user_home_dir_t
check ".ssh is labelled" label /var/home/tester/.ssh ssh_home_t
check "the update timer is not skipped" bash -c 'systemctl start bootc-fetch-apply-updates.timer && systemctl is-active bootc-fetch-apply-updates.timer; rc=$?; systemctl stop bootc-fetch-apply-updates.timer; exit $rc'
check "nor is its service" bash -c '! systemctl show -P Conditions bootc-fetch-apply-updates.service | grep ostree-booted'
check "SSH takes no passwords" bash -c 'sshd -T | grep -iqx "passwordauthentication no"'
check "one port online is enough" bash -c 'systemctl show -P ExecStart systemd-networkd-wait-online | grep -q -- --any && systemctl start systemd-networkd-wait-online'
exit "$fail"
