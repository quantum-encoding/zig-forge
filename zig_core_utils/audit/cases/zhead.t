!setup
seq 1 30 > f; printf 'x\ny' > g; : > e; mkdir d
!end
$T f
$T -n 3 f
$T -n3 f
$T -3 f
$T -n -5 f
$T -n -0 f
$T -n 0 f
$T -n +3 f
$T -c 5 f
$T -c -5 f
$T -c 1K f
$T -c 1kB f
$T -c 0 f
$T -n 2 f g
$T -q -n 2 f g
$T -v -n 2 f
$T -n -1 g
$T -c -1 g
cat f | $T -n -5
cat f | $T -c -5
$T -n 2 - < f
$T -n 2 f - g < f
$T nofile
$T nofile f
$T d
$T d f
$T e f
$T -n x f
$T -c x f
$T -n 99999999999999999999 f
$T --lines=2 f
$T --bytes=2 f
$T --bogus
$T -5q f g
$T -5c f
$T -n 2 -z f
printf 'a\0b\0c\0' | $T -z -n 2 | od -c
seq 1 1000000 | $T -n 1
seq 1 100000 | $T -n -99990
yes | $T -c 1000000 | md5sum
$T -n 2 f > /dev/full
(read l; $T -n 2; echo --; cat | $T -1) < f
($T -n 2 >/dev/null; cat) < f | head -2
$T -n 1b f
$T -n 1K f | tail -1
