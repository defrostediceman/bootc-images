# shellcheck shell=bash disable=SC2034
# What every set of checks starts with, on the machine itself

# check WHAT COMMAND...: say ok or FAIL, & what COMMAND printed if it failed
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
# settled: the boot is over, & no unit failed
settled() {
    systemctl is-system-running --wait
    local failed
    failed=$(systemctl --failed --no-legend --plain)
    echo "$failed"
    [[ -z $failed ]]
}
# label FILE TYPE: FILE has this SELinux type
label() { [[ $(stat -c %C "$1") == *":$2:"* ]]; }
