#!/bin/bash
# no_loss.sh TOOL: files that ztar must not lose. Works in a new folder under
# $TMPDIR and leaves it there. $CI, if set, is a directory on a file system that
# ignores case.
set -u
T=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1"); W=$(mktemp -d "${TMPDIR:-/tmp}/ztar-loss-XXXXXX") || exit 1; cd "$W" || exit 1
bad=0
is() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got [$2], want [$3]"; bad=$((bad+1)); fi; }
left() { find "$1" -name '.ztar-*' | wc -l | tr -d ' '; }

# An archive that is cut short.
head -c 100000 /dev/urandom > f; "$T" -cf f.tar f; head -c 5000 f.tar > cut.tar
mkdir a; echo GOOD > a/f; "$T" -xf cut.tar -C a 2>/dev/null; is "cut archive reported" $? 2
is "cut archive keeps the file" "$(cat a/f)" GOOD; is "nothing left behind" "$(left a)" 0
for o in --unlink-first --recursive-unlink; do echo GOOD > a/f; "$T" -xf cut.tar $o -C a 2>/dev/null; is "the same with $o" "$(head -c 4 a/f)" GOOD; done
"$T" -xf f.tar -C a; is "a whole one replaces it" "$? $(cksum < a/f)" "0 $(cksum < f)"

# Killed while a file is being replaced.
echo GOOD > a/f; mkfifo p; "$T" -xf p -C a & pid=$!; exec 9> p; head -c 60000 f.tar >&9; sleep 1
is "a temporary file is in use" "$(left a)" 1
kill -TERM $pid; exec 9>&-; wait $pid; is "ended by the signal" $? 143
is "file kept when stopped" "$(cat a/f)" GOOD; is "nothing left when stopped" "$(left a)" 0

# Other kinds replace a file, too.
mkdir s b; ln -s here s/x; mkfifo s/y; echo one > s/z; ln s/z s/zz; mkdir s/w; "$T" -cf s.tar -C s x y z zz w
for n in x y z zz w; do echo OLD > b/$n; done; "$T" -xf s.tar -C b; is "all kinds replaced" "$? $(readlink b/x) $([ -p b/y ] && echo pipe) $(cat b/z b/zz | tr '\n' ' ')$([ -d b/w ] && echo dir)" "0 here pipe one one dir"
is "still linked" "$([ b/z -ef b/zz ] && echo yes)" yes; is "no temporary names" "$(left b)" 0
"$T" -xf s.tar -C b; is "the same again" $? 0
mkdir -p full/f/in; "$T" -xf f.tar -C full 2>/dev/null; is "a full directory stays" "$? $(ls full/f) $(left full)" "2 in 0"
"$T" -xf f.tar --recursive-unlink -C full; is "unless told otherwise" "$? $(cksum < full/f)" "0 $(cksum < f)"

# One name several times: the later wins.
mkdir v1 v2 c; echo v1 > v1/dup; echo v2 > v2/dup; "$T" -cf dup.tar -C v1 dup -C ../v2 dup; "$T" -xf dup.tar -C c; is "a later member wins" "$? $(cat c/dup)" "0 v2"

# A directory that turns into a link while the archive is extracted.
mkdir -p l/d1 l/d2 out r; echo SAFE > out/two; echo 1 > l/d1/one; echo 2 > l/d2/x; echo 3 > l/d1/two
"$T" -cf l.tar -C l d1/one d2/x d1/two; mkfifo q; "$T" -xf q -C r 2>/dev/null & pid=$!; exec 9> q; head -c 2048 l.tar >&9; sleep 1
mv r/d1 r/away; ln -s "$W/out" r/d1; tail -c +2049 l.tar >&9; exec 9>&-; wait $pid
is "not written through a new link" "$? $(cat out/two)" "2 SAFE"

# Directories that may be used but not read.
mkdir -p n/deep; chmod 300 n/deep; "$T" -cf n.tar --transform 's,^,deep/,' f; echo OLD > n/deep/f; "$T" -xf n.tar -C n; is "an unreadable directory" "$? $(cksum < n/deep/f)" "0 $(cksum < f)"; chmod 700 n/deep; is "nothing left there" "$(left n)" 0

# Zeros and holes.
{ head -c 9000 /dev/urandom; head -c 200000 /dev/zero; echo mid; head -c 70000 /dev/zero; } > h; for i in 1 2; do dd if=/dev/zero of=h bs=1 count=1 seek=$((3000000 * i)) 2>/dev/null; done; cp h h0
"$T" -cSf h.tar --remove-files h; is "sparse file archived, then removed" "$? $([ -e h ] && echo there)" "0 "
mkdir hx; "$T" -xf h.tar -C hx; is "and whole again" "$(cksum < hx/h)" "$(cksum < h0)"

