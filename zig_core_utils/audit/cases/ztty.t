$T
$T -s
script -qec "$T" /dev/null | sed 's/[0-9]*.$//'
script -qec "$T -s; echo \$?" /dev/null | tr -d '\r'
$T x
$T --bogus
$T > /dev/full
$T --silent
$T --quiet x
$T -s x
$T -s > /dev/full
$T <&-
$T -s <&-; echo $?
$T < /dev/zero
script -qec "$T > /dev/full; echo \$?" /dev/null | tr -d "\r"
script -qec "$T < /dev/tty" /dev/null | tr -d "\r"
