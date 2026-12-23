$T | head -3
$T a b | head -3
$T -- -x | head -2
$T --bogus
$T -x
$T a > /dev/full
$T | head -c 10000000 | md5sum
$T '' | head -2 | od -c
$T "$(printf 'x%.0s' $(seq 1 20000))" | head -1 | wc -c
$T a -x
$T a -- -x | head -2
$T -- | head -2
$T -- -- a | head -2
$T a --help | wc -c | head -c 0
$T --help=x
$T a '' b | head -2 | od -c
$T "$(printf 'a\nb')" | head -4
$T "$(printf '\377\376')" | head -2 | od -c
$T "$(printf 'x%.0s' $(seq 1 100000))" | head -3 | md5sum
$T "$(printf 'x%.0s' $(seq 1 3000))" y | head -c 5000000 | md5sum
$T >&-
$T | true
$T - | head -2
