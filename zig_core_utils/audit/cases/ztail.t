!setup
seq 1 30 > f; printf 'x\ny' > g; : > e; mkdir d; printf 'a\0b\0c\0' > z
!end
$T f
$T -n 3 f
$T -n3 f
$T -3 f
$T +28 f
$T -n +28 f
$T -n +0 f
$T -n 0 f
$T -n -3 f
$T -c 5 f
$T -c +70 f
$T -c 1K f
$T -c 0 f
$T -n 2 f g
$T -q -n 2 f g
$T -v -n 2 f
$T -n 1 g
cat f | $T -n 3
cat f | $T -c 3
cat f | $T -n +29
cat f | $T -c +70
$T -n 2 - < f
$T nofile
$T nofile f
$T d
$T e
$T -n x f
$T -c x f
$T --bogus
$T -z -n 2 z | od -c
seq 1 1000000 | $T -n 1
seq 1 300000 > big; $T -n 200000 big | md5sum
seq 1 300000 > big; $T -n 1 big
awk 'BEGIN{for(i=0;i<200000;i++)printf "x"; print ""; print "l"}' | $T -n 2 | wc -c
$T -n 2 f > /dev/full
(sleep .3; echo new >> f; sleep 1.5; echo 2 >> f; sleep 1.5) & timeout 3 $T -n 1 -f f
(sleep .5; mv f f1; echo new > f; sleep 1.5) & timeout 3 $T -n 1 -F f
sleep 1 & $T --pid=$! -f -s .1 -n 1 f
$T -f nofile
$T -n 5 /proc/version | wc -l
$T -r f
$T -c 1000000 f | wc -c
$T --lines=2 f
$T -n 99999999999999999999 f
