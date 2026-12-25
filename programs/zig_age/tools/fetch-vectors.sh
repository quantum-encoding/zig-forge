#!/bin/sh
# Fetches CCTV's age vectors again, checks them against testdata/cctv.sha256 and writes
# testdata/vectors.zig: fetch-vectors.sh DIR. DIR has to be new. Give --accept as the second
# argument to take a new version of the vectors: the checksums are written then, not checked.
set -eu
commit=b88c4b206254ac543df240097e0f1fcc6a664821
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir "$1"
curl -sSfL "https://codeload.github.com/C2SP/CCTV/tar.gz/$commit" | tar -xzf - -C "$1"
from=$1/CCTV-$commit/age/testdata
if command -v sha256sum >/dev/null; then sum=sha256sum; else sum='shasum -a 256'; fi
if [ "${2:-}" = --accept ]; then
    (cd "$from" && LC_ALL=C $sum *) > "$root/testdata/cctv.sha256"
else
    (cd "$from" && $sum -c "$root/testdata/cctv.sha256" >/dev/null)
fi
mkdir -p "$root/testdata/cctv"
cp "$from"/* "$root/testdata/cctv/"
{
    printf '//! The vectors by name. tools/fetch-vectors.sh writes this file.\n\npub const all = [_][2][]const u8{\n'
    (cd "$from" && LC_ALL=C ls) | while read -r name; do
        printf '    .{ "%s", @embedFile("cctv/%s") },\n' "$name" "$name"
    done
    printf '};\n'
} > "$root/testdata/vectors.zig"
echo "$(ls "$from" | wc -l) vectors"
