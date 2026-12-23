!setup
printf '1 a\n2 b\n4 d\n' > a; printf '1 x\n2 y\n2 z\n3 w\n' > b; printf 'k:1:p\nm:2:q\n' > c; printf 'k:9\nm:8\n' > e; printf '2 a\n1 b\n' > u; mkdir d; : > z
!end
$T a b
$T -a1 a b
$T -a2 a b
$T -a1 -a2 a b
$T -v1 a b
$T -v2 a b
$T -a1 -a2 -e E -o 0,1.2,2.2 a b
$T -o 1.1,2.2 a b
$T -o auto -a1 -a2 -e X a b
$T -o bogus a b
$T -t: c e
$T -t: -1 1 -2 1 c e
$T -1 2 a b
$T -j 1 a b
$T -j 0 a b
$T -t ab a b
$T -i a b
printf 'A 1\n' > p; printf 'a 2\n' > q; $T -i p q
$T --header a b
$T u b
$T --check-order u b
$T --nocheck-order u b
$T a
$T
$T a b c
$T a nofile
$T d a
$T - b < a
$T - - < a
$T z b
$T -a2 z b
$T -t '' a b
$T -z a b
$T --bogus
printf '  1   a\n' > p; $T p b
$T -a 3 a b
$T -a x a b
$T -v 0 a b
$T -1 0 a b
$T -1 x a b
$T -2 '' a b
$T -j 1 -1 2 a b
$T -j 2 -j 2 a b
$T -1 99999999999999999999 a b
$T -j1 a b
$T -j2 a b
$T -j1 1 -j2 1 a b
$T -j1 2 a b
$T -o 3.1 a b
$T -o 1 a b
$T -o 1.x a b
$T -o 0.1 a b
$T -o 1.0 a b
$T -o '' a b
$T -o 1.1, a b
$T -o '1.1 2.2' a b
$T -o '1.1	0' a b
$T -o 1.2 2.2 0 a b
$T -o 1.2 -o 2.2 a b
$T -o 1.2 2.2 a b c
$T -o 1.9,0,2.9 -e X a b
$T -o auto -a1 -a2 a b
$T -a1 -a2 -e X a b
$T -v1 -v2 a b
$T -a1 -v2 a b
$T -v1 -a2 -o 0,1.2,2.2 -e - a b
$T -e a -e a a b
$T -e a -e b a b
$T -t: -t: c e
$T '-t:' '-t;' c e
$T -t '\0' a b
$T -t '
' a b
[utf8] printf 'aé1\n' > p; printf 'aé2\n' > q; $T -t é p q
$T -t ' ' a b
printf '1  a\n' > p; printf '1  b\n' > q; $T p q; $T -t ' ' p q
printf ' 1 a \n' > p; printf '1\tb  c\n' > q; $T p q | od -c
printf 'a:\n:b\n' > p; printf 'a:x:\n:y\n' > q; $T -t: --nocheck-order p q
printf '1 a\n1 b\n2 c\n' > p; printf '1 x\n1 y\n1 z\n3 w\n' > q; $T -a1 -a2 p q
printf 'h1 h2\nb 1\na 2\n' > p; printf 'k1 k2\nb 3\n' > q; $T --header p q
printf 'h1 h2\nb 1\n' > p; printf 'k1 k2 k3\nb 3 4\n' > q; $T --header -o auto -a1 -a2 -e X p q
printf 'h1 h2\n' > p; $T --header p z
$T --header -a1 a z
$T --header -a2 z b
printf 'h a\n1 b\n' > p; printf 'k c\n1 d\n' > q; $T --header --check-order p q
printf 'B 1\na 2\n' > p; printf 'a 3\nB 4\n' > q; $T -i p q; $T p q
printf 'a 1\nc 2\nb 3\n' > p; printf 'a 1\nc 3\nb 4\n' > q; $T p q
printf 'a 1\nc 2\nb 3\n' > p; printf 'a 1\nd 3\n' > q; $T p q; $T q p
printf 'a 1\nc 2\nb 3\n' > p; $T -a1 p z
printf 'a 1\nc 2\nb 3\n' > p; $T --check-order p z
printf 'a 1\nc 2\nb 3\n' > p; $T --check-order -v1 p p
printf 'a 1\nc 2\nb 3\n' > p; $T --nocheck-order -v1 p b
printf 'a 1\nb' > p; printf 'a 2\nb 3' > q; $T p q
printf 'a 1\0b 2\0' > p; printf 'a 3\0b\n4\0' > q; $T -z p q | od -c
printf 'a\0x 1\n' > p; printf 'a\0x 2\n\377 3\n' > q; $T -a2 p q | od -c
printf '\n\n1 a\n' > p; $T -a1 -a2 p b
$T a -
$T -a1 - b < a
$T a nofile
$T nofile a
$T a d
$T -a1 a z
$T -v1 a z
$T z z
$T --ignore-case --header a b
$T a -a1 b
$T -12 a b
$T -1 1 -2 1 a b
seq 1 50000 | sort > p; seq 2 2 60000 | sort > q; $T p q | md5sum; $T -v1 p q | md5sum; $T -a2 -o 0,1.1,2.1 -e E p q | md5sum
awk 'BEGIN{for(i=0;i<300;i++)print "k",i}' > p; $T p p | md5sum
awk 'BEGIN{for(i=0;i<200000;i++)printf "x "; print ""}' > p; $T p p | md5sum
$T a b > /dev/full
$T a b >&-
yes '1 a' | head -1000 > p; $T p p | head -1
