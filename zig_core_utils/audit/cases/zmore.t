!ref more
!setup
seq 1 60 > f; seq 101 112 > g; printf 'x' > n; mkdir d; : > e
printf 'a\n\n\n\nb\n\n\nc\n' > s; printf 'one\n\ftwo\nthree\n\ffour\n' > ff
printf '_\bu_\bn b\bbo\boX\tT\n' > u; printf '\0\1\2bin' > bin
python3 -c 'print("x" * 100 + "\n" + "y" * 40 + "\nz\n" * 8)' > w
printf '\r\nhey\r\n\033[31mred\033[0m \001 \377 \303\251\n' > c
for i in $(seq 1 30); do printf '中文字%s\n' $i; done > wide
!end
# Not on a terminal everything is copied.
$T f
$T f g
$T < f
cat f | $T
cat f | $T g
$T n
$T e
$T bin c
$T /bin/ls
$T d
$T d g
$T +5 f
$T +/2. f
$T -s s
$T -n 5 f
$T -n x f
$T -5 -d -c g
$T --bogus
$T -x f
$T nofile
$T f nofile
MORE=-s $T s
seq 1 200000 | $T | tail -n 2
$T <&-
$T f >&-
$T f > /dev/full
# On a terminal: rows, columns, keys. A search that finds nothing is not compared:
# the reference shows the next lines without a prompt.
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 'dd3 5\rdf2f' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 'sbb3b' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '3sz4z z' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '^L  ..' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T s
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T -s s
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '    ' $T ff
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '  ' $T -l ff
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T u
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 5 41 '  ' $T w
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 5 40 '  ' $T -f w
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T -c f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '\r ' $T -c f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T -p f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '\r^L' $T -p f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T c
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '3 \r \r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '3\r\r 2d d' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '   bb^b2b' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ':n:n:p:p3:p:n' $T f g s
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '    :pq' $T g s f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '=:f3=' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '!echo hi\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ':!echo hi; false\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '!\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '/\r/9\r/\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '3f3s99s' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '99f' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '99b' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '/6.\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '^d^f^b' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '^c' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 "' " $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '.' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 'Q' $T f g
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T /bin/ls
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T d
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T +5 f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T +/2. f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T -n 3 f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T -3 f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T +99 f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T +5 f g
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T -e g
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T g
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 2 40 ' ' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 4 40 ' ' $T f g
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 3 40 ' ' $T f g
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '  \r\r' $T g f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '  3 ' $T g f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '  s' $T g f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '  =:f/9\r' $T g f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ':n:n:n' $T g f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '5:n' $T g f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ':n' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ':p' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '/1\+\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 'n' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T -20 f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '/2\r/x^u5\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '2/3\r' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '0 ' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '0d' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 "/3\\r':f" $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 " /3\\r'" $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '3 .' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '3s.' $T f
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 '' $T -n 3 g s
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 6 30 '  b ' $T wide
[utf8] SHELL=/bin/sh python3 $AUDIT/screen.py 8 40 ' ' $T -n 20 f g
[utf8] python3 $AUDIT/screen.py 8 40 '  ' bash -c "cat f | $T"
[utf8] python3 $AUDIT/screen.py 8 40 ' ' bash -c "$T < f"
[utf8] python3 $AUDIT/screen.py 8 40 'f=' bash -c "cat f | $T"
[utf8] python3 $AUDIT/screen.py 8 40 '' bash -c "$T g | cat"
[utf8] python3 $AUDIT/screen.py 8 40 '' bash -c "MORE='-n 3' $T f"
[utf8] python3 $AUDIT/screen.py 8 60 '' $T
