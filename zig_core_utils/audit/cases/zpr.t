!setup
seq 1 100 > f; printf 'a\tb\nlong line here that goes on and on and on past the width of columns for sure yes it does indeed\n' > g; touch -d 2020-01-02 f g; mkdir d
!end
$T f
$T -t f
$T -l 20 f
$T -l 10 f
$T -h TITLE f
$T -3 f
$T -3 -a f
$T -2 -t f
$T -n f
$T -n:3 -t f
$T -d f
$T -m f g
$T -m -t f g
$T -o 4 -t f
$T -w 40 -2 -t f
$T -W 20 -t g
$T +2 f
$T +2:2 -l 20 f
$T -s, -3 -t f
$T -S'|' -3 -t f
$T -e4 -t g
$T -F -t f
$T -D %Y f
$T -N 5 -n -t f
$T -T f
$T -J -m f g -t
$T nofile
$T d
$T --bogus
$T -r nofile
$T < /dev/null
$T -l x f
$T +99 f
# from probes: arguments
$T -0 f
$T --columns=x f
$T --columns=0 f
$T -a f
$T -m -3 f
$T -a -m f g
$T -l 0 f
$T -l x f
$T -w 0 f
$T -w x f
$T -W 0 f
$T -w 5 -3 f
$T -w 2 -3 f
$T -o x f
$T -o -1 f
$T -N x f
$T -n:x f
$T -n0 f
$T -nab f
$T -n:33 f
$T -ex f
$T -e0 f
$T -e:x f
$T -e99999999999 f
$T -i:0 f
$T -ix f
$T +0 f
$T +x f
$T +3:2 f
$T +1:x f
$T --pages=x f
$T --pages= f
$T --pages=2:1 f
$T +9 -l 20 f
$T +3 f
$T -D '' f
$T -x f
$T -S f
$T -s f
$T -J f
$T -t +2 f
$T -5x f
$T -z f
$T +1 +2 f
printf 'a\fb\n\fc\n\n\f\fd' > ff; touch -d 2020-01-02 ff; $T ff
printf 'a\fb\n\fc\n\n\f\fd' > ff; $T -t ff | cat -A
printf 'a\fb\n\fc\n\n\f\fd' > ff; $T -T ff | cat -A
printf 'a\fb\n\fc\n\n\f\fd' > ff; touch -d 2020-01-02 ff; $T -F ff | cat -A
printf 'a\fb\n\fc\n\n\f\fd' > ff; touch -d 2020-01-02 ff; $T -2 ff
printf 'a\fb\n\fc\n\n\f\fd' > ff; $T -2 -t ff | cat -A
printf 'a\fb\n\fc\n\n\f\fd' > ff; $T -2 -a -t ff | cat -A
printf 'a\fb\n\fc\n\n\f\fd' > ff; $T -m -t ff f | cat -A
printf 'a\fb\n\fc\n\n\f\fd' > ff; $T +2 -n -t ff | cat -A
(seq 1 56; printf '\f'; seq 57 60) > ff; touch -d 2020-01-02 ff; $T ff
(seq 1 56; printf '\f\n'; seq 57 60) > ff; touch -d 2020-01-02 ff; $T -n ff
printf 'a\001b\177c\200d\be\n\b\bx\n' > c; $T -t c | cat -A
printf 'a\001b\177c\200d\be\n\b\bx\n' > c; $T -t -c c | cat -A
printf 'a\001b\177c\200d\be\n\b\bx\n' > c; $T -t -v c | cat -A
printf 'a\001b\177c\200d\be\n\b\bx\n' > c; $T -t -2 -c c | cat -A
$T -t -2 f | cat -A
$T -t -3 f | cat -A
$T -t -3 -l 12 f | cat -A
$T -t -3 -a f | cat -A
$T -t -3 -a -s f | cat -A
$T -t -3 -a -s: f
$T -t -3 -s: -w 30 f
$T -t -3 -a -s: -W 30 f
$T -t -3 -S f | cat -A
$T -t -3 -S: f | cat -A
$T -t -3 -S'a b  c' f | cat -A
$T -t -3 -S'  ' f | cat -A
$T -t -3 -J f | cat -A
$T -t -3 -J -S: f | cat -A
$T -t -3 -J -a g f | cat -A
$T -t -5 -w 30 f | cat -A
$T -t -5 -W 30 g | cat -A
$T -t -w 20 g | cat -A
$T -t -W 20 g | cat -A
$T -t -J -W 20 g | cat -A
$T -t -s: g
$T -t -e g | cat -A
$T -t -e4 g | cat -A
$T -t -e:3 -t f | head -2
printf 'a:b:c\n' | $T -t -e:4 | cat -A
printf 'a:b\tc\n' | $T -t -e:4 | cat -A
printf 'a       b       c d\n' | $T -t -i | cat -A
printf 'a       b       c d\n' | $T -t -i:4 | cat -A
printf 'a       b       c d  \n' | $T -t -i4 | cat -A
printf 'a\tb\n' | $T -t -i | cat -A
printf 'a\tb\n' | $T -t -2 | cat -A
printf 'a\tb\n' | $T -t -2 -e4 | cat -A
$T -t -o 3 f | head -3 | cat -A
$T -t -o 3 -i f | head -3 | cat -A
$T -t -o 10 -3 f | cat -A
$T -t -o 10 -n -3 f | cat -A
$T -t -n f | cat -A
$T -t -n: f
$T -t -n:2 f
$T -t -n2 -3 f | cat -A
$T -t -n:2 -3 f | cat -A
$T -t -n -N 98 f
$T -t -n -N -3 f | head -5
$T -t -n -N 98 +2 -l 20 f
$T -t -n +2 -l 20 f
$T -t -n -3 -a f | cat -A
$T -t -n -W 20 g | cat -A
$T -t -m f g | cat -A
$T -t -m g f | cat -A
$T -t -m -s f g | cat -A
$T -t -m -s: f g | cat -A
$T -t -m -J f g | cat -A
$T -t -m -S: f g | cat -A
$T -t -m -n f g | cat -A
$T -t -m -n:3 -o 2 f g | cat -A
$T -t -m -W 30 g f g | cat -A
$T -t -m -w 30 g f g | cat -A
$T -m f nofile g
$T -m nofile nofile2
$T -r -m f nofile g
$T -m g
$T -t -m g - < f | cat -A
printf 'x\ny\n' > a; printf '1\n' > b; : > e; $T -t -m a b | cat -A; $T -t -m b a | cat -A; $T -t -m e a | cat -A; $T -t -m a e b | cat -A; $T -t -m -S: e e a | cat -A
printf 'x\ny\n' > a; printf '1\n' > b; $T -m -n -h X -D d a b
$T -d f
$T -d -t f | tail -5
$T -d -l 17 f
$T -d -3 -l 17 f
$T -l 10 f | tail -3
$T -l 11 f
$T -l 66 f
$T -l 67 f
$T -F -l 5 f | cat -A
$T -F f | cat -A
$T -f -l 20 f | cat -A
$T -F -t f | cat -A
$T -F -m f g | cat -A
$T -h '' f | head -4 | cat -A
$T -h 'a very long title that is much wider than the page will ever be, whatever you do with it' f | head -4
$T -h "$(printf 'a\tb')" f | head -4 | cat -A
[utf8] $T -h 'é' f | head -4 | cat -A
$T -W 30 f | head -4 | cat -A
$T -w 30 f | head -4 | cat -A
$T -o 5 f | head -7 | cat -A
$T -D '%Y %B' f | head -3
$T -D 'x' f | head -3
$T --date-format=%s f | head -3
POSIXLY_CORRECT=1 $T f | head -3
$T +2 f
$T +2:2 -l 30 f
$T +1:1 -l 30 f
$T --pages=2:3 -l 30 f
$T --pages=2 -3 -l 20 f
$T +2 -3 -a -l 20 f
$T +2 -m -l 20 f g
$T +99 -m -l 20 f g
$T +2 g
$T f g
$T f nofile g
$T -r f nofile g
$T - -t < f | head -3
$T -t - g < f | tail -4
$T -t f f | wc -l
$T -t /dev/null
$T /dev/null
$T -3 /dev/null
$T -m /dev/null /dev/null
printf 'no newline' | $T -t | cat -A
printf 'no newline' | $T -t -2 | cat -A
printf '\n\n\n' | $T -t | cat -A
printf '\n\n\n' | $T -t -2 | cat -A
printf '\n\n\n' | $T -t -2 -a | cat -A
$T --columns=3 --across --omit-header --separator=, f
$T --double-space --length=20 --form-feed --header=Y --indent=2 --number-lines=:3 --omit-pagination f
$T --merge --join-lines --sep-string=XY --show-control-chars --page-width=40 -t g f
$T --expand-tabs --output-tabs --show-nonprinting --first-line-number=7 --number-lines --no-file-warnings -t g nofile | cat -A
$T -b -3 -t f | tail -3
seq 1 5000 | $T -t -5 -a | md5sum
seq 1 5000 | $T -t -5 | md5sum
seq 1 5000 | $T -t -5 -n | md5sum
seq 1 5000 | $T -t -n -d | md5sum
seq 1 100000 | $T -t | md5sum
awk 'BEGIN{for(i=0;i<200000;i++)printf "x"; print ""}' | $T -t | md5sum
awk 'BEGIN{for(i=0;i<200000;i++)printf "x"; print ""}' | $T -t -2 | md5sum
awk 'BEGIN{for(i=0;i<3000;i++)printf "a%d\tb%d c\f"(i%5?"":"\n"),i,i*7}' | $T -t -3 | md5sum
awk 'BEGIN{for(i=0;i<3000;i++)printf "a%d\tb%d c"(i%9?"\n":"\f"),i,i*7}' | $T -t -3 -a -n | md5sum
awk 'BEGIN{for(i=0;i<3000;i++)printf "a%d\tb%d c"(i%9?"\n":"\f"),i,i*7}' > x; $T -t -m -n x f x | md5sum
yes | $T -t | head -2
yes | head -c 1000000 | $T -t > /dev/full
$T -t f >&-
$T -t <&-
$T -t -2 -5 f
$T -t -2 f -5
$T -t -2 -a -5 f
$T -t -n:3 -i4 -e4 g | cat -A
