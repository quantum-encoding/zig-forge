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
