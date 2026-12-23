$T hello
$T '%s\n' a b c
$T '%d\n' 5 -5 0x10 010 "'a" '"b'
$T '%d\n' x
$T '%d\n' 5x
$T '%d\n' ''
$T '%d\n'
$T '%i %u %o %x %X\n' 10 10 10 255 255
$T '%u\n' -1
$T '%f %e %g\n' 1.5 1.5 1.5
$T '%.3f|%10.2f|%-10.2f|%+f\n' 1 2 3 4
$T '%a\n' 1
$T '%5s|%-5s|%.2s\n' ab ab abcdef
$T '%*d|%-*d\n' 5 1 5 2
$T '%.*f\n' 2 3.14159
$T '%c%c\n' abc def
$T '%b\n' 'a\tb\0101'
$T '%b' 'a\cb' z
$T '%q\n' 'a b' "it's" ok ''
$T '%%\n'
$T '%z\n' 1
$T '%'
$T '\x41\101\u00e9\n'
$T '\U0001F600\n'
[utf8] $T '\u00e9\n'
$T '\c' x
$T 'a\cb\n'
$T
$T '%s %s\n' a b c
$T '%s'
$T -- '%s\n' x
$T --bogus
$T '%#x %#o %05d % d %+d\n' 255 8 42 42 42
$T '%d\n' 99999999999999999999
$T '%x\n' -1
$T '%s\n' "$(printf '\377')"
$T "%'d\n" 1000
$T '%d %s\n' 1 a 2
$T 'no format' extra
$T '\q\n'
$T '%ld %hhd\n' 5 5
$T '%1$s %1$s\n' a
$T '%e\n' inf nan
$T '%f\n' 1e400
$T '%.0f %.0f %.0f\n' .5 1.5 2.5
$T x > /dev/full