# Removal of originals.
mkdir m; for i in 1 2 3; do echo "p$i" > m/$i; done; ln m/1 m/4; ln -s 1 m/5; "$T" -cf m.tar --remove-files m; is "originals removed" "$? $([ -e m ] && echo there) $("$T" -tf m.tar | wc -l | tr -d ' ')" "0  6"
mkdir k; echo p1 > k/1; "$T" -cf k.tar -I false --remove-files k 2>/dev/null; is "kept when the compressor fails" "$? $(cat k/1)" "2 p1"

# What the archive does not hold.
mark() { if [ "$(uname)" = Darwin ]; then xattr -w user.note text "$1"; else python3 -c 'import os,sys; os.setxattr(sys.argv[1],"user.note",b"text")' "$1" 2>/dev/null; fi; }
mkdir -p at/tagged; echo 1 > at/plain; echo 2 > at/marked; echo 3 > at/tagged/in
if mark at/marked && mark at/tagged; then
  "$T" -cf at.tar --remove-files at 2> at.err; is "files with attributes stay" "$? $(find at | sort | tr '\n' ' ')" "2 at at/marked at/tagged "
  is "and are named" "$(grep -c 'user.note' at.err)" 2
else echo "SKIP attributes"; fi
echo 1 > acl; if { [ "$(uname)" = Darwin ] && chmod +a 'everyone deny execute' acl; } 2>/dev/null || setfacl -m u:12345:r acl 2>/dev/null; then
  "$T" -cf acl.tar --remove-files acl 2>/dev/null; is "a file with an access list stays" "$? $(cat acl)" "2 1"
else echo "SKIP access lists"; fi
# Files named like those in which macOS keeps attributes, but which are files like others;
# in $CI, on a disk without attributes, also real ones.
for p in "$W" ${CI:+"$CI"}; do D=$(mktemp -d "$p/co-XXXXXX"); (cd "$D"; mkdir -p f/sub f/._sub2 f/sub2; echo 1 > f/a; echo 2 > f/b; echo 3 > f/sub/x; echo 4 > f/sub2/y
  echo own > f/._lonely; [ "$p" = "$W" ] && { echo own > f/._a; echo own > f/._._a; echo own > f/._sub; }
  echo text > f/own; echo "somebody's" > f/._own
  "$T" -cf o.tar --remove-files f 2> err; echo "$? $(find f 2>/dev/null | wc -l | tr -d ' ') $("$T" -xOf o.tar f/a f/sub/x f/._lonely f/._own f/own | sort | tr '\n' ' ')") > "$W/co.out"
  is "names like ._f" "$(cat "$W/co.out")" "0 0 1 3 own somebody's text "; done
