#!/bin/bash
# move-macos.sh DIR [WORK]: moves and copies that must not lose files, on macOS.
#
# DIR has zmv, zcp and zinstall. Each check moves files made for it between small disk
# images, all in a new folder under WORK (by default the temporary folder), which is
# left there with 3 to 5 GB in it, so remove old ones. The status is the number of failed checks.
P=$(cd "$1" && pwd -P) || exit 99
R=$(mktemp -d "${2:-${TMPDIR:-/tmp}}/zmv-check-XXXXXX") && R=$(cd "$R" && pwd -P) || exit 99
mkdir -p "$R"/m/{ap,cs,sm,ex,hf} && cd "$R" || exit 99
bad=0
mk() { hdiutil create -quiet -size $2 -fs "$3" -volname zt$1 $R/$1.dmg && hdiutil attach -quiet -nobrowse -mountpoint $R/m/$1 $R/$1.dmg; }
mk ap 2500m APFS; mk cs 100m "Case-sensitive APFS"; mk sm 60m APFS; mk ex 60m ExFAT; mk hf 60m HFS+
trap 'cd /; for i in ap cs sm ex hf; do mount | grep -q " $R/m/$i " && { hdiutil detach -quiet $R/m/$i || echo "still attached: $R/m/$i"; }; done' EXIT
ok() { if eval "$2"; then echo "ok   $1"; else echo "BAD  $1"; bad=$((bad + 1)); fi; }
# 1 changes during the move
mkdir s; echo old > s/edited; echo old > s/replaced; mkfile 700m s/zbig; $P/zmv s m/ap/ 2>e1 & p=$!; sleep 0.4; echo new >> s/edited; echo new > s/r2; mv -f s/r2 s/replaced; echo new > s/third; wait $p; r=$?
ok "1 edited, replaced and new files survive (exit $r)" '[ $r != 0 ] && grep -q new s/edited s/replaced && grep -q new s/third && [ "$(cat s/replaced)" = new ]'
sed 's/^/     /' e1 | head -5
for k in tag acl; do mkdir s$k; echo a > s$k/a; mkfile 500m s$k/z; $P/zmv s$k m/ap/ 2>/dev/null & p=$!; sleep 0.3; [ $k = tag ] && xattr -w user.late 1 s$k/a || chmod +a "guest deny read" s$k/a; kill -0 $p || echo "     too late"; wait $p; r=$?; ok "1 $k added during a move (exit $r)" '[ $r != 0 -a -e s$k/a ]'; done
mkdir m/ap/nolist; chmod 300 m/ap/nolist; echo a > nl; $P/zmv nl m/ap/nolist/ 2>/dev/null; r=$?; chmod 700 m/ap/nolist; ok "a folder that cannot be flushed (exit $r)" '[ $r != 0 -a -e nl -a -z "$(ls -A m/ap/nolist)" ]'
# 2 names differing in case, 3 through a link
mkdir m/cs/t; echo A > m/cs/t/Makefile; echo B > m/cs/t/makefile; $P/zmv m/cs/t m/hf/t 2>e2; r=$?
ok "2 zmv keeps both case variants (exit $r)" '[ $r != 0 ] && [ "$(cat m/cs/t/Makefile m/cs/t/makefile | sort | tr -d "\n")" = AB ]'
mkdir -p m/cs/u; echo A > m/cs/u/Makefile; echo B > m/cs/u/makefile; $P/zcp -r m/cs/u m/ap/u 2>>e2; r=$?; ok "2 zcp -r reports the clash (exit $r)" '[ $r != 0 ]'
for how in "zmv" "zcp -a" "zcp -r"; do echo precious > victim; k=v$RANDOM; mkdir m/cs/$k; ln -s $R/victim m/cs/$k/Link; echo evil > m/cs/$k/link; $P/$how m/cs/$k m/ap/$k 2>>e3; r=$?; ok "3 $how does not write through the link (exit $r)" '[ "$(cat victim)" = precious ]'; done
mkdir vd; mkdir -p m/cs/w/link; ln -s $R/vd m/cs/w/Link; echo evil > m/cs/w/link/f; $P/zcp -r m/cs/w m/ap/w 2>>e3; ok "3 zcp -r does not fill a linked directory" '[ -z "$(ls vd)" ]'
# 5 resource fork, tags, dates, ACL
echo x > f5; head -c 20000 /dev/urandom > f5/..namedfork/rsrc; xattr -w user.tag hello f5; chmod +a "everyone deny delete" f5 2>/dev/null; chmod -a "everyone deny delete" f5; chmod +a "guest deny read" f5; SetFile -d "01/02/2003 04:05:06" f5 2>/dev/null; chflags hidden f5
h=$(md5 -q f5/..namedfork/rsrc); b=$(stat -f '%B %m %Sf' f5); $P/zmv f5 m/ap/f5; r=$?
ok "5 fork kept (exit $r)" '[ "$(md5 -q m/ap/f5/..namedfork/rsrc)" = $h ]'; ok "5 tag kept" '[ "$(xattr -p user.tag m/ap/f5)" = hello ]'; ok "5 dates and flags kept" '[ "$(stat -f "%B %m %Sf" m/ap/f5)" = "$b" ]'; ok "5 ACL kept" 'ls -le m/ap/f5 | grep -q "guest deny read"'
mkdir d5; echo y > d5/a; xattr -w user.tag dir d5; xattr -w user.tag file d5/a; ln -s a d5/l; xattr -s -w user.tag link d5/l; $P/zmv d5 m/hf/; ok "5 tree attributes kept" '[ "$(xattr -p user.tag m/hf/d5)$(xattr -p user.tag m/hf/d5/a)$(xattr -s -p user.tag m/hf/d5/l)" = dirfilelink ]'
echo z > f6; xattr -w user.tag ex f6; $P/zmv f6 m/ex/f6; r=$?; ok "5 attributes on exFAT (exit $r)" '[ "$(xattr -p user.tag m/ex/f6)" = ex ]'
# 7 full disk leaves the destination alone
echo precious > m/sm/x; mkfile 100m x; $P/zmv x m/sm/x 2>e7; r=$?; ok "7 full disk: both kept (exit $r)" '[ $r != 0 ] && [ "$(cat m/sm/x)" = precious ] && [ -s x ] && [ $(ls -A m/sm | grep -vc "^\.fseventsd\|^\.Trashes\|^\.Spot") = 1 ]'
$P/zmv -b x m/sm/x 2>>e7; ok "7 -b: name back in place" '[ "$(cat m/sm/x)" = precious ]'
sed 's/^/     /' e7
echo precious > m/ap/y; mkfile 700m y; $P/zmv y m/ap/y & p=$!; sleep 0.3; kill -9 $p; wait $p 2>/dev/null; ok "7 kill -9: destination whole" '[ "$(cat m/ap/y)" = precious ] && [ -s y ]'
$P/zmv y m/ap/y & p=$!; sleep 0.3; kill -TERM $p; wait $p 2>/dev/null; r=$?; ok "7 interrupt: only the kill -9 leftover (exit $r)" '[ "$(cat m/ap/y)" = precious ] && [ -s y ] && [ $(ls -A m/ap | grep -c "^\.zmv") -le 1 ]'
# 8 links to a failed copy
mkfile 100m h1; ln h1 h2; $P/zmv h1 h2 m/sm/ 2>e8; r=$?; ok "8 both names kept (exit $r)" '[ -s h1 ] && [ -s h2 ] && [ ! -e m/sm/h2 ]'
echo l > g1; ln g1 g2; ln g1 g3; $P/zmv g1 g2 g3 m/ap/; r=$?; ok "8 links stay links (exit $r)" '[ $(stat -f %l m/ap/g1) = 3 ] && [ ! -e g1 ] && [ ! -e g3 ]'
# 9 names that are one
echo f > File; ln File other; $P/zinstall File file 2>e9; $P/zcp --remove-destination File file 2>>e9; ok "9 source name kept" '[ -e File ]'
echo c > Case; $P/zmv Case case; r=$?; ok "13 case rename (exit $r)" 'ls | grep -qx case'
echo c > m/ex/a; $P/zmv m/ex/a m/ex/b 2>e13; r=$?; ok "13 rename on exFAT (exit $r)" '[ -e m/ex/b ]'
# 11 mount inside
mkdir -p tr/in; hdiutil create -quiet -size 20m -fs APFS -volname ztin $R/in.dmg; hdiutil attach -quiet -nobrowse -mountpoint $R/tr/in $R/in.dmg; echo keep > tr/in/k; $P/zmv tr m/ap/ 2>e11; r=$?; ok "11 mounted disk untouched (exit $r)" '[ -e tr/in/k ]'; sed 's/^/     /' e11; hdiutil detach -quiet $R/tr/in
# ordinary moves
mkdir -p o/a/b; echo 1 > o/a/b/f; mkfifo o/p; ln -s f o/a/l; ln o/a/b/f o/h; touch -t 200102030405 o/a; $P/zmv -v o m/ap/ > eo 2>&1; r=$?; ok "tree moved (exit $r)" '[ $r = 0 -a ! -e o -a "$(cat m/ap/o/a/b/f)" = 1 -a -p m/ap/o/p -a $(stat -f %l m/ap/o/h) = 2 -a "$(stat -f %Sm -t %Y m/ap/o/a)" = 2001 ]'
if ditto --hfsCompression /usr/bin/ssh m/cs/cw 2>/dev/null; then h=$(md5 -q m/cs/cw); $P/zmv m/cs/cw m/ap/cw; r=$?; ok "compressed file (exit $r)" '[ "$(md5 -q m/ap/cw)" = $h -a ! -e m/cs/cw ]'; else echo "skip compressed file: the system made none"; fi
mkdir q; echo a > q/f; $P/zmv q/f m/ap/qf; r=$?; ok "source given with a folder (exit $r)" '[ $r = 0 -a -z "$(ls -A q)" -a "$(cat m/ap/qf)" = a ]'
mkdir ed m/ap/ed; echo q > ed/q; $P/zmv -T ed m/ap/ed; ok "over an empty directory" '[ -e m/ap/ed/q ]'
mkdir dd; chmod +a "everyone deny delete" dd; echo q > dd/q; $P/zmv dd m/ap/ 2>edd; r=$?; ok "deny-delete folder: copy or original (exit $r)" '[ -e dd/q -o -e m/ap/dd/q ]'; sed 's/^/     /' edd
echo "leftovers: $(ls -A m/ap m/cs m/hf m/sm m/ex | grep '^\.zmv' | tr '\n' ' ')"
exit $bad
