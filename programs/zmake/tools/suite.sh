#!/bin/sh
# suite.sh TREE WORK MAKE [test...]: run GNU make 4.4.1's own test suite against MAKE.
#
# TREE is the unpacked https://ftp.gnu.org/gnu/make/make-4.4.1.tar.gz
# (SHA-256 dd16fb1d67bfab79a72f5e8390735c49e3e8e70b4945a15ab1f81ddb78658fb3) after
# `./configure && make`. WORK is a new directory for every run. Needs perl and a C compiler.
# The suite runs in 8 parts at the same time. The tests that do not pass in full must be
# those in suite-expected.txt.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tree=$(cd "$1" && pwd)
mkdir "$2"
work=$(cd "$2" && pwd)
make=$3
shift 3
all=
if [ $# -eq 0 ]; then
    all=1
    set -- $(cd "$tree/tests/scripts" && ls -d features/* functions/* misc/* options/* targets/* variables/* | grep -v '~$')
fi
for k in 0 1 2 3 4 5 6 7; do
    list=
    i=0
    for t; do
        [ $((i % 8)) = $k ] && list="$list $t"
        i=$((i + 1))
    done
    [ -n "$list" ] || continue
    w=$work/$k
    mkdir -p "$w/src" "$w/tmp"
    cp -r "$tree/tests" "$w/tests"
    cp "$tree/src/gnumake.h" "$w/src/"
    cp "$make" "$w/make"
    (
        ulimit -t 10
        cd "$w/tests"
        TMPDIR=$w/tmp exec perl ./run_make_tests.pl -make "$w/make" -srcdir "$w" $list
    ) >"$work/$k.log" 2>&1 </dev/null &
done
wait
cat "$work"/?.log | grep -E '^(features|functions|misc|options|targets|variables)/' | sort >"$work/all.log"
{ grep -v ' ok ' "$work/all.log" || :; } | sed 's/ \.\.* */ /' >"$work/failed.txt"
cat "$work/failed.txt"
grep -oE '\(?[0-9]+(/[0-9]+)? passed' "$work/all.log" | tr -d '(' |
    awk '{ n = split($1, a, "/"); p += a[1]; t += (n > 1 ? a[2] : a[1]) } END { print p " of " t " passed" }' | tee "$work/total.txt"
[ -z "$all" ] || { cat "$work/failed.txt" "$work/total.txt" | diff "$here/suite-expected.txt" - && echo "as expected"; }
