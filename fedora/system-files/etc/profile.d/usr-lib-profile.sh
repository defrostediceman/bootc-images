# shellcheck shell=sh disable=SC1090
# Login shells also read /usr/lib/profile.d, where system extensions, which cannot reach /etc, add to them.
for _usr_profile in /usr/lib/profile.d/*.sh; do
    [ -r "$_usr_profile" ] && . "$_usr_profile"
done
unset _usr_profile
