!setup
echo a > a; echo b > b; mkdir d; ln -s a sl
!end
$T a c
$T a b
$T a
$T
$T a b c
$T nofile c
$T sl c
$T d c
$T a d/x
$T a nodir/x
$T --bogus
$T -- a c