if [ "$(uname)" = Darwin ]; then
  D=$(mktemp -d "${CI:-$W}/ct-XXXXXX"); (cd "$D"; mkdir f; echo 1 > f/a; echo 2 > f/b; xattr -w user.note text f/a; "$T" -cf o.tar --remove-files f 2> err; echo "$? $(ls f | tr '\n' ' ')$(xattr -p user.note f/a) $(grep -vc 'f/a: not removed\|f: Cannot rmdir\|previous errors' err)") > "$W/ct.out"
  is "a tagged file stays, and only it is named" "$(cat "$W/ct.out")" "2 a text 0"
  # Nor when its neighbour is replaced, by extracting or by changing an archive.
  D=$(mktemp -d "${CI:-$W}/cr-XXXXXX"); (cd "$D"; mkdir s; echo new > s/own; "$T" -cf a.tar -C s own; echo old > own; echo "somebody's" > ._own; echo "somebody's" > ._a.tar; "$T" -xf a.tar 2> /dev/null; "$T" -rf a.tar s 2> /dev/null; cat ._own ._a.tar; ls -A | grep -c ztar-) > "$W/cr.out" 2>&1
  is "a neighbour of what is replaced" "$(tr '\n' ' ' < "$W/cr.out")" "somebody's somebody's 0 "
  # Nor when its neighbour is made new; but macOS's own such files are followed by theirs.
  D=$(mktemp -d "${CI:-$W}/cn-XXXXXX"); (cd "$D"; mkdir s x; echo new > s/own; "$T" -cf a.tar -C s own; echo "somebody's" > ._own; echo "somebody's" > ._n.tar; "$T" -xf a.tar 2> /dev/null; "$T" -cf n.tar s 2> /dev/null; cat ._own ._n.tar
    echo t > s/tagged; xattr -w user.note text s/tagged; env -u COPYFILE_DISABLE /usr/bin/tar -cf m.tar -C s tagged; "$T" -xf m.tar -C x && cat x/tagged) > "$W/cn.out" 2>&1
  is "a neighbour of what is new" "$(tr '\n' ' ' < "$W/cn.out")" "somebody's somebody's t "
  # Tags in an archive from a Mac, where they come before their file.
  D=$(mktemp -d "${CI:-$W}/tg-XXXXXX"); (cd "$D"; mkdir s x; for i in 1 2 3; do echo "t$i" > s/f$i; xattr -w user.note "tag$i" s/f$i; done; cp -R s s2; env -u COPYFILE_DISABLE /usr/bin/tar -cf m.tar -C s f1 f2 f3; "$T" -tf m.tar | tr '\n' ' '
    for n in 1 2; do "$T" -xf m.tar -C x; echo "$?"; done; cat x/f1 x/f2 x/f3; for i in 1 2 3; do xattr -p user.note x/f$i 2>/dev/null || strings x/._f$i | grep -o "tag$i"; done; ls -A x | grep -c ztar; head -c 4000 m.tar > cut.tar; "$T" -xf cut.tar -C x 2> /dev/null; echo "$?"; ls -A x | grep -c ztar) > "$W/tg.out" 2>&1
  is "tags from a Mac's archive" "$(tr '\n' ' ' < "$W/tg.out")" "._f1 f1 ._f2 f2 ._f3 f3 0 0 t1 t2 t3 tag1 tag2 tag3 0 2 0 "
  # One that is not in the archive must not go with its neighbour.
  D=$(mktemp -d "${CI:-$W}/cx-XXXXXX"); (cd "$D"; echo text > own; echo "somebody's" > ._own; "$T" -cf o.tar --remove-files own 2> /dev/null; cat ._own; [ -e own ] || "$T" -xOf o.tar own) > "$W/cx.out" 2>&1
  is "a neighbour that is not in the archive" "$(head -1 "$W/cx.out")" "somebody's"
  : > fork; xattr -wx com.apple.ResourceFork 5253 fork; "$T" -cf fork.tar --remove-files fork 2>/dev/null; is "a resource fork stays" "$? $(xattr -px com.apple.ResourceFork fork | tr -d ' ')" "2 5253"
  for f in hidden nodump opaque uchg uappnd; do echo 1 > fl; chflags $f fl; "$T" -cf fl.tar --remove-files fl 2> fl.err; is "a file with the flag $f stays" "$? $(cat fl) $(grep -c 'the flag' fl.err)" "2 1 1"; chflags 0 fl; done
  echo 1 > opened; xattr -w 'com.apple.lastuseddate#PS' x opened; "$T" -cf op.tar --remove-files opened; is "the date of opening does not count" "$? $([ -e opened ] && echo there)" "0 "
fi

# --overwrite writes into files, but not by way of a link from the archive.
mkdir ow ow/real owl owl2 owl2/l; echo KEEP > ow/real/f; ln -s real owl/l; echo EVIL > owl2/l/f; echo EVIL > owl2/k; ln -s real/f owl/k
"$T" -cf ow.tar -C owl l k -C ../owl2 l/f k
"$T" -xf ow.tar --overwrite -C ow 2>/dev/null; is "--overwrite through the archive's link" "$? $(cat ow/real/f)" "2 KEEP"

