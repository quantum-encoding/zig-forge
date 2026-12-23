!setup
printf '\ta\tb\n  \tc\nabc\tdef\t\n' > f; printf 'a\bb\tc\n' > b; mkdir d
!end
$T f
$T -t 4 f
$T -4 f
$T -t 2,6,10 f
$T -t '2 6' f
$T -t 2,/5 f
$T -t 2,+5 f
$T -i f
$T -t 0 f
$T -t x f
$T -t 5,3 f
$T b
$T f b
$T < f
$T nofile f
$T d
$T --bogus
$T f > /dev/full
printf 'a\tb' | $T
$T -t '' f
$T -t , f
$T -t 4,2 f
$T -t 4,4 f
$T -t /4 f
$T -t 4,/8 f
$T -t +4 f
$T -t 3,+4 f
$T -t /4,8 f
$T -t 4,8,+4,2 f
$T -t /4,+5 f
$T -t 4/ f
$T -t 4+ f
$T -t 1,/0 f
$T -t 4,x f
$T -t 99999999999999999999999 f
$T -4,8 f
$T -4 -8 f
$T -4x f
$T -48 f
$T -i4 f
$T -t 2 -t 4 f
$T -t '2	4' f
$T --tabs=3 --initial f
printf 'x\ty\tz\tw\n' | $T -t 3,6
printf ' \t x\ty\n' | $T -i | od -c
printf 'a' > x; printf '\tb\n' > y; $T x y
printf 'a\t' > x; $T x nofile x
printf '\303\251\tx\n' | $T
[utf8] printf '\303\251\tx\n' | $T
printf 'a\b\b\bb\tx\n' | $T -t 2,5
printf '\0\t\377\tb\r\tc\n' | $T | od -c
awk 'BEGIN{for(i=0;i<100000;i++)printf "a\tbcd\t"}' | $T -t 5 | md5sum
awk 'BEGIN{for(i=0;i<100000;i++)printf "a\tbcd\t\n"}' | $T | md5sum
yes "$(printf 'a\tb')" | $T | head -1
yes "$(printf 'a\tb')" | $T > /dev/full
$T d f
$T f >&-
