!setup
printf 'hello world\nfoo\n' > f; printf 'no nl' > g; : > e; mkdir d; printf 'h\303\251llo \344\270\255\n\377\376 x\n' > u; printf 'a\tb\r\fc\vd \n' > w
!end
$T f
$T -l f
$T -w f
$T -c f
$T -m f
$T -L f
$T f g e
$T < f
cat f | $T
$T - < f
$T f - < g
$T -lw f
$T -cl f
$T u
$T -m u
$T -L u
[utf8] $T -m u
[utf8] $T -L u
[utf8] $T -mlwcL u
[utf8] printf 'a\302\240b \342\200\203c\n' | $T -w
$T w
$T -L w
$T nofile
$T nofile f
$T d
$T d f
$T --total=always f
$T --total=never f g
$T --total=only f g
$T --total=bogus f
printf 'f\0g\0' | $T --files0-from=-
printf 'f\0g\0' > l; $T --files0-from=l
printf 'f\0\0g' | $T --files0-from=-
$T --files0-from=l f
$T --bogus
seq 1 300000 | $T
truncate -s 3G big; $T -c big
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' | $T
$T /proc/version | wc -l
$T -c /proc/version | wc -l
(head -c 3 > /dev/null; $T -c) < f
$T f > /dev/full
seq 1 2000000 > big; $T big
