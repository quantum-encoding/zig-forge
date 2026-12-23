!ref gzip
!setup
printf 'hello hello hello\n' > f; seq 1 50000 > b; : > e; mkdir d; touch -d 2002-01-01 f b e; gzip -k f b e; gzip -c b > c.gz; printf 'garbage' > g.gz; head -c 100 c.gz > t.gz; touch -d 2001-01-01 f; chmod 640 f; cp -p f u; cp b v
!end
[nofs] $T u; gzip -dc u.gz; ls u*
[nofs] $T -k u; ls u*; stat -c '%a %Y' u.gz
$T -c b | gzip -dc | md5sum
$T -d < c.gz | md5sum
$T -dc c.gz | md5sum
$T -dk c.gz; md5sum c
$T -d c.gz
$T -t c.gz
$T -t g.gz
$T -t t.gz
$T -dc t.gz | wc -c
$T -d g.gz
$T -d t.gz
$T -d f.gz < /dev/null; cat f
$T -df f.gz; cat f
[nofs] $T f < /dev/null; cat f | wc -c
$T -d f
$T nofile
$T d
$T -9 -c b | gzip -dc | md5sum
$T -1 -c b | gzip -dc | md5sum
$T -dc e.gz | wc -c
cat f.gz b.gz | $T -dc | md5sum
$T --bogus
$T -c b > /dev/full
$T -dc b.gz > /dev/full
head -c 20000000 /dev/zero | $T -c | gzip -dc | md5sum
seq 1 2000000 | $T -c | gzip -dc | md5sum
seq 1 2000000 | gzip -c | $T -dc | md5sum
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; gzip -c b > m/x.gz; $T -d m/x.gz; echo $?; ls m; umount m
[root] mkdir m; mount -t tmpfs -o size=8k tmpfs m; echo hi > m/s; $T -d -c b.gz > m/o; echo $?; umount m
$T -l b.gz | wc -l
# Damage: every byte of the end matters, and nothing may be lost or left behind
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 16 20 24 30; do cp b.gz x.gz; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' x.gz -$i; $T -t x.gz 2>/dev/null; echo $i $?; done
for i in 0 1 2 3 5 6 7 8 9 12 14 20 40 100 1000 5000; do cp b.gz x.gz; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' x.gz $i; $T -t x.gz 2>/dev/null; echo $i $?; done
s=$(stat -c %s b.gz); for n in 0 1 5 10 11 20 $((s/2)) $((s-9)) $((s-8)) $((s-5)) $((s-4)) $((s-1)); do head -c $n b.gz > x.gz; $T -t x.gz 2>/dev/null; echo $n $?; done
mv b b0; python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' b.gz -7; $T -d b.gz 2>/dev/null; echo $?; ls -A
mv b b0; head -c 5000 b.gz > x.gz; $T -d x.gz; echo $?; ls -A
python3 -c 'import sys;f,i=sys.argv[1],int(sys.argv[2]);b=bytearray(open(f,"rb").read());b[i]^=1;open(f,"wb").write(b)' b.gz 3000; $T -dc b.gz > o; echo $?
$T -t f.gz t.gz b.gz; echo $?
$T -d f.gz b.gz < /dev/null; echo $?; ls -A
mv b b0; mv f f0; $T -d f.gz t.gz b.gz; echo $?; ls -A; cmp b b0
(cat b.gz; echo junk) > x.gz; $T -dc x.gz | md5sum; $T -t x.gz; echo $?; $T -d x.gz; echo $?; ls -A
(cat b.gz; head -c 512 /dev/zero) > x.gz; $T -dc x.gz | md5sum; $T -t x.gz; echo $?
(cat b.gz; head -c 3 /dev/zero) > x.gz; $T -dc x.gz | md5sum; $T -t x.gz; echo $?
(cat f.gz; cat t.gz) > x.gz; $T -dc x.gz | wc -c; $T -t x.gz; echo $?
(cat e.gz f.gz e.gz b.gz) | $T -dc | md5sum
: > x.gz; $T -t x.gz; echo $?; $T -d x.gz; echo $?; ls -A
$T -dc < /dev/null | wc -c
head -c 1000 /dev/zero | $T -dc; echo $?
$T -dcf f; $T -dcf f.gz
printf x > x; printf y > y.gz; $T -dcf x; $T -dc y.gz; echo $?
# Files, links, owners and modes
[nofs] mv f f0; chmod 604 f.gz; touch -d 2002-02-02 f.gz; $T -dk f.gz; stat -c '%a %Y' f
[root,nofs] mv f f0; chown 1000:1000 f.gz; chmod 6755 f.gz; $T -dk f.gz; stat -c '%a %u %g' f
mkdir q; cp b.gz q/; $T -d q/b.gz; ls -A q
chmod 555 .; $T -d b.gz; echo $?; chmod 755 .
mv b b0; mkdir b; $T -df b.gz; echo $?; ls -A
$T -d d; $T -t d; echo $?
$T -d -- f.gz < /dev/null; echo $?
cp b.gz -x.gz; $T -dk -- -x.gz; ls -A
[root] mkfifo p.gz; timeout 3 $T -d p.gz; echo $?
rm b; $T -d b.gz & wait $!; echo $?; ls b*
$T -dc b.gz f.gz | md5sum
$T -dc b.gz nofile f.gz | md5sum
$T -dc - < b.gz | md5sum
[nostderr] $T -dc b.gz | head -1
$T -t < b.gz; echo $?
$T -t < g.gz; echo $?
[root] mkdir m; mount -t tmpfs -o size=200k tmpfs m; cp b.gz m/; $T -d m/b.gz; echo $?; ls -A m; cmp b.gz m/b.gz; umount m
# Compressing
for l in 1 2 3 4 5 6 7 8 9; do $T -$l -c b | gzip -t; echo $?; done
for n in 0 1 2 3 257 258 259 32767 32768 32769 65535 65536 65537 131073 1000000; do seq 1 200000 | head -c $n | $T -c | gzip -dc | md5sum; done
for n in 1 100 32768 65536 200000; do python3 -c 'import random,sys;random.seed(1);sys.stdout.buffer.write(random.randbytes(int(sys.argv[1])))' $n > r; $T -c r | gzip -dc | cmp - r; done
[nofs] $T b f < /dev/null; ls -A
[nofs] rm f.gz; $T f; gzip -lN f.gz | tail -1 | awk '{print $2,$NF}'; stat -c '%a %Y' f.gz
[nofs] rm f.gz; $T -n f; gzip -lN f.gz | tail -1 | awk '{print $2,$NF}'
$T -c f | od -An -tx1 -N 10
$T -c < f | od -An -tx1 -N 10
$T -9 -c < f | od -An -tx1 -N 10
$T -1 -c < f | od -An -tx1 -N 10
$T -n -c f | od -An -tx1 -N 10
$T f.gz; echo $?
[nofs] $T -f f.gz; ls -A
ln v w; $T v; echo $?; ls -A
[nofs] ln v w; $T -f v; echo $?; ls -A
ln -s v w; $T w; echo $?; ls -A
[nofs] ln -s v w; $T -k w; echo $?; ls -A
$T d; echo $?
$T d f nofile; echo $?
$T -q d; echo $?
[nofs] mkdir d/e; cp f d/x; cp b d/e/y; $T -r d; echo $?; find d | sort
mkdir d/e; cp f.gz d/x.gz; cp b.gz d/e/y.gz; $T -dr d; echo $?; find d | sort
[nofs] $T -S .foo v; ls -A
cp b.gz x.foo; $T -S .foo -d x.foo; ls -A
$T -S '' v; echo $?
$T -S a/b v; echo $?
cp b.gz x.tgz; cp b.gz y.taz; cp b.gz z.z; cp b.gz w-gz; $T -d x.tgz y.taz z.z w-gz; ls -A
cp b.gz x.GZ; $T -d x.GZ; ls -A
rm b; $T -d b; ls b*
$T -d nosuch; echo $?
$T -l b.gz f.gz
$T -l < b.gz
$T -l g.gz; echo $?
$T -l t.gz; echo $?
$T -l nofile; echo $?
$T -ql b.gz
$T -v -c b > /dev/null
$T -vt b.gz f.gz
$T -vdk c.gz
[nofs] $T -v v
[nofs] $T -vk v
$T -tc b.gz; echo $?
$T -19c b | gzip -t; echo $?
$T --best -c b | gzip -t; echo $?
$T --fast -c b | gzip -t; echo $?
$T -c -d f.gz
$T -x f; echo $?
$T -S; echo $?
[nofs] rm f.gz; chmod 555 .; $T f; echo $?; chmod 755 .; ls -A
[nofs] : > z; $T z; gzip -dc z.gz | wc -c
gzip -c f | (cat; gzip -c b) | $T -dc | md5sum
printf '\037\213\010\034\0\0\0\0\0\003\004\0abcdname\0comment\0' > x.gz; gzip -c < f | tail -c +11 >> x.gz; $T -dc x.gz; echo $?
printf '\037\213\010\040\0\0\0\0\0\003' > x.gz; gzip -c < f | tail -c +11 >> x.gz; $T -dc x.gz; echo $?
printf '\037\213\007\0\0\0\0\0\0\003' > x.gz; gzip -c < f | tail -c +11 >> x.gz; $T -dc x.gz; echo $?
[root] mkdir m; mount -t tmpfs -o size=700k tmpfs m; python3 -c 'import random,sys;random.seed(1);sys.stdout.buffer.write(random.randbytes(int(sys.argv[1])))' 500000 > m/r; md5sum m/r > s; $T m/r; echo $?; ls -A m; md5sum -c s; umount m
# standard streams closed: nothing meant for one may land in a file
[nofs] printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 <&-; zcat in1.gz
[nofs] printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 >&-; zcat in1.gz
[nofs] printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 2>&-; zcat in1.gz
[nofs] printf 'data\n' > in1; printf 'old\n' > out1; $T -vk in1 <&- >&- 2>&-; zcat in1.gz
printf 'data\n' > in1; printf 'old\n' > out1; gzip in1; $T -dv in1.gz <&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; gzip in1; $T -dv in1.gz >&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; gzip in1; $T -dv in1.gz 2>&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; gzip in1; $T -dv in1.gz <&- >&- 2>&-; cat in1
