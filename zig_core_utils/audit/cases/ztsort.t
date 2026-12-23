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
printf 'a b b a' | $T
printf 'a b\nb c\nc a\n' | $T
printf 'a b\nb c\nc a\nc d\nd c\n' | $T
printf 'a b\nb a\nc d\nd c\ne f\n' | $T
printf 'a b\nb c\nc d\nd b\na d\n' | $T
printf 'b a\na b\nc b\nb c\nd a\n' | $T
printf 'a a\n' | $T
printf 'a a\nb b\na b\n' | $T
printf 'a b\na b\na b\n' | $T
printf 'a b\na c\na d\na e\n' | $T
printf 'e a\nd a\nc a\nb a\n' | $T
printf 'b z\na z\nz y\nz x\nx w\ny w\n' | $T
printf '\t a \n\n\t b\t\tc  d ' | $T
printf 'a\rb c\n' | $T | od -c
printf 'B a\nA b\n\303\251 z\n1 0\n' | $T | od -c
printf ' \n\t' | $T
printf 'x' | $T
seq 1 3000 | awk '{print ($1*7919)%3001, ($1*7919)%3001+3001}' | $T | md5sum
seq 1 300 | awk '{print $1, ($1*17)%300}' > x; $T x 2> y | md5sum; cut -d: -f2- y | md5sum; rm y
seq 1 200000 | awk '{print $1%5000, 5000+$1%7000}' | $T | md5sum
$T <&-
$T f >&-
$T 'a b'
