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
$T --help | head -c 0
$T --version | head -c 0
$T "$(printf '\377')"
$T a > /dev/full
POSIXLY_CORRECT=1 $T -e 'a\tb'
POSIXLY_CORRECT=1 $T -n a
$T -e '\01012\1012\400\777' | od -c
$T -e '\08\8\9' | od -c
$T -e '\xfff\x4\xG' | od -c
$T -e '\\\\n\\n' | od -c
$T -e '\b\f\r\v\e\E' | od -c
$T -e '\c' x
$T -e 'a' '\n' 'b'
$T -e '\"\?'
$T -eE 'a\tb'
$T -Ee 'a\tb'
$T -e -E 'a\tb'
$T -- -n a
$T -e -- '\t'
$T -nnn a
$T -ene 'a\t'
$T -e -x '\t'
$T --help a
$T --version a
$T --hel
$T --bogus
$T -e
$T -n
$T -
$T 'a b' '  c'
$T -e "$(printf 'a\nb')" | od -c
$T -e '\0' '\00' '\000' '\0000' | od -c
POSIXLY_CORRECT=1 $T --help
POSIXLY_CORRECT=1 $T -n -e 'a\tb'
POSIXLY_CORRECT=1 $T -e -n 'a\tb'
POSIXLY_CORRECT=1 $T -nE 'a\tb'
POSIXLY_CORRECT=1 $T 'a\cb'
$T -E '\' | od -c
$T a >&-
$T -e 'a\c' > /dev/full
$T "$(printf 'x%.0s' $(seq 1 100000))" | md5sum
