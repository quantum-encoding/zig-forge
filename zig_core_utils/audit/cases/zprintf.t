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
# conversions
$T '%d\n' "'" '"'
$T '%d\n' "'ab" '"é'
$T '%f\n' "'a"
$T '%s\n' "'a"
$T '%d|' 5x ; echo $?
$T '%d %d\n' x 3; echo $?
$T '%d\n' 1.5
$T '%d\n' 0x 0xg 0xff -0x10 +7 '+ 5' ' 5' '5 ' 0b11 08 07
$T '%u\n' -5 -18446744073709551615 -18446744073709551616
$T '%d\n' 9223372036854775807 9223372036854775808 -9223372036854775808 -9223372036854775809
$T '%x\n' 18446744073709551615 18446744073709551616
$T '%o %x %X %u\n' 0 0 0 0
$T '%#o %#x %#X\n' 0 0 0
$T '%.0d|%.0x|%.0u|%5.0d|\n' 0 0 0 0
$T '%.3d|%8.3d|%-8.3d|%08.3d|%08d|\n' 5 5 5 5 -5
$T '%+d|% d|%+ d|%+.2d\n' 5 5 5 5
$T '%05x|%#05x|%#8.4x|%-#8x|\n' 255 255 255 255
$T '%i\n' -0
$T "%'d %'.2f %'u %'g\n" 1234567 1234567.891 1234567 1234567
$T '%ld%hd%jd%zd%td%Ld%hhd%lld\n' 1 2 3 4 5 6 7 8
$T '%f\n' 5x x '' 0x1p3 0x inf -inf nan -nan infinity 1e400000 1e-400000
$T '%f %F %e %E %g %G\n' 1 1 1 1 1 1
$T '%g %#g %g %g %g\n' 100000 100000 1000000 0.0001 0.00001
$T '%.0e %.0f %#.0f %#.0e\n' 25000 0.5 2.5 1
$T '%.10g %.25f %.40g\n' 0.1 0.1 0.1
$T '%10.3e|%-12.2e|%012.2f|%+.1f|% .1f\n' 1234.5 1234.5 -1.5 2 2
$T '%a %A %.2a %20a|%-20a|%020a\n' 1 .5 3.14 2 2 2
$T '%.0a %.1a %a %a %a\n' 1 1.99 0 -0 1e-4940
$T '%La %.20a\n' 0.1 0.1
$T '%.1f %.1f %.2f %.0f\n' 0.25 0.35 1.005 1e25
$T '%.50f\n' 1e-30
$T '%f\n' 1e4000 | md5sum
$T '%g %g\n' 1e4000 123456789012345678901234567890
$T '%c|%c|%5c|%-5c|\n' '' abc x y
$T '%c' '' | od -c
$T '%.3s|%.s|%.0s|%-6.2s|%6.2s|\n' abcdef abc abc abc abc
$T '%s|\n' ''
$T '%-05d|\n' 3
# star
$T '%*d|%*d\n' -5 5 x 5
$T '%.*d|%.*f|%.*s\n' -1 5 -1 5 2 abc
$T '%*.*f|\n' 10 2 3.14159
$T '%*d\n' 99999999999 5
$T '%.*d\n' 99999999999 5
$T '%*s|'
# indexed
$T '%2$s %1$s\n' a b
$T '%2$s %1$s\n' a b c
$T '%1$d %d\n' 1 2
$T '%1$*2$d|\n' 5 6
$T '%3$s|\n' a b
$T '%0$s\n' a
$T '%1$s %3$s %2$s\n' a b c d e f
# invalid
$T 'x%'
$T 'x%5'
$T 'x%.'
$T '%l\n' 1
$T '%#d\n' 1
$T '%#s\n' 1
$T '%0s\n' 1
$T '%0c\n' 1
$T '%.3c\n' 1
$T "%'s\n" 1
$T '%#u' 1
$T "%'x" 1
$T '%5b|\n' a
$T '%5q|\n' a
$T '%C' a
$T '%5%|\n'
$T '%n' a
$T 'a%d%k' 1
# escapes
$T '\a\b\e\f\n\r\t\v\\\"\?' | od -c
$T '\x'
$T '\xg'
$T '\x4\x414'
$T '\1\12\123\1234|\08|\400' | od -c
$T 'a\'
$T '\u'
$T '\u12'
$T '\ud800'
$T '\u0041\u0024\u0040\u0060\u007f' | od -c
$T '\u0080\u00e9\u4e2d\U0010ffff\U00110000'
[utf8] $T '\u0080\u00e9\u4e2d\U0010ffff\U0001F600' | od -c
[utf8] $T '\U00110000'
[utf8] $T '%d\n' "'é" "'éx" "'中"
$T '%b\n' '\01234|\1234|\x41|\u00e9' 'a\' '\"' '\q' '\0' '\e'
$T '%b|%b' 'a\c' b
$T 'a\cb' x y; echo $?
$T '%s\c' x y
# quoting
$T '%q\n' "$(printf 'a\tb')" 'a\b' '~' '#a' 'a#' "a'b" "$(printf '\303\251')" 'a"b' '$x' '=' 'a=b'
[utf8] $T '%q\n' "$(printf '\303\251')" "$(printf '\303')"
# reuse and leftovers
$T '%s-%s\n' a b c d e
$T '%s\n'
$T '%d %s\n'
$T '%d\n' 1 2 x 4; echo $?
$T 'a\n' x y
$T 'a' ''
$T '%%\n' a
$T --
$T -- -n
$T -- %s x
$T --help x
$T -x
$T '%d' 5 > /dev/full
$T '%s' "$(printf 'x%.0s' $(seq 1 100000))" | md5sum
$T '%s\n' a >&-
$T '%s' $(seq 1 3000) | md5sum
$T '%5.1f|' $(seq 1 300) | md5sum
POSIXLY_CORRECT=1 $T '%d\n' "'ab"
