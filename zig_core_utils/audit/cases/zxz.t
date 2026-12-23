!ref xz
!setup
printf 'hello hello hello\n' > f; seq 1 50000 > b; : > e; mkdir d; xz -k f b e; xz -c b > c.xz; printf 'garbage' > g.xz; head -c 100 c.xz > t.xz; touch -d 2001-01-01 f; chmod 640 f; cp -p f u; cp b v
!end
[nofs] $T u; xz -dc u.xz; ls u*
[nofs] $T -k u; ls u*; stat -c '%a %Y' u.xz
$T -c b | xz -dc | md5sum
$T -d < c.xz | md5sum
$T -dc c.xz | md5sum
$T -dk c.xz; md5sum c
$T -d c.xz
$T -t c.xz
$T -t g.xz
$T -t t.xz
$T -dc t.xz | wc -c
$T -d g.xz
$T -d t.xz
$T -d f.xz < /dev/null; cat f
$T -df f.xz; cat f
[nofs] $T f < /dev/null; cat f | wc -c
$T -d f
$T nofile
$T d
$T -9 -c b | xz -dc | md5sum
$T -1 -c b | xz -dc | md5sum
$T -dc e.xz | wc -c
cat f.xz b.xz | $T -dc | md5sum
$T --bogus
$T -c b > /dev/full
$T -dc b.xz > /dev/full
head -c 20000000 /dev/zero | $T -c | xz -dc | md5sum
seq 1 2000000 | $T -c | xz -dc | md5sum
seq 1 2000000 | xz -c | $T -dc | md5sum
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; xz -c b > m/x.xz; $T -d m/x.xz; echo $?; ls m; umount m
[root] mkdir m; mount -t tmpfs -o size=8k tmpfs m; echo hi > m/s; $T -d -c b.xz > m/o; echo $?; umount m
$T -l b.xz | wc -l
# Damage: every byte of the end matters, and nothing may be lost or left behind
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 16 20 24 30; do cp b.xz x.xz; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' x.xz -$i; $T -t x.xz 2>/dev/null; echo $i $?; done
for i in 0 1 2 3 5 6 7 8 9 12 14 20 40 100 1000 5000; do cp b.xz x.xz; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' x.xz $i; $T -t x.xz 2>/dev/null; echo $i $?; done
s=$(stat -c %s b.xz); for n in 0 1 5 10 11 20 $((s/2)) $((s-9)) $((s-8)) $((s-5)) $((s-4)) $((s-1)); do head -c $n b.xz > x.xz; $T -t x.xz 2>/dev/null; echo $n $?; done
mv b b0; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' b.xz -7; $T -d b.xz 2>/dev/null; echo $?; ls -A
mv b b0; head -c 5000 b.xz > x.xz; $T -d x.xz; echo $?; ls -A
python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' b.xz 3000; $T -dc b.xz > o; echo $?
$T -t f.xz t.xz b.xz; echo $?
$T -d f.xz b.xz < /dev/null; echo $?; ls -A
mv b b0; mv f f0; $T -d f.xz t.xz b.xz; echo $?; ls -A; cmp b b0
(cat b.xz; echo junk) > x.xz; $T -dc x.xz | md5sum; $T -t x.xz; echo $?; $T -d x.xz; echo $?; ls -A
(cat b.xz; head -c 512 /dev/zero) > x.xz; $T -dc x.xz | md5sum; $T -t x.xz; echo $?
(cat b.xz; head -c 3 /dev/zero) > x.xz; $T -dc x.xz | md5sum; $T -t x.xz; echo $?
(cat f.xz; cat t.xz) > x.xz; $T -dc x.xz | wc -c; $T -t x.xz; echo $?
(cat e.xz f.xz e.xz b.xz) | $T -dc | md5sum
: > x.xz; $T -t x.xz; echo $?; $T -d x.xz; echo $?; ls -A
$T -dc < /dev/null | wc -c
head -c 1000 /dev/zero | $T -dc; echo $?
$T -dcf f; $T -dcf f.xz
printf x > x; printf y > y.xz; $T -dcf x; $T -dc y.xz; echo $?
# Files, links, owners and modes
[nofs] mv f f0; chmod 604 f.xz; touch -d 2002-02-02 f.xz; $T -dk f.xz; stat -c '%a %Y' f
[root,nofs] mv f f0; chown 1000:1000 f.xz; chmod 6755 f.xz; $T -dk f.xz; stat -c '%a %u %g' f
mkdir q; cp b.xz q/; $T -d q/b.xz; ls -A q
chmod 555 .; $T -d b.xz; echo $?; chmod 755 .
mv b b0; mkdir b; $T -df b.xz; echo $?; ls -A
$T -d d; $T -t d; echo $?
$T -d -- f.xz < /dev/null; echo $?
cp b.xz -x.xz; $T -dk -- -x.xz; ls -A
[root] mkfifo p.xz; timeout 3 $T -d p.xz; echo $?
rm b; $T -d b.xz & wait $!; echo $?; ls b*
$T -dc b.xz f.xz | md5sum
$T -dc b.xz nofile f.xz | md5sum
$T -dc - < b.xz | md5sum
[nostderr] $T -dc b.xz | head -1
$T -t < b.xz; echo $?
$T -t < g.xz; echo $?
[root] mkdir m; mount -t tmpfs -o size=200k tmpfs m; cp b.xz m/; $T -d m/b.xz; echo $?; ls -A m; cmp b.xz m/b.xz; umount m
# Check types, indexes and other shapes
for c in none crc32 crc64 sha256; do xz -c -C $c b > x.xz; $T -dc x.xz | md5sum; $T -t x.xz; echo $?; done
for c in crc32 crc64 sha256; do xz -c -C $c f > x.xz; for i in 9 13 17 21 25 29 33 37 41 45 49 53 57; do cp x.xz y.xz; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' y.xz -$i; $T -t y.xz 2>/dev/null; echo $c $i $?; done; done
xz -c --block-size=20000 b > x.xz; $T -dc x.xz | md5sum; for i in 14 15 16 17 18 20 25 30 40 50; do cp x.xz y.xz; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' y.xz -$i; $T -t y.xz 2>/dev/null; echo $i $?; done
xz -c -T2 --block-size=50000 b | $T -dc | md5sum
xz -c --lzma2=dict=4KiB b | $T -dc | md5sum
xz -c --lzma2=dict=64MiB b | $T -dc | md5sum
xz -c --lzma2=lc=0,lp=4,pb=0 b | $T -dc | md5sum
python3 -c 'import random,sys;random.seed(1);sys.stdout.buffer.write(random.randbytes(int(sys.argv[1])))' 300000 > r; xz -c r | $T -dc | cmp - r
xz -c --format=lzma b > x.lzma; $T -dc x.lzma | md5sum; $T -d x.lzma; echo $?; ls -A; cmp b x
xz -c --format=lzma b | head -c 5000 | $T -dc | wc -c
xz -c --x86 --lzma2 b > x.xz; $T -t x.xz 2>/dev/null; echo $?
xz -c --delta=dist=4 --lzma2 b > x.xz; $T -t x.xz 2>/dev/null; echo $?
xz -c b > x.xz; printf '\3' | dd of=x.xz bs=1 seek=7 conv=notrunc 2>/dev/null; $T -t x.xz 2>/dev/null; echo $?
cp b.xz x.txz; $T -d x.txz; ls -A
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 <&-; xzcat in1.xz
printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 >&-; xzcat in1.xz
printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 2>&-; xzcat in1.xz
printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 <&- >&- 2>&-; xzcat in1.xz
printf 'data\n' > in1; printf 'old\n' > out1; xz in1; $T -dv in1.xz <&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; xz in1; $T -dv in1.xz >&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; xz in1; $T -dv in1.xz 2>&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; xz in1; $T -dv in1.xz <&- >&- 2>&-; cat in1
