#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2154,SC2329 # for inner shells; fail & check come from lib.sh
# Run on the booted machine by boot.sh.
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
check "run0 runs bootc" bash -c 'runuser -l admin -c "run0 --via-shell bootc status" | grep -q BootcHost'
key_is_safe() {
    runuser -l admin -c 'mkdir -m 700 .ssh && restorecon .ssh && echo key > .ssh/id && ! run0 true > .ssh/id' && label /var/home/admin/.ssh/id ssh_home_t
}
check "but not ~/.ssh" key_is_safe
check "others cannot" bash -c 'runuser -l tester -c "run0 --no-ask-password true" 2>&1 | grep -i "authentication required\|access denied"'
check "the update timer is not skipped" bash -c 'systemctl start bootc-fetch-apply-updates.timer && systemctl is-active bootc-fetch-apply-updates.timer; rc=$?; systemctl stop bootc-fetch-apply-updates.timer; exit $rc'
check "nor is its service" bash -c '! systemctl show -P Conditions bootc-fetch-apply-updates.service | grep ostree-booted'
check "SSH takes no passwords" bash -c 'sshd -T | grep -iqx "passwordauthentication no"'
check "one port online is enough" bash -c 'systemctl show -P ExecStart systemd-networkd-wait-online | grep -q -- --any && systemctl start systemd-networkd-wait-online'
check "the merge in the initramfs needs the labelled folder" bash -c 'grep -q ConditionPathIsDirectory /usr/lib/systemd/system/systemd-confext-sysroot.service.d/10-bootc.conf && lsinitrd "/usr/lib/modules/$(uname -r)/initramfs.img" | grep -q systemd-confext-sysroot.service.d/10-bootc.conf'

# For confext.sh, after a reboot. A disk image behind a link, as stowah does it.
tree=$(mktemp -d /var/tmp/probe.XXXX) c=$tree/etc
mkdir -p "$c"/{extension-release.d,sysusers.d,systemd/system/multi-user.target.wants}
echo ID=_any > "$c"/extension-release.d/extension-release.probe
echo probe-host > "$c"/hostname
echo 'u probe - "Probe"' > "$c"/sysusers.d/probe.conf
printf '[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/bin/id probe\n' > "$c"/systemd/system/probe.service
ln -s ../probe.service "$c"/systemd/system/multi-user.target.wants/
chcon -R -t etc_t "$tree" && chcon -R -t systemd_unit_file_t "$c"/systemd/system
mke2fs -q -t ext4 -d "$tree" /var/tmp/probe.raw 8M
mkdir -p /var/lib/confexts && ln -s /var/tmp/probe.raw /var/lib/confexts/
exit "$fail"