# Changing an archive: the old one stays whole until a new one takes its name.
names() { "$T" -tf "$1" 2>/dev/null | tr '\n' ' '; }
mkdir ch; cd ch; for i in 1 2 3 4 5; do echo "c$i" > f$i; done; "$T" -cf a.tar f1 f2; "$T" -cf b.tar f3 f4
chmod 640 a.tar; ln -s a.tar link.tar; "$T" -rf link.tar f3; is "append" "$? $(names a.tar)$([ -L link.tar ] && echo link) $(ls -l a.tar | cut -c1-10)" "0 f1 f2 f3 link -rw-r-----"
echo new > f1; touch -t 203001010000 f1; "$T" -uf a.tar f1 f2; is "update" "$? $(names a.tar)" "0 f1 f2 f3 f1 "
w=$(cksum < a.tar); "$T" -uf a.tar f1 f2; is "update with nothing newer" "$? $(cksum < a.tar)" "0 $w"
"$T" --delete -f a.tar f1; is "delete" "$? $(names a.tar)" "0 f2 f3 "
"$T" -Af a.tar b.tar; is "add an archive" "$? $(names a.tar)" "0 f2 f3 f3 f4 "; mkdir x; "$T" -xf a.tar -C x; is "contents" "$(cat x/f2 x/f3 x/f4 | tr '\n' ' ')" "c2 c3 c4 "
"$T" -rf new.tar f5; is "append makes an archive" "$? $(names new.tar)" "0 f5 "; is "no temporary files" "$(left .)" 0
# The newest copy counts for -u, not the last.
touch -t 202001010000 f4; "$T" -cf n.tar f4; touch -t 201001010000 f4; "$T" -rf n.tar f4; touch -t 201501010000 f4; "$T" -uf n.tar f4; is "update looks at the newest" "$? $(names n.tar)" "0 f4 f4 "
# Data after the end, in the archive or in one that is added.
"$T" -cf a.tar f1 f2; "$T" -cf b.tar f3 f4; cat a.tar b.tar > cat.tar; { head -c 1024 a.tar; head -c 512 /dev/zero; tail -c +1537 a.tar; } > hole.tar; (cat a.tar; echo junk) > junk.tar
for f in cat hole junk; do w=$(cksum < $f.tar)
  for o in "-rf $f.tar f5" "-uf $f.tar f5" "-irf $f.tar f5" "--delete -f $f.tar f1" "-i --delete -f $f.tar f1" "-Af $f.tar b.tar" "-rf $f.tar --remove-files f5"; do "$T" $o 2>/dev/null; is "data after the end: $o" "$? $(cksum < $f.tar) $(cat f5)" "2 $w c5"; done
done
w=$(cksum < a.tar); for f in cat hole junk; do "$T" -Af a.tar b.tar $f.tar 2>/dev/null; is "adding $f.tar" "$? $(cksum < a.tar)" "2 $w"; done
head -c 1500 a.tar > cut.tar; gzip < a.tar > z.tar; for f in cut z; do w=$(cksum < $f.tar); "$T" -rf $f.tar f5 2>/dev/null; is "$f.tar stays" "$? $(cksum < $f.tar)" "2 $w"; done
# A link whose contents go.
ln f5 h5; "$T" -cf h.tar f5 h5; w=$(cksum < h.tar); "$T" --delete -f h.tar f5 2>/dev/null; is "contents another member needs" "$? $(cksum < h.tar)" "2 $w"
"$T" --delete -f h.tar h5; is "the link itself" "$? $(names h.tar)" "0 f5 "
# Two programs at once: with the lock both sets are in it, one after the other.
bad2=0; for r in $(seq 1 20); do mkdir p q; for i in 1 2 3; do head -c 30000 /dev/urandom > p/p$i; head -c 30000 /dev/urandom > q/q$i; done; "$T" -cf two.tar f1
  "$T" -rf two.tar --remove-files p/p1 p/p2 p/p3 2>/dev/null & a=$!; "$T" -rf two.tar --remove-files q/q1 q/q2 q/q3 2>/dev/null & b=$!; wait $a; wait $b
  for f in p/p1 p/p2 p/p3 q/q1 q/q2 q/q3; do [ -e $f ] || "$T" -tf two.tar | grep -qx $f || bad2=$((bad2+1)); done; mv p old-p$r; mv q old-q$r; done; is "two at once, 20 times: files lost" $bad2 0
bad3=0; for r in 1 2 3 4 5; do mkdir p q; for i in 1 2 3; do head -c 3000000 /dev/urandom > p/p$i; head -c 3000000 /dev/urandom > q/q$i; done
  "$T" -cf c2.tar --remove-files p 2>/dev/null & a=$!; "$T" -cf c2.tar --remove-files q 2>/dev/null & b=$!; wait $a; ra=$?; wait $b; rb=$?
  # One after the other is what was asked for; at the same time only one may succeed.
  "$T" -tf c2.tar > /dev/null 2>&1 || bad3=$((bad3+1)); mv p old-cp$r 2>/dev/null; mv q old-cq$r 2>/dev/null; done; is "two new ones at once: archives mixed up" $bad3 0
