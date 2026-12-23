!setup
printf 'a b\nb c\na c\n' > f; printf 'a b\nb a\n' > l; mkdir d
!end
$T f
$T < f
$T - < f
$T l
$T nofile
$T d
printf 'a b c' | $T
printf 'a a b b\n' | $T
printf 'x y\na b\nm n\n' | $T
printf 'c d\nb d\na d\n' | $T
printf 'a b\nb c\nc a\nx y\n' | $T
$T f f
$T --bogus
: | $T
seq 1 20000 | awk '{print $1, $1+1}' | $T | md5sum
$T f > /dev/full
