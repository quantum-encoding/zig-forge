#!/bin/bash
# beside-macos.sh BIN: on macOS, zgzip, zxz, zzstd and zcurl leave a file "._f" of
# somebody's own alone when they make f. On FAT and exFAT macOS itself would overwrite it.
# BIN holds the programs. Works on two small disk images in a temporary folder.
[ "$(uname)" = Darwin ] && [ -x "$1/zgzip" ] || { echo "usage, on macOS: beside-macos.sh BIN"; exit 1; }
B=$(cd "$1" && pwd); HERE=$(cd "$(dirname "$0")" && pwd); W=$(mktemp -d); n=0; bad=0
export B
ok() { n=$((n+1)); [ "$2" = "$3" ] || { bad=$((bad+1)); echo "FAIL $1: $2, not $3"; }; }
for k in ExFAT "MS-DOS FAT32"; do
  m=$W/m; mkdir -p "$m"
  hdiutil create -quiet -size 64m -fs "$k" -volname ZTEST "$W/$n.dmg" && hdiutil attach -quiet -nobrowse -mountpoint "$m" "$W/$n.dmg" || { echo "no $k image"; exit 1; }
  # What to run in the folder, the file it makes, the original, and how to make that.
  while IFS="|" read -r cmd new old make; do
    for own in yes no; do
      d=$m/$n; mkdir "$d"; cd "$d" || exit 1
      [ "$old" ] && { echo data | $make > "$old"; xattr -w user.zcu value "$old"; }
      [ $own = yes ] && echo mine > "._$new"
      python3 "$HERE/web.py" "\$B/$cmd" 2> "$W/err"; r=$?
      if [ $own = yes ]; then
        ok "$k $cmd: refuses" "$((r != 0))" 1; ok "$k $cmd: ._$new" "$(cat "._$new")" mine
        ok "$k $cmd: says so" "$(grep -c '\._' "$W/err")" 1; ok "$k $cmd: no $new" "$([ -e "$new" ] && echo there)" ""
        [ "$old" ] && ok "$k $cmd: $old stays" "$([ -s "$old" ] && xattr -p user.zcu "$old")" value
      else
        ok "$k $cmd alone" "$r" 0; ok "$k $cmd alone: $new" "$([ -s "$new" ] && echo there)" there
        [ "$old" ] && ok "$k $cmd alone: attribute" "$(xattr -p user.zcu "$new")" value
      fi
      ok "$k $cmd: nothing left" "$(find . -name '.z*' -o -name '._.z*')" ""
      cd "$W" || exit 1
    done
  done <<'EOF'
zgzip f|f.gz|f|cat
zgzip -d f.gz|f|f.gz|gzip -nc
zxz -d f.xz|f|f.xz|xz -c
zzstd -d --rm f.zst|f|f.zst|zstd -qc
zcurl -sS -o f $U/a|f||
EOF
  hdiutil detach -quiet "$m"
done
echo "$n checks, $bad bad; images in $W"
[ $bad = 0 ]
