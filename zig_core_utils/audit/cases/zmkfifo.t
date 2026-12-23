!setup
echo a > a; mkdir d
!end
$T p
$T p q
$T a
$T -m 600 p
$T -m u=rw p
$T -m 1777 p
$T -m bogus p
$T
$T nodir/p
$T a p
umask 077; $T p
umask 077; $T -m 666 p
$T --bogus
