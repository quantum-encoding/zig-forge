!setup
seq 1 30 > f; printf 'x\ny' > g; : > e; mkdir d; printf 'a\0b\0c\0' > z
!end
$T f
$T -n 3 f
$T -n3 f
$T -3 f
$T -n -5 f
$T -n -0 f
$T -n 0 f
$T -n +3 f
$T -c 5 f
$T -c -5 f
$T -c 1K f
$T -c 1kB f
$T -c 0 f
$T -n 2 f g
$T -q -n 2 f g
$T -v -n 2 f
$T -n -1 g
$T -c -1 g
cat f | $T -n -5
cat f | $T -c -5
$T -n 2 - < f
$T -n 2 f - g < f
$T nofile
$T nofile f
$T d
$T d f
$T e f
$T -n x f
$T -c x f
$T -n 99999999999999999999 f
$T --lines=2 f
$T --bytes=2 f
$T --bogus
$T -5q f g
$T -5c f
$T -n 2 -z f
printf 'a\0b\0c\0' | $T -z -n 2 | od -c
seq 1 1000000 | $T -n 1
seq 1 100000 | $T -n -99990
yes | $T -c 1000000 | md5sum
$T -n 2 f > /dev/full
(read l; $T -n 2; echo --; cat | $T -1) < f
($T -n 2 >/dev/null; cat) < f | head -2
$T -n 1b f
$T -n 1K f | tail -1
# numbers
$T -n ' 3' f
$T -n 010 f
$T -n -+3 f
$T -n --3 f
$T -n -x f
$T -n 1g f
$T -n 1m f
$T -n 1kb f
$T -n K f
$T -n '' f
$T -n 1bB f
$T -n 0x3 f
$T -n -99999999999999999999 f
$T -c -99999999999999999999 f
$T -c 99999Y f
$T -c 1b f
$T -c 1KiB f
$T -c -1K f
$T -c -0 f
$T -3 -n 2 f
$T -n 2 -3 f
$T -5x f
$T -5cl f
$T -2cb f
$T -1k f
$T -1b f
$T -2v f
$T -3vq f
$T -2z z
$T -5c3 f
$T -5 -c 3 f
$T -c 3 -n 5 f
$T -n
$T --lines
$T --line=2 f
$T --silent -n 1 f g
$T --quiet --verbose -n 1 f g
$T -v -q -n 1 f g
$T f -n 1 g
# lines and bytes held back
$T -n -29 f
$T -n -30 f
$T -n -31 f
$T -n -1 e
$T -c -1 e
$T -n -2 g
$T -c -3 g
$T -c -4 g
printf 'a\n\nb' | $T -n -1
printf 'a\n\nb' | $T -n -2 | od -c
printf 'a\0b\0c' | $T -z -n -1 | od -c
seq 1 100000 | $T -n -1 | md5sum
seq 1 100000 | $T -n -50000 | md5sum
seq 1 100000 > big; $T -n -50000 big | md5sum
seq 1 100000 > big; $T -c -50000 big | md5sum
seq 1 100000 | $T -c -50000 | md5sum
seq 1 100000 | $T -c -588895
seq 1 100000 | $T -c -588894
seq 1 100000 | $T -c -588890
awk 'BEGIN{for(i=0;i<300000;i++)printf "x"; print ""; print "l"}' | $T -n -1 | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)printf "x"; print ""; print "l"}' | $T -n 1 | wc -c
awk 'BEGIN{print "l";for(i=0;i<65471;i++)printf "x"}' | $T -n -1
awk 'BEGIN{for(i=0;i<65471;i++)printf "x";print "";printf "z"}' | $T -n -1 | md5sum
yes | $T -n 100000 | md5sum
yes | $T -n -100 | $T -n 3
yes | $T -c -100 | $T -c 3
# where reading stops
seq 1 100000 > big; ($T -n 1; $T -n 1) < big
seq 1 100000 > big; ($T -n 60000 > /dev/null; $T -n 2) < big
seq 1 100000 > big; ($T -c 7; $T -c 7) < big
seq 1 100000 > big; ($T -n -99998; cat | wc -c) < big
seq 1 100000 > big; ($T -c -588880; cat | wc -c) < big
($T -n -28; cat) < f
($T -c -78; cat) < f
($T -n 0; $T -n 1) < f
printf 'a\nb' > h; ($T -n 5; cat) < h
# headers, files and errors
$T -n 1 e g f
$T -n 1 nofile f d g
$T -n -1 f d
$T -c -1 d f
$T -c 1 d
$T -n 0 d
$T -c 0 d
$T -n 0 nofile
$T -v < f
$T -v - < f
$T -n 1 'a b' f
chmod 000 g; $T -n 1 g f
$T - - < f
$T -n 1 <&-
$T f >&-
yes | $T -c 1000000 > /dev/full
yes | $T -n 1000000 > /dev/full
yes | $T -n -10 > /dev/full
yes | $T -c -10 > /dev/full
$T -n -2 f > /dev/full
$T -n 1 f f > /dev/full
printf '\377\0\n\1' | $T -n 1 | od -c
$T -n 1 /proc/version | wc -l
$T -n -0 /proc/self/status | wc -l
$T -c 100000 /dev/zero | md5sum
