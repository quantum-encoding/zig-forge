#!/bin/sh
# What zparquet writes to files that the shell opened goes after what is there:
# streams.sh ZPARQUET FILE...
set -u
tool=$1; shift
dir=$(mktemp -d) || exit 1
failed=0
for file; do
    "$tool" check "$file" > "$dir/alone" || failed=1
    [ -s "$dir/alone" ] || { echo "$file: no output"; failed=1; }
    { echo first; cat "$dir/alone"; echo last; } > "$dir/wanted"
    { echo first; "$tool" check "$file"; echo last; } > "$dir/group"
    echo first > "$dir/added"
    "$tool" check "$file" >> "$dir/added"
    echo last >> "$dir/added"
    cmp "$dir/wanted" "$dir/group" && cmp "$dir/wanted" "$dir/added" || failed=1
done
{ echo first; "$tool" check "$dir/nothing"; "$tool" nonsense "$1"; echo last; } > "$dir/errors" 2>&1
[ "$(wc -l < "$dir/errors")" -eq 4 ] && [ "$(sed -n 1p "$dir/errors")" = first ] && [ "$(sed -n 4p "$dir/errors")" = last ] || { cat "$dir/errors"; failed=1; }
# Only what was made above.
unlink "$dir/alone"; unlink "$dir/wanted"; unlink "$dir/group"; unlink "$dir/added"; unlink "$dir/errors"
exit $failed
