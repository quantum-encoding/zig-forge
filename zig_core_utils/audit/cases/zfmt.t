!setup
printf 'the quick brown fox jumps over the lazy dog and then some more words to wrap around the eighty col limit ok\nshort line. Next sentence.  Two spaces.\n\n  indented para\n  more here\nout\n' > f; printf '> quoted text here\n> more quoted\nnot\n' > q; mkdir d; : > e
!end
$T f
$T -w 40 f
$T -40 f
$T -w 20 -g 15 f
$T -s -w 40 f
$T -u f
$T -c f
$T -t f
$T -p '> ' q
$T -p '>' -w 12 q
$T -w 0 f
$T -w x f
$T -w 3000 f
$T < f
$T - < f
$T nofile f
$T d
$T e
$T --bogus
$T f q
printf 'nonl' | $T
printf 'a\n\n\nb\n' | $T
printf '\ttabbed line of text\n\tmore\n' | $T | od -c
