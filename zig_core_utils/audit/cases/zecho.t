$T
$T a b
$T -n a
$T -e 'a\tb\n\x41\101\0101\\\a'
$T -E 'a\tb'
$T -e 'a\cb' c
$T -ne 'a\n'
$T -en 'x'
$T -neE 'a\n'
$T -x a
$T -- a
$T -n -n a
$T - a
$T -nx a
$T a -n
$T ''
$T '' ''
$T -e '\0' | od -c
$T -e '\x'
$T -e '\xg'
$T -e '\z'
$T -e '\u00e9'
$T -e 'a\'
$T -e '\033[1m\e'
$T --help
$T --version | head -c 0
$T "$(printf '\377')"
$T a > /dev/full
POSIXLY_CORRECT=1 $T -e 'a\tb'
POSIXLY_CORRECT=1 $T -n a
