!setup
printf '1\n2\n3\n' > a; printf 'x\ny\n' > b; printf 'p' > c; mkdir d; : > e
!end
$T a b
$T a b c
$T -d: a b
$T -d ':,' a b c
$T -s a
$T -s a b
$T -s -d, a
$T -s -d ',\n' a b
$T -d '\0' a b
$T -d '\t\\' a b c
$T -d '' a b
$T - - < a
$T - b < a
$T a
$T nofile
$T a nofile
$T d
$T e a
$T -s e
$T -z a b | od -c
$T -d '\' a b
$T --bogus
$T < a
$T a b > /dev/full
$T b a
$T a a c b
$T c a
$T -d '\n' a b
$T -d ':\n' a b c
$T -d '\0:' a b c | od -c
$T -d '\b\f\r\v\q' a a a a a a | od -c
$T -d 'ab\' a b
$T -d ' ' a b
$T -d: -d, a b
$T --delimiters=: --serial a b
$T --delim=: a b
$T -sd: a
$T -s c a
$T -s c c
$T -s d a
$T -s nofile a
$T -s - < a
$T -s - - < a
$T -s -d '\0' a
$T -s -d '\n:' a
$T -s -d ':,' a a
$T -s -z a | od -c
printf 'a\0b\0' | $T -s -z - | od -c
printf 'a\0b\0c' | $T -z - - | od -c
printf '\n\n' | $T - b
printf '\n\na' | $T -s - | od -c
printf 'a\0b\n\377\n' | $T - b | od -c
$T a - b - < b
$T a d
$T d a
$T nofile nofile2
$T ''
[utf8] $T -d 'é' a b
[utf8] $T -d 'éü' a b a
$T -d "$(printf '\303\251')" a b | od -c
seq 1 200000 | $T - - - | md5sum
seq 1 200000 | $T -s | md5sum
seq 1 200000 | $T -s -d ':,' | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)printf "x"; print ""; print "l"}' | $T - a | md5sum
yes | $T - - | head -2
yes | $T -s | head -c 10
yes | $T - - > /dev/full
$T a <&-
$T - <&-
$T a b >&-
$T $(for i in $(seq 1 300); do printf 'a '; done) | md5sum
