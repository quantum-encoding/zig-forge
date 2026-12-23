!setup
seq 1 50 > f; : > e; mkdir d; printf 'a\nb' > n
!end
$T f | sort -n | md5sum
$T -n 5 f | wc -l
$T -n 0 f
$T -n 5 f | sort | uniq -d
$T -i 1-10 | sort -n
$T -i 5-5
$T -i 10-1
$T -i x
$T -i 1-5 f
$T -e a b c | sort
$T -e
$T -r -n 5 -e a
$T -r -n 7 f | wc -l
$T -r -i 1-3 -n 1000 | sort -u
$T -o out f; sort -n out | md5sum; rm out
$T -o f f; sort -n f | md5sum; rm f
$T e
$T -r e
$T < f | wc -l
$T nofile
$T d
$T f f
$T n | sort
$T -z -e a b | od -c | wc -l
$T --random-source=/dev/zero f
$T --random-source=nofile f
$T -n x f
$T --bogus
test "$($T f)" != "$($T f)"
$T -i 1-1000000000 -n 2 | wc -l
$T f > /dev/full
