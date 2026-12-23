#!/bin/sh
# Write a converted utility's build.zig: lib/convert-build.sh zcat [zls ...]
# Every converted utility has the same build file apart from its name.
cd "$(dirname "$0")/.." || exit 1
for t in "$@"; do
    [ -d "$t/src" ] || { echo "no such utility: $t" >&2; exit 1; }
    script=null
    for f in test/gnu_parity.sh tests/gnu_parity.sh; do [ -f "$t/$f" ] && script="\"$f\""; done
    sed "s/@TOOL@/$t/g; s|@SCRIPT@|$script|" lib/build.zig.in > "$t/build.zig"
done
