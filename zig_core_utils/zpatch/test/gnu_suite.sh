#!/bin/bash
# GNU patch's own tests with another program in place of patch:
#
#     gnu_suite.sh PROGRAM TESTS [TEST...]
#
# TESTS is the folder "tests" of the unpacked source, which is not kept here (GPL):
#     https://ftp.gnu.org/gnu/patch/patch-2.8.tar.xz
#     SHA-256 f87cee69eec2b4fcbf60a396b030ad6aa3415f192aa5f7ee84cad5e11f7f5ae3
# The tests make and remove files in a new folder in $TMPDIR or /tmp.
program=$(realpath "$1") tests=$(realpath "$2"); shift 2
[ -f "$tests/test-lib.sh" ] || { echo "no tests of GNU patch in $tests" >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/tests"
name=zpatch-tested; cp "$program" "$work/bin/$name"
[ $# = 0 ] && set -- $(cd "$tests" && ls | grep -vE '^Makefile|^test-lib')
one() {
    # Without a terminal the questions get empty answers. The program is called by its
    # plain name, which is what it puts in front of its messages.
    ( cd "$work" && PATH=$work/bin:$PATH PATCH=$name srcdir=$tests abs_top_builddir=$work LC_ALL=C TZ=UTC0 \
        timeout 60 setsid -w bash "$tests/$1" > "$work/$1.log" 2>&1 < /dev/null )
    case $? in 0) r=ok ;; 77) r=skip ;; *) r=FAIL ;; esac
    echo "$r $1 $(grep -oE '\([0-9]+ passed, [0-9]+ failed\)' "$work/$1.log" | tail -1)"
}
for t; do one "$t" & while [ "$(jobs -r | wc -l)" -ge 4 ]; do sleep .03; done; done | sort > "$work/all"
cat "$work/all"
echo "$(grep -c '^ok' "$work/all") pass, $(grep -c '^FAIL' "$work/all") fail, $(grep -c '^skip' "$work/all") skipped"
