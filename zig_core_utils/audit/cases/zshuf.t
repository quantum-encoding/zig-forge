!setup
seq 1 50 > f; : > e; mkdir d; printf 'a\nb' > n
!end
$T f | sort -n | md5sum
$T -n 5 f | wc -l
$T -n 0 f
$T -n 5 f | sort | uniq -d
$T -i 1-10 | sort -n
$T -i 5-5
$T -i 10-1
$T -i x
$T -i 1-5 f
$T -e a b c | sort
$T -e
$T -r -n 5 -e a
$T -r -n 7 f | wc -l
$T -r -i 1-3 -n 1000 | sort -u
$T -o out f; sort -n out | md5sum; rm out
$T -o f f; sort -n f | md5sum; rm f
$T e
$T -r e
$T < f | wc -l
$T nofile
$T d
$T f f
$T n | sort
$T -z -e a b | od -c | wc -l
$T --random-source=/dev/zero f
$T --random-source=nofile f
$T -n x f
$T --bogus
test "$($T f)" != "$($T f)"
$T -i 1-1000000000 -n 2 | wc -l
$T f > /dev/full
$T --random-source=/dev/zero -n 5 f
$T --random-source=f f
$T --random-source=f -n 7 f
$T --random-source=f -i 1-40 -n 9
$T --random-source=f -i 1-1000000 -n 9
$T --random-source=f -i 0-255 -n 9
$T --random-source=f -i 0-256 -n 9
$T --random-source=f -e a b c d e f g
$T --random-source=f -r -n 20 -e a b c
$T --random-source=f -r -n 9 -i 5-1000
$T --random-source=f < f
cat f | $T --random-source=f -n 3
cat f | $T --random-source=f -n 60
seq 1 3000 > r; seq 1 500 | $T --random-source=r -n 20
seq 1 3000 > r; seq 1 500 | $T --random-source=r -n 20 -z | od -c
seq 1 200000 > r; seq 1 20000 | $T --random-source=r | md5sum
$T --random-source=f -r f | wc -l
$T --random-source=/dev/null f
$T --random-source=d f
$T --random-source=f --random-source=f f
$T --random-source=f --random-source=g f
$T -i 1
$T -i 3-2
$T -i 3-1
$T -i 1-x
$T -i -1
$T -i 0-18446744073709551615 -n 0
$T -i 1-18446744073709551616
$T --random-source=f -i 18446744073709551614-18446744073709551615
$T -i 1-2 -i 1-2
$T -i 1-2 -e a
$T -n -1 f
$T -n 99999999999999999999 e
$T -n 3 -n 0 f
$T -n 0 nofile
$T -n 0 -o out f; ls
$T -r -n 0 f
$T -r -n 3 e
$T -r -n 3 -e
$T -r -n 3 -i 3-2
$T -o a -o b f
$T -o a -o a e; ls
$T -o nodir/a f
$T -o d f
$T --echo --head-count=1 --zero-terminated a | od -c
$T --input-range=7-7 --repeat -n 3
$T -e a -n 1
$T -e 'a b' ''  | sort
printf 'a\0b\n\0' | $T -z -n 9 | tr '\0' '|' | wc -c
printf 'a' | $T
printf '\n\n\n' | $T
awk 'BEGIN{for(j=0;j<3;j++){for(i=0;i<200000;i++)printf "x"; print ""}}' | $T | md5sum
seq 1 300000 | $T | sort -n | md5sum
seq 1 300000 | $T -n 100000 | sort -u | wc -l
$T -r -i 0-9 | head -c 100000 | tr -d '0-9\n' | wc -c
$T -r -i 0-9 | head -c 1000000 | sort | uniq -c | awk '{exit !($1>45000&&$1<55000)}'
yes | head -c 1000000 | $T > /dev/full
$T -r -e a > /dev/full
$T <&-
$T f >&-
$T -o out e >&-; cat out
# standard streams closed: nothing meant for one may land in a file
printf 'a\n' > in1; $T in1 -o out1 <&-; cat out1
printf 'a\n' > in1; $T in1 -o out1 >&-; cat out1
printf 'a\n' > in1; $T in1 -o out1 2>&-; cat out1
printf 'a\n' > in1; $T in1 -o out1 <&- >&- 2>&-; cat out1
