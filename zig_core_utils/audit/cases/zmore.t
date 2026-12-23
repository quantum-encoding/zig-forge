!ref more
!setup
seq 1 30 > f; printf 'x' > g; mkdir d
!end
$T f
$T f g
$T < f
cat f | $T
$T nofile
$T d
$T --bogus
$T +5 f
script -qec "stty rows 10 cols 40; printf '  q' | $T f" /dev/null > /dev/null; echo $?
