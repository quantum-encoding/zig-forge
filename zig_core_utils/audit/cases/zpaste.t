!setup
printf '1\n2\n3\n' > a; printf 'x\ny\n' > b; printf 'p' > c; mkdir d; : > e
!end
$T a b
$T a b c
$T -d: a b
$T -d ':,' a b c
$T -s a
$T -s a b
$T -s -d, a
$T -s -d ',\n' a b
$T -d '\0' a b
$T -d '\t\\' a b c
$T -d '' a b
$T - - < a
$T - b < a
$T a
$T nofile
$T a nofile
$T d
$T e a
$T -s e
$T -z a b | od -c
$T -d '\' a b
$T --bogus
$T < a
$T a b > /dev/full
