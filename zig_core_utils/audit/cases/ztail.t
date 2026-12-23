!setup
seq 1 30 > f; printf 'x\ny' > g; : > e; mkdir d; printf 'a\0b\0c\0' > z
!end
$T f
$T -n 3 f
$T -n3 f
$T -3 f
$T +28 f
$T -n +28 f
$T -n +0 f
$T -n 0 f
$T -n -3 f
$T -c 5 f
$T -c +70 f
$T -c 1K f
$T -c 0 f
$T -n 2 f g
$T -q -n 2 f g
$T -v -n 2 f
$T -n 1 g
cat f | $T -n 3
cat f | $T -c 3
cat f | $T -n +29
cat f | $T -c +70
$T -n 2 - < f
$T nofile
$T nofile f
$T d
$T e
$T -n x f
$T -c x f
$T --bogus
$T -z -n 2 z | od -c
seq 1 1000000 | $T -n 1
seq 1 300000 > big; $T -n 200000 big | md5sum
seq 1 300000 > big; $T -n 1 big
awk 'BEGIN{for(i=0;i<200000;i++)printf "x"; print ""; print "l"}' | $T -n 2 | wc -c
$T -n 2 f > /dev/full
(sleep .3; echo new >> f; sleep 1.5; echo 2 >> f; sleep 1.5) & timeout 3 $T -n 1 -f f
(sleep .5; mv f f1; echo new > f; sleep 1.5) & timeout 3 $T -n 1 -F f
sleep 1 & $T --pid=$! -f -s .1 -n 1 f
$T -f nofile
$T -n 5 /proc/version | wc -l
$T -r f
$T -c 1000000 f | wc -c
$T --lines=2 f
$T -n 99999999999999999999 f
# numbers and old forms
$T -n ' 3' f
$T -n -3 f
$T -n --3 f
$T -n +-3 f
$T -n '' f
$T -n + f
$T -n - f
$T -n 1k f | wc -l
$T -n 1g f
$T -c 1kB f | wc -c
$T -c -5 f
$T -c +5 f | head -2
$T -c +0 f | head -2
$T -c +1 f | head -2
$T -c +99999999999999999999 f
$T -n +99999999999999999999 f
$T -c 99999999999999999999 f | wc -c
$T -c +1K f
$T -5c f
$T -5l f
$T -1b f | wc -c
$T -b f | wc -c
$T -c f
$T -l f
$T +5c f | head -2
$T +28l f
$T + f | head -2
$T +c f | head -2
$T -5x f
$T -5cf nofile
$T -3 -n 2 f
$T -n 2 -3 f
$T -3 f g
$T +28 f g
$T -3 -- f
$T -- -3
$T -99999999999999999999 f
$T -n 3 +28 f
_POSIX2_VERSION=200112 $T +28 f
# parts of files and pipes
$T -n 1 g g
$T -n 0 nofile
$T -c 0 nofile
$T -n +1 nofile
$T -n 3 g | od -c
printf 'a\n\n\n' | $T -n 2 | od -c
printf 'a\n\nb' | $T -n 1 | od -c
printf '\n' | $T -n 1 | od -c
printf '\n' > h; $T -n 1 h | od -c
printf 'a\n\nb' > h; $T -n 2 h | od -c
printf 'a\n\nb' > h; $T -n 3 h | od -c
printf 'a\n\nb' > h; $T -n +2 h | od -c
printf 'a\0b\nc\0d' | $T -z -n 2 | od -c
printf 'a\0b\0' | $T -z -n +2 | od -c
$T -c +3 z | od -c
printf 'abc' | $T -c 2
printf 'abc' | $T -c 3
printf 'abc' | $T -c +3
printf 'abc' | $T -c +4
seq 1 100000 | $T -n 50000 | md5sum
seq 1 100000 | $T -n 99999 | md5sum
seq 1 100000 | $T -n 100001 | md5sum
seq 1 100000 | $T -c 300000 | md5sum
seq 1 100000 | $T -n +50000 | md5sum
seq 1 100000 | $T -c +300000 | md5sum
seq 1 100000 > big; $T -n 50000 big | md5sum
seq 1 100000 > big; $T -n 99999 big | md5sum
seq 1 100000 > big; $T -n 100001 big | md5sum
seq 1 100000 > big; $T -c 300000 big | md5sum
seq 1 100000 > big; $T -n +50000 big | md5sum
seq 1 100000 > big; $T -c +300000 big | md5sum
awk 'BEGIN{for(j=0;j<4;j++){for(i=0;i<150000;i++)printf "x";print j}}' > big; $T -n 2 big | md5sum; $T -n 2 < big | md5sum; cat big | $T -n 2 | md5sum
seq 1 100000 > big; (read a; $T -n 1; cat) < big
seq 1 100000 > big; (head -c 588800 > /dev/null; $T -n 99 | md5sum) < big
seq 1 100000 > big; (head -c 588890 > /dev/null; $T -c 99) < big
(read a; $T -n +2 | head -2) < f
$T -n 2 /dev/null
$T -n 3 /proc/self/status | wc -l
$T -n +2 /proc/self/status | wc -l | awk '{print ($1 > 20)}'
# headers and errors
$T -n 1 e g f
$T -v -n 1 < f
$T -n 1 nofile f d g
$T -n +1 d
$T -c 1 d
$T -c +1 d
$T -n 1 'a b' f
$T -n 1 -q -v f g
$T --silent -n 1 f g
chmod 000 g; $T -n 1 g f
$T - - < f
$T <&-
$T -n 1 f >&-
seq 1 100000 | $T -n +1 > /dev/full
seq 1 100000 > big; $T -n 50000 big > /dev/full
# options for following
$T -s x f
$T -s -1 f
$T -s 1x f
$T -s '' f
$T -s 1e-3 -n 1 f
$T --pid=x f
$T --pid=-1 f
$T --pid=1 -n 1 f
$T --retry -n 1 f
$T --max-unchanged-stats=x f
$T --max-unchanged-stats=3 -n 1 f
$T --follow=x f
$T --follow=name -
$T -F - f
$T --retry -f nofile & p=$!; sleep .5; kill $p; wait
# following
(sleep .3; printf 'new\nhalf' >> f; sleep 1.3) & timeout 1.2 $T -c 3 -f f
(sleep .3; echo n1 >> f; sleep 1.2; echo n2 >> g; sleep 1.2; echo n3 >> f; sleep 1) & timeout 3.4 $T -n 1 -f f g
(sleep .3; echo n1 >> f; sleep 1.2; echo n2 >> g; sleep 1) & timeout 2.6 $T -q -n 1 -f f g
(sleep .4; echo short > f; sleep 1.4) & timeout 1.7 $T -n 1 -f f
(sleep .4; rm f; sleep 1.4) & timeout 1.7 $T -n 1 -f f
(sleep .4; rm f; sleep 7) & timeout 6.5 $T -n 1 --follow=name f
(sleep .4; rm f; sleep 1.5; echo back > f; sleep 2) & timeout 3.5 $T -n 1 -F f
(sleep 1.4; echo now > late; sleep 2) & timeout 3 $T -F late f
(sleep .4; rm f; mkdir f; sleep 2) & timeout 2 $T -n 1 -F f
timeout 1 $T -n 1 -f d f
timeout 1 $T -f nofile nofile2
timeout 1 $T -n 1 -f nofile f
timeout 2 $T -n 1 --pid=999999 -f f
sleep .5 & timeout 5 $T --pid=$! -n 1 -s .1 -f f g
(sleep .4; echo x >> f) & sleep 1 & timeout 5 $T --pid=$! -n 1 -s .1 -f f
(echo a; sleep .5; echo b) | timeout 3 $T -f
(echo a; sleep .5; echo b) | timeout 3 $T -n 1 -f -
mkfifo p; (echo a; sleep .5; echo b; sleep 1) > p & timeout 1.3 $T -f p
timeout 3 $T -n 1 -f f | head -1
timeout 1 $T -n 1 -f f > /dev/full
timeout 1 $T -n 0 -f f
(sleep .3; echo x >> f; sleep 1) & timeout 1 $T -n 0 -f f
$T --pid=99999999999999999 f
# a reader or a writer that goes away while nothing happens
timeout 5 $T -n 1 -f f | head -1; echo ${PIPESTATUS[0]}
timeout 5 $T -n 1 -f f | true; echo ${PIPESTATUS[0]}
mkfifo p; (exec 3> p; echo a >&3; sleep 3) & (sleep .7; echo new >> f) & timeout 2 $T -n 1 -f p f 2>&1 | head -c 60
