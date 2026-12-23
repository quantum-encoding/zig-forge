!ref zstd
!setup
printf 'hello hello hello\n' > f; seq 1 50000 > b; : > e; mkdir d; zstd -q -k f b e; zstd -q -c b > c.zst; printf 'garbage' > g.zst; head -c 100 c.zst > t.zst; touch -d 2001-01-01 f; chmod 640 f; cp -p f u; cp b v
!end
[nofs] $T -q u; zstd -dc u.zst; ls u*
[nofs] $T -q -k u; ls u*; stat -c '%a %Y' u.zst
$T -q -c b | zstd -dc | md5sum
$T -q -d < c.zst | md5sum
$T -q -dc c.zst | md5sum
$T -q -dk c.zst; md5sum c
$T -q -d c.zst
$T -q -t c.zst
$T -q -t g.zst
$T -q -t t.zst
$T -q -dc t.zst | wc -c
$T -q -d g.zst
$T -q -d t.zst
$T -q -d f.zst < /dev/null; cat f
$T -q -df f.zst; cat f
[nofs] $T -q f < /dev/null; cat f | wc -c
$T -q -d f
$T -q nofile
$T -q d
$T -q -9 -c b | zstd -dc | md5sum
$T -q -1 -c b | zstd -dc | md5sum
$T -q -dc e.zst | wc -c
cat f.zst b.zst | $T -q -dc | md5sum
$T --bogus
$T -q -c b > /dev/full
$T -q -dc b.zst > /dev/full
head -c 20000000 /dev/zero | $T -q -c | zstd -dc | md5sum
seq 1 2000000 | $T -q -c | zstd -dc | md5sum
seq 1 2000000 | zstd -q -c | $T -q -dc | md5sum
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; zstd -q -c b > m/x.zst; $T -q -d m/x.zst; echo $?; ls m; umount m
[root] mkdir m; mount -t tmpfs -o size=8k tmpfs m; echo hi > m/s; $T -q -d -c b.zst > m/o; echo $?; umount m
$T -q -l b.zst | wc -l
# Damage: every byte of the end matters, and nothing may be lost or left behind
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 16 20 24 30; do cp b.zst x.zst; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' x.zst -$i; $T -q -t x.zst 2>/dev/null; echo $i $?; done
for i in 0 1 2 3 5 6 7 8 9 12 14 20 40 100 1000 5000; do cp b.zst x.zst; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' x.zst $i; $T -q -t x.zst 2>/dev/null; echo $i $?; done
s=$(stat -c %s b.zst); for n in 0 1 5 10 11 20 $((s/2)) $((s-9)) $((s-8)) $((s-5)) $((s-4)) $((s-1)); do head -c $n b.zst > x.zst; $T -q -t x.zst 2>/dev/null; echo $n $?; done
mv b b0; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' b.zst -7; $T -q -d b.zst 2>/dev/null; echo $?; ls -A
mv b b0; head -c 5000 b.zst > x.zst; $T -q -d x.zst; echo $?; ls -A
python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' b.zst 3000; $T -q -dc b.zst > o; echo $?
$T -q -t f.zst t.zst b.zst; echo $?
$T -q -d f.zst b.zst < /dev/null; echo $?; ls -A
mv b b0; mv f f0; $T -q -d f.zst t.zst b.zst; echo $?; ls -A; cmp b b0
(cat b.zst; echo junk) > x.zst; $T -q -dc x.zst | md5sum; $T -q -t x.zst; echo $?; $T -q -d x.zst; echo $?; ls -A
(cat b.zst; head -c 512 /dev/zero) > x.zst; $T -q -dc x.zst | md5sum; $T -q -t x.zst; echo $?
(cat b.zst; head -c 3 /dev/zero) > x.zst; $T -q -dc x.zst | md5sum; $T -q -t x.zst; echo $?
(cat f.zst; cat t.zst) > x.zst; $T -q -dc x.zst | wc -c; $T -q -t x.zst; echo $?
(cat e.zst f.zst e.zst b.zst) | $T -q -dc | md5sum
: > x.zst; $T -q -t x.zst; echo $?; $T -q -d x.zst; echo $?; ls -A
$T -q -dc < /dev/null | wc -c
head -c 1000 /dev/zero | $T -q -dc; echo $?
$T -q -dcf f; $T -q -dcf f.zst
printf x > x; printf y > y.zst; $T -q -dcf x; $T -q -dc y.zst; echo $?
# Files, links, owners and modes
[nofs] mv f f0; chmod 604 f.zst; touch -d 2002-02-02 f.zst; $T -q -dk f.zst; stat -c '%a %Y' f
[root,nofs] mv f f0; chown 1000:1000 f.zst; chmod 6755 f.zst; $T -q -dk f.zst; stat -c '%a %u %g' f
mkdir q; cp b.zst q/; $T -q -d q/b.zst; ls -A q
chmod 555 .; $T -q -d b.zst; echo $?; chmod 755 .
mv b b0; mkdir b; $T -q -df b.zst; echo $?; ls -A
$T -q -d d; $T -q -t d; echo $?
$T -q -d -- f.zst < /dev/null; echo $?
cp b.zst -x.zst; $T -q -dk -- -x.zst; ls -A
[root] mkfifo p.zst; timeout 3 $T -q -d p.zst; echo $?
rm b; $T -q -d b.zst & wait $!; echo $?; ls b*
$T -q -dc b.zst f.zst | md5sum
$T -q -dc b.zst nofile f.zst | md5sum
$T -q -dc - < b.zst | md5sum
[nostderr] $T -q -dc b.zst | head -1
$T -q -t < b.zst; echo $?
$T -q -t < g.zst; echo $?
[root] mkdir m; mount -t tmpfs -o size=200k tmpfs m; cp b.zst m/; $T -q -d m/b.zst; echo $?; ls -A m; cmp b.zst m/b.zst; umount m
# Frame shapes
zstd -q -c --no-check b | $T -q -dc | md5sum
zstd -q -c --no-content-size b | $T -q -dc | md5sum
zstd -q -c -19 b | $T -q -dc | md5sum
zstd -q -c --long=27 b | $T -q -dc | md5sum
python3 -c 'import random,sys;random.seed(1);sys.stdout.buffer.write(random.randbytes(int(sys.argv[1])))' 400000 > r; zstd -q -c r | $T -q -dc | cmp - r
seq 1 3000000 > r; zstd -q -c -3 --long=27 r > x.zst; $T -q -dc x.zst | md5sum
printf 'P\052M\030\3\0\0\0abc' > x.zst; cat b.zst >> x.zst; $T -q -dc x.zst | md5sum
printf 'P\052M\030\3\0\0\0ab' > x.zst; $T -q -t x.zst; echo $?
printf 'P\052M\030\3\0\0\0abc' > x.zst; $T -q -t x.zst; echo $?
cp b.zst x.tzst; $T -q -d x.tzst; ls -A
$T -q -d --rm f.zst < /dev/null; echo $?
mv b b0; $T -q -d --rm b.zst; echo $?; ls -A
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -q in1 <&-; zstdcat in1.zst
printf 'data\n' > in1; printf 'old\n' > out1; $T -q in1 >&-; zstdcat in1.zst
printf 'data\n' > in1; printf 'old\n' > out1; $T -q in1 2>&-; zstdcat in1.zst
printf 'data\n' > in1; printf 'old\n' > out1; $T -q in1 <&- >&- 2>&-; zstdcat in1.zst
printf 'data\n' > in1; printf 'old\n' > out1; zstd -q --rm in1; $T -q -d in1.zst <&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; zstd -q --rm in1; $T -q -d in1.zst >&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; zstd -q --rm in1; $T -q -d in1.zst 2>&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; zstd -q --rm in1; $T -q -d in1.zst <&- >&- 2>&-; cat in1
