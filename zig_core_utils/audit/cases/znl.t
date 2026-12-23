!setup
printf 'a\n\nb\n\n\nc\n' > f; printf '\\:\\:\\:\nhead\n\\:\\:\nbody\nb2\n\\:\nfoot\n' > s; mkdir d
!end
$T f
$T -b a f
$T -b n f
$T -b t f
$T -b pb f
$T -b p'^[ac]' f
$T -b x f
$T s
$T -h a -f a s
$T -p -h a s
$T -v 10 f
$T -v -5 -b a f
$T -i 5 f
$T -i -1 f
$T -n ln f
$T -n rz f
$T -n rn f
$T -n x f
$T -w 3 f
$T -w 0 f
$T -s : f
$T -s '' f
$T -l 2 -b a f
$T -d xy f
$T -d x f
$T f f
$T < f
$T - < f
$T nofile f
$T d
$T --bogus
$T -v x f
printf 'no nl' | $T
$T f > /dev/full
$T -b p f
$T -b 'p[' f
$T -b 'pb\|c' f
$T -b x -f y -n z f
$T -i x f
$T -i 0 f
$T -i '' f
$T -l 0 -b a f
$T -l 3 -b a f
$T -l x f
$T -l -1 f
$T -w x f
$T -w -1 f
$T -w 1 -b a f f f
$T -w 1000 f | md5sum
$T -v 9223372036854775807 f
$T -v 9223372036854775807 -b n f
$T -v 9223372036854775808 f
$T -v -9223372036854775808 f
$T -i 9223372036854775807 f
$T -v 999998 -b a f
$T -n rz -v -5 -b a f
$T -n ln -v -5 -b a f
$T -n rz -w 3 -v 998 -b a f
$T -s "$(printf 'a\tb')" f
$T -s '%d%s' f
$T -d '' s
$T -d x s
printf 'x:x:x:\nh\nx:x:\nb\nx:\nf\n' | $T -d x -h a -f a
printf 'abcabcabc\nh\nabcabc\nb\nabc\nf\n' | $T -d abc -h a -f a
printf 'ababab\nh\nabab\nb\nab\nf\n' | $T -d ab -h a -f a
printf '\\:\\:\\: \n\\:\\:\\:\\:\n\\:' | $T -f a
$T -v 5 -i 10 -h a -f a s s
$T -p -v 5 -h a -f a s s
$T -b t -h pe -f n s
$T --body-numbering=a --number-width=2 --number-separator=. f
$T --no-renumber --join-blank-lines=2 --body=a f
printf 'a\0b\n\377\n \n' | $T | od -c
printf '\n\n\n' | $T -b a -l 2
printf '' | $T
awk 'BEGIN{for(i=0;i<200000;i++)print i%7?i:""}' | $T | md5sum
awk 'BEGIN{for(i=0;i<200000;i++)print i%7?i:""}' | $T -b a -l 3 -n rz | md5sum
awk 'BEGIN{for(i=0;i<20000;i++)print i%7?i:""}' | $T -b 'p[13]7*$' | md5sum
yes | $T | head -2
yes | head -c 1000000 | $T > /dev/full
$T d f
$T f >&-
