!setup
printf '        a       b\n    x   y\n          z\n  \tq\n' > f; mkdir d
!end
$T f | od -c
$T -a f | od -c
$T -t 4 f | od -c
$T -t 4 --first-only f | od -c
$T -4 f | od -c
$T -t 2,6 f | od -c
$T -t 0 f
$T -t x f
$T < f | od -c
$T nofile f
$T d
$T --bogus
printf 'a  b        c' | $T -a | od -c
printf '\t \t  x\n' | $T -a | od -c
$T -t '' f | od -c
$T -t 4,2 f
$T -t /4 f | od -c
$T -t 2,/4 f | od -c
$T -t 3,+4 f | od -c
$T -t 4/ f
$T -t 99999999999999999999999 f
$T -48 f | od -c
$T -4,8 f | od -c
$T -4x f
$T -4 -a f | od -c
$T -99999999999999999999999 f
$T -a --first-only f | od -c
$T --first-only -a f | od -c
$T --all --tabs=3 f | od -c
printf '       a\n' | $T | od -c
printf '        a\n' | $T | od -c
printf 'abcdefg h\n' | $T -a | od -c
printf 'abcdefg  h\n' | $T -a | od -c
printf 'abcdef  h\n' | $T -a | od -c
printf 'abcdefg \th\n' | $T -a | od -c
printf 'abcdefg \t h  \t  i\n' | $T -a | od -c
printf '  \t  \t   x\n' | $T | od -c
printf 'a  \b  b    c    d\n' | $T -a -t 4 | od -c
printf 'a b c d e f g h\n' | $T -t 1 | od -c
printf 'a b  c   d    e\n' | $T -t 2 | od -c
printf '      ' | $T -t 4 | od -c
printf '    \n\n    ' | $T -t 4 | od -c
printf '  ' > x; printf '  a\n' > y; $T -t 4 x y | od -c
printf 'x       y       z       w\n' | $T -t 8,16 | od -c
printf 'x   y       z       w\n' | $T -t 4,6 | od -c
printf '\303\251      x       y\n' | $T -a | od -c
[utf8] printf '\303\251      x       y\n' | $T -a | od -c
printf '\0 \377      x\n' | $T -a | od -c
awk 'BEGIN{for(i=0;i<100000;i++)printf "a%" (i%13) "sb",""}' | $T -a | md5sum
awk 'BEGIN{for(i=0;i<100000;i++)printf "%" (i%23) "sb  c\n",""}' | $T | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)printf " "}' | $T -t 1000000 | md5sum
$T f > /dev/full
