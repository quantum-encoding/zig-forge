#!/bin/bash
# GNU diffutils' own tests of diff with another program in its place:
#
#     gnu_suite.sh PROGRAM TESTS [TEST...]
#
# TESTS is the folder "tests" of the unpacked source, which is not kept here (GPL):
#     https://ftp.gnu.org/gnu/diffutils/diffutils-3.12.tar.xz
#     SHA-256 7c8b7f9fc8609141fdea9cece85249d308624391ff61dedaf528fcb337727dfd
# Left out are the tests of cmp, diff3 and sdiff, of the build, and of what zdiff does not
# have: ifdef, side-by-side. Files are made in a new folder in $TMPDIR or /tmp.
program=$(realpath "$1") tests=$(realpath "$2"); shift 2
[ -f "$tests/init.sh" ] || { echo "no tests of GNU diffutils in $tests" >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/src" "$work/tests"; cp "$program" "$work/src/diff"
for t in cmp diff3 sdiff; do ln -s "$(command -v $t)" "$work/src/$t"; done
[ $# = 0 ] && set -- basic bignum binary brief-vs-stat-zero-kernel-lies bug-64316 colliding-file-names colors \
    empty-file excess-slash expand-tabs filename-quoting function-line-vs-leading-space ignore-case \
    ignore-matching-lines ignore-tab-expansion invalid-re label-vs-func large-subopt new-file no-dereference \
    no-newline-at-eof starting-file stdin strcoll-0-names strip-trailing-cr timezone y2038-vs-32bit
one() {
    ( cd "$work/tests" && srcdir=$tests abs_srcdir=$tests top_srcdir=$tests/.. abs_top_srcdir=$tests/.. VERSION=3.12 \
        PACKAGE_VERSION=3.12 LC_ALL=C AWK=awk SHELL=/bin/sh built_programs=diff timeout 60 bash "$tests/$1" > "$work/$1.log" 2>&1 )
    case $? in 0) r=ok ;; 77) r=skip ;; *) r=FAIL ;; esac
    echo "$r $1"
}
for t; do one "$t" & while [ "$(jobs -r | wc -l)" -ge 4 ]; do sleep .03; done; done | sort > "$work/all"
cat "$work/all"
echo "$(grep -c '^ok' "$work/all") pass, $(grep -c '^FAIL' "$work/all") fail, $(grep -c '^skip' "$work/all") skipped"
