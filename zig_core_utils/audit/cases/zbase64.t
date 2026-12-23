!ref base64
!setup
printf 'hello world\n' > f; awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; : > e; mkdir d; head -c 100000 /dev/zero > z
!end
$T f
$T b
$T e
$T z | md5sum
$T -w 0 b
$T -w 10 b
$T -w x b
$T < f
$T - < f
$T < b | $T -d | cmp - b
$T z | $T -d | cmp - z
echo '!!!!' | $T -d
echo 'ab cd' | $T -d
echo 'ab cd' | $T -di
echo a | $T -d
printf 'x' | $T | $T --decode
$T nofile
$T d
$T f f
$T --bogus
$T f > /dev/full
$T -w 0 e
printf '\n\n' | $T -d
printf a | $T 
printf ab | $T 
printf abc | $T 
printf abcd | $T 

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T q | $T -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T -w $w | md5sum; done
seq 1 5 | head -c 8 | $T -w 1
seq 1 200 | $T -w 0 | tail -c 3
seq 1 200 | $T -w 3 | $T -d | head -3
seq 1 200 | $T | sed 's/$/\r/' | $T -d | head -3
seq 1 200 | $T | sed 's/$/\r/' | $T -di | tail -3
seq 1 200 | $T | sed '3s/./*/7' | $T -d | od -c | tail -3
seq 1 200 | $T | sed '3s/./*/7' | $T -di | od -c | tail -3
seq 1 200 | $T | head -c 301 | $T -d | od -c | tail -3
seq 1 30000 | $T | sed '1999s/./ /9' | $T -d | md5sum
(printf 'a'; $T b) | $T -d | od -c | tail -3
printf '\0' | $T -d
printf '\0\0\0\0\0\0\0\0' | $T -di
printf '\377\377\377\377\377\377\377\377\377' | $T
printf '=' | $T -d
printf '========' | $T -d
$T -d b
$T -d d
$T -d nofile
$T -d e
$T -d < e
$T b | $T -d > /dev/full
$T -w 1 z > /dev/full
seq 1 3000 | $T -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T -d | head -c 100 | od -c
$T <&-
$T f >&-
$T -w -1 f
$T -w +5 f
$T -w ' 5' f
$T -w 5k f
$T -w '' f
$T -w 99999999999999999999 f
$T -w 9223372036854775807 f
$T --wrap f
$T --wrap=5 --wrap=6 b
$T --dec f
$T -id f
$T -d f f e
$T -D f
$T -- f
$T ''
printf 'YQ' | $T -d | od -An -c
printf 'YQ' | $T -di | od -An -c
printf 'YWI' | $T -d | od -An -c
printf 'YWI' | $T -di | od -An -c
printf 'YQ=' | $T -d | od -An -c
printf 'YQ=' | $T -di | od -An -c
printf 'YR==' | $T -d | od -An -c
printf 'YR==' | $T -di | od -An -c
printf 'YR' | $T -d | od -An -c
printf 'YR' | $T -di | od -An -c
printf 'YWJ' | $T -d | od -An -c
printf 'YWJ' | $T -di | od -An -c
printf 'YQ==YQ==' | $T -d | od -An -c
printf 'YQ==YQ==' | $T -di | od -An -c
printf 'YWI=YQ==' | $T -d | od -An -c
printf 'YWI=YQ==' | $T -di | od -An -c
printf 'YWJjY' | $T -d | od -An -c
printf 'YWJjY' | $T -di | od -An -c
printf 'YWJjYWJj*' | $T -d | od -An -c
printf 'YWJjYWJj*' | $T -di | od -An -c
printf 'YWJjYW*j' | $T -d | od -An -c
printf 'YWJjYW*j' | $T -di | od -An -c
printf 'YWJjY*' | $T -d | od -An -c
printf 'YWJjY*' | $T -di | od -An -c
printf 'YWJjYWJ=' | $T -d | od -An -c
printf 'YWJjYWJ=' | $T -di | od -An -c
printf 'Y=' | $T -d | od -An -c
printf 'Y=' | $T -di | od -An -c
printf 'Y===' | $T -d | od -An -c
printf 'Y===' | $T -di | od -An -c
printf 'YQ===' | $T -d | od -An -c
printf 'YQ===' | $T -di | od -An -c
printf 'YQ=\n=' | $T -d | od -An -c
printf 'YQ=\n=' | $T -di | od -An -c
printf 'YWJjYQ=a' | $T -d | od -An -c
printf 'YWJjYQ=a' | $T -di | od -An -c
printf 'YW\rJj' | $T -d | od -An -c
printf 'YW\rJj' | $T -di | od -An -c
printf '=YWJj' | $T -d | od -An -c
printf '=YWJj' | $T -di | od -An -c
printf 'YQ==\n\n' | $T -d | od -An -c
printf 'YQ==\n\n' | $T -di | od -An -c
printf 'YW Jj' | $T -d | od -An -c
printf 'YW Jj' | $T -di | od -An -c
printf 'YQ==*' | $T -d | od -An -c
printf 'YQ==*' | $T -di | od -An -c
printf 'YWI==' | $T -d | od -An -c
printf 'YWI==' | $T -di | od -An -c
printf 'YWI=' | $T -d | od -An -c
printf 'YWI=' | $T -di | od -An -c
printf 'YWJj=' | $T -d | od -An -c
printf 'YWJj=' | $T -di | od -An -c
printf 'YWJjYQ' | $T -d | od -An -c
printf 'YWJjYQ' | $T -di | od -An -c
printf '-_-_' | $T -d | od -An -c
printf '-_-_' | $T -di | od -An -c
printf '+/+/' | $T -d | od -An -c
printf '+/+/' | $T -di | od -An -c
printf 'AAAA_' | $T -d | od -An -c
printf 'AAAA_' | $T -di | od -An -c
printf 'A' | $T -d | od -An -c
printf 'A' | $T -di | od -An -c
printf 'AA=A' | $T -d | od -An -c
printf 'AA=A' | $T -di | od -An -c
printf 'AB=A' | $T -d | od -An -c
printf 'AB=A' | $T -di | od -An -c
printf 'ABC=ABCD' | $T -d | od -An -c
printf 'ABC=ABCD' | $T -di | od -An -c
printf 'ABA=ABCD' | $T -d | od -An -c
printf 'ABA=ABCD' | $T -di | od -An -c
