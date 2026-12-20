# shellcheck shell=bash disable=SC2016,SC2154,SC2329 # as in checks.sh
# The second boot, with Secure Boot on & confext.sh's probe in place.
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
exit "$fail"