# Stopped on the way.
head -c 40000000 /dev/urandom > big; "$T" -cf s.tar f1 big f2; w=$(cksum < s.tar); for o in "--delete -f s.tar f1" "-rf s.tar big" "-Af s.tar b.tar"; do "$T" $o & pid=$!; for n in $(seq 1 200); do [ "$(left .)" = 1 ] && break; sleep 0.005; done; kill -TERM $pid 2>/dev/null; wait $pid; r=$?
  is "stopped: $o" "$([ $r = 143 ] || [ $r = 0 ] && echo ended) $([ $r = 0 ] || cksum < s.tar) $(left .)" "ended $([ $r = 0 ] || echo "$w") 0"; [ $r = 0 ] && echo "NOTE: it had finished"; done
cd ..

# An archive in the folder that it takes. $CI, if set, can be a FAT or exFAT disk, where
# macOS changes the number of a file with its first data.
for p in "$W" ${CI:+"$CI"}; do D=$(mktemp -d "$p/in-XXXXXX"); (cd "$D"; mkdir f; for x in a m z; do head -c 60000 /dev/urandom > f/$x; done
  "$T" -cf f/n.tar f 2> err; echo "$? $("$T" -tf f/n.tar | sort | tr '\n' ' ')$(grep -c itself err)"
  "$T" -rf f/n.tar f 2> err; echo "$? $("$T" -tf f/n.tar | sort | uniq -c | awk '{print $1 $2}' | tr '\n' ' ')$(grep -c itself err)"
  "$T" -cf o.tar --remove-files f/a f/m 2> err; echo "$? $(ls f | tr '\n' ' ')") > "$W/in.out"
  is "archive in its own folder" "$(cat "$W/in.out")" "0 f/ f/a f/m f/z 1
0 2f/ 2f/a 2f/m 2f/z 1
0 n.tar z "; done

# Somebody else's archive in a folder where one may write: said, as the owner changes.
if [ "$(id -u)" = 0 ] && id nobody > /dev/null 2>&1 && command -v setpriv > /dev/null; then
  mkdir om; chmod 777 om; echo 1 > om/f; "$T" -cf om/a.tar -C om f; chmod 666 om/a.tar; cp "$T" om/ztar; chmod 755 om/ztar "$W"
  (cd om; setpriv --reuid nobody --clear-groups ./ztar -rf a.tar f 2> err); is "another owner" "$? $(grep -c 'belonged to root and now belongs to nobody' om/err) $("$T" -tf om/a.tar | wc -l | tr -d ' ')" "0 1 2"
fi

# Many small files that replace others, which wait for each other.
mkdir -p gs/d/e gt; for i in $(seq 1 150); do echo "new $i" > gs/d/$i; done; for i in $(seq 1 5); do mkdir gs/d/e/$i; echo "new e$i" > gs/d/e/$i/f; done
"$T" -cf g.tar -C gs d; "$T" -xf g.tar -C gt; for f in $(cd gt; find d -type f); do echo OLD > gt/$f; done
"$T" -xf g.tar -C gt; is "many files replaced" "$? $(cat $(find gt -type f) | grep -c new) $(left gt)" "0 155 0"
# The same name twice, a link to a file that waits, a file that turns into a folder.
mkdir g1 g2 g3 g4; echo one > g1/a; echo x > g1/k; echo two > g2/a; echo later > g3/b; ln g3/b g3/l; mkdir g4/k; echo in > g4/k/in
"$T" -cf w.tar -C g1 a k -C ../g2 a -C ../g3 b l -C ../g4 k
mkdir gw; for f in a b l k; do echo OLD > gw/$f; done; "$T" -xf w.tar -C gw; is "names used twice" "$? $(cat gw/a gw/b gw/l gw/k/in | tr '\n' ' ')$([ gw/b -ef gw/l ] && echo linked) $(left gw)" "0 two later later in linked 0"
# Cut short, or stopped, after files that are complete.
for f in $(cd gt; find d -type f); do echo OLD > gt/$f; done; head -c 20000 g.tar > gc.tar; "$T" -xf gc.tar -C gt 2>/dev/null; is "cut short: each file old or new" "$? $(cat $(find gt -type f) | grep -cv 'OLD\|new [e0-9]*$') $(find gt -type f | wc -l | tr -d ' ') $(left gt)" "2 0 155 0"
for f in $(cd gt; find d -type f); do echo OLD > gt/$f; done; mkfifo gp; "$T" -xf gp -C gt & pid=$!; exec 9> gp; head -c 20000 g.tar >&9; sleep 1; w=$(left gt); kill -TERM $pid; exec 9>&-; wait $pid
is "stopped: nothing left" "$? $([ $w -gt 1 ] && echo waited) $(cat $(find gt -type f) | grep -c OLD) $(left gt)" "143 waited 155 0"

