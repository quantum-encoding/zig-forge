$T
$T root
$T t root
$T nosuch
$T nosuch t
$T --bogus
[root] $T
[root] setpriv --reuid=12345 --regid=54321 --clear-groups $T
$T t root
$T -- root
$T ""
$T 0
$T > /dev/full
$T root > /dev/full
$T daemon bin nosuch sys
$T -x
[root] setpriv --reuid=0 --regid=1 --groups=1,2,3,3,1 $T
[root] setpriv --reuid=0 --rgid=1 --egid=2 --groups=2,1,5 $T
