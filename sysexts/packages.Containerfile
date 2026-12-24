# The tree of a sysext of Fedora packages, for the base BASE: the packages in sysexts/NAME/packages, & what they need
# that BASE lacks. Only the files they own under /usr ship. Their files in /etc that sysexts/NAME/etc-left-out matches
# are left out, as each works without them or a machine's confext gives them; any other fails the build. Units their
# scriptlets enable are enabled from /usr/lib instead. sysexts/NAME/usr, if there is one, is added over the tree.
ARG BASE=localhost/fedora-bootc:45

FROM ${BASE} AS build
ARG NAME
COPY sysexts/${NAME}/ /sysext/

RUN <<'EOF'
set -euo pipefail
rpm -qa | sort > /tmp/before
find /etc/systemd -type l | sort > /tmp/links-before
semodule -l | sort > /tmp/modules-before
# shellcheck disable=SC2046
dnf -y install --setopt=install_weak_deps=False $(grep -v '^#' /sysext/packages)
removed=$(rpm -qa | sort | comm -23 /tmp/before -)
[ -z "$removed" ] || { echo "the packages upgrade or remove the base's, which a sysext cannot: $removed" >&2; exit 1; }
rpm -qa | sort | comm -13 /tmp/before - | grep -v '^gpg-pubkey-' > /tmp/added
[ -s /tmp/added ] || { echo "the base has every package already" >&2; exit 1; }
modules=$(semodule -l | sort | comm -13 /tmp/modules-before - || true)
[ -z "$modules" ] || { echo "the packages add SELinux modules, which a sysext cannot carry: $modules" >&2; exit 1; }
find /etc/systemd -type l | sort | comm -13 /tmp/links-before - > /tmp/links || true
odd=$(grep -vE '^/etc/systemd/(system|user)/[^/]+\.(wants|requires)/[^/]+$' /tmp/links || true)
[ -z "$odd" ] || { echo "the packages' scriptlets link units in a way a sysext cannot carry: $odd" >&2; exit 1; }

rpm -q --qf '[%{FILEFLAGS:fflags}\t%{FILENAMES}\n]' $(< /tmp/added) | awk -F'\t' '$1 !~ /g/ { print $2 }' | sort -u > /tmp/files
left=$(grep -v '^#' /sysext/etc-left-out 2> /dev/null | paste -sd'|' || true)
etc=$(grep '^/etc/' /tmp/files | { if [ -n "$left" ]; then grep -vE "^/etc/($left)(/.*)?$"; else cat; fi; } || true)
[ -z "$etc" ] || { echo "the packages need files in /etc, which a sysext cannot carry: $etc" >&2; exit 1; }
grep '^/usr/' /tmp/files | grep -v '^/usr/lib/\.build-id' > /tmp/ship || true
odd=$(grep '[[:space:]"\\]' /tmp/ship || true)
[ -z "$odd" ] || { echo "paths with spaces, quotes or backslashes: $odd" >&2; exit 1; }
mkdir /tree
dnf -q -y install tar
tar -C / --no-recursion -cf - -T <(sed 's|^/||' /tmp/ship) | tar -C /tree -xf -
while read -r l; do
    mkdir -p "$(dirname "/tree/usr/lib/${l#/etc/}")"
    ln -s "$(readlink "$l")" "/tree/usr/lib/${l#/etc/}"
done < /tmp/links
[ ! -d /sysext/usr ] || cp -a /sysext/usr/. /tree/usr/
rpm -q --qf '%{NAME}-%{EPOCHNUM}:%{VERSION}-%{RELEASE}.%{ARCH}\n' $(< /tmp/added) | sort > /packages
if find /tree -perm /6000 | grep .; then echo "setuid or setgid files" >&2; exit 1; fi
EOF

FROM scratch
COPY --from=build /tree/usr /usr
COPY --from=build /packages /packages

LABEL org.opencontainers.image.source="https://github.com/defrostediceman/novatron"
