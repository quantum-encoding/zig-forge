$T 1 + 2
$T 5 - 8
$T 3 '*' 4
$T 7 / 2
$T -7 / 2
$T -7 % 3
$T 7 % 0
$T 7 / 0
$T 1 + x
$T 0
$T ''
$T a
$T 1 '<' 2
$T 10 '<' 9
$T a '<' b
$T 10 '<' 9a
$T 1 = 1
$T 1 = 01
$T a '!=' b
$T 1 '|' 2
$T 0 '|' 2
$T '' '|' ''
$T 1 '&' 2
$T 1 '&' 0
$T '(' 1 + 2 ')' '*' 3
$T 1 + 2 '*' 3
$T abc : a.
$T abc : 'a\(.\)c'
$T abc : x
$T abc : '\(x\)'
$T match abc 'b'
$T length hello
$T length ''
$T substr hello 2 3
$T substr hello 0 3
$T substr hello 9 3
$T index hello lo
$T index hello z
$T + length
$T 9223372036854775807 + 1
$T 99999999999999999999 '*' 99999999999999999999
$T -9223372036854775808 / -1
$T
$T 1 2
$T 1 +
$T '(' 1
$T ')' 
$T 1 '(' 2
$T --bogus
$T -- 5
$T foo : '\(.*\)o'
$T a.c : 'a\.c'
$T aaa : 'a\{2\}'
$T abc : '^abc$'
$T 1 '>=' 1
$T 0 '&' 1 / 0
$T 1 '|' 1 / 0
[utf8] $T length "$(printf 'h\303\251')"
$T 2 - 1 - 1
$T 00
$T -0
# Large numbers, precedence, laziness.
$T 123456789012345678901234567890 / 987654321
$T 123456789012345678901234567890 % -987654321
$T -5 / 2 '*' 2 + -5 % 2
$T 1 - 2 '*' 3 + 4
$T 10 - 2 - 3
$T 2 '*' '(' 3 + 4 ')' - 1
$T 1 '<' 2 '<' 3
$T 3 '>' 2 '>' 1
$T 1 '==' 1
$T 1 '|' 0 '&' 0
$T 0 '|' 0 '|' 5
$T 0 '&' x + 1
$T 1 '|' x + 1
$T 1 '&' x + 1
$T '' '|' 0
$T 00 '|' ''
$T -00
$T -
$T --
$T -- -- 
$T - '|' 3
$T 007 + 1
$T +5 + 1
$T ' 5' + 1
$T 5a = 5
$T 05 = 5
$T -0 = 0
$T a '<=' a
$T b '>' abc
$T 9999999999999999999999 '>' 1
# Strings.
$T abc : '\(a\)\(b\)'
$T abc : '\(b\)'
$T abc : 'b'
$T abc : '.*'
$T abc : 'ab\|abc'
$T aXbXc : '.*X'
$T abab : '\(ab\)\1'
$T abab : '\(.\).\1'
$T 'a
b' : '.*'
$T abc : '*'
$T '*a' : '*a'
$T abc : ''
$T '' : ''
$T '' : '\(\)'
$T abc : '['
$T abc : '\(a'
$T abc : 'a\)'
$T abc : 'a\'
$T abc : 'a\{1'
$T abc : '[[:foo:]]'
$T + match : m
$T match + length '\(l.\)'
$T length + index
$T length length ab
$T length 5 + 1
$T index abc ''
$T index '' a
$T index hello xo
$T substr abc 2
$T substr abc 0 1
$T substr abc -1 5
$T substr abc 1 -1
$T substr abc a 1
$T substr abc 1 b
$T substr abc 2 99999999999999999999999
$T substr abc 99999999999999999999999 1
$T substr abc 3 1 : c
$T match a
$T length
$T substr
$T index a
$T +
$T 1 + '(' 2
$T '(' 1 2 ')'
$T '(' ')'
$T '('
$T 1 ')' 2
$T a b
$T 1 '*'
$T a + 1
$T 1.5 + 1
$T 1 / 0
$T 1 % 0
$T 0 / 5
$T --help x
$T -x
$T x --help
$T 1 '&' 0 '|' 7
[utf8] $T length 'añb€'
[utf8] $T index 'añb€' '€'
[utf8] $T substr 'añb€c' 2 3
[utf8] $T 'añb' : 'a.'
[utf8] $T 'añb' : 'a\(.\)'
$T length 'añb'
$T "$(seq 1 3000 | tr -d '\n')" + 1 | md5sum
$T 1 + 1 > /dev/full
