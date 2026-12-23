#!/bin/sh
# Write a converted utility's build.zig: lib/convert-build.sh zcat [zls ...]
# Every converted utility has the same build file apart from its name.
cd "$(dirname "$0")/.." || exit 1
for t in "$@"; do
    [ -d "$t/src" ] || { echo "no such utility: $t" >&2; exit 1; }
    sed "s/@TOOL@/$t/g" lib/build.zig.in > "$t/build.zig"
done
