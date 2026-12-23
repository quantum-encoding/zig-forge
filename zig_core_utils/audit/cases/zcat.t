!setup
printf 'a\nb\n\n\n\nc\td\r\n' > f; printf 'no newline' > g; : > e; mkdir d; head -c 300000 /dev/urandom > /dev/null; i=0; awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > bin
!end
$T f
$T f g f
$T f - g < f
$T < f
$T -n f
$T -n f g f
$T -b f
$T -s f
$T -E f
$T -T f
$T -v bin
$T -A bin
$T -e bin
$T -t bin
$T -u f
$T -nsE f g
$T -bn f
$T e
$T -n e
$T d
$T nofile f
$T f nofile
$T d f
$T --bogus
$T -x
$T --number f
$T --show-all f
$T f > /dev/full
$T f f >> f; wc -c f
$T f > f
$T < f >> f; wc -c f
seq 1 100000 | $T -n | tail -1
seq 1 100000 | $T | md5sum
seq 1 1000000 | $T | head -1
$T /proc/version | wc -l
$T - - < f
chmod 000 f; $T f g
$T /proc/self/mem | wc -c
printf 'a\r\nb\r' | $T -E
$T -n - < g
awk 'BEGIN{for(i=0;i<70000;i++)printf "x"}' | $T -n | wc -c
$T <&-
$T f >&-