# Device numbers that are no 32-bit numbers, or no numbers, must not become others.
if command -v python3 > /dev/null; then
  python3 - <<'P'
import tarfile
def dev(name, major, minor):
    h = bytearray(tarfile.TarInfo(name).tobuf(tarfile.GNU_FORMAT)); h[156:157] = b"3"
    for at, v in ((329, major), (337, minor)): h[at:at + 8] = v if isinstance(v, bytes) else b"\x80" + v.to_bytes(7, "big")
    h[148:156] = b" " * 8; h[148:156] = b"%06o\0 " % sum(h); return bytes(h)
open("dev.tar", "wb").write(dev("big", 2**32 + 1, 3) + dev("minor", 1, 2**32 + 3) + dev("bad", b"zzzzzzz\0", 3) + dev("empty", b"\0" * 8, 3) + b"\0" * 1024)
P
  is "device numbers are listed as they are" "$("$T" -tvf dev.tar 2>/dev/null | grep -oE '[0-9?]+, *[0-9?]+' | tr -d ' ' | tr '\n' ' ')" "4294967297,3 1,4294967299 ?,3 0,3 "
  mkdir dv; "$T" -xf dev.tar -C dv big minor bad 2> dv.err; is "and make no other device" "$? $(ls dv | wc -l | tr -d ' ') $(grep -c 'Cannot mknod' dv.err)" "2 0 3"
fi

# With few files that may be open, the group is smaller.
for f in $(cd gt; find d -type f); do echo OLD > gt/$f; done; for n in 16 24 40; do (ulimit -n $n; "$T" -xf g.tar -C gt); is "$n open files" "$? $(cat $(find gt -type f) | grep -c new) $(left gt)" "0 155 0"; for f in $(cd gt; find d -type f); do echo OLD > gt/$f; done; done

# Links that are there already, extracted once more.
mkdir hl hlx; echo 1 > hl/x; ln hl/x hl/y; "$T" -cf hl.tar -C hl x y
for o in "" --overwrite --overwrite; do "$T" -xf hl.tar $o -C hlx; is "linked files again $o" "$? $(cat hlx/y) $([ hlx/x -ef hlx/y ] && echo linked)" "0 1 linked"; done

if [ -n "${CI:-}" ]; then
  D=$(mktemp -d "$CI/ci-XXXXXX"); mkdir up lo; echo ONE > up/Name; echo two > lo/name; "$T" -cf ci.tar -C up Name -C ../lo name
  mkdir "$D/1"; "$T" -xf ci.tar -C "$D/1" 2>/dev/null; is "names that differ by case" "$? $(cat "$D"/1/*)" "2 ONE"
  for o in --skip-old-files --overwrite --unlink-first --keep-newer-files; do mkdir "$D/$o"; "$T" -xf ci.tar $o -C "$D/$o" 2>/dev/null; is "the same with $o" "$? $(cat "$D/$o"/*)" "2 ONE"; done
  mkdir up/Dir lo/dir; echo A > up/Dir/a; echo B > lo/dir/a; "$T" -cf cd.tar -C up Dir -C ../lo dir; for p in "" pre; do mkdir "$D/2$p"; [ -n "$p" ] && mkdir "$D/2$p/Dir"; "$T" -xf cd.tar -C "$D/2$p" 2>/dev/null; is "directories by case $p" "$? $(cat "$D"/2$p/Dir/a)" "2 A"; done
  echo SAFE > victim; mkdir lk; ln -s "$W/victim" lk/Link; echo EVIL > lo/link; "$T" -cf lk.tar -C lk Link -C ../lo link; mkdir "$D/3"; "$T" -xf lk.tar -C "$D/3" 2>/dev/null; is "no writing through a link by case" "$? $(cat victim)" "2 SAFE"
  "$T" -xPf lk.tar -C "$D/3" 2>/dev/null; is "nor with -P" "$(cat victim)" SAFE
  mkdir "$D/4"; echo OLD > "$D/4/Name"; "$T" -xf ci.tar -C "$D/4" 2>/dev/null; is "by case while waiting" "$? $(cat "$D"/4/*)" "2 ONE"
  "$T" -xf ci.tar -C "$D/1" Name; is "extracting once more" $? 0
fi
echo "$bad failed; files in $W"; [ $bad = 0 ]
