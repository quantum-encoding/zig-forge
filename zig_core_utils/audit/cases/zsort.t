!setup
printf 'banana\napple\ncherry\nApple\nbanana\n\n10\n9\n-3\n1.5\n1e2\n' > f; printf 'b 2\na 10\nc 1\na 2\n' > k; printf 'x:3:q\ny:1:z\nz:2:a\n' > c; printf '1K\n2M\n900\n1G\n5k\n' > h; printf 'Mar\nJan\nfoo\nDec\n' > m; printf '1.10\n1.9\n1.2\na1\na10\na9\n' > v; mkdir d; printf 'b\na' > n; printf 'a\nb\nc\n' > s
!end
$T f
$T -r f
$T -n f
$T -g f
$T -f f
$T -u f
$T -fu f
$T -nu f
$T -h h
$T -hr h
$T -M m
$T -V v
$T -b k
$T -d f
$T -i f
$T -k2 k
$T -k2n k
$T -k2,2n -k1,1r k
$T -k1,1 k
$T -s -k1,1 k
$T -t: -k2 c
$T -t: -k2,2nr c
$T -t: -k3.1,3.1 c
$T -t '' c
$T -t ab c
$T -t '\0' c
$T -k0 k
$T -k1.0 k
$T -k x k
$T -k 1,x k
$T -k 1n,1r k
$T -c f
$T -c s
$T -C f
$T -C s
$T -cu f
$T -c f s
$T -o out f
$T -o f f
$T f -o f
$T -o nodir/x f
$T -m s s
$T -m s n
$T n
$T n s
$T - < f
$T < f
$T nofile
$T f nofile
$T d
$T -z f | od -c | tail -2
printf 'b\0a\0' | $T -z | od -c
$T --bogus
$T -n -r -u f
$T -S 1M f
$T --parallel=2 f
$T --parallel=x f
$T -T nodir f
$T -R f | sort
$T -R f f | uniq -c | wc -l
$T --random-source=/dev/zero -R f | sort
$T --files0-from=- < /dev/null
printf 'f\0s\0' | $T --files0-from=-
$T --reverse --numeric-sort f
$T --key=2 --field-separator=' ' k
$T --sort=numeric f
$T --sort=bogus f
$T --check=quiet f
$T --debug k 2>/dev/null
$T -n -g f
$T -nh h
printf '%s\n' 0x10 1e3 nan inf -inf 5 abc | $T -g
printf '%s\n' -5 -10 +3 ' 2' 00012 .5 -.5 1,000 | $T -n
printf '%s\n' 123456789012345678901234567890 123456789012345678901234567889 2 | $T -n
printf 'a\tb\nA c\n' | $T
printf '\377\n\303\251\nz\n' | $T | od -c
awk 'BEGIN{srand(1);for(i=0;i<300000;i++)print int(rand()*1e9)}' | $T -n | md5sum
awk 'BEGIN{srand(2);for(i=0;i<300000;i++)print int(rand()*1e9), i%7}' | $T -k2,2n -k1,1 | md5sum
awk 'BEGIN{srand(1);for(i=0;i<300000;i++)print int(rand()*1e9)}' | $T -S 100k | md5sum
awk 'BEGIN{for(i=0;i<100000;i++)printf "x";print "";print "a"}' | $T | wc -c
$T f > /dev/full
seq 1 1000000 | $T | head -1
$T -b -k2 k
$T -k 2b,2 k
$T -k 1.2 k
$T -k 1.2b k
[root] mkdir t; mount -t tmpfs -o size=16k tmpfs t; cp f t/f; seq 1 100000 > big; $T -o t/f big; echo $?; umount t
chmod 000 f; $T f
$T -m -o s s n; cat s
$T -m -o n s n; cat n
seq 1 50000 | shuf --random-source=/dev/zero > r; $T -n -S 100k r | md5sum; $T -S 64k -r r | md5sum; $T -u -n -S 64k r r | md5sum
awk 'BEGIN{srand(3);for(i=0;i<20000;i++)printf "%s,%d,%.3f\n",substr("abcdefghij",rand()*9+1,rand()*4),rand()*100-50,rand()*1000}' > r; $T -t, -k2,2n -k3,3g r | md5sum; $T -t, -k1,1 -s r | md5sum; $T -t, -k1.2,1.3r -k2n r | md5sum; $T -t, -u -k1,1 r; $T -t, -k2,2rn r | md5sum; $T -t, -k3n -r r | md5sum
$T -k 2 -k 1 k
$T -k 2n -k 1 k
$T -k1,1n k
$T -bf f
$T -rs f
$T -k 1b,1 f
$T -t a -k2 f
printf 'a b  c\na  b c\n a b c\n' > w; $T -k2 w; $T -k2b w; $T -b -k2 w; $T -k3 w; $T -k2,2 -s w; $T -k2b,2b w
printf '%s\n' a.1.10 a.1.9 a.01.9 1.0~rc1 1.0 foo.tar.gz foo-1.tar.gz .x | $T -V
printf '%s\n' 1Ki 1K 1k 1M 0.5G -1K -2 0 5E 3P | $T -h
printf '%s\n' feb Jan DECember xx mar | $T -M
$T -k 1,1.0 k
$T -k 1.1,1.1 -k 1.3n k
$T -o out -o out2 f
$T -k 0,1 k
$T -k 1x k
$T -k 1, k
$T -S x f
$T -S 1x f
$T -t: -t, f
$T -T /nonexistent -S 64k f
seq 1 200000 > r; $T -T /nonexistent -S 64k r
$T --batch-size=1 f
printf 'a\n' | $T - nofile
printf 'b\na' | $T -c
$T -C n; echo $?
$T -cu s
printf 'a\na\n' | $T -cu
$T -dg f
$T -k1,1n -k1,1g f
$T -Mn f
$T --version-sort v
$T -o f -m f s; cat f
# standard streams closed: nothing meant for one may land in a file
printf 'b\na\n' > in1; $T -o in1 in1 <&-; cat in1
printf 'b\na\n' > in1; $T -o in1 in1 >&-; cat in1
printf 'b\na\n' > in1; $T -o in1 in1 2>&-; cat in1
printf 'b\na\n' > in1; $T -o in1 in1 <&- >&- 2>&-; cat in1
seq 60000 -1 1 > in1; $T -S 100k -T . -n in1 -o out1 <&- >&- 2>&-; md5sum out1
# With standard streams closed, no file takes their place.
printf 'b\na\n' > in1; $T -o out1 in1 >&-; cat out1; $T -o out2 in1 <&- >&- 2>&-; cat out2
