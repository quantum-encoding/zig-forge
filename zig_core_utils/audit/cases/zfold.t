!setup
printf 'the quick brown fox jumps over the lazy dog and then some more words to wrap around the eighty col limit ok\n' > f; printf 'a\tb\tc\bd\re\n' > t; printf 'h\303\251llo w\303\266rld\n' > u; mkdir d
!end
$T f
$T -w 10 f
$T -10 f
$T -s -w 10 f
$T -b -w 10 f
$T -w 1 f
$T -w 0 f
$T -w x f
$T -w 9 t | od -c
$T -b -w 3 t | od -c
$T -w 3 u
[utf8] $T -w 3 u
$T -s -w 3 f
$T f t
$T < f
$T - < f
$T nofile f
$T d
$T --bogus
printf 'nonl' | $T -w 2 | od -c
$T f > /dev/full
printf 'aaa\n\nbbb\n' | $T -w 2
$T -5x f
$T -w -1 f
$T -w 1x f
$T -w '' f
$T -w 99999999999999999999999 f
$T -w 18446744073709551615 f
$T -3 -s f
$T -3s f
$T -s3 f
$T -w 5 -w 20 f
$T --width=20 --spaces --bytes f
printf 'ab cd ef\n' | $T -s -w 2
printf 'ab cd ef\n' | $T -s -w 3
printf 'ab\tcd ef\n' | $T -s -w 6
printf 'abcdef   ghi\n' | $T -s -w 4 | od -c
printf 'a\tb\tc' | $T -w 8 | od -c
printf 'a\tb\tc' | $T -w 7 | od -c
printf '\t\t\n' | $T -w 4 | od -c
printf 'abcdef\b\b\b\bxyz\n' | $T -w 5 | od -c
printf '\b\b\babc\n' | $T -w 2 | od -c
printf 'abc\rdefgh\rij\n' | $T -w 4 | od -c
printf 'abc\rdefgh\rij\n' | $T -b -w 4 | od -c
printf 'a\0b\377c\n' | $T -w 2 | od -c
printf 'ab\ncd\n\nefg' | $T -s -w 2 | od -c
awk 'BEGIN{for(i=0;i<300000;i++)printf "x"}' | $T | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)printf "x"}' | $T -s -w 100000 | md5sum
awk 'BEGIN{for(i=0;i<60000;i++)printf "ab c\td "}' | $T -s -w 33 | md5sum
awk 'BEGIN{for(i=0;i<60000;i++)printf "ab c\td\b "}' | $T -w 33 | md5sum
printf 'abc' > n; $T -w 2 n n
yes | tr -d '\n' | $T | head -2
yes | tr -d '\n' | head -c 1000000 | $T > /dev/full
$T <&- 2>&1 | head -1
$T f >&-
