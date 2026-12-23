#!/bin/bash
# move-exfat-macos.sh DIR [WORK [MIN]]: moves by DIR/zmv from and to exFAT on macOS, which
# keeps the attributes of "f" there in a file "._f" beside it. Uses two disk images that
# grow as needed, to about 20 MB together, in a new folder under WORK, and leaves them
# there, detached. Does not start with less than MIN MB free (6656). The status is the
# number of failed checks.
P=$(cd "$1" && pwd -P) || exit 99
[ "$(df -m "${2:-${TMPDIR:-/tmp}}" | awk 'END { print $4 }')" -ge $((${3:-6656} + 40)) ] || { echo "too little free space"; exit 98; }
R=$(mktemp -d "${2:-${TMPDIR:-/tmp}}/zmv-exfat-XXXXXX") && R=$(cd "$R" && pwd -P) && mkdir "$R"/{ex,ap} && cd "$R" || exit 99
trap 'cd /; for i in ex ap; do mount | grep -q " $R/$i " && hdiutil detach -quiet "$R/$i"; done' EXIT
for i in "ex 20m ExFAT" "ap 40m APFS"; do set -- $i
  hdiutil create -quiet -type SPARSE -size $2 -fs $3 -volname z$1 $1 && hdiutil attach -quiet -nobrowse -mountpoint "$R/$1" $1.sparseimage || { echo "no image $1"; exit 99; }
done
bad=0; ok() { if eval "$2"; then echo "ok   $1"; else echo "BAD  $1"; bad=$((bad + 1)); fi; }
ls() { /bin/ls "$@"; }
# A resource fork must be well formed to be accepted here: 16 bytes of header, 256 where
# the data starts, 5 bytes of data, and an empty map.
fork=$(printf '%08x%08x%08x%08x' 256 265 9 30; printf '%0480d' 0; printf '%08x' 5; printf 73706f6f6e; printf '%048d' 0; printf '%s' 001c001effff)
rsrc() { xattr -px com.apple.ResourceFork "$1" 2>/dev/null | tr -d ' \n' | tr A-F a-f; }
tag() { xattr -p user.tag "$1" 2>/dev/null; }
fill() { mkdir $1 $1/sub; for i in 1 2 3; do echo data$i > $1/f$i; done; xattr -w user.tag one $1/f1; xattr -wx com.apple.ResourceFork "$fork" $1/f2; xattr -w user.tag dir $1/sub; }

# What the code relies on.
fill ex/a; ok "macOS keeps attributes in ._ files here" '[ -e ex/a/._f1 -a -e ex/a/._f2 -a -e ex/a/._sub ]'
ok "with resource forks" '[ "$(rsrc ex/a/f2)" = "$fork" ]'
ok "they start as expected" '[ "$(head -c 8 ex/a/._f1 | xxd -p)" = 0005160700020000 ]'
echo x > ex/gone; xattr -w user.tag x ex/gone; perl -e 'unlink "ex/gone"'; ok "they go with their file" '[ ! -e ex/._gone ]'

$P/zmv ex/a ap/a; r=$?; ok "folder from exFAT (exit $r)" '[ $r = 0 -a ! -e ex/a ]'
ok "contents and attributes" '[ "$(cat ap/a/f1 ap/a/f2 ap/a/f3 | tr -d "\n")$(tag ap/a/f1)$(tag ap/a/sub)$(rsrc ap/a/f2)" = "data1data2data3onedir$fork" ]'
ok "no ._ files left over" '[ -z "$(find ap/a -name "._*")" ]'
$P/zmv ap/a ex/b; r=$?; ok "and back (exit $r)" '[ $r = 0 -a ! -e ap/a -a "$(tag ex/b/f1)$(tag ex/b/sub)$(rsrc ex/b/f2)" = "onedir$fork" ]'

# Files that only look like it.
mkdir ex/c; echo f > ex/c/f; echo text > ex/c/._f; echo lone > ex/c/._lone; echo h > ex/c/h; xattr -w user.tag t ex/c/h
# One that has more than macOS shows: a second entry of a kind it does not know.
perl -e 'open F, "+<", "ex/c/._h"; binmode F; seek F, 38, 0; print F pack("N", 5); close F'; odd=$(md5 -q ex/c/._h)
 $P/zmv ex/c ap/c; r=$?
ok "ordinary files named ._* (exit $r)" '[ "$(cat ap/c/._f ex/c/._f 2>/dev/null | head -1)$(cat ap/c/._lone ex/c/._lone 2>/dev/null | head -1)" = textlone ]'
ok "a ._ file with something unknown in it" '[ "$(md5 -q ap/c/._h 2>/dev/null || md5 -q ex/c/._h)" = $odd ]'

# A tag added while the rest is being copied.
fill ex/d; mkfile 8m ex/d/z; $P/zmv ex/d ap/d 2>/dev/null & p=$!; for _ in $(seq 400); do [ -n "$(find ap -maxdepth 2 -name z -size +0 2>/dev/null)" ] && break; sleep 0.002; done
xattr -w user.late 1 ex/d/f3 2>/dev/null; wait $p; r=$?; ok "a late tag is somewhere (exit $r)" '[ -n "$(xattr -p user.late ex/d/f3 2>/dev/null)$(xattr -p user.late ap/d/f3 2>/dev/null)" ]'
echo s > ex/s; xattr -w user.tag s ex/s; $P/zmv ex/s ap/s; r=$?; ok "a single file (exit $r)" '[ $r = 0 -a "$(tag ap/s)" = s -a ! -e ex/s -a ! -e ex/._s ]'
exit $bad
