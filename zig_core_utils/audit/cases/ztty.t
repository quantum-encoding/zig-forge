$T
$T -s
script -qec "$T" /dev/null | sed 's/[0-9]*.$//'
script -qec "$T -s; echo \$?" /dev/null | tr -d '\r'
$T x
$T --bogus
$T > /dev/full
