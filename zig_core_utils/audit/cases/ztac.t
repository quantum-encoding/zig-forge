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
$T --before f
$T --separator=2 --regex f
$T -s 2 -s 3 f
$T -s '' g | od -c
printf 'a\0b\0c' | $T -s '' | od -c
$T -r -s '' f
$T -r -s '[' f
$T -r -s '\(' f
printf 'aXXXb' | $T -s XX | od -c
printf 'aXXXb' | $T -b -s XX | od -c
printf 'aXXXXb' | $T -s XX | od -c
printf 'XXaXX' | $T -s XX | od -c
printf 'XXaXX' | $T -b -s XX | od -c
printf 'aXXXb' | $T -r -s 'XX*' | od -c
printf 'aXXXb' | $T -r -s 'X\+' | od -c
printf 'a12b345c' | $T -r -s '[0-9]\{2\}' | od -c
printf 'a1b22c333d' | $T -r -b -s '[0-9][0-9]*' | od -c
printf '1a\n2b\n3c\n' | $T -r -s '^' | od -c
printf '1a\n2b\n3c\n' | $T -r -b -s '^2' | od -c
printf '1a\n2b\n3c\n' | $T -r -s '$' | od -c
printf 'a.b\nc' | $T -r -s 'b.c' | od -c
printf 'aXbYcXd' | $T -r -s 'X\|Y' | od -c
printf 'aabaa' | $T -r -s '\(a\)\1' | od -c
printf '\n' | $T | od -c
printf '\n\n' | $T -b | od -c
printf 'a' | $T | od -c
printf 'a\nb' | $T -b | od -c
$T g g
$T - g < f
$T f - < g
(read x; $T) < f
$T d f
$T 'a b' f
$T <&-
$T f >&-
printf '\377\n\0\n\1' | $T | od -c
seq 1 200000 > big; $T -b big | md5sum
seq 1 200000 > big; $T -s 99 big | md5sum
seq 1 200000 | $T -s 99 | md5sum
seq 1 20000 | $T -r -s '9\n' | md5sum
seq 1 20000 | $T -r -s '[0-9]*\n' | md5sum
seq 1 600000 | $T | md5sum
awk 'BEGIN{for(j=0;j<5;j++){for(i=0;i<300000;i++)printf "x";print j}}' > big; $T big | md5sum; $T -b big | md5sum
awk 'BEGIN{for(j=0;j<5;j++){for(i=0;i<300000;i++)printf "x";print j}}' | $T -s xx1 | md5sum
awk 'BEGIN{for(i=0;i<2000;i++)printf "ab"}' | $T -s aba | md5sum
seq 1 200000 > big; $T big | head -1
seq 1 200000 > big; $T big > /dev/full
$T /proc/version | wc -l
$T /proc/self/status | wc -l
TMPDIR=/nosuch $T < f
$T f - <&- >&-
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 - <&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 - >&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 - 2>&-; cat in1
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 - <&- >&- 2>&-; cat in1
