!setup
printf 'hello world\n' > f; : > e; mkdir d; head -c 1000000 /dev/zero > z; printf x > 'a\b'; printf x > "$(printf 'n\nl')"; b2sum f e z > ok; sed 's/^./0/' ok > bad; b2sum --tag f e > tag; head -c 111 z > p111; head -c 112 z > p112; head -c 119 z > p119; head -c 127 z > p127; head -c 128 z > p128; head -c 55 z > p55; head -c 56 z > p56; head -c 64 z > p64; head -c 63 z > p63
!end
$T f
$T f e z
$T < f
$T - < f
$T -b f
$T -t f
$T --tag f
$T -z f | od -c | tail -2
$T p55 p56 p63 p64 p111 p112 p119 p127 p128
$T 'a\b'
$T n*
$T nofile
$T nofile f
$T d
$T -c ok
$T -c bad
$T -c tag
$T -c < ok
$T -c --quiet bad
$T -c --status bad
$T -c --status ok
echo garbage >> ok; $T -c ok
echo garbage >> ok; $T -c -w ok
echo garbage >> ok; $T -c --strict ok
echo garbage > g; $T -c g
$T -c e
$T -c nofile
echo "$(b2sum f | cut -d' ' -f1)  gone" > g; $T -c g
echo "$(b2sum f | cut -d' ' -f1)  gone" > g; $T -c --ignore-missing g
echo "$(b2sum f | cut -d' ' -f1)  gone" >> ok; $T -c --ignore-missing ok
b2sum f | tr a-f A-F | sed 's/F$/f/;s/  .*/  f/' > up; $T -c up
$T 'a\b' n* > esc; $T -c esc; rm esc
$T --bogus
$T --quiet f
$T f > /dev/full
b2sum f | sed 's/$/\r/' > cr; $T -c cr
seq 1 1000000 | $T
$T -l 128 f
$T -l 7 f
$T -l 1024 f
$T -l 256 --tag f
