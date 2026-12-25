#!/usr/bin/env bash
# Whether other programs find in what is written here what was in the original.
# usage: interop.sh BIN WORKDIR     with dump and make in BIN; needs TAR=GNU-TAR-1.35, and PYTHON=
# one with the package zipfile-zstd; judge-go is `go build tools/judge.go`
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
  for method in stored deflate zstd; do
    "$bin/make" $method "$f" out.zip 2> log || { echo "FAILS: $b $method"; cat log; fail=1; continue; }
    "$bin/dump" out.zip | grep -v '^==' > got
    # ZIP has no owners, whole seconds from 1970 to 2038, and even ones from 1980 to 2107 else.
    awk -v CONVFMT=%.0f '$1 == "file" || $1 == "dir" || $1 == "symlink" { split($8, t, "."); if (t[1] < 0) t[1] = 315532800; if (t[1] > 4354819198) t[1] = 4354819198; if (t[1] > 2147483647) t[1] -= t[1] % 2
      print $1, $2, 0, 0, "-", "-", $7, t[1] ".000000000", $9, $10, $11 }' want > w1
    [ -s w1 ] || continue
    same "$b $method, itself" w1 got
    judge libarchive out.zip | awk '{ $3 = 0; $4 = 0; print }' > lib; same "$b $method, libarchive" got lib
    if [ $method != zstd ]; then
      "$bin/judge-go" out.zip | grep -v '^==' > go; same "$b $method, Go" got go
      unzip -tq out.zip > log 2>&1 || { echo "Info-ZIP: $b $method"; cat log; fail=1; }
      7z t out.zip > log 2>&1 || { echo "7z: $b $method"; cat log; fail=1; }
    fi
    "$PYTHON" -c 'import sys, zipfile_zstd, zipfile; z = zipfile.ZipFile(sys.argv[1]); assert z.testzip() is None and z.comment == b"a comment"; print(len(z.infolist()))' out.zip > py; wc -l < w1 > w2
    same "$b $method, CPython" w2 py
  done
done
echo "$n comparisons"; [ $fail = 0 ] && echo "all the same"; exit $fail
