$T | head -3
$T a b | head -3
$T -- -x | head -2
$T --bogus
$T -x
$T a > /dev/full
$T | head -c 10000000 | md5sum
$T '' | head -2 | od -c
$T "$(printf 'x%.0s' $(seq 1 20000))" | head -1 | wc -c
