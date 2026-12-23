!setup
printf 'a\nb\nd\n' > a; printf 'b\nc\nd\n' > b; printf 'b\na\n' > u; mkdir d; : > e; printf 'a\nb' > n
!end
$T a b
$T -1 a b
$T -12 a b
$T -123 a b
$T -3 a b
$T --total a b
$T --output-delimiter=, a b
$T --output-delimiter= a b | od -c
$T u b
$T --check-order u b
$T --nocheck-order u b
$T a
$T
$T a b c
$T a nofile
$T d a
$T - b < a
$T e a
$T n a
$T -z a b | od -c
$T --bogus
$T a b > /dev/full
$T -2 a b
$T -13 a b
$T -23 a b
$T -1 -1 a b
$T --output-delimiter=XY -1 a b
$T --output-delimiter=X --output-delimiter=X a b
$T --output-delimiter=X --output-delimiter=Y a b
$T --total --output-delimiter=: a b
$T --total -123 a b
$T --total -z a b | od -c
$T --total e e
$T b u
$T --check-order b u
$T u u
$T --check-order u u
$T --check-order u e
$T u e
printf 'a\nc\nb\n' > x; printf 'a\nc\nb\n' > y; $T x y
printf 'a\nc\nb\n' > x; printf 'a\nc\nd\n' > y; $T x y
printf 'c\nb\na\n' > x; printf 'c\nd\n' > y; $T x y; $T y x
printf 'c\nb\na\n' > x; $T --nocheck-order x e; $T -123 x e
printf 'a\na\nb\n' > x; $T x a
printf 'a\0b' > x; printf 'a\0a' > y; $T x y | od -c
printf '\377\n' > x; printf 'a\n\303\251\n' > y; $T x y | od -c
printf 'a\0b\0' > x; printf 'b\0c' > y; $T -z x y | od -c
printf '\n\na\n' > x; $T x a
printf 'a\nab\n' > x; printf 'a\nab \n' > y; $T x y
$T a n
$T a - < b
$T nofile a
$T a d
$T - nofile < a
$T a b -1
$T --check a b
$T --tot a b
seq -w 1 100000 > x; seq -w 1 2 100000 > y; $T x y | md5sum
awk 'BEGIN{for(i=0;i<200000;i++)printf "x"; print ""}' > x; $T x a | md5sum
seq -w 1 1000000 | $T - a | head -1
seq -w 1 1000000 | $T - a > /dev/full
$T a b >&-
$T - a <&-
$T -3 b a >&-
