#!/usr/bin/env bash
# Whether other programs find in what is written here what was in the original.
# usage: interop.sh BIN WORKDIR     with dump and make in BIN; run from the program's directory
set -euo pipefail
bin=$1; w=$2; here=$(cd "$(dirname "$0")/.." && pwd); mkdir -p "$w"; cd "$w"
fail=0; n=0
judge() { python3 "$here/tools/judge.py" "$@" | grep -v '^=='; }
same() { n=$((n + 1)); diff "$2" "$3" > diff.txt || { echo "DIFFERS: $1"; head -4 diff.txt | cut -c1-200; fail=1; }; }
for f in "$here"/vectors/made/*.tar; do
  b=$(basename "$f" .tar)
  "$bin/dump" "$f" | grep -v '^==' > want
  for format in ustar pax gnu; do
    "$bin/make" $format "$f" out.tar 2> log || { grep -q DoesNotFit log && continue; echo "FAILS: $b $format"; cat log; fail=1; continue; }
    # Other formats than pax have whole seconds, rounded down.
    if [ $format = pax ]; then cp want w1; else sed -E 's/^(([^ ]+ ){7}-?[0-9]+)\.[0-9]{9}/\1.000000000/' want > w1; fi
    judge tarfile out.tar > got; same "$b $format, CPython" w1 got
    # libarchive reads "-1.75" as -1 and +0.75.
    if ! grep -q ' -[0-9]*\.[0-9]*[1-9][0-9]* ' w1; then judge libarchive out.tar > got; same "$b $format, libarchive" w1 got; fi
    "$TAR" -tvf out.tar > list 2> err || { echo "GNU tar fails: $b $format"; fail=1; }
    [ -s err ] && { echo "GNU tar warns: $b $format"; cat err; fail=1; }
    [ "$(wc -l < list)" = "$(wc -l < want)" ] || { echo "GNU tar lists another number: $b $format"; fail=1; }
  done
  "$bin/make" newc "$f" out.cpio 2> log || { echo "FAILS: $b newc"; cat log; fail=1; continue; }
  "$bin/dump" out.cpio | grep -v '^==' > w1
  judge libarchive out.cpio > got; same "$b newc, libarchive" w1 got
  cpio -it < out.cpio 2> err | wc -l > got; wc -l < w1 > w2; same "$b newc, GNU cpio" w2 got
done
echo "$n comparisons"; [ $fail = 0 ] && echo "all the same"; exit $fail
