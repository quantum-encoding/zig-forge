#!/bin/bash
# attrs-macos.sh DIR [WORK]: zcp and zinstall in DIR must leave the attributes, forks, access
# lists, flags, modes and dates that Apple's cp and install do. Works in a new folder under
# WORK (by default the temporary folder). The status is the number of differences.
A=$(cd "$1" && pwd -P) || exit 99; bad=0
D=$(mktemp -d "${2:-${TMPDIR:-/tmp}}/attrs-check-XXXXXX") && cd "$D" || exit 99
umask 022
src() { mkdir s; echo data > s/f; echo fork > s/f/..namedfork/rsrc; xattr -w user.tag hello s/f; xattr -w com.apple.metadata:_kMDItemUserTags TAG s/f; xattr -w com.apple.quarantine "0081;5f000000;Test;" s/f; xattr -wx com.apple.FinderInfo 5445585400000000000000000000000000000000000000000000000000000000 s/f; touch -t 200102030405 s/f; chflags hidden s/f; echo r > s/ro; xattr -w user.tag v s/ro; chmod 444 s/ro; chmod +a "guest deny read" s/f; echo p > s/plain; mkdir s/d; /bin/cp -p s/f s/d/f; xattr -w user.tag dir s/d; chmod 750 s/d; chmod +a "guest deny list" s/d; ln -s f s/l; xattr -s -w user.tag link s/l; }
show() { for x in $(find $1 | sort); do echo "$x $(xattr -s $x | grep -v provenance | sort | while read a; do echo "$a=$(xattr -s -px $a $x | tr -d ' \n' | cut -c1-60)"; done | grep -v quarantine= | tr '\n' ' ')$(xattr -s $x | grep -c quarantine) acl$(/bin/ls -lde $x | grep -c deny) $(stat -f '%Sf %Sp born%SB mod%Sm' -t %Y $x)"; done; }
src
run() { (mkdir t; cd t; echo old > ef; xattr -w user.old 1 ef; chmod +a "guest deny write" ef; mkdir ed ed/d; xattr -w user.old 1 ed/d; "$@" 2>&1 | head -2; echo "exit ${PIPESTATUS[0]}"; show .) ; mv t t.$RANDOM$RANDOM; }
n=0; one() { a=$1; b=$2; shift 2; run $a "$@" > a.txt; run $b "$@" > b.txt; if cmp -s a.txt b.txt; then echo "same  $(basename $a) $*"; else bad=$((bad + 1)); echo "DIFF  $(basename $a) $*"; diff a.txt b.txt; fi; }
C="one /bin/cp $A/zcp"; I="one /usr/bin/install $A/zinstall"
for o in "" -p -a; do for f in f ro plain; do $C $o ../s/$f n; $C $o ../s/$f ef; done; done
for o in -R -pR -a; do $C $o ../s/d n; $C $o ../s/d ed; $C $o ../s/l n; done
for o in "" -p "-m 600"; do for f in f ro plain; do $I $o ../s/$f n; $I $o ../s/$f ef; done; done
exit $bad
