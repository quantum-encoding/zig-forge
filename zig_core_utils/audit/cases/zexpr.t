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
