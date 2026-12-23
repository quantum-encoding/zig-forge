!ref test
!setup
echo a > a; : > e; mkdir d; ln -s a sl; ln -s nowhere dang; mkfifo p; chmod 4755 a; touch -d 2001-01-01 old; ln a h
!end
$T
$T x
$T ''
$T -n x
$T -n ''
$T -z x
$T -z ''
$T -f a
$T -f d
$T -f nofile
$T -d d
$T -e a
$T -e dang
$T -L dang
$T -h sl
$T -s a
$T -s e
$T -r a
$T -w a
$T -x a
$T -x e
$T -p p
$T -S p
$T -b a
$T -c /dev/null
$T -u a
$T -g a
$T -k /tmp
$T -O a
$T -G a
$T -N a
$T -t 0
$T -t x
$T a -nt old
$T old -nt a
$T a -ot old
$T a -nt nofile
$T a -ef h
$T a -ef e
$T a = a
$T a == a
$T a != a
$T a '<' b
$T a '>' b
$T 1 -eq 1
$T 1 -eq 01
$T 1 -ne 1
$T 1 -lt 2
$T 2 -le 2
$T 2 -gt 3
$T 3 -ge 3
$T x -eq 1
$T 1 -eq x
$T ' 1' -eq 1
$T 99999999999999999999 -gt 1
$T -5 -lt 3
$T ! x
$T ! ''
$T ! a = b
$T ! ! x
$T x -a y
$T x -a ''
$T x -o ''
$T '' -o ''
$T x -a '' -o y
$T '(' x ')'
$T '(' '' ')'
$T '(' a = b ')' -o x
$T -f
$T =
$T a =
$T = a
$T a b
$T a b c
$T -z
$T !
$T '(' x
$T a -bogus b
$T -Q a
$T -l abc -eq 3
$T --help
$T -a a
$T '-n' = '-n'
$T '(' = ')'
$T -x /root/x
[root] $T -r a -a -w a
$T a '<' b -a b '<' a
$T 5 -eq +5
$T 5 -eq -5
$T -0 -eq 0
$T 007 -eq 7
$T '5 ' -eq 5
$T 5x -eq 5
$T '' -eq 0
$T +-5 -eq 5
$T - -eq 5
$T -l abc -gt 2 -a x
$T 3 -eq -l abc
$T -l ab = ab
$T a -nt -l b
$T '(' a -a b ')'
$T '(' '(' a ')' ')'
$T '(' a ')' b
$T '(' ')'
$T '(' a b c d ')'
$T ! '(' a ')'
$T ! a -a b
$T a -a
$T a -o -a b
$T -a -a -a
$T -o -o -o
$T '!' = '!'
$T '(' -f a ')'
$T -e a -a -d d -a ! -d a
$T -e ''
$T a -ef ./a
$T nofile -ef nofile
$T nofile -nt a
$T nofile -ot a
$T -h dang
$T -r e -a -w e -a ! -x e
$T -t 99
$T -t 1
$T -t 99999999999999
$T a b -o c
$T --version
$T x '>' y '>' z
$T -v a
$T -S d -o -b d -o -c d
