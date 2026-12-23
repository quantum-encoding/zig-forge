!ref basenc
!setup
printf 'hello world\n' > f; awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' > b; : > e; mkdir d; head -c 100000 /dev/zero > z
!end
$T f
$T
$T --base64 f
$T --base64 b
$T --base64 e
$T --base64 z | md5sum
$T --base64 -w 0 b
$T --base64 -w 10 b
$T --base64 -w x b
$T --base64 < f
$T --base64 - < f
$T --base64 < b | $T --base64 -d | cmp - b
$T --base64 z | $T --base64 -d | cmp - z
echo '!!!!' | $T --base64 -d
echo 'ab cd' | $T --base64 -d
echo 'ab cd' | $T --base64 -di
echo a | $T --base64 -d
printf 'x' | $T --base64 | $T --base64 --decode
$T --base64 nofile
$T --base64 d
$T --base64 f f
$T --base64 --bogus
$T --base64 f > /dev/full
$T --base64 -w 0 e
printf '\n\n' | $T --base64 -d
printf a | $T --base64 
printf ab | $T --base64 
printf abc | $T --base64 
printf abcd | $T --base64 
$T --base64url f
$T --base64url b
$T --base64url e
$T --base64url z | md5sum
$T --base64url -w 0 b
$T --base64url -w 10 b
$T --base64url -w x b
$T --base64url < f
$T --base64url - < f
$T --base64url < b | $T --base64url -d | cmp - b
$T --base64url z | $T --base64url -d | cmp - z
echo '!!!!' | $T --base64url -d
echo 'ab cd' | $T --base64url -d
echo 'ab cd' | $T --base64url -di
echo a | $T --base64url -d
printf 'x' | $T --base64url | $T --base64url --decode
$T --base64url nofile
$T --base64url d
$T --base64url f f
$T --base64url --bogus
$T --base64url f > /dev/full
$T --base64url -w 0 e
printf '\n\n' | $T --base64url -d
printf a | $T --base64url 
printf ab | $T --base64url 
printf abc | $T --base64url 
printf abcd | $T --base64url 
$T --base32 f
$T --base32 b
$T --base32 e
$T --base32 z | md5sum
$T --base32 -w 0 b
$T --base32 -w 10 b
$T --base32 -w x b
$T --base32 < f
$T --base32 - < f
$T --base32 < b | $T --base32 -d | cmp - b
$T --base32 z | $T --base32 -d | cmp - z
echo '!!!!' | $T --base32 -d
echo 'ab cd' | $T --base32 -d
echo 'ab cd' | $T --base32 -di
echo a | $T --base32 -d
printf 'x' | $T --base32 | $T --base32 --decode
$T --base32 nofile
$T --base32 d
$T --base32 f f
$T --base32 --bogus
$T --base32 f > /dev/full
$T --base32 -w 0 e
printf '\n\n' | $T --base32 -d
printf a | $T --base32 
printf ab | $T --base32 
printf abc | $T --base32 
printf abcd | $T --base32 
$T --base32hex f
$T --base32hex b
$T --base32hex e
$T --base32hex z | md5sum
$T --base32hex -w 0 b
$T --base32hex -w 10 b
$T --base32hex -w x b
$T --base32hex < f
$T --base32hex - < f
$T --base32hex < b | $T --base32hex -d | cmp - b
$T --base32hex z | $T --base32hex -d | cmp - z
echo '!!!!' | $T --base32hex -d
echo 'ab cd' | $T --base32hex -d
echo 'ab cd' | $T --base32hex -di
echo a | $T --base32hex -d
printf 'x' | $T --base32hex | $T --base32hex --decode
$T --base32hex nofile
$T --base32hex d
$T --base32hex f f
$T --base32hex --bogus
$T --base32hex f > /dev/full
$T --base32hex -w 0 e
printf '\n\n' | $T --base32hex -d
printf a | $T --base32hex 
printf ab | $T --base32hex 
printf abc | $T --base32hex 
printf abcd | $T --base32hex 
$T --base16 f
$T --base16 b
$T --base16 e
$T --base16 z | md5sum
$T --base16 -w 0 b
$T --base16 -w 10 b
$T --base16 -w x b
$T --base16 < f
$T --base16 - < f
$T --base16 < b | $T --base16 -d | cmp - b
$T --base16 z | $T --base16 -d | cmp - z
echo '!!!!' | $T --base16 -d
echo 'ab cd' | $T --base16 -d
echo 'ab cd' | $T --base16 -di
echo a | $T --base16 -d
printf 'x' | $T --base16 | $T --base16 --decode
$T --base16 nofile
$T --base16 d
$T --base16 f f
$T --base16 --bogus
$T --base16 f > /dev/full
$T --base16 -w 0 e
printf '\n\n' | $T --base16 -d
printf a | $T --base16 
printf ab | $T --base16 
printf abc | $T --base16 
printf abcd | $T --base16 
$T --base2msbf f
$T --base2msbf b
$T --base2msbf e
$T --base2msbf z | md5sum
$T --base2msbf -w 0 b
$T --base2msbf -w 10 b
$T --base2msbf -w x b
$T --base2msbf < f
$T --base2msbf - < f
$T --base2msbf < b | $T --base2msbf -d | cmp - b
$T --base2msbf z | $T --base2msbf -d | cmp - z
echo '!!!!' | $T --base2msbf -d
echo 'ab cd' | $T --base2msbf -d
echo 'ab cd' | $T --base2msbf -di
echo a | $T --base2msbf -d
printf 'x' | $T --base2msbf | $T --base2msbf --decode
$T --base2msbf nofile
$T --base2msbf d
$T --base2msbf f f
$T --base2msbf --bogus
$T --base2msbf f > /dev/full
$T --base2msbf -w 0 e
printf '\n\n' | $T --base2msbf -d
printf a | $T --base2msbf 
printf ab | $T --base2msbf 
printf abc | $T --base2msbf 
printf abcd | $T --base2msbf 
$T --base2lsbf f
$T --base2lsbf b
$T --base2lsbf e
$T --base2lsbf z | md5sum
$T --base2lsbf -w 0 b
$T --base2lsbf -w 10 b
$T --base2lsbf -w x b
$T --base2lsbf < f
$T --base2lsbf - < f
$T --base2lsbf < b | $T --base2lsbf -d | cmp - b
$T --base2lsbf z | $T --base2lsbf -d | cmp - z
echo '!!!!' | $T --base2lsbf -d
echo 'ab cd' | $T --base2lsbf -d
echo 'ab cd' | $T --base2lsbf -di
echo a | $T --base2lsbf -d
printf 'x' | $T --base2lsbf | $T --base2lsbf --decode
$T --base2lsbf nofile
$T --base2lsbf d
$T --base2lsbf f f
$T --base2lsbf --bogus
$T --base2lsbf f > /dev/full
$T --base2lsbf -w 0 e
printf '\n\n' | $T --base2lsbf -d
printf a | $T --base2lsbf 
printf ab | $T --base2lsbf 
printf abc | $T --base2lsbf 
printf abcd | $T --base2lsbf 
$T --z85 f
$T --z85 b
$T --z85 e
$T --z85 z | md5sum
$T --z85 -w 0 b
$T --z85 -w 10 b
$T --z85 -w x b
$T --z85 < f
$T --z85 - < f
$T --z85 < b | $T --z85 -d | cmp - b
$T --z85 z | $T --z85 -d | cmp - z
echo '!!!!' | $T --z85 -d
echo 'ab cd' | $T --z85 -d
echo 'ab cd' | $T --z85 -di
echo a | $T --z85 -d
printf 'x' | $T --z85 | $T --z85 --decode
$T --z85 nofile
$T --z85 d
$T --z85 f f
$T --z85 --bogus
$T --z85 f > /dev/full
$T --z85 -w 0 e
printf '\n\n' | $T --z85 -d
printf a | $T --z85 
printf ab | $T --z85 
printf abc | $T --z85 
printf abcd | $T --z85 

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base64 | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base64 q | $T --base64 -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base64 -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base64 -w 1
seq 1 200 | $T --base64 -w 0 | tail -c 3
seq 1 200 | $T --base64 -w 3 | $T --base64 -d | head -3
seq 1 200 | $T --base64 | sed 's/$/\r/' | $T --base64 -d | head -3
seq 1 200 | $T --base64 | sed 's/$/\r/' | $T --base64 -di | tail -3
seq 1 200 | $T --base64 | sed '3s/./*/7' | $T --base64 -d | od -c | tail -3
seq 1 200 | $T --base64 | sed '3s/./*/7' | $T --base64 -di | od -c | tail -3
seq 1 200 | $T --base64 | head -c 301 | $T --base64 -d | od -c | tail -3
seq 1 30000 | $T --base64 | sed '1999s/./ /9' | $T --base64 -d | md5sum
(printf 'a'; $T --base64 b) | $T --base64 -d | od -c | tail -3
printf '\0' | $T --base64 -d
printf '\0\0\0\0\0\0\0\0' | $T --base64 -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base64
printf '=' | $T --base64 -d
printf '========' | $T --base64 -d
$T --base64 -d b
$T --base64 -d d
$T --base64 -d nofile
$T --base64 -d e
$T --base64 -d < e
$T --base64 b | $T --base64 -d > /dev/full
$T --base64 -w 1 z > /dev/full
seq 1 3000 | $T --base64 -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base64 /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base64 -d | head -c 100 | od -c
$T --base64 <&-
$T --base64 f >&-
$T --base64 -w -1 f
$T --base64 -w +5 f
$T --base64 -w ' 5' f
$T --base64 -w 5k f
$T --base64 -w '' f
$T --base64 -w 99999999999999999999 f
$T --base64 -w 9223372036854775807 f
$T --base64 --wrap f
$T --base64 --wrap=5 --wrap=6 b
$T --base64 --dec f
$T --base64 -id f
$T --base64 -d f f e
$T --base64 -D f
$T --base64 -- f
$T --base64 ''
printf 'YQ' | $T --base64 -d | od -An -c
printf 'YQ' | $T --base64 -di | od -An -c
printf 'YWI' | $T --base64 -d | od -An -c
printf 'YWI' | $T --base64 -di | od -An -c
printf 'YQ=' | $T --base64 -d | od -An -c
printf 'YQ=' | $T --base64 -di | od -An -c
printf 'YR==' | $T --base64 -d | od -An -c
printf 'YR==' | $T --base64 -di | od -An -c
printf 'YR' | $T --base64 -d | od -An -c
printf 'YR' | $T --base64 -di | od -An -c
printf 'YWJ' | $T --base64 -d | od -An -c
printf 'YWJ' | $T --base64 -di | od -An -c
printf 'YQ==YQ==' | $T --base64 -d | od -An -c
printf 'YQ==YQ==' | $T --base64 -di | od -An -c
printf 'YWI=YQ==' | $T --base64 -d | od -An -c
printf 'YWI=YQ==' | $T --base64 -di | od -An -c
printf 'YWJjY' | $T --base64 -d | od -An -c
printf 'YWJjY' | $T --base64 -di | od -An -c
printf 'YWJjYWJj*' | $T --base64 -d | od -An -c
printf 'YWJjYWJj*' | $T --base64 -di | od -An -c
printf 'YWJjYW*j' | $T --base64 -d | od -An -c
printf 'YWJjYW*j' | $T --base64 -di | od -An -c
printf 'YWJjY*' | $T --base64 -d | od -An -c
printf 'YWJjY*' | $T --base64 -di | od -An -c
printf 'YWJjYWJ=' | $T --base64 -d | od -An -c
printf 'YWJjYWJ=' | $T --base64 -di | od -An -c
printf 'Y=' | $T --base64 -d | od -An -c
printf 'Y=' | $T --base64 -di | od -An -c
printf 'Y===' | $T --base64 -d | od -An -c
printf 'Y===' | $T --base64 -di | od -An -c
printf 'YQ===' | $T --base64 -d | od -An -c
printf 'YQ===' | $T --base64 -di | od -An -c
printf 'YQ=\n=' | $T --base64 -d | od -An -c
printf 'YQ=\n=' | $T --base64 -di | od -An -c
printf 'YWJjYQ=a' | $T --base64 -d | od -An -c
printf 'YWJjYQ=a' | $T --base64 -di | od -An -c
printf 'YW\rJj' | $T --base64 -d | od -An -c
printf 'YW\rJj' | $T --base64 -di | od -An -c
printf '=YWJj' | $T --base64 -d | od -An -c
printf '=YWJj' | $T --base64 -di | od -An -c
printf 'YQ==\n\n' | $T --base64 -d | od -An -c
printf 'YQ==\n\n' | $T --base64 -di | od -An -c
printf 'YW Jj' | $T --base64 -d | od -An -c
printf 'YW Jj' | $T --base64 -di | od -An -c
printf 'YQ==*' | $T --base64 -d | od -An -c
printf 'YQ==*' | $T --base64 -di | od -An -c
printf 'YWI==' | $T --base64 -d | od -An -c
printf 'YWI==' | $T --base64 -di | od -An -c
printf 'YWI=' | $T --base64 -d | od -An -c
printf 'YWI=' | $T --base64 -di | od -An -c
printf 'YWJj=' | $T --base64 -d | od -An -c
printf 'YWJj=' | $T --base64 -di | od -An -c
printf 'YWJjYQ' | $T --base64 -d | od -An -c
printf 'YWJjYQ' | $T --base64 -di | od -An -c
printf '-_-_' | $T --base64 -d | od -An -c
printf '-_-_' | $T --base64 -di | od -An -c
printf '+/+/' | $T --base64 -d | od -An -c
printf '+/+/' | $T --base64 -di | od -An -c
printf 'AAAA_' | $T --base64 -d | od -An -c
printf 'AAAA_' | $T --base64 -di | od -An -c
printf 'A' | $T --base64 -d | od -An -c
printf 'A' | $T --base64 -di | od -An -c
printf 'AA=A' | $T --base64 -d | od -An -c
printf 'AA=A' | $T --base64 -di | od -An -c
printf 'AB=A' | $T --base64 -d | od -An -c
printf 'AB=A' | $T --base64 -di | od -An -c
printf 'ABC=ABCD' | $T --base64 -d | od -An -c
printf 'ABC=ABCD' | $T --base64 -di | od -An -c
printf 'ABA=ABCD' | $T --base64 -d | od -An -c
printf 'ABA=ABCD' | $T --base64 -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base64url | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base64url q | $T --base64url -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base64url -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base64url -w 1
seq 1 200 | $T --base64url -w 0 | tail -c 3
seq 1 200 | $T --base64url -w 3 | $T --base64url -d | head -3
seq 1 200 | $T --base64url | sed 's/$/\r/' | $T --base64url -d | head -3
seq 1 200 | $T --base64url | sed 's/$/\r/' | $T --base64url -di | tail -3
seq 1 200 | $T --base64url | sed '3s/./*/7' | $T --base64url -d | od -c | tail -3
seq 1 200 | $T --base64url | sed '3s/./*/7' | $T --base64url -di | od -c | tail -3
seq 1 200 | $T --base64url | head -c 301 | $T --base64url -d | od -c | tail -3
seq 1 30000 | $T --base64url | sed '1999s/./ /9' | $T --base64url -d | md5sum
(printf 'a'; $T --base64url b) | $T --base64url -d | od -c | tail -3
printf '\0' | $T --base64url -d
printf '\0\0\0\0\0\0\0\0' | $T --base64url -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base64url
printf '=' | $T --base64url -d
printf '========' | $T --base64url -d
$T --base64url -d b
$T --base64url -d d
$T --base64url -d nofile
$T --base64url -d e
$T --base64url -d < e
$T --base64url b | $T --base64url -d > /dev/full
$T --base64url -w 1 z > /dev/full
seq 1 3000 | $T --base64url -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base64url /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base64url -d | head -c 100 | od -c
$T --base64url <&-
$T --base64url f >&-
$T --base64url -w -1 f
$T --base64url -w +5 f
$T --base64url -w ' 5' f
$T --base64url -w 5k f
$T --base64url -w '' f
$T --base64url -w 99999999999999999999 f
$T --base64url -w 9223372036854775807 f
$T --base64url --wrap f
$T --base64url --wrap=5 --wrap=6 b
$T --base64url --dec f
$T --base64url -id f
$T --base64url -d f f e
$T --base64url -D f
$T --base64url -- f
$T --base64url ''
printf 'YQ' | $T --base64url -d | od -An -c
printf 'YQ' | $T --base64url -di | od -An -c
printf 'YWI' | $T --base64url -d | od -An -c
printf 'YWI' | $T --base64url -di | od -An -c
printf 'YQ=' | $T --base64url -d | od -An -c
printf 'YQ=' | $T --base64url -di | od -An -c
printf 'YR==' | $T --base64url -d | od -An -c
printf 'YR==' | $T --base64url -di | od -An -c
printf 'YR' | $T --base64url -d | od -An -c
printf 'YR' | $T --base64url -di | od -An -c
printf 'YWJ' | $T --base64url -d | od -An -c
printf 'YWJ' | $T --base64url -di | od -An -c
printf 'YQ==YQ==' | $T --base64url -d | od -An -c
printf 'YQ==YQ==' | $T --base64url -di | od -An -c
printf 'YWI=YQ==' | $T --base64url -d | od -An -c
printf 'YWI=YQ==' | $T --base64url -di | od -An -c
printf 'YWJjY' | $T --base64url -d | od -An -c
printf 'YWJjY' | $T --base64url -di | od -An -c
printf 'YWJjYWJj*' | $T --base64url -d | od -An -c
printf 'YWJjYWJj*' | $T --base64url -di | od -An -c
printf 'YWJjYW*j' | $T --base64url -d | od -An -c
printf 'YWJjYW*j' | $T --base64url -di | od -An -c
printf 'YWJjY*' | $T --base64url -d | od -An -c
printf 'YWJjY*' | $T --base64url -di | od -An -c
printf 'YWJjYWJ=' | $T --base64url -d | od -An -c
printf 'YWJjYWJ=' | $T --base64url -di | od -An -c
printf 'Y=' | $T --base64url -d | od -An -c
printf 'Y=' | $T --base64url -di | od -An -c
printf 'Y===' | $T --base64url -d | od -An -c
printf 'Y===' | $T --base64url -di | od -An -c
printf 'YQ===' | $T --base64url -d | od -An -c
printf 'YQ===' | $T --base64url -di | od -An -c
printf 'YQ=\n=' | $T --base64url -d | od -An -c
printf 'YQ=\n=' | $T --base64url -di | od -An -c
printf 'YWJjYQ=a' | $T --base64url -d | od -An -c
printf 'YWJjYQ=a' | $T --base64url -di | od -An -c
printf 'YW\rJj' | $T --base64url -d | od -An -c
printf 'YW\rJj' | $T --base64url -di | od -An -c
printf '=YWJj' | $T --base64url -d | od -An -c
printf '=YWJj' | $T --base64url -di | od -An -c
printf 'YQ==\n\n' | $T --base64url -d | od -An -c
printf 'YQ==\n\n' | $T --base64url -di | od -An -c
printf 'YW Jj' | $T --base64url -d | od -An -c
printf 'YW Jj' | $T --base64url -di | od -An -c
printf 'YQ==*' | $T --base64url -d | od -An -c
printf 'YQ==*' | $T --base64url -di | od -An -c
printf 'YWI==' | $T --base64url -d | od -An -c
printf 'YWI==' | $T --base64url -di | od -An -c
printf 'YWI=' | $T --base64url -d | od -An -c
printf 'YWI=' | $T --base64url -di | od -An -c
printf 'YWJj=' | $T --base64url -d | od -An -c
printf 'YWJj=' | $T --base64url -di | od -An -c
printf 'YWJjYQ' | $T --base64url -d | od -An -c
printf 'YWJjYQ' | $T --base64url -di | od -An -c
printf '-_-_' | $T --base64url -d | od -An -c
printf '-_-_' | $T --base64url -di | od -An -c
printf '+/+/' | $T --base64url -d | od -An -c
printf '+/+/' | $T --base64url -di | od -An -c
printf 'AAAA_' | $T --base64url -d | od -An -c
printf 'AAAA_' | $T --base64url -di | od -An -c
printf 'A' | $T --base64url -d | od -An -c
printf 'A' | $T --base64url -di | od -An -c
printf 'AA=A' | $T --base64url -d | od -An -c
printf 'AA=A' | $T --base64url -di | od -An -c
printf 'AB=A' | $T --base64url -d | od -An -c
printf 'AB=A' | $T --base64url -di | od -An -c
printf 'ABC=ABCD' | $T --base64url -d | od -An -c
printf 'ABC=ABCD' | $T --base64url -di | od -An -c
printf 'ABA=ABCD' | $T --base64url -d | od -An -c
printf 'ABA=ABCD' | $T --base64url -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base32 | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base32 q | $T --base32 -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base32 -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base32 -w 1
seq 1 200 | $T --base32 -w 0 | tail -c 3
seq 1 200 | $T --base32 -w 3 | $T --base32 -d | head -3
seq 1 200 | $T --base32 | sed 's/$/\r/' | $T --base32 -d | head -3
seq 1 200 | $T --base32 | sed 's/$/\r/' | $T --base32 -di | tail -3
seq 1 200 | $T --base32 | sed '3s/./*/7' | $T --base32 -d | od -c | tail -3
seq 1 200 | $T --base32 | sed '3s/./*/7' | $T --base32 -di | od -c | tail -3
seq 1 200 | $T --base32 | head -c 301 | $T --base32 -d | od -c | tail -3
seq 1 30000 | $T --base32 | sed '1999s/./ /9' | $T --base32 -d | md5sum
(printf 'a'; $T --base32 b) | $T --base32 -d | od -c | tail -3
printf '\0' | $T --base32 -d
printf '\0\0\0\0\0\0\0\0' | $T --base32 -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base32
printf '=' | $T --base32 -d
printf '========' | $T --base32 -d
$T --base32 -d b
$T --base32 -d d
$T --base32 -d nofile
$T --base32 -d e
$T --base32 -d < e
$T --base32 b | $T --base32 -d > /dev/full
$T --base32 -w 1 z > /dev/full
seq 1 3000 | $T --base32 -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base32 /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base32 -d | head -c 100 | od -c
$T --base32 <&-
$T --base32 f >&-
$T --base32 -w -1 f
$T --base32 -w +5 f
$T --base32 -w ' 5' f
$T --base32 -w 5k f
$T --base32 -w '' f
$T --base32 -w 99999999999999999999 f
$T --base32 -w 9223372036854775807 f
$T --base32 --wrap f
$T --base32 --wrap=5 --wrap=6 b
$T --base32 --dec f
$T --base32 -id f
$T --base32 -d f f e
$T --base32 -D f
$T --base32 -- f
$T --base32 ''
printf 'ME' | $T --base32 -d | od -An -c
printf 'ME' | $T --base32 -di | od -An -c
printf 'ME======' | $T --base32 -d | od -An -c
printf 'ME======' | $T --base32 -di | od -An -c
printf 'ME=====' | $T --base32 -d | od -An -c
printf 'ME=====' | $T --base32 -di | od -An -c
printf 'MF======' | $T --base32 -d | od -An -c
printf 'MF======' | $T --base32 -di | od -An -c
printf 'MF' | $T --base32 -d | od -An -c
printf 'MF' | $T --base32 -di | od -An -c
printf 'MFRA' | $T --base32 -d | od -An -c
printf 'MFRA' | $T --base32 -di | od -An -c
printf 'MFRB' | $T --base32 -d | od -An -c
printf 'MFRB' | $T --base32 -di | od -An -c
printf 'MFRA====ME======' | $T --base32 -d | od -An -c
printf 'MFRA====ME======' | $T --base32 -di | od -An -c
printf 'me======' | $T --base32 -d | od -An -c
printf 'me======' | $T --base32 -di | od -An -c
printf 'MFRGGZDF*' | $T --base32 -d | od -An -c
printf 'MFRGGZDF*' | $T --base32 -di | od -An -c
printf 'MFRGG*DF' | $T --base32 -d | od -An -c
printf 'MFRGG*DF' | $T --base32 -di | od -An -c
printf 'MFRGGZDFM' | $T --base32 -d | od -An -c
printf 'MFRGGZDFM' | $T --base32 -di | od -An -c
printf 'MFR=====' | $T --base32 -d | od -An -c
printf 'MFR=====' | $T --base32 -di | od -An -c
printf 'MFR' | $T --base32 -d | od -An -c
printf 'MFR' | $T --base32 -di | od -An -c
printf 'M' | $T --base32 -d | od -An -c
printf 'M' | $T --base32 -di | od -An -c
printf 'MFRGG===MFRGG===' | $T --base32 -d | od -An -c
printf 'MFRGG===MFRGG===' | $T --base32 -di | od -An -c
printf 'MFRGGZA=' | $T --base32 -d | od -An -c
printf 'MFRGGZA=' | $T --base32 -di | od -An -c
printf 'MFRGG=' | $T --base32 -d | od -An -c
printf 'MFRGG=' | $T --base32 -di | od -An -c
printf 'MFRGGZ==' | $T --base32 -d | od -An -c
printf 'MFRGGZ==' | $T --base32 -di | od -An -c
printf 'MFRGGZ' | $T --base32 -d | od -An -c
printf 'MFRGGZ' | $T --base32 -di | od -An -c
printf 'MFRGGZD' | $T --base32 -d | od -An -c
printf 'MFRGGZD' | $T --base32 -di | od -An -c
printf 'MFRGGZA' | $T --base32 -d | od -An -c
printf 'MFRGGZA' | $T --base32 -di | od -An -c
printf 'ME=====\n=' | $T --base32 -d | od -An -c
printf 'ME=====\n=' | $T --base32 -di | od -An -c
printf 'ME==' | $T --base32 -d | od -An -c
printf 'ME==' | $T --base32 -di | od -An -c
printf '0189ABUV' | $T --base32 -d | od -An -c
printf '0189ABUV' | $T --base32 -di | od -An -c
printf '01' | $T --base32 -d | od -An -c
printf '01' | $T --base32 -di | od -An -c
printf 'ME======M' | $T --base32 -d | od -An -c
printf 'ME======M' | $T --base32 -di | od -An -c
printf 'ME======\n' | $T --base32 -d | od -An -c
printf 'ME======\n' | $T --base32 -di | od -An -c
printf 'AA=AAAAA' | $T --base32 -d | od -An -c
printf 'AA=AAAAA' | $T --base32 -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base32hex | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base32hex q | $T --base32hex -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base32hex -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base32hex -w 1
seq 1 200 | $T --base32hex -w 0 | tail -c 3
seq 1 200 | $T --base32hex -w 3 | $T --base32hex -d | head -3
seq 1 200 | $T --base32hex | sed 's/$/\r/' | $T --base32hex -d | head -3
seq 1 200 | $T --base32hex | sed 's/$/\r/' | $T --base32hex -di | tail -3
seq 1 200 | $T --base32hex | sed '3s/./*/7' | $T --base32hex -d | od -c | tail -3
seq 1 200 | $T --base32hex | sed '3s/./*/7' | $T --base32hex -di | od -c | tail -3
seq 1 200 | $T --base32hex | head -c 301 | $T --base32hex -d | od -c | tail -3
seq 1 30000 | $T --base32hex | sed '1999s/./ /9' | $T --base32hex -d | md5sum
(printf 'a'; $T --base32hex b) | $T --base32hex -d | od -c | tail -3
printf '\0' | $T --base32hex -d
printf '\0\0\0\0\0\0\0\0' | $T --base32hex -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base32hex
printf '=' | $T --base32hex -d
printf '========' | $T --base32hex -d
$T --base32hex -d b
$T --base32hex -d d
$T --base32hex -d nofile
$T --base32hex -d e
$T --base32hex -d < e
$T --base32hex b | $T --base32hex -d > /dev/full
$T --base32hex -w 1 z > /dev/full
seq 1 3000 | $T --base32hex -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base32hex /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base32hex -d | head -c 100 | od -c
$T --base32hex <&-
$T --base32hex f >&-
$T --base32hex -w -1 f
$T --base32hex -w +5 f
$T --base32hex -w ' 5' f
$T --base32hex -w 5k f
$T --base32hex -w '' f
$T --base32hex -w 99999999999999999999 f
$T --base32hex -w 9223372036854775807 f
$T --base32hex --wrap f
$T --base32hex --wrap=5 --wrap=6 b
$T --base32hex --dec f
$T --base32hex -id f
$T --base32hex -d f f e
$T --base32hex -D f
$T --base32hex -- f
$T --base32hex ''
printf 'ME' | $T --base32hex -d | od -An -c
printf 'ME' | $T --base32hex -di | od -An -c
printf 'ME======' | $T --base32hex -d | od -An -c
printf 'ME======' | $T --base32hex -di | od -An -c
printf 'ME=====' | $T --base32hex -d | od -An -c
printf 'ME=====' | $T --base32hex -di | od -An -c
printf 'MF======' | $T --base32hex -d | od -An -c
printf 'MF======' | $T --base32hex -di | od -An -c
printf 'MF' | $T --base32hex -d | od -An -c
printf 'MF' | $T --base32hex -di | od -An -c
printf 'MFRA' | $T --base32hex -d | od -An -c
printf 'MFRA' | $T --base32hex -di | od -An -c
printf 'MFRB' | $T --base32hex -d | od -An -c
printf 'MFRB' | $T --base32hex -di | od -An -c
printf 'MFRA====ME======' | $T --base32hex -d | od -An -c
printf 'MFRA====ME======' | $T --base32hex -di | od -An -c
printf 'me======' | $T --base32hex -d | od -An -c
printf 'me======' | $T --base32hex -di | od -An -c
printf 'MFRGGZDF*' | $T --base32hex -d | od -An -c
printf 'MFRGGZDF*' | $T --base32hex -di | od -An -c
printf 'MFRGG*DF' | $T --base32hex -d | od -An -c
printf 'MFRGG*DF' | $T --base32hex -di | od -An -c
printf 'MFRGGZDFM' | $T --base32hex -d | od -An -c
printf 'MFRGGZDFM' | $T --base32hex -di | od -An -c
printf 'MFR=====' | $T --base32hex -d | od -An -c
printf 'MFR=====' | $T --base32hex -di | od -An -c
printf 'MFR' | $T --base32hex -d | od -An -c
printf 'MFR' | $T --base32hex -di | od -An -c
printf 'M' | $T --base32hex -d | od -An -c
printf 'M' | $T --base32hex -di | od -An -c
printf 'MFRGG===MFRGG===' | $T --base32hex -d | od -An -c
printf 'MFRGG===MFRGG===' | $T --base32hex -di | od -An -c
printf 'MFRGGZA=' | $T --base32hex -d | od -An -c
printf 'MFRGGZA=' | $T --base32hex -di | od -An -c
printf 'MFRGG=' | $T --base32hex -d | od -An -c
printf 'MFRGG=' | $T --base32hex -di | od -An -c
printf 'MFRGGZ==' | $T --base32hex -d | od -An -c
printf 'MFRGGZ==' | $T --base32hex -di | od -An -c
printf 'MFRGGZ' | $T --base32hex -d | od -An -c
printf 'MFRGGZ' | $T --base32hex -di | od -An -c
printf 'MFRGGZD' | $T --base32hex -d | od -An -c
printf 'MFRGGZD' | $T --base32hex -di | od -An -c
printf 'MFRGGZA' | $T --base32hex -d | od -An -c
printf 'MFRGGZA' | $T --base32hex -di | od -An -c
printf 'ME=====\n=' | $T --base32hex -d | od -An -c
printf 'ME=====\n=' | $T --base32hex -di | od -An -c
printf 'ME==' | $T --base32hex -d | od -An -c
printf 'ME==' | $T --base32hex -di | od -An -c
printf '0189ABUV' | $T --base32hex -d | od -An -c
printf '0189ABUV' | $T --base32hex -di | od -An -c
printf '01' | $T --base32hex -d | od -An -c
printf '01' | $T --base32hex -di | od -An -c
printf 'ME======M' | $T --base32hex -d | od -An -c
printf 'ME======M' | $T --base32hex -di | od -An -c
printf 'ME======\n' | $T --base32hex -d | od -An -c
printf 'ME======\n' | $T --base32hex -di | od -An -c
printf 'AA=AAAAA' | $T --base32hex -d | od -An -c
printf 'AA=AAAAA' | $T --base32hex -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base16 | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base16 q | $T --base16 -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base16 -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base16 -w 1
seq 1 200 | $T --base16 -w 0 | tail -c 3
seq 1 200 | $T --base16 -w 3 | $T --base16 -d | head -3
seq 1 200 | $T --base16 | sed 's/$/\r/' | $T --base16 -d | head -3
seq 1 200 | $T --base16 | sed 's/$/\r/' | $T --base16 -di | tail -3
seq 1 200 | $T --base16 | sed '3s/./*/7' | $T --base16 -d | od -c | tail -3
seq 1 200 | $T --base16 | sed '3s/./*/7' | $T --base16 -di | od -c | tail -3
seq 1 200 | $T --base16 | head -c 301 | $T --base16 -d | od -c | tail -3
seq 1 30000 | $T --base16 | sed '1999s/./ /9' | $T --base16 -d | md5sum
(printf 'a'; $T --base16 b) | $T --base16 -d | od -c | tail -3
printf '\0' | $T --base16 -d
printf '\0\0\0\0\0\0\0\0' | $T --base16 -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base16
printf '=' | $T --base16 -d
printf '========' | $T --base16 -d
$T --base16 -d b
$T --base16 -d d
$T --base16 -d nofile
$T --base16 -d e
$T --base16 -d < e
$T --base16 b | $T --base16 -d > /dev/full
$T --base16 -w 1 z > /dev/full
seq 1 3000 | $T --base16 -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base16 /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base16 -d | head -c 100 | od -c
$T --base16 <&-
$T --base16 f >&-
$T --base16 -w -1 f
$T --base16 -w +5 f
$T --base16 -w ' 5' f
$T --base16 -w 5k f
$T --base16 -w '' f
$T --base16 -w 99999999999999999999 f
$T --base16 -w 9223372036854775807 f
$T --base16 --wrap f
$T --base16 --wrap=5 --wrap=6 b
$T --base16 --dec f
$T --base16 -id f
$T --base16 -d f f e
$T --base16 -D f
$T --base16 -- f
$T --base16 ''
printf '4' | $T --base16 -d | od -An -c
printf '4' | $T --base16 -di | od -An -c
printf '41' | $T --base16 -d | od -An -c
printf '41' | $T --base16 -di | od -An -c
printf '414' | $T --base16 -d | od -An -c
printf '414' | $T --base16 -di | od -An -c
printf '414g' | $T --base16 -d | od -An -c
printf '414g' | $T --base16 -di | od -An -c
printf 'aA' | $T --base16 -d | od -An -c
printf 'aA' | $T --base16 -di | od -An -c
printf '4\n1' | $T --base16 -d | od -An -c
printf '4\n1' | $T --base16 -di | od -An -c
printf '41*42' | $T --base16 -d | od -An -c
printf '41*42' | $T --base16 -di | od -An -c
printf '4 1' | $T --base16 -d | od -An -c
printf '4 1' | $T --base16 -di | od -An -c
printf 'G0' | $T --base16 -d | od -An -c
printf 'G0' | $T --base16 -di | od -An -c
printf '0G' | $T --base16 -d | od -An -c
printf '0G' | $T --base16 -di | od -An -c
printf '0x41' | $T --base16 -d | od -An -c
printf '0x41' | $T --base16 -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base2msbf | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base2msbf q | $T --base2msbf -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base2msbf -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base2msbf -w 1
seq 1 200 | $T --base2msbf -w 0 | tail -c 3
seq 1 200 | $T --base2msbf -w 3 | $T --base2msbf -d | head -3
seq 1 200 | $T --base2msbf | sed 's/$/\r/' | $T --base2msbf -d | head -3
seq 1 200 | $T --base2msbf | sed 's/$/\r/' | $T --base2msbf -di | tail -3
seq 1 200 | $T --base2msbf | sed '3s/./*/7' | $T --base2msbf -d | od -c | tail -3
seq 1 200 | $T --base2msbf | sed '3s/./*/7' | $T --base2msbf -di | od -c | tail -3
seq 1 200 | $T --base2msbf | head -c 301 | $T --base2msbf -d | od -c | tail -3
seq 1 30000 | $T --base2msbf | sed '1999s/./ /9' | $T --base2msbf -d | md5sum
(printf 'a'; $T --base2msbf b) | $T --base2msbf -d | od -c | tail -3
printf '\0' | $T --base2msbf -d
printf '\0\0\0\0\0\0\0\0' | $T --base2msbf -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base2msbf
printf '=' | $T --base2msbf -d
printf '========' | $T --base2msbf -d
$T --base2msbf -d b
$T --base2msbf -d d
$T --base2msbf -d nofile
$T --base2msbf -d e
$T --base2msbf -d < e
$T --base2msbf b | $T --base2msbf -d > /dev/full
$T --base2msbf -w 1 z > /dev/full
seq 1 3000 | $T --base2msbf -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base2msbf /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base2msbf -d | head -c 100 | od -c
$T --base2msbf <&-
$T --base2msbf f >&-
$T --base2msbf -w -1 f
$T --base2msbf -w +5 f
$T --base2msbf -w ' 5' f
$T --base2msbf -w 5k f
$T --base2msbf -w '' f
$T --base2msbf -w 99999999999999999999 f
$T --base2msbf -w 9223372036854775807 f
$T --base2msbf --wrap f
$T --base2msbf --wrap=5 --wrap=6 b
$T --base2msbf --dec f
$T --base2msbf -id f
$T --base2msbf -d f f e
$T --base2msbf -D f
$T --base2msbf -- f
$T --base2msbf ''
printf '0' | $T --base2msbf -d | od -An -c
printf '0' | $T --base2msbf -di | od -An -c
printf '01000001' | $T --base2msbf -d | od -An -c
printf '01000001' | $T --base2msbf -di | od -An -c
printf '010000010' | $T --base2msbf -d | od -An -c
printf '010000010' | $T --base2msbf -di | od -An -c
printf '0100\n0001' | $T --base2msbf -d | od -An -c
printf '0100\n0001' | $T --base2msbf -di | od -An -c
printf '01000001x' | $T --base2msbf -d | od -An -c
printf '01000001x' | $T --base2msbf -di | od -An -c
printf '0100000201000001' | $T --base2msbf -d | od -An -c
printf '0100000201000001' | $T --base2msbf -di | od -An -c
printf '2' | $T --base2msbf -d | od -An -c
printf '2' | $T --base2msbf -di | od -An -c
printf '0100 0001' | $T --base2msbf -d | od -An -c
printf '0100 0001' | $T --base2msbf -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --base2lsbf | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --base2lsbf q | $T --base2lsbf -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --base2lsbf -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --base2lsbf -w 1
seq 1 200 | $T --base2lsbf -w 0 | tail -c 3
seq 1 200 | $T --base2lsbf -w 3 | $T --base2lsbf -d | head -3
seq 1 200 | $T --base2lsbf | sed 's/$/\r/' | $T --base2lsbf -d | head -3
seq 1 200 | $T --base2lsbf | sed 's/$/\r/' | $T --base2lsbf -di | tail -3
seq 1 200 | $T --base2lsbf | sed '3s/./*/7' | $T --base2lsbf -d | od -c | tail -3
seq 1 200 | $T --base2lsbf | sed '3s/./*/7' | $T --base2lsbf -di | od -c | tail -3
seq 1 200 | $T --base2lsbf | head -c 301 | $T --base2lsbf -d | od -c | tail -3
seq 1 30000 | $T --base2lsbf | sed '1999s/./ /9' | $T --base2lsbf -d | md5sum
(printf 'a'; $T --base2lsbf b) | $T --base2lsbf -d | od -c | tail -3
printf '\0' | $T --base2lsbf -d
printf '\0\0\0\0\0\0\0\0' | $T --base2lsbf -di
printf '\377\377\377\377\377\377\377\377\377' | $T --base2lsbf
printf '=' | $T --base2lsbf -d
printf '========' | $T --base2lsbf -d
$T --base2lsbf -d b
$T --base2lsbf -d d
$T --base2lsbf -d nofile
$T --base2lsbf -d e
$T --base2lsbf -d < e
$T --base2lsbf b | $T --base2lsbf -d > /dev/full
$T --base2lsbf -w 1 z > /dev/full
seq 1 3000 | $T --base2lsbf -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --base2lsbf /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --base2lsbf -d | head -c 100 | od -c
$T --base2lsbf <&-
$T --base2lsbf f >&-
$T --base2lsbf -w -1 f
$T --base2lsbf -w +5 f
$T --base2lsbf -w ' 5' f
$T --base2lsbf -w 5k f
$T --base2lsbf -w '' f
$T --base2lsbf -w 99999999999999999999 f
$T --base2lsbf -w 9223372036854775807 f
$T --base2lsbf --wrap f
$T --base2lsbf --wrap=5 --wrap=6 b
$T --base2lsbf --dec f
$T --base2lsbf -id f
$T --base2lsbf -d f f e
$T --base2lsbf -D f
$T --base2lsbf -- f
$T --base2lsbf ''
printf '0' | $T --base2lsbf -d | od -An -c
printf '0' | $T --base2lsbf -di | od -An -c
printf '01000001' | $T --base2lsbf -d | od -An -c
printf '01000001' | $T --base2lsbf -di | od -An -c
printf '010000010' | $T --base2lsbf -d | od -An -c
printf '010000010' | $T --base2lsbf -di | od -An -c
printf '0100\n0001' | $T --base2lsbf -d | od -An -c
printf '0100\n0001' | $T --base2lsbf -di | od -An -c
printf '01000001x' | $T --base2lsbf -d | od -An -c
printf '01000001x' | $T --base2lsbf -di | od -An -c
printf '0100000201000001' | $T --base2lsbf -d | od -An -c
printf '0100000201000001' | $T --base2lsbf -di | od -An -c
printf '2' | $T --base2lsbf -d | od -An -c
printf '2' | $T --base2lsbf -di | od -An -c
printf '0100 0001' | $T --base2lsbf -d | od -An -c
printf '0100 0001' | $T --base2lsbf -di | od -An -c

