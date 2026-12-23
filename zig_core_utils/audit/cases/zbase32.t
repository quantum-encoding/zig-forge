!ref base32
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
printf 'ME' | $T -d | od -An -c
printf 'ME' | $T -di | od -An -c
printf 'ME======' | $T -d | od -An -c
printf 'ME======' | $T -di | od -An -c
printf 'ME=====' | $T -d | od -An -c
printf 'ME=====' | $T -di | od -An -c
printf 'MF======' | $T -d | od -An -c
printf 'MF======' | $T -di | od -An -c
printf 'MF' | $T -d | od -An -c
printf 'MF' | $T -di | od -An -c
printf 'MFRA' | $T -d | od -An -c
printf 'MFRA' | $T -di | od -An -c
printf 'MFRB' | $T -d | od -An -c
printf 'MFRB' | $T -di | od -An -c
printf 'MFRA====ME======' | $T -d | od -An -c
printf 'MFRA====ME======' | $T -di | od -An -c
printf 'me======' | $T -d | od -An -c
printf 'me======' | $T -di | od -An -c
printf 'MFRGGZDF*' | $T -d | od -An -c
printf 'MFRGGZDF*' | $T -di | od -An -c
printf 'MFRGG*DF' | $T -d | od -An -c
printf 'MFRGG*DF' | $T -di | od -An -c
printf 'MFRGGZDFM' | $T -d | od -An -c
printf 'MFRGGZDFM' | $T -di | od -An -c
printf 'MFR=====' | $T -d | od -An -c
printf 'MFR=====' | $T -di | od -An -c
printf 'MFR' | $T -d | od -An -c
printf 'MFR' | $T -di | od -An -c
printf 'M' | $T -d | od -An -c
printf 'M' | $T -di | od -An -c
printf 'MFRGG===MFRGG===' | $T -d | od -An -c
printf 'MFRGG===MFRGG===' | $T -di | od -An -c
printf 'MFRGGZA=' | $T -d | od -An -c
printf 'MFRGGZA=' | $T -di | od -An -c
printf 'MFRGG=' | $T -d | od -An -c
printf 'MFRGG=' | $T -di | od -An -c
printf 'MFRGGZ==' | $T -d | od -An -c
printf 'MFRGGZ==' | $T -di | od -An -c
printf 'MFRGGZ' | $T -d | od -An -c
printf 'MFRGGZ' | $T -di | od -An -c
printf 'MFRGGZD' | $T -d | od -An -c
printf 'MFRGGZD' | $T -di | od -An -c
printf 'MFRGGZA' | $T -d | od -An -c
printf 'MFRGGZA' | $T -di | od -An -c
printf 'ME=====\n=' | $T -d | od -An -c
printf 'ME=====\n=' | $T -di | od -An -c
printf 'ME==' | $T -d | od -An -c
printf 'ME==' | $T -di | od -An -c
printf '0189ABUV' | $T -d | od -An -c
printf '0189ABUV' | $T -di | od -An -c
printf '01' | $T -d | od -An -c
printf '01' | $T -di | od -An -c
printf 'ME======M' | $T -d | od -An -c
printf 'ME======M' | $T -di | od -An -c
printf 'ME======\n' | $T -d | od -An -c
printf 'ME======\n' | $T -di | od -An -c
printf 'AA=AAAAA' | $T -d | od -An -c
printf 'AA=AAAAA' | $T -di | od -An -c
