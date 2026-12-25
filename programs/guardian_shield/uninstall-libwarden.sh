#!/bin/bash
# Take libwarden.so, libwarden-fork.so and wardenctl off a machine, as root.
set -eu
[ "$(id -u)" = 0 ] || { echo "run this as root"; exit 1; }
# It must not stand in its own removal's way.
export WARDEN_DISABLE=1

# First of all: while the line is there and the library is not, every program complains.
list=/etc/ld.so.preload
if [ -e $list ] && grep -q libwarden $list; then
    new=$(mktemp $list.XXXXXX)
    # The file is a list of names between blanks or colons, and other libraries may be in it.
    tr -s ' \t:' '\n' < $list | grep -v -e '/libwarden[^/]*$' -e '^$' > "$new" || true
    chmod 644 "$new"
    if [ -s "$new" ]; then mv -f "$new" $list; else rm -f $list "$new"; fi
    echo "taken out of $list"
fi
if [ -e $list ] && grep -q libwarden $list; then echo "$list still names libwarden; nothing else was removed"; exit 1; fi

rm -fv /usr/local/lib/security/libwarden.so /usr/local/lib/security/libwarden-fork.so \
    /usr/lib/libwarden.so /usr/lib/libwarden-fork.so /usr/local/lib/libwarden.so /usr/local/lib/libwarden-fork.so \
    /usr/local/bin/wardenctl /tmp/.warden_emergency_disable /var/run/warden_emergency_disable
if [ -e /etc/warden ]; then
    old=/etc/warden.removed-$(date +%Y%m%d%H%M%S)
    mv /etc/warden "$old"
    echo "the settings are now in $old"
fi

# LD_PRELOAD lines are left to their owners.
grep -lsE '^[^#]*LD_PRELOAD.*libwarden' /etc/environment /etc/profile /etc/profile.d/* /etc/bash.bashrc /etc/zsh/* \
    /root/.{bashrc,profile,zshrc} /home/*/.{bashrc,bash_profile,profile,zshrc,zprofile} |
    sed 's/^/take the LD_PRELOAD line with libwarden out of: /' || true
echo "Done. Programs that are running keep it until they end."
