#!/bin/bash
# move-exfat-macos.sh DIR [WORK [MIN [FS]]]: moves by DIR/zmv and copies by DIR/zcp from and
# to exFAT, or with FS "MS-DOS FAT32" to that, on macOS, which keeps the attributes of "f"
# there in a file "._f" beside it. Uses two disk images that
# grow as needed, to about 20 MB together, in a new folder under WORK, and leaves them
# there, detached. Does not start with less than MIN MB free (6656). The status is the
# number of failed checks.
P=$(cd "$1" && pwd -P) || exit 99
[ "$(df -m "${2:-${TMPDIR:-/tmp}}" | awk 'END { print $4 }')" -ge $((${3:-6656} + 40)) ] || { echo "too little free space"; exit 98; }
R=$(mktemp -d "${2:-${TMPDIR:-/tmp}}/zmv-exfat-XXXXXX") && R=$(cd "$R" && pwd -P) && mkdir "$R"/{ex,ap} && cd "$R" || exit 99
trap 'cd /; for i in ex ap; do mount | grep -q " $R/$i " && hdiutil detach -quiet "$R/$i"; done' EXIT
image() { hdiutil create -quiet -type SPARSE -size $2 -fs "$3" -volname Z$1 $1 && hdiutil attach -quiet -nobrowse -mountpoint "$R/$1" $1.sparseimage || { echo "no image $1"; exit 99; }; }
image ex 40m "${4:-ExFAT}"; image ap 40m APFS
# macOS remembers names as they were made; mounted anew it lists them as they are stored.
again() { hdiutil detach -quiet "$R/ex" && hdiutil attach -quiet -nobrowse -mountpoint "$R/ex" ex.sparseimage || { echo "cannot mount again"; exit 99; }; }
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
# Bytes that macOS does not show, where it does not look: they must arrive somewhere.
for at in end 8 300; do
  mkdir ex/h$at; echo x > ex/h$at/f; xattr -w user.tag t ex/h$at/f
  perl -e '($p, $a) = @ARGV; open F, "+<", $p; binmode F; $a eq "end" ? seek F, 0, 2 : seek F, $a, 0; print F "hidden"; close F' ex/h$at/._f $at
  $P/zmv ex/h$at ap/h$at; r=$?; ok "hidden bytes at $at (exit $r)" 'cat ex/h$at/._f ap/h$at/._f 2>/dev/null | grep -q hidden'
done

# race LABEL WHAT INNER: move WHAT of a small tree while the tag of WHAT/INNER changes. If
# the change was made, the new tag must be at the source or at the target.
race() {
  local i d n=0 lost=0 set
  for i in $(seq 30); do
    d=ex/r$1$i; mkdir -p $d/s; for f in 1 2 3; do echo $f > $d/s/$f; xattr -w user.tag old $d/s/$f; done; touch $d/s/none; xattr -w user.tag old $d/s/none; xattr -w user.tag old $d/s
    $P/zmv $d/$2 ap/r$1$i 2>/dev/null & p=$!
    perl -e "select undef, undef, undef, $i / 1500"
    set=no; xattr -w user.tag new $d/$2$3 2>/dev/null && set=yes; wait $p
    [ $set = yes ] || continue
    n=$((n + 1)); [ "$(tag $d/$2$3)" = new ] || [ "$(tag ap/r$1$i$3)" = new ] || lost=$((lost + 1))
  done
  ok "tag changed during a move: $1 ($n changed, $lost lost)" "[ $n -gt 0 -a $lost = 0 ]"
}
race file s/1 ""; race member s /2; race folder s ""; race empty s/none ""

# macOS gives an empty file here a new number with every name.
touch ex/none; $P/zmv ex/none ap/none; r=$?; ok "an empty file (exit $r)" '[ $r = 0 -a ! -e ex/none -a -f ap/none -a ! -s ap/none ]'
mkdir ex/e ex/e/sub; touch ex/e/one; touch ex/e/sub/two; echo x > ex/e/three; touch ex/e/tagged; xattr -w user.tag t ex/e/tagged; $P/zmv ex/e ap/e; r=$?
ok "a folder with empty files (exit $r)" '[ $r = 0 -a ! -e ex/e -a -f ap/e/one -a -f ap/e/sub/two -a "$(cat ap/e/three)$(tag ap/e/tagged)" = xt ]'

# A name with an accent, made in the short form as Windows does, is listed on FAT in the
# long one. In that it cannot be renamed there, until the disk has been mounted anew.
u=$(printf '\303\274'); there() { perl -e 'exit !lstat $ARGV[0]' "$1"; }
for w in made mounted; do
  mkdir ex/n "ex/n/d$u"; echo x > "ex/n/f$u.txt"; touch "ex/n/e$u.txt"; echo y > "ex/n/d$u/g$u.txt"; xattr -w user.tag t "ex/n/f$u.txt"; echo s > "ex/s$u.txt"; touch "ex/z$u.txt"
  [ $w = mounted ] && again; $P/zmv ex/n ap/n$w; r=$?
  ok "a folder with accented names, just $w (exit $r)" '[ $r = 0 -a "$(cat ap/n$w/f*.txt ap/n$w/d*/g*.txt | tr -d "\n")$(tag ap/n$w/f*.txt)" = xyt -a -f ap/n$w/e*.txt ] && ! there ex/n'
  for k in s z; do n=$(echo ex/$k*.txt); $P/zmv "$n" ap/$k$w; r=$?; ok "a single $([ $k = z ] && echo "empty ")file with an accent, just $w (exit $r)" '[ $r = 0 -a -f ap/$k$w -a -z "$(find ex -maxdepth 1 -name "$k*.txt")" ]'; done
  [ -e ex/n ] && mv ex/n ex/left$w
