#!/usr/bin/env bash
# check-readme.sh: README.md names every program and core utility, and its counts are right.
set -euo pipefail
cd "$(dirname "$0")/.."
bad=0
programs=$(git ls-files 'programs/*/build.zig' | awk -F/ 'NF == 3 { print $2 }' | sort)
listed=$(sed -nE 's/^\| \[[^]]+\]\(programs\/([^)]+)\) \|.*/\1/p' README.md | sort)
tools=$(git ls-files 'zig_core_utils/z*/build.zig' | awk -F/ 'NF == 3 { print $2 }' | sort)
diff <(echo "$programs") <(echo "$listed") || { echo "programs: < has a build.zig but no row, > has a row but no build.zig"; bad=1; }
for t in $tools; do grep -qF "\`$t\`" README.md || { echo "core utility without a mention: $t"; bad=1; }; done
want="$(echo "$programs" | wc -l | tr -d ' ') programs and libraries, $(echo "$tools" | wc -l | tr -d ' ') core utilities"
grep -qF "$want" README.md || { echo "the first line should say: $want"; bad=1; }
for link in $(grep -oE '\]\([^)#]+' README.md | cut -c3- | grep -v '^http' | sort -u); do [ -e "$link" ] || { echo "dead link: $link"; bad=1; }; done
[ $bad = 0 ] && echo "README.md: $want"
exit $bad
