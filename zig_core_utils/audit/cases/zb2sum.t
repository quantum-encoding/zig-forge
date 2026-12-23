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
# Forged, damaged and unusual lists
$T -c --quiet ok
$T -c --quiet bad; $T -c -w bad
$T -c nofile ok
$T -c ok nofile
$T -c ok bad
$T -c ok ok
$T -c d
$T -c d ok
sed 1q bad > one; $T -c --status one; echo $?
$T -c --status --warn bad
$T -c --warn --status bad
$T -c --quiet --status bad
sed 's/  /X /' ok > q; $T -c -w q
sed 's/  / /' ok > q; $T -c -w q
(sed 1q ok; sed '1d;s/  / /' ok) > q; $T -c -w q
(sed '1!d;s/  / /' ok; sed 1d ok) > q; $T -c -w q
sed 's/  / */' ok > q; $T -c -w q
sed 's/  /\t/' ok > q; $T -c -w q
sed 's/^/  /' ok > q; $T -c -w q
sed 's/^/\t/' ok > q; $T -c -w q
sed 's/^/\\/' ok > q; $T -c -w q
sed 's/^./g/' ok > q; $T -c -w q
sed 's/^.//' ok > q; $T -c -w q
sed 's/^..//' ok > q; $T -c -w q
sed 's/^/0/' ok > q; $T -c -w q
sed 's/  .*//' ok > q; $T -c -w q
sed 's/  .*/  /' ok > q; $T -c -w q
sed 's/  .*/ /' ok > q; $T -c -w q
sed 's/  .*/   /' ok > q; $T -c -w q
sed 's/  .*/  -/' ok > q; $T -c -w q; $T -c -w < q
(echo '# note'; echo; cat ok; echo ' # x') > q; $T -c -w q
printf '\r\n\n' > q; $T -c -w q
tr '\n' '\0' < ok > q; $T -c -w q
printf %s "$(cat ok)" > q; $T -c -w q
printf 'z\0  f\n' > q; $T -c -w q
head -c 3000 /dev/zero > q; $T -c -w q
(head -c 200000 /dev/zero | tr '\0' a; echo; cat ok) > q; $T -c -w q
printf '%s\0junk\n' "$(sed 1q ok)" > q; $T -c -w q
echo '\' > q; $T -c -w q
echo ' ' > q; $T -c -w q
(cat ok; echo x; echo y) > q; $T -c q; $T -c --strict q; $T -c --strict --status q
$T 'a\b' n* > q; sed 's/n\\nl/n\\xl/' q > r; $T -c -w r
$T 'a\b' > q; sed 's/$/\\/' q > r; $T -c -w r
$T 'a\b' > q; sed 's/^\\//' q > r; $T -c -w r
printf x > "$(printf 'c\rr')"; $T c*; $T c* > q; $T -c q
printf x > ' lead'; $T ' lead' > q; $T -c q; $T --tag ' lead' > q; $T -c q
printf x > 'p) = q'; $T --tag 'p) = q' > q; cat q; $T -c -w q
$T -c -w tag
sed 's/ (/(/' tag > q; $T -c -w q
sed 's/ (/  (/' tag > q; $T -c -w q
sed 's/) = /)= /' tag > q; $T -c -w q
sed 's/) = /)=/' tag > q; $T -c -w q
sed 's/) = /)  =  /' tag > q; $T -c -w q
sed 's/) = /) /' tag > q; $T -c -w q
sed 's/) = / = /' tag > q; $T -c -w q
sed 's/$/ /' tag > q; $T -c -w q
sed 's/.$//' tag > q; $T -c -w q
sed 's/^./x/' tag > q; $T -c -w q
sed 's/^/ /' tag > q; $T -c -w q
sed 's/^BLAKE2b/FOO/' tag > q; $T -c -w q
sed 's/^BLAKE2b/MD4/' tag > q; $T -c -w q
sed 's/^BLAKE2b/BLAKE2b-128/' tag > q; $T -c -w q
tr a-f A-F < tag > q; $T -c -w q
$T --tag 'a\b' n* > q; $T -c q
(cat tag; cat ok) > q; $T -c -w q
echo "$(sed 1q ok | cut -d' ' -f1)  d" > q; $T -c q; $T -c --ignore-missing q
: > secret; chmod 0 secret; echo "$(sed 1q ok | cut -d' ' -f1)  secret" > q; $T -c q; $T -c --ignore-missing q
: > secret; chmod 0 secret; $T secret f; $T -c secret
echo "$(sed 1q ok | cut -d' ' -f1)  f/x" > q; $T -c q; $T -c --ignore-missing q
ln -s nowhere dang; echo "$(sed 1q ok | cut -d' ' -f1)  dang" > q; $T -c --ignore-missing q
(sed 's/  .*/  gone/;1q' ok; cat bad) > q; $T -c --ignore-missing q
$T -c --ignore-missing --quiet ok
echo "$(sed 1q ok | cut -d' ' -f1)  gone" > g; $T -c --ignore-missing --status g; $T -c --ignore-missing --quiet g
$T -c ok > /dev/full
$T -c bad > /dev/full
$T -c - < ok
$T -c - - < ok
$T - - < f
$T - f - < f
$T <&-
$T f <&-
$T f >&-
yes f | head -5000 | xargs $T | head -1
[nostderr] $T -c ok | true
# Options
$T --check ok
$T --chec ok
$T --s ok
$T -bt f; $T -tb f
$T --tag -b f
$T --tag -t f
$T -t --tag f
$T -c -b ok
$T -c -t ok
$T -c --tag ok
$T -c -z ok
$T --strict f
$T --warn f
$T --status f
$T --ignore-missing f
$T -c --strict --warn --quiet --status --ignore-missing ok
$T -z 'a\b' n* | od -c
$T --tag -z 'a\b' n* | od -c
$T --tag n*
$T -x f
$T -l 8 f
$T --tag=x f
$T -- f
$T -- -f
$T f -b
POSIXLY_CORRECT=1 $T f -b
$T ''
$T f/ d/
$T /dev/null
$T /proc/self/nothing
$T /proc/version > a; $T < /proc/version | cmp - a | wc -c
$T p5* p6* p1*
$T e e e
for i in 1 54 57 62 65 110 113 118 120 126 129 239 240 255 256 257 4095 4096 4097 131071 131072 131073; do head -c $i /dev/zero | tr '\0' x | $T; done
(printf abc; sleep .1; printf def) | $T
printf abc | $T
printf abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq | $T
$T -l 0 f
$T -l 8 f
$T -l 504 f
$T -l 512 --tag f
$T -l 520 f
$T -l 99999999999999999999999 f
$T -l -8 f
$T -l +8 f
$T -l ' 8' f
$T -l 8x f
$T -l '' f
$T -l 0x10 f
$T -l
$T --length=128 f e z > q; $T -c q
$T --length=128 --tag f e z > q; cat q; $T -c q
$T -l 8 f > q; $T -c q
$T -l 128 f > q; $T -l 256 -c q; $T -l 512 -c q
$T -l 128 --tag f > q; $T -l 256 -c q
($T f; $T -l 128 e; $T -l 256 z) > q; $T -c q
sed 's/BLAKE2b/BLAKE2b-512/' tag > q; $T -c -w q
sed 's/BLAKE2b/BLAKE2b-520/' tag > q; $T -c -w q
sed 's/BLAKE2b/BLAKE2b-7/' tag > q; $T -c -w q
sed 's/BLAKE2b/BLAKE2b-0/' tag > q; $T -c -w q
sed 's/BLAKE2b/BLAKE2b-/' tag > q; $T -c -w q
sed 's/BLAKE2b/BLAKE2b-+512/' tag > q; $T -c -w q
sed 's/BLAKE2b/BLAKE2b-99999999999999999999999999/' tag > q; $T -c -w q
echo '0  f' > q; $T -c -w q
echo '00  f' > q; $T -c -w q
$T -l 7 -c ok
