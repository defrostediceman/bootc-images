# shellcheck shell=bash disable=SC2034 # fail is read by the script that follows
# Put in front of each script that boot.sh runs on the machine.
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
