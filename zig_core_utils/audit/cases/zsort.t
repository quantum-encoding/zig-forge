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
