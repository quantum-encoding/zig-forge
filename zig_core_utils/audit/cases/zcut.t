!setup
printf 'a:b:c:d\n1:2:3\nnodelim\n\n:x\n' > f; printf 'a\tb\tc\n' > t; printf 'h\303\251llo\n' > u; mkdir d
!end
$T -d: -f1 f
$T -d: -f2,3 f
$T -d: -f3,1 f
$T -d: -f2- f
$T -d: -f-2 f
$T -d: -f1-2,2-3 f
$T -d: -f99 f
$T -d: -s -f1 f
$T -d: -s -f2 f
$T -d: --complement -f2 f
$T -d: -f1,3 --output-delimiter=XY f
$T -c1-3 f
$T -c2,4- f
$T -b1 f
$T -b1-2,4 --output-delimiter=_ f
$T -c1-2 u
[utf8] $T -c1-2 u
$T -f2 t
$T -f1 f
$T -f0 f
$T -f 3-1 f
$T -f x f
$T -f '' f
$T -f - f
$T f
$T -b1 -c1 f
$T -b1 -f1 f
$T -d ab -f1 f
$T -d '' -f1 f
$T -d: -c1 f
$T -s -c1 f
$T -z -f1 -d: f | od -c | head -3
$T -d: -f1 f - < f
$T -f1 nofile
$T -f1 d
$T --bogus
$T -d '
' -f2 f
$T -n -b1 f
$T -d: -f1 --only-delimited f
printf 'a:b' | $T -d: -f2
printf 'a b' | $T -d' ' -f2 | od -c
awk 'BEGIN{for(i=0;i<100000;i++)printf "x:";print ""}' | $T -d: -f 90000- | wc -c
$T -f 99999999999999999999 f
$T -d: -f2,4-,3 f
$T --fields=1 --delimiter=: f
$T -d: -f1 f > /dev/full
seq 1 1000000 | $T -c1 | head -1
