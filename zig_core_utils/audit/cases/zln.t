!setup
echo a > a; echo b > b; mkdir d; ln -s a sl; ln -s nowhere dang; ln -s d dl
!end
$T a c
$T -s a c
$T a b
$T -f a b
$T -sf a b
$T -s a b
$T a
$T -s d/x
$T -s a d
$T a d
$T a b d
$T -s a b d
$T -t d a b
$T -T a d
$T -sfn a dl
$T -sf a dl
$T -sfT a dl
$T d c
$T sl c
$T -P sl c
$T -L sl c
$T dang c
$T -L dang c
$T nofile c
$T -s nofile c
$T -sr a d/c
$T -sr d/../a d/c
$T -r a c
$T -v a c
$T -sv a c
$T -b a b
$T --backup=numbered -f a b
$T -S .z -f a b
$T -i a b < /dev/null
echo y | $T -i a b
$T -f a a
$T -sf a a
$T a a
$T -f a hard; $T -f a hard
$T
$T --bogus
$T a b c
$T a nodir/c
$T -s '' c
$T -- a c
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 l1 <&- >&- 2>&-; cat l1 in1
