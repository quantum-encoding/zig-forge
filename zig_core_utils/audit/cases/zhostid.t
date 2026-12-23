$T
$T x
$T --bogus
[root] printf '\1\2\3\4' > /etc/hostid; $T; rm /etc/hostid
$T > /dev/full
$T --
$T x y
$T -x
