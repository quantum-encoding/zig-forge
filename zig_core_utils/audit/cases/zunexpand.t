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
