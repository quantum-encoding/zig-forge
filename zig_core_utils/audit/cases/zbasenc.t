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