done
$P/zmv ap/nmounted ex/n; r=$?; ok "accented names to it (exit $r)" '[ $r = 0 -a "$(cat ex/n/f*.txt)$(tag ex/n/f*.txt)" = xt ] && ! there ap/nmounted'
echo old > "ex/v$u.txt"; echo new > ap/v; again; n=$(echo ex/v*.txt); $P/zmv ap/v "$n"; r=$?; ok "over a file with an accent (exit $r)" '{ [ $r = 0 -a "$(cat ex/v*.txt)" = new ] && ! there ap/v; } || [ $r != 0 -a "$(cat ex/v*.txt ap/v | tr -d "\n")" = oldnew ]'

# macOS deletes, renames and overwrites "._f" along with "f", even if it is something else.
other() { mkdir $1; echo own > $1/own; echo "a file of its own" > $1/._own; }
saved() { grep -qs "a file of its own" "$@"; }
other ex/x1; $P/zmv ex/x1/own ap/x1 2>/dev/null; r=$?; ok "a foreign ._ file beside a single file (exit $r)" 'saved ex/x1/._own ap/._x1 && [ "$(cat ex/x1/own ap/x1 2>/dev/null | head -1)" = own ]'
other ex/x2; $P/zmv ex/x2 ap/x2; r=$?; ok "one in a folder (exit $r)" '[ $r = 0 ] && saved ap/x2/._own && ! there ex/x2'
other ex/x3; echo new > ap/x3; $P/zmv ap/x3 ex/x3/own 2>/dev/null; r=$?; ok "one beside the target (exit $r)" 'saved ex/x3/._own && [ -n "$(cat ap/x3 2>/dev/null)$(grep new ex/x3/own)" ]'
mkdir ex/x4; echo "a file of its own" > ex/x4/._new; echo new > ap/x4; $P/zmv ap/x4 ex/x4/new 2>/dev/null; r=$?; ok "one beside a new target (exit $r)" 'saved ex/x4/._new && [ -n "$(cat ap/x4 ex/x4/new 2>/dev/null)" ]'

mkdir ex/x5; echo "a file of its own" > ex/x5/._own; echo x > ex/x5/x; $P/zmv ex/x5/x ex/x5/own 2>/dev/null; r=$?; ok "one beside a new name on the disk (exit $r)" 'saved ex/x5/._own ex/x5/._x && [ "$(cat ex/x5/x ex/x5/own 2>/dev/null)" = x ]'

# As old systems wrote them, with a resource fork but no list of attributes: macOS gives
# the fork when asked for it, but does not list it. "$2" is the name of the system.
double() { perl -e '($p, $by, $f) = @ARGV; $f = pack "H*", $f; open F, ">", $p; binmode F; print F pack("N2a16nN6", 0x51607, 0x20000, $by, 2, 9, 50, 32, 2, 82, length $f), "TEXT" . "\0" x 28, $f; close F' "$1" "$2" "$fork"; }
spoon() { grep -qs spoon "$@" || [ "$(rsrc "${1/._/}")$(rsrc "${2/._/}")" = "$fork" ]; }
for by in "Mac OS X        " "Netatalk        "; do k=x6${by:0:1}; mkdir ex/$k ex/$k/d; echo f > ex/$k/f; echo f > ex/$k/d/f; double ex/$k/._f "$by"; double ex/$k/d/._f "$by"; done; again
for k in x6M x6N; do $P/zmv ex/$k/f ap/$k 2>/dev/null; r=$?; ok "an old resource fork, single file, $k (exit $r)" 'spoon ex/$k/._f ap/._$k && [ "$(cat ex/$k/f ap/$k 2>/dev/null | head -1)" = f ]'
  $P/zmv ex/$k/d ap/$k.d; r=$?; ok "one in a folder, $k (exit $r)" '[ $r = 0 ] && spoon ap/$k.d/._f ap/$k.d/._f && ! there ex/$k/d'; done

# Copies take the attributes along with the files, too.
fill ex/k; $P/zcp -a ex/k ex/k2; r=$?; ok "zcp -a on the same disk (exit $r)" '[ $r = 0 -a "$(cat ex/k2/f1)$(tag ex/k2/f1)$(tag ex/k2/sub)$(rsrc ex/k2/f2)" = "data1onedir$fork" ]'
$P/zcp -a ex/k ap/k; r=$?; ok "zcp -a to another (exit $r)" '[ $r = 0 -a "$(tag ap/k/f1)$(tag ap/k/sub)$(rsrc ap/k/f2)" = "onedir$fork" -a -z "$(find ap/k -name "._*")" ]'
mkdir ex/o; echo p > ex/o/p; echo text > ex/o/._p; $P/zcp -a ex/o ap/o; r=$?; ok "zcp -a keeps an ordinary ._ file (exit $r)" '[ "$(cat ap/o/._p)" = text ]'

echo s > ex/s; xattr -w user.tag s ex/s; $P/zmv ex/s ap/s; r=$?; ok "a single file (exit $r)" '[ $r = 0 -a "$(tag ap/s)" = s -a ! -e ex/s -a ! -e ex/._s ]'
exit $bad
