!setup
printf '1\n2\n3\n' > f; printf 'a\nb\nc' > g; : > e; mkdir d
!end
$T f
$T g
$T f g
$T e
$T < f
cat f | $T
$T - < f
$T -s 2 f
$T -b f
$T -b -s 2 f
$T -r -s '[0-9]' f
$T -s '' f
$T -s ab f
printf 'xAByABz' | $T -s AB
printf 'xAByABz' | $T -b -s AB
$T nofile f
$T d
$T --bogus
seq 1 200000 | $T | md5sum
seq 1 200000 > big; $T big | md5sum
$T f > /dev/full
printf '\n\n\n' | $T
printf '\n\na' | $T
printf 'a\0b\n\0' | $T | od -c
seq 1 1000000 | $T | head -1
