#!/usr/bin/env bash
# Has another implementation decode what the encoder here writes, and this decoder read
# what the other one writes:
#   interop.sh ZSTD WORKDIR FILE...      needs `zig build pack corpus`
set -uo pipefail
Z=$1; W=$2; shift 2
B=$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin
mkdir -p "$W/ours" "$W/theirs" "$W/plain"
export Z W B
one() {
  f=$1; n=$(basename "$f"); bad=0
  cp "$f" "$W/plain/$n"
  sum=$(sha256sum < "$f")
  check() { if [ "$("$Z" -dq --long=31 -c "$W/ours/$n.$1.zst" | sha256sum)" != "$sum" ]; then echo "DIFFERENT: $n level $1 $2"; bad=1; fi; }
  "$B/pack" -o "$W/ours" -5,1,4,8,13 "$f" 2>/dev/null || { echo "FAILED: $n"; bad=1; }
  for l in -5 1 4 8 13; do check $l whole; done
  "$B/pack" --in-pieces -o "$W/ours" 2,3,6 "$f" 2>/dev/null || { echo "FAILED: $n"; bad=1; }
  for l in 2 3 6; do check $l pieces; done
  "$B/pack" --long --in-pieces -o "$W/ours" 1,5,9 "$f" 2>/dev/null || { echo "FAILED: $n"; bad=1; }
  for l in 1 5 9; do check $l long; done
  if [ "$(stat -c %s "$f")" -lt 12000000 ]; then
    "$B/pack" -o "$W/ours" 16,18,19,22 "$f" 2>/dev/null || { echo "FAILED: $n"; bad=1; }
    for l in 16 18 19 22; do check $l whole; done
  fi
  for a in "-1" "-5" "-12" "-3 --long=27" "--fast=4"; do
    d="$W/theirs/$(echo "$a" | tr -d ' =-')"; mkdir -p "$d"
    "$Z" -qf $a "$f" -o "$d/$n.zst"
  done
  [ $bad = 0 ] && echo "same: $n"
}
export -f one
printf '%s\n' "$@" | xargs -P "$(nproc)" -I{} bash -c 'one "{}"' | sort
for d in "$W"/theirs/*; do "$B/corpus" "$d" "$W/plain" 2>&1 | sed "s|^|$(basename "$d"): |" & done; wait
