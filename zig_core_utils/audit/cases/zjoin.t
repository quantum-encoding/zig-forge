!setup
printf '1 a\n2 b\n4 d\n' > a; printf '1 x\n2 y\n2 z\n3 w\n' > b; printf 'k:1:p\nm:2:q\n' > c; printf 'k:9\nm:8\n' > e; printf '2 a\n1 b\n' > u; mkdir d; : > z
!end
$T a b
$T -a1 a b
$T -a2 a b
$T -a1 -a2 a b
$T -v1 a b
$T -v2 a b
$T -a1 -a2 -e E -o 0,1.2,2.2 a b
$T -o 1.1,2.2 a b
$T -o auto -a1 -a2 -e X a b
$T -o bogus a b
$T -t: c e
$T -t: -1 1 -2 1 c e
$T -1 2 a b
$T -j 1 a b
$T -j 0 a b
$T -t ab a b
$T -i a b
printf 'A 1\n' > p; printf 'a 2\n' > q; $T -i p q
$T --header a b
$T u b
$T --check-order u b
$T --nocheck-order u b
$T a
$T
$T a b c
$T a nofile
$T d a
$T - b < a
$T - - < a
$T z b
$T -a2 z b
$T -t '' a b
$T -z a b
$T --bogus
printf '  1   a\n' > p; $T p b
