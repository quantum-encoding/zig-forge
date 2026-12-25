#!/bin/sh
# Fetches the specifications and the regression tests of cmark and cmark-gfm, and runs their
# examples: spec.sh DIR      needs `zig build spec`
# The files are not kept here: the specifications are under CC BY-SA 4.0.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1"; cd "$1"
cm=https://raw.githubusercontent.com/commonmark/cmark/0.31.1/test
gh=https://raw.githubusercontent.com/github/cmark-gfm/0.29.0.gfm.13/test
status=0
while read -r mode name url sum passed; do
  [ -f "$name" ] || curl -fsSL -o "$name" "$url"
  echo "$sum  $name" | sha256sum -c --quiet - || { echo "$name is another file"; exit 1; }
  got=$("$here/zig-out/bin/spec" "$mode" "$name" | tail -1) || true
  echo "$name: $got"
  case $got in "$passed passed") ;; *) echo "  expected $passed"; status=1 ;; esac
done <<END
commonmark commonmark-0.31.2.txt https://spec.commonmark.org/0.31.2/spec.txt bfef4ddc97276b6ab6c2a28ace48478e35b1c50e60cde9f517ab8ab030aa3b82 652 of 652
gfm gfm-0.29.txt $gh/spec.txt 7d8e5814befec287ac116786d81ff14e0adc9b13295b4494649e995408fd871c 672 of 672
commonmark cmark-regression.txt $cm/regression.txt aaa16d0e50464dfd03628acb4eaa4db462efb3ae523d7419ba15787add74d3ed 23 of 23
gfm gfm-extensions.txt $gh/extensions.txt a2a45e98be9fca95f564f927265a0f63beea6cae5369d1cf4bde44caa51b2a3a 27 of 30
gfm gfm-regression.txt $gh/regression.txt 0920d7e8134d5e4ec3693f3f52d904b42de45e23a66c29f54fe714dc54213fd9 20 of 26
END
exit $status
