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
check "names resolve through resolved" bash -c 'systemctl is-active systemd-resolved && resolvectl query localhost'
check "timesyncd keeps the time" bash -c 'systemctl is-active systemd-timesyncd && ! rpm -q chrony'
check "no NetworkManager, firewalld or sudo" bash -c '! rpm -q NetworkManager && ! rpm -q firewalld && ! rpm -q sudo'
useradd -m -G wheel admin
check "wheel can use run0" bash -c '[ "$(runuser -l admin -c "run0 --no-ask-password id -u")" = 0 ]'
run0_files() {
    local f
    for f in /var/home/admin/f /tmp/admin-f; do
        runuser -l admin -c "run0 id -u > $f && run0 id -u >> $f && [ \"\$(run0 cat < $f)\" = \$'0\\n0' ] && run0 ls /none 2> $f.err; grep -q none $f.err" || return 1
    done
    run0 id -u > /root/f && [[ $(< /root/f) == 0 ]]
}
check "run0 reads & writes files" run0_files
key_is_safe() {
    runuser -l admin -c 'mkdir -m 700 .ssh && restorecon .ssh && echo key > .ssh/id && ! run0 true > .ssh/id' && label /var/home/admin/.ssh/id ssh_home_t
}
check "but not ~/.ssh" key_is_safe
check "others cannot" bash -c 'runuser -l tester -c "run0 --no-ask-password true" 2>&1 | grep -i "authentication required\|access denied"'
check "the update timer is not skipped" bash -c 'systemctl start bootc-fetch-apply-updates.timer && systemctl is-active bootc-fetch-apply-updates.timer; rc=$?; systemctl stop bootc-fetch-apply-updates.timer; exit $rc'
check "nor is its service" bash -c '! systemctl show -P Conditions bootc-fetch-apply-updates.service | grep ostree-booted'
check "SSH takes no passwords" bash -c 'sshd -T | grep -iqx "passwordauthentication no"'
check "one port online is enough" bash -c 'systemctl show -P ExecStart systemd-networkd-wait-online | grep -q -- --any && systemctl start systemd-networkd-wait-online'
exit "$fail"
