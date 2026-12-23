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
