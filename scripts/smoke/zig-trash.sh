# a file goes to the trash and comes back
# NSFileManager takes the account's own Trash whatever HOME says.
if [ "$(uname)" = Darwin ]; then export HOME=$(eval echo "~$(id -un)"); else export HOME=$PWD/h; mkdir h; fi
 # Without Full Disk Access macOS shows nobody the Trash: then only the refusal is checked.
if [ "$(uname)" = Darwin ] && ! ls ~/.Trash >/dev/null 2>&1; then ! $OUT/bin/trash list 2>e; grep "Full Disk Access" e; exit; fi
echo keep > zz-smoke-file; $OUT/bin/trash -n zz-smoke-file; [ -f zz-smoke-file ]
$OUT/bin/trash zz-smoke-file; [ ! -e zz-smoke-file ]; $OUT/bin/trash list --json; $OUT/bin/trash restore zz-smoke-file; grep -q keep zz-smoke-file
