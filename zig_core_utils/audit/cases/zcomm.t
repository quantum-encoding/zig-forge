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
