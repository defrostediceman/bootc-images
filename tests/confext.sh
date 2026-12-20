#!/usr/bin/env bash
# shellcheck disable=SC2154,SC2016 # fail comes from lib.sh; quoted for the inner shell
# Run by boot.sh after a reboot, with the confext that checks.sh left.
check "no failed units with a confext" settled
check "the confext merged before the boot began" test "$(hostnamectl hostname)" = probe-host
check "its user exists" id probe
check "its service started by itself" systemctl is-active probe
check "/etc is writable" bash -c 'echo kept > /etc/kept && useradd kept'
check "sshd & passwd keep their labels" bash -c 'stat -c %C /etc/passwd /etc/shadow | tr "\n" " " | grep "passwd_file_t.*shadow_t"'
systemd-confext refresh --always-refresh=yes
check "changes outlive a refresh" bash -c 'grep kept /etc/kept && id kept'
check "stowah is ready, & idle without a config" bash -c 'stowah version && systemctl is-enabled stowah.timer && [ "$(systemctl show -P ConditionResult stowah)" = no ]'
exit "$fail"