# Damaged and unusual input
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 75 76 77 113 114 115 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i | $T --z85 | md5sum; done
for i in 1 2 3 4 5 6 7 8 9 10 55 56 57 58 30719 30720 30721 61440 70001; do seq 1 20000 | head -c $i > q; $T --z85 q | $T --z85 -d | cmp - q; done
for w in 1 2 3 4 5 7 8 75 77 1000 99999; do seq 1 200 | $T --z85 -w $w | md5sum; done
seq 1 5 | head -c 8 | $T --z85 -w 1
seq 1 200 | $T --z85 -w 0 | tail -c 3
seq 1 200 | $T --z85 -w 3 | $T --z85 -d | head -3
seq 1 200 | $T --z85 | sed 's/$/\r/' | $T --z85 -d | head -3
seq 1 200 | $T --z85 | sed 's/$/\r/' | $T --z85 -di | tail -3
seq 1 200 | $T --z85 | sed '3s/./*/7' | $T --z85 -d | od -c | tail -3
seq 1 200 | $T --z85 | sed '3s/./*/7' | $T --z85 -di | od -c | tail -3
seq 1 200 | $T --z85 | head -c 301 | $T --z85 -d | od -c | tail -3
seq 1 30000 | $T --z85 | sed '1999s/./ /9' | $T --z85 -d | md5sum
(printf 'a'; $T --z85 b) | $T --z85 -d | od -c | tail -3
printf '\0' | $T --z85 -d
printf '\0\0\0\0\0\0\0\0' | $T --z85 -di
printf '\377\377\377\377\377\377\377\377\377' | $T --z85
printf '=' | $T --z85 -d
printf '========' | $T --z85 -d
$T --z85 -d b
$T --z85 -d d
$T --z85 -d nofile
$T --z85 -d e
$T --z85 -d < e
$T --z85 b | $T --z85 -d > /dev/full
$T --z85 -w 1 z > /dev/full
seq 1 3000 | $T --z85 -w0 | (head -c 10; cat > /dev/null)
[nostderr] $T --z85 /dev/zero | head -c 100
[nostderr] yes AAAAAAAA | $T --z85 -d | head -c 100 | od -c
$T --z85 <&-
$T --z85 f >&-
$T --z85 -w -1 f
$T --z85 -w +5 f
$T --z85 -w ' 5' f
$T --z85 -w 5k f
$T --z85 -w '' f
$T --z85 -w 99999999999999999999 f
$T --z85 -w 9223372036854775807 f
$T --z85 --wrap f
$T --z85 --wrap=5 --wrap=6 b
$T --z85 --dec f
$T --z85 -id f
$T --z85 -d f f e
$T --z85 -D f
$T --z85 -- f
$T --z85 ''
printf 'hello' | $T --z85 -d | od -An -c
printf 'hello' | $T --z85 -di | od -An -c
printf 'hell' | $T --z85 -d | od -An -c
printf 'hell' | $T --z85 -di | od -An -c
printf 'hel\nlo' | $T --z85 -d | od -An -c
printf 'hel\nlo' | $T --z85 -di | od -An -c
printf 'hello*' | $T --z85 -d | od -An -c
printf 'hello*' | $T --z85 -di | od -An -c
printf 'hello wor' | $T --z85 -d | od -An -c
printf 'hello wor' | $T --z85 -di | od -An -c
printf '#####' | $T --z85 -d | od -An -c
printf '#####' | $T --z85 -di | od -An -c
printf '%%%%nSc1' | $T --z85 -d | od -An -c
printf '%%%%nSc1' | $T --z85 -di | od -An -c
printf '%%%%nSc0' | $T --z85 -d | od -An -c
printf '%%%%nSc0' | $T --z85 -di | od -An -c
printf '%%%%nSc' | $T --z85 -d | od -An -c
printf '%%%%nSc' | $T --z85 -di | od -An -c
printf 'hellohell' | $T --z85 -d | od -An -c
printf 'hellohell' | $T --z85 -di | od -An -c
printf 'he llo' | $T --z85 -d | od -An -c
printf 'he llo' | $T --z85 -di | od -An -c
printf '~~~~~' | $T --z85 -d | od -An -c
printf '~~~~~' | $T --z85 -di | od -An -c
printf 'hello\"' | $T --z85 -d | od -An -c
printf 'hello\"' | $T --z85 -di | od -An -c

# Choosing the code
$T --base64 --base32 f
$T --z85 --base16 -d f
$T -d f
$T -w x f
$T --base f
$T --base2 f
$T --base6 f
$T --z f
$T --base64=1 f
$T f --base64 f
