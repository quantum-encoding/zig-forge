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
$T -w 0 f
$T -w 1 f
$T -w 2500 f
$T -w 2501 f
$T -w -1 f
$T -w 1x f
$T -w '' f
$T -g 10 f
$T -g 30 -w 20 f
$T -g 0 -w 20 f
$T -w 40 -g 40 f
$T -w 40 -g 38 f
$T -0 f
$T -30 -w 50 f
$T -w 50 -30 f
$T -s -30 f
$T -30x f
$T -30 -s f
$T --width=30 --split-only f
$T --goal=30 f
$T --uniform-spacing -w 30 f
$T --crown-margin -w 30 f
$T --tagged-paragraph -w 30 f
$T -c -t -w 30 f
printf 'a b  c. d.  e? f! g:  h\n' | $T -u | cat -A
printf 'a.\nb. c\n(d) "e."  f\n' | $T | cat -A
printf 'a.\nb. c\n(d) "e."  f\n' | $T -u | cat -A
printf 'a   b\tc\t\td\n' | $T | cat -A
printf 'word\n    indented second\n    third\nfourth\n' | $T | cat -A
printf 'word\n    indented second\n    third\nfourth\n' | $T -c | cat -A
printf 'word\n    indented second\n    third\nfourth\n' | $T -t | cat -A
printf 'one\n\ntwo words here and more\n  hanging part\n\nthree\n' | $T -t -w 12 | cat -A
printf 'one line only of some words that wrap\n\nsecond line only of some words that wrap\n' | $T -t -w 20
printf 'one line only of some words that wrap\n\nsecond line only of some words that wrap\n' | $T -c -w 20
printf '  one line only of words that wrap\n' | $T -t -w 20
printf '\t\tone two three four five six seven\n' | $T -w 30 | cat -A
printf '        one two three four five six seven\n' | $T -w 30 | cat -A
printf '\ta b\n        c d\n' | $T | cat -A
printf '\n\n\na\n \n\t\nb\n\n\n' | $T | cat -A
printf '   ' | $T | cat -A
printf '\n' | $T | cat -A
printf 'a ' | $T | cat -A
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa b c d\n' | $T -w 10
printf 'b c d aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa e f\n' | $T -w 10
printf 'a\0b c\n\377\376 d\n' | $T | od -c
printf 'a\rb\fc\vd e\n' | $T -w 5 | od -c
printf 'h\303\251llo w\303\266rld and more w\303\266rds\n' | $T -w 12
[utf8] printf 'h\303\251llo w\303\266rld and more w\303\266rds a\302\240b\n' | $T -w 12
# prefixes
$T -p '>' q
$T -p '> ' -w 12 q
$T -p '  > ' q
$T -p 'x' q
$T -p '' -w 30 f
printf '# a comment that is long enough to wrap\n#  more of it\ncode stays the same even if long\n  # indented comment one\n  # two\n' | $T -p '#' -w 24 | cat -A
printf '# a comment that is long enough to wrap\n#  more of it\ncode stays the same even if long\n  # indented comment one\n  # two\n' | $T -p '# ' -w 24 | cat -A
printf '  # a b c\n # d e f\n#\n#\n# g\n' | $T -p ' #' -w 24 | cat -A
printf '> a\n>\n> b\n>> c\n> > d\n>' | $T -p '>' | cat -A
printf '\t> a b c d e f g\n\t> h i j\n' | $T -p '>' -w 20 | cat -A
printf 'ab\nabc d\nab c\n' | $T -p 'abc' | cat -A
printf '#\n# x' | $T -p '#' | cat -A
printf '//  a b\n//    c d e f g h i j k\n' | $T -t -p '//' -w 16 | cat -A
# large
seq 1 3000 | $T | md5sum
seq 1 3000 | tr '\n' ' ' | $T | md5sum
seq 1 3000 | $T -s | md5sum
seq 1 3000 | tr '\n' ' ' | $T -w 30 -g 20 | md5sum
awk 'BEGIN{for(i=0;i<4000;i++)printf "%s%s", substr("abcdefghijklmnop",1,i*7%16+1), i%9?" ":". "; print ""}' | $T | md5sum
awk 'BEGIN{for(i=0;i<4000;i++)printf "%s%s", substr("abcdefghijklmnop",1,i*7%16+1), i%9?" ":".\n"; print ""}' | $T -w 60 | md5sum
awk 'BEGIN{for(i=0;i<4000;i++)printf "%s%s", substr("(bcdefghijklm,op",1+i%3,i*7%16+1), i%19?" ":"\n"; print ""}' | $T -u -w 50 | md5sum
awk 'BEGIN{for(i=0;i<4000;i++)printf "%s%s", substr("(bcdefghijklm,op",1+i%3,i*7%16+1), i%19?" ":"\n   "; print ""}' | $T -t -w 50 | md5sum
awk 'BEGIN{for(i=0;i<20000;i++)printf "x"; print " y z"}' | $T | md5sum
awk 'BEGIN{for(i=0;i<20000;i++)printf "x"; print " y z"}' | $T -p x | md5sum
awk 'BEGIN{for(i=0;i<990;i++)printf "ab "; print ""}' | $T -w 2500 | md5sum
yes 'some words' | $T | head -2
yes 'some words' | head -c 1000000 | $T > /dev/full
$T <&-
$T f >&-
$T f nofile q
$T 'a b'
