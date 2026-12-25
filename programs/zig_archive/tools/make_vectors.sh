#!/usr/bin/env bash
# Archives made by other programs, for vectors/made. Run on a Linux test machine as a user
# who may use sudo, which the two device nodes need. usage: TAR=GNU-TAR-1.35 PYTHON=... make_vectors.sh OUT
set -euo pipefail
export LC_ALL=C.UTF-8 TZ=UTC
tar=${TAR:-tar}; "$tar" --version | grep -q "GNU tar) 1.35" || { echo "needs GNU tar 1.35" >&2; exit 2; }
mkdir -p "$1"; out=$(realpath "$1")
d=$(mktemp -d); cd "$d"; mkdir t; cd t
L100=$(printf 'n%.0s' {1..100}); L60=$(printf 'd%.0s' {1..60}); L101=${L100}n
mkdir -p "$L60/$L60" dir empty
printf 'hello\n' > file; : > nothing; seq 1 400 > dir/numbers
printf x > "$L100"; printf y > "$L101"; printf z > "$L60/$L60/$L60"; printf 'ü' > 'dir/größe 1'
ln file hard; ln -s dir/numbers sym; ln -s "$L60/$L60/$L60" longsym
mkfifo pipe; sudo mknod null c 1 3; sudo mknod block b 7 200; sudo chown 1000:1000 null block
chmod 4711 nothing; chmod 1777 empty
truncate -s 300000 sparse
printf A | dd of=sparse bs=1 seek=100000 conv=notrunc status=none
printf B | dd of=sparse bs=1 seek=250000 conv=notrunc status=none
truncate -s 100000 hole
find . -exec touch -h -d '2021-03-04 05:06:07' {} +
touch -d '2021-03-04 05:06:07.123456789' file; touch -d '1969-12-31 23:59:58.25' dir/numbers
o=(--sort=name --owner=user:1000 --group=group:1000 -b1 --exclude=sparse --exclude=hole)
ls -A | sort > ../names; grep -v -e "$L101" -e longsym ../names > ../short
pax=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime
"$tar" "${o[@]}" --mtime=2021-03-04 --format=ustar -cf "$out/gnu-ustar.tar" -T ../short
"$tar" "${o[@]}" --mtime=2021-03-04 --format=v7 -cf "$out/gnu-v7.tar" dir empty file hard sym nothing
"$tar" "${o[@]}" --format=gnu -cf "$out/gnu-gnu.tar" -T ../names
"$tar" "${o[@]}" --format=pax --pax-option="$pax" -cf "$out/gnu-pax.tar" -T ../names
"$tar" "${o[@]}" --format=pax --pax-option="$pax" -cf "$out/gnu-pax-flat.tar" "$L100" "$L101" dir file hard longsym null
big=(-b1 --sort=name --owner=big:3000000000 --group=big:4000000000)
"$tar" "${big[@]}" --format=pax --pax-option='globexthdr.name=g,comment=for all' -cf "$out/gnu-global.tar" file dir
"$tar" "${big[@]}" --format=gnu --mtime=2300-01-01 -cf "$out/gnu-base256.tar" file dir
for v in 0.0 0.1 1.0; do
  "$tar" -b1 -S --format=pax --sparse-version=$v --owner=0 --group=0 -cf "$out/gnu-sparse-$v.tar" sparse hole file
done
"$tar" -b1 -S --format=gnu --owner=0 --group=0 -cf "$out/gnu-sparse-old.tar" sparse hole file
bsdtar --format=pax -b1 --exclude sparse --exclude hole -T ../names -cf "$out/bsd-pax.tar"
bsdtar --format=ustar -b1 --no-recursion -cf "$out/bsd-ustar.tar" file dir hard sym null empty
python3 - "$out" <<'P'
import os, sys, tarfile
for f, n in ((tarfile.USTAR_FORMAT, "ustar"), (tarfile.GNU_FORMAT, "gnu"), (tarfile.PAX_FORMAT, "pax")):
    old = f == tarfile.USTAR_FORMAT
    def plain(i):
        i.mtime = int(max(i.mtime, 0))
        return i
    with tarfile.open(f"{sys.argv[1]}/cpython-{n}.tar", "w", format=f) as t:
        for x in sorted(os.listdir(".")):
            if x in ("sparse", "hole") or old and (len(x) > 100 or x == "longsym"):
                continue
            t.add(x, filter=plain if old else None)
P
touch -d '2021-03-04 05:06:07' dir/numbers file
find . ! -name sparse ! -name hole | sort > ../all
cpio -o -H newc --quiet < ../all > "$out/gnu-newc.cpio"
cpio -o -H crc --quiet < ../all > "$out/gnu-crc.cpio"
bsdtar --format=newc --exclude sparse --exclude hole -cf "$out/bsd-newc.cpio" .
busybox cpio -o -H newc < ../all > "$out/busybox-newc.cpio" 2> ../log
cat "$out/gnu-newc.cpio" "$out/busybox-newc.cpio" > "$out/joined.cpio"
# ZIP. PYTHON is one with the package zipfile-zstd, for method 93.
z=(file nothing dir "$L101" sym empty)
zip -qry "$out/infozip.zip" "${z[@]}"
zip -qr - dir file < /dev/null | cat > "$out/infozip-pipe.zip"
zip -qry0 "$out/infozip-stored.zip" "${z[@]}"
printf 'a comment' | zip -qz "$out/infozip-stored.zip" > ../log
7z a -tzip -mm=Deflate -snl "$out/7zip.zip" "${z[@]}" > ../log
bsdtar --format=zip -cf "$out/bsd.zip" "${z[@]}"
python3 - "$out" "${z[@]}" <<'P'
import sys, zipfile
class Pipe:
    def __init__(s, f): s.f = f
    def write(s, b): return s.f.write(b)
    def flush(s): s.f.flush()
with open(sys.argv[1] + "/cpython-pipe.zip", "wb") as f, zipfile.ZipFile(Pipe(f), "w", zipfile.ZIP_DEFLATED) as z:
    for n in ("dir/numbers", "file"): z.write(n)
with zipfile.ZipFile(sys.argv[1] + "/cpython-zip64.zip", "w", zipfile.ZIP_DEFLATED) as z:
    with z.open("numbers", "w", force_zip64=True) as f: f.write(open("dir/numbers", "rb").read())
P
"$PYTHON" - "$out" <<'P'
import sys, zipfile_zstd, zipfile
with zipfile.ZipFile(sys.argv[1] + "/cpython-zstd.zip", "w", zipfile.ZIP_ZSTANDARD) as z:
    for n in ("dir/numbers", "file", "nothing"): z.write(n)
P
ls -l "$out"
echo "made from $d"
