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
# from probes: types, addresses, old offsets
$T -t fL f
$T -t f2 f
$T -t fH f
$T -t fB f
$T -t f16 f
$T -t f3 f
$T -t d3 f
$T -t d16 f
$T -t x9 f
$T -t q f
$T -t xz f
$T -t xQ f
$T -t  f
$T -t az f
$T -t x1z -t c -An f
$T -t d1 -t f8 f
$T -t 1 f
$T -t u12345678901234567890 f
$T -j x f
$T -j 1x f
$T -j 99999999999999999999999 f
$T -j 010 f
$T -j 0x5 f
$T -j 1b z
$T -N x f
$T --read-bytes=x f
$T -S x f
$T -S 0 f
$T --strings f
$T --strings=2 f
$T -S2 -N 9 f
$T -w x f
$T -wx f
$T --width f
$T --width=x f
$T -w7 f
$T -A qq f
$T -A d -t x1 f
$T --endian=x f
$T --endian=big -t f4 f
$T f 3
$T f +3.
$T f +1b
$T f +0x3
$T f +x3
$T f 3 5
$T --traditional f 3
$T --traditional f 3 7
$T --traditional f f 3 7
$T --traditional f x
$T --traditional f f
$T -t x1 f +3
$T -j 1 f +3
$T -v f +3
$T -c f +3
$T z f +3
$T -e f
$T -F f
$T -D f
$T -H f
$T -I f
$T -L f
$T -O f
$T -B f
$T -h f
$T -X f
$T -a -c -b f
$T -ab f
$T -t aco1 f
$T -tx1,x2 f
$T -N0 -An f
$T +3 < f
$T 3 < f
$T -w1 -c f
$T -w1K -tx1 f f
$T -w4 -tx8 f
$T -w16 -tfL f
$T -w3 -td2 -tx1 f
$T -a z
$T -b -N 33 z
$T -c -w8 z f
$T -v -tx2 -w10 z
$T z z
$T -tx1 -w7 z
printf 'aaaaaaaaaaaaaaaabbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' | $T -c
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' | $T -c
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -c b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -a b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -tx1z b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -td1u1o1x1 b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -td2u2o2x2 --endian=big b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -td4u4o4x4z b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -td8u8o8x8 --endian=big b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -tfFfDfLfHfB b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -tfFfDfLfHfB --endian=big b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -tx1x2x4x8 -Ax -w32 b
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; $T -tcf4d2 -An b
printf '\0\0\0\0\0\0\200\077\0\0\200\177\0\0\200\377\0\0\300\177\1\0\0\0\377\377\177\177' | $T -tf4
printf '\0\0\0\0\0\0\0\0\0\0\0\0\0\0\360\077\1\0\0\0\0\0\0\0\232\231\231\231\231\231\271\077' | $T -tf8 -w8
printf '\0\0\0\0\0\0\0\200\377\077\0\0\0\0\0\0\315\314\314\314\314\314\314\314\373\077\0\0\0\0\0\0' | $T -tfL
printf '\0\074\1\0\377\173\0\174\0\374\0\200\1\174' | $T -tfH
$T -j 3 -N 7 -tx1z f
$T -j 25 f f -tx1
$T -j 23 f
$T -j 24 f
$T -j 5 < f
cat f | $T -j 5
cat f | $T -j 50
$T -j 100 nofile f
$T -N 5 f f
$T -N 30 f f
$T -N 1b z
$T -N 0 nofile
$T -N 5 -c < f
($T -N 5 -c; cat) < f
$T -Ad -j 5 f
$T -Ax -c f
$T -An -tx4 f
$T -Ao -tx4 f
$T -A '' f
$T -S 5 f
$T -S 6 f
$T -S 3 -Ad -j 2 f
$T -S 3 -An f
$T -S 1 b f 2>&1
printf 'ab\t\n\\\a\b\f\r\vcd\0xyz' | $T -S 3
printf 'abc\377def\0gh\0\0ijk\0' | $T -S 3
$T -S 3 -tx1 f
$T --strings=99999999999999999999 f
$T --address-radix=d --format=x1 --skip-bytes=2 --read-bytes=3 --output-duplicates f
$T --traditional -c f 3
$T --traditional +3 < f
$T --traditional 3 7 < f
$T --traditional f
$T --traditional f 1.
$T --traditional f 0x3
$T -- f
$T -c f d
$T -tx1 f > /dev/full
$T f <&-
$T <&-
$T f >&-
$T -tx1 /dev/null
seq 1 100000 | $T | md5sum
seq 1 100000 | $T -tx1z | md5sum
seq 1 100000 | $T -tfFfD -Ax | md5sum
seq 1 100000 | $T -c -w20 -Ad | md5sum
head -c 3000000 /dev/zero | $T
yes | $T -v > /dev/full
$T -N 40 /dev/zero
# long double, in the form that the machine has
python3 -c 'import ctypes,os,sys; k=10 if os.uname().machine=="x86_64" else 16; [sys.stdout.buffer.write(bytes(ctypes.c_longdouble(x))[:k].ljust(16,b"\0")) for x in (0.0,-0.0,1.0,-1.5,0.1,1e-4,1e-5,123456789.0,1e17,1e33,1e34,1e300,5e-324,1/3,float("inf"),float("-inf"),2.0**-1022)]' > l; $T -tfL l; $T -An -tf16 -w32 -j16 l
python3 -c 'import random,sys; random.seed(7); b=bytearray(random.randbytes(8000)); sys.stdout.buffer.write(b)' > r; $T -v -tfL r
