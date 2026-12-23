!setup
printf 'hello world\nfoo\n' > f; printf 'no nl' > g; : > e; mkdir d; printf 'h\303\251llo \344\270\255\n\377\376 x\n' > u; printf 'a\tb\r\fc\vd \n' > w
!end
$T f
$T -l f
$T -w f
$T -c f
$T -m f
$T -L f
$T f g e
$T < f
cat f | $T
$T - < f
$T f - < g
$T -lw f
$T -cl f
$T u
$T -m u
$T -L u
[utf8] $T -m u
[utf8] $T -L u
[utf8] $T -mlwcL u
[utf8] printf 'a\302\240b \342\200\203c\n' | $T -w
$T w
$T -L w
$T nofile
$T nofile f
$T d
$T d f
$T --total=always f
$T --total=never f g
$T --total=only f g
$T --total=bogus f
printf 'f\0g\0' | $T --files0-from=-
printf 'f\0g\0' > l; $T --files0-from=l
printf 'f\0\0g' | $T --files0-from=-
$T --files0-from=l f
$T --bogus
seq 1 300000 | $T
truncate -s 3G big; $T -c big
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' | $T
$T /proc/version | wc -l
$T -c /proc/version | wc -l
(head -c 3 > /dev/null; $T -c) < f
$T f > /dev/full
seq 1 2000000 > big; $T big
# columns
$T -c f g
$T -c g
$T -m g e
$T -lwmcL f g
$T -L f g e
$T -c -c f
$T --bytes --chars --lines --words --max-line-length f
$T --max f
$T - f < g
$T - - < g
$T g < f
$T - < f nofile
$T e
$T -c e e
seq 1 20000 > b; $T b
seq 1 20000 > b; $T b f
seq 1 20000 > b; $T f - < b
seq 1 20000 > b; $T d b
$T d d
$T d nofile
$T -c d
$T 'a b'
printf 'x\n' > "$(printf 'n\nl')"; $T n*
printf 'x\n' > "a b"; $T a*
# total
$T --total=auto f
$T --total=auto f g
$T --total=always f g
$T --total=always e
$T --total=always < f
$T --total=never f
$T --total=only f
$T --total=only f nofile
$T --total=o f
$T --total=a f
$T --total= f
$T --total f
# file lists
printf 'f\0nofile\0g\0' | $T --files0-from=-
printf 'f' | $T --files0-from=-
printf 'f\0-\0' | $T --files0-from=-
printf 'f\0-\0' > l; $T --files0-from=l < g
printf '' | $T --files0-from=-
printf '\0' | $T --files0-from=-
printf 'f\0\0\0g\0' > l; $T --files0-from=l
$T --files0-from=nofile
$T --files0-from=d
$T --files0-from=l
printf 'f\0f\0' > l; $T --files0-from=l --files0-from=nofile
printf 'f\0' | $T -c --files0-from=-
printf 'f\0' > l; $T --files0-from=l
printf 'd\0f\0' > l; $T --files0-from=l
# counting
printf 'a  b\n\n c' | $T
printf ' ' | $T
printf '\n' | $T -L
printf 'ab\tc\n\t\td' | $T -L
printf 'abcdefgh\ti\b\bj' | $T -L
printf 'ab\rcde\ff\n' | $T -L
printf 'a\vb\v\n' | $T -wL
printf '\001\002 \003' | $T -wL
printf '\177\200\377 x\n' | $T -wmL
printf 'a\0b c\0 d\n' | $T
[utf8] printf 'a\0b c\0 d\n' | $T -lwmcL
[utf8] printf '\377' | $T -wmcL
[utf8] printf '\303' | $T -wmcL
[utf8] printf '\303\303\251 \342\202 x\n' | $T -wmcL
[utf8] printf '\355\240\200\n' | $T -wmcL
[utf8] printf '\360\237\230\200\n' | $T -wmcL
[utf8] printf 'e\314\201\n' | $T -wmcL
[utf8] printf 'a\302\240b a\342\200\207b a\342\200\257b a\342\201\240b' | $T -wmcL
[utf8] POSIXLY_CORRECT=1 $T u
[utf8] printf 'a\302\240b' | POSIXLY_CORRECT=1 $T -w
[utf8] printf '\343\200\200a\343\200\200\343\200\200b\342\200\250c' | $T -wmL
[utf8] printf 'a\302\205b\314\201\t\344\270\255\n' | $T -wmL
[utf8] awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' | $T -lwmcL
[utf8] awk 'BEGIN{for(i=0;i<100000;i++)printf "x\303\251 \344\270\255"}' | $T -lwmcL
[utf8] awk 'BEGIN{printf "x";for(i=0;i<100000;i++)printf "\303\251\344\270\255"}' | $T -lwmcL
awk 'BEGIN{for(i=0;i<100000;i++)printf "abc de\tf"}' | $T -lwmcL
head -c 1000000 /dev/zero | $T -lwmcL
seq 1 100000 | tr '\n' ' ' | $T -lwmcL
seq 1 100000 | tr 0-3 ' \t\n\r' | $T -lwmcL
# where counting starts and what is left
(read x; $T -c) < f
(read x; $T) < f
seq 1 20000 > b; (head -c 50000 > /dev/null; $T -c; $T -c) < b
printf '%s' "$(printf 'x%.0s' $(seq 1 8192))" > b; $T -c b
$T -c < d
$T <&-
$T - <&-
$T -c <&-
$T f >&-
yes | head -c 3000000 | $T -c
$T -c /dev/null
$T -l /proc/self/status | wc -l
$T -c /proc/self/maps | awk '{print ($1 > 100)}'
$T -c /sys/kernel/mm/transparent_hugepage/enabled
printf 'a\240b' | POSIXLY_CORRECT=1 $T
