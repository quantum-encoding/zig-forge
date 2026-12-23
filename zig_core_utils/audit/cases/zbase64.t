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
