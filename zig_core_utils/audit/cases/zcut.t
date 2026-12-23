!setup
printf 'a:b:c:d\n1:2:3\nnodelim\n\n:x\n' > f; printf 'a\tb\tc\n' > t; printf 'h\303\251llo\n' > u; mkdir d
!end
$T -d: -f1 f
$T -d: -f2,3 f
$T -d: -f3,1 f
$T -d: -f2- f
$T -d: -f-2 f
$T -d: -f1-2,2-3 f
$T -d: -f99 f
$T -d: -s -f1 f
$T -d: -s -f2 f
$T -d: --complement -f2 f
$T -d: -f1,3 --output-delimiter=XY f
$T -c1-3 f
$T -c2,4- f
$T -b1 f
$T -b1-2,4 --output-delimiter=_ f
$T -c1-2 u
[utf8] $T -c1-2 u
$T -f2 t
$T -f1 f
$T -f0 f
$T -f 3-1 f
$T -f x f
$T -f '' f
$T -f - f
$T f
$T -b1 -c1 f
$T -b1 -f1 f
$T -d ab -f1 f
$T -d '' -f1 f
$T -d: -c1 f
$T -s -c1 f
$T -z -f1 -d: f | od -c | head -3
$T -d: -f1 f - < f
$T -f1 nofile
$T -f1 d
$T --bogus
$T -d '
' -f2 f
$T -n -b1 f
$T -d: -f1 --only-delimited f
printf 'a:b' | $T -d: -f2
printf 'a b' | $T -d' ' -f2 | od -c
awk 'BEGIN{for(i=0;i<100000;i++)printf "x:";print ""}' | $T -d: -f 90000- | wc -c
$T -f 99999999999999999999 f
$T -d: -f2,4-,3 f
$T --fields=1 --delimiter=: f
$T -d: -f1 f > /dev/full
seq 1 1000000 | $T -c1 | head -1
# lists
$T -d: -f1,1 f
$T -d: -f '1 3' f
$T -d: -f '1	3' f
$T -d: -f ',' f
$T -d: -f '1,' f
$T -d: -f ',1' f
$T -d: -f '1--2' f
$T -d: -f '1-2-3' f
$T -d: -f '0-2' f
$T -d: -f '-0' f
$T -d: -f '1-0' f
$T -d: -f '2-' --complement f
$T -d: -f '1-' --complement f
$T -d: -f '-1,3-' --complement f
$T -d: -f '1,+2' f
$T -d: -f 18446744073709551615 f
$T -d: -f 18446744073709551614- f
$T -d: -f 1,99999999999999999999x f
$T -b 0 f
$T -b '' f
$T -b 3-1 f
$T -b - f
$T -b 1x f
$T -b 99999999999999999999 f
$T -b 1--2 f
$T -c 1 -f 1 f
$T -f 1 -f 2 f
# output delimiters
$T -b1,2,4-5 --output-delimiter=: f
$T -b1-3,2-4,6 --output-delimiter=: f
$T -b2 --complement --output-delimiter=: f
$T -b1,2 --output-delimiter= f | od -c
$T -d: -f1,2 --output-delimiter= f | od -c
$T -d: -f1,2 --output-delimiter='\t' f
$T -d: -f1- --output-delimiter=, f
$T -d: -f1 --output-d=, f
$T -d: -f1,99 --output-delimiter=, f
# delimiters
printf 'a\0b\0c\n' | $T -d '' -f2 | od -c
printf 'a\377b\n' | $T -d "$(printf '\377')" -f2
$T -d "$(printf '\303\251')" -f1 u
[utf8] $T -d "$(printf '\303\251')" -f1 u
printf 'a::b\n' | $T -d: -f2,3
printf ':a:\n' | $T -d: -f1,3
printf ':\n:\n' | $T -d: -f1
printf ':\n:\n' | $T -s -d: -f2
printf '\n\n' | $T -d: -f2
printf '\n\n' | $T -s -d: -f1
# newline as the delimiter
printf 'a\nb\nc\n' | $T -d '
' -f1
printf 'a\nb\nc\n' | $T -d '
' -f1,3
printf 'a\nb\nc' | $T -d '
' -f2-
printf 'a\n' | $T -d '
' -f2
printf 'a' | $T -d '
' -f2
printf 'a\n' | $T -d '
' -f1
printf 'a\n' | $T -s -d '
' -f1
printf 'a' | $T -s -d '
' -f1
printf 'a\n' | $T -s -d '
' -f2
printf '\n\n' | $T -d '
' -f1,2 --output-delimiter=:
printf 'a\nb\nc\n' | $T -d '
' -f2 --complement --output-delimiter=:
printf 'a\0b\0c\0' | $T -z -d '' -f2,3 | od -c
printf 'a\nb:c\0d:e' | $T -z -d: -f2 | od -c
printf 'a:b\0' | $T -z -d: -f1 | od -c
# no final newline, empty, binary
printf '' | $T -f1
printf 'a:' | $T -d: -f2
printf 'a:' | $T -d: -f1
printf 'a:b\nc' | $T -d: -f1
printf 'a:b\nc' | $T -s -d: -f1
printf 'abc\nd' | $T -b2
printf 'abc\nd' | $T -b2-
printf '\377\376:\200\n\0:\1\n' | $T -d: -f2 | od -c
printf '\377\376:\200\n' | $T -c2 | od -c
# long lines and fields that cross any buffer
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<300000;i++)printf "%d:",i;print ""}}' | $T -d: -f 1,3,100000-100005,299999- | md5sum
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<300000;i++)printf "x";print ":end"}}' | $T -d: -f 2
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<300000;i++)printf "x";print ":end"}}' | $T -d: -f 1 | md5sum
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<300000;i++)printf "x";print ""}}' | $T -s -d: -f 1
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<300000;i++)printf "x";print ""}}' | $T -d: -f 2 | md5sum
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<300000;i++)printf "%d",i%10;print ""}}' | $T -b 1,131070-131080,200000- --output-delimiter=: | md5sum
seq 1 300000 | $T -b 2-3,5 --output-delimiter=: | md5sum
seq 1 300000 | $T -d5 -f 2 | md5sum
seq 1 300000 | $T -d5 -f 1,3- --output-delimiter=xyz | md5sum
seq 1 300000 | $T -s -d5 -f 2 --complement | md5sum
yes a:b | tr -d '\n' | $T -d: -f2- | head -c 1
yes a:b | tr -d '\n' | $T -c5- | head -c 1
yes a:b | $T -d: -f1 > /dev/full
# files
$T -d: -f1 nofile f d f
$T -d: -f1 '' f
$T -d: -f1 'a b' f
$T -d: -f1 - - < f
[nostderr] $T -d: -f1 <&-
$T -d: -f1 f >&-
