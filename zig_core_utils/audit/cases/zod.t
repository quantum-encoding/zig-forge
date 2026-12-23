!setup
printf 'Hello\0World\n\377\376\001abcdefgh' > f; head -c 100 /dev/zero > z; mkdir d; : > e
!end
$T f
$T -c f
$T -x f
$T -b f
$T -d f
$T -o f
$T -s f
$T -a f
$T -t x1 f
$T -An -tx1 f
$T -tx1z f
$T -t x2 f
$T -t x4 f
$T -t x8 f
$T -t d1 f
$T -t d4 f
$T -t d8 f
$T -t u1 f
$T -t u4 f
$T -t o1 f
$T -t c f
$T -t a f
$T -t f4 f
$T -t f8 f
$T -t fD f
$T -t x1c f
$T -t x1 -t c f
$T -t xC f
$T -t xS f
$T -t xI f
$T -t xL f
$T -A d f
$T -A x f
$T -A n f
$T -A q f
$T -j 5 f
$T -j 500 f
$T -N 5 f
$T -j 2 -N 4 -c f
$T -w8 -tx1 f
$T -w -tx1 f
$T -w3 -tx1 f
$T -w5 -tx4 f
$T z
$T -v z
$T e
$T < f
$T f f
$T nofile
$T nofile f
$T d
$T -t q f
$T -S 3 f
$T --bogus
$T -f f
$T -l f
$T -i f
$T --endian=big -tx2 f
$T -j x f
$T f +3
$T -c f > /dev/full
$T -j 1K z
$T -N 0 f
