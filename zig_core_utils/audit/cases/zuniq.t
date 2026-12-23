!setup
printf 'a\na\nb\nB\nc\nc\nc\na\n' > f; printf '1 x\n2 x\n3 y\n' > g; mkdir d; : > e; printf 'a\na' > n
!end
$T f
$T -c f
$T -d f
$T -u f
$T -D f
$T -i f
$T -ci f
$T --all-repeated=prepend f
$T --all-repeated=separate f
$T --all-repeated=bogus f
$T --group f
$T --group=prepend f
$T --group=append f
$T --group=both f
$T --group -c f
$T -f 1 g
$T -s 2 g
$T -w 1 f
$T -w 0 f
$T -f x g
$T -du f
$T -cD f
$T f out
$T f nodir/x
$T f g h
$T < f
$T - < f
$T n
$T -c n
$T e
$T nofile
$T d
$T -z f | od -c
$T --bogus
$T -1 g
$T +1 g
seq 1 300000 | $T | md5sum
$T f > /dev/full
printf 'a\0b\na\0c\n' | $T | od -c
awk 'BEGIN{for(j=0;j<2;j++){for(i=0;i<100000;i++)printf "x";print ""}}' | $T | wc
# comparison
$T -f 1 -s 1 g
$T -f 99 g
$T -s 99 g
$T -c -f 99999999999999999999999 g
$T -c -s 99999999999999999999999 g
$T -w 99999999999999999999999 f
$T -w 1 -s 1 -c f
$T -c -w 0 f
$T -f1x g
$T -s x g
$T -w x g
$T -f -1 g
$T -f +1 g
$T -f ' 1' g
$T -f '' g
$T --skip-fields=1 --skip-chars=0 --check-chars=2 g
printf ' a b\n  a b\n\ta b\nx  a b\n' | $T -f 1
printf 'a\t b\na b\n' | $T -f 1 -c
printf 'a b\0a c\0a\nb\0c\nb\0' | $T -z -w1 | od -c
printf 'a b\0a\nb\0c\nb\0' | $T -z -f1 | od -c
printf 'straSSe\nSTRASSE\n\303\251\n\303\211\n' | $T -i | od -c
[utf8] printf '\303\251\n\303\211\n\303\251a\n\303\250a\n' | $T -ic | od -c
[utf8] printf '\303\251a\n\303\250a\n' | $T -s1 -c | od -c
# groups
$T -D f
$T -D -i f
$T --all-repeated f
$T --all-repeated=none f
$T --all-repeated=sep f
$T --all-repeated=prepend -i f
$T --all-repeated= f
$T -Du f
$T -dD f
$T -cd f
$T -cu f
$T -cdu f
$T -u g
$T --group=sep f
$T --group=bogus f
$T --group= f
$T --group -d f
$T --group -u f
$T --group -D f
$T --group=both e | od -c
$T --group=append e | od -c
$T --group=append n
$T --group=prepend g
$T --group -f1 g
$T -D n
$T -u n
printf 'a\na\nb\nb\n' | $T --all-repeated=separate
printf 'x\na\na\nb\nb\ny\n' | $T --all-repeated=separate
printf 'x\na\na\nb\nb\ny\n' | $T --all-repeated=prepend
# obsolete numbers
$T -0 g
$T -1c g
$T -1 -f 0 g
$T -f 0 -1 g
$T -1 -2 g
$T -99999999999999999999999 g
# operands
$T f - 
$T f out; $T g out; cat out
$T - out < f
$T f ''
$T '' 
$T nofile out
$T f d
$T d out
chmod 000 f; $T f
echo keep > ro; chmod 444 ro; $T f ro; cat ro
ln -s nowhere/x l; $T f l
umask 077; $T f out
# data
printf '\n\n\na' | $T -c
printf '' | $T -c
printf '\0\0\n\0\0\n\377\n' | $T -c | od -c
awk 'BEGIN{for(i=0;i<70000;i++)printf "x\n"}' | $T -c
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<200000;i++)printf "x";print j==2}}' | $T -c | md5sum
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<200000;i++)printf "x";print j==2}}' | $T -D | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)print int(i/3)}' | $T -c | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)print int(i/3)}' | $T -c -s2 | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)print int(i/3)}' | $T -D --all-repeated=separate | md5sum
seq 1 10000000 | $T | head -2
seq 1 10000000 | $T -c > /dev/full
seq 1 10000000 | $T /dev/stdin /dev/full
$T f >&-
$T <&-
$T < d
[utf8] printf 'a\343\200\200b\nx\343\200\200b\n' | $T -f1 -c | od -c
[utf8] printf '\303\251\303\251a\n\303\251\303\251b\n' | $T -w2 -c | od -c
[utf8] printf '\303\251\303\251a\n\303\251\303\250b\n' | $T -w2 -c | od -c
[utf8] printf '\377\303a\n\377\304a\n' | $T -s2 -c | od -c
$T g +2
$T -- +2 g
$T +2x g
$T f out >&-; cat out
# standard streams closed: nothing meant for one may land in a file
printf 'a\na\n' > in1; $T in1 out1 <&-; cat out1
printf 'a\na\n' > in1; $T in1 out1 >&-; cat out1
printf 'a\na\n' > in1; $T in1 out1 2>&-; cat out1
printf 'a\na\n' > in1; $T in1 out1 <&- >&- 2>&-; cat out1
