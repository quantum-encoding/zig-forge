$T
$T x
$T --bogus
[root] $T
[root] setpriv --reuid=12345 $T
$T > /dev/full
$T --
$T x y
$T -x
