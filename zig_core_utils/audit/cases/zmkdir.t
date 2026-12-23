!setup
echo a > a; mkdir d; ln -s nowhere dang; ln -s d dl
!end
$T x
$T x y
$T d
$T -p d
$T -p x/y/z
$T x/y
$T -m 700 x
$T -m u=rwx,go= x
$T -m 1777 x
$T -m a-w x
$T -m =rwx,+t x
$T -p -m 700 x/y/z
$T -m 9 x
$T -m bogus x
$T -v x
$T -pv x/y/z
$T -pv d
$T a
$T -p a
$T -p a/x
$T a/x
$T dang
$T -p dang
$T -p dl/x
$T
$T ''
$T --bogus x
umask 077; $T x
umask 077; $T -p x/y
umask 777; $T -p x/y
umask 077; $T -m 755 x
umask 077; $T -p -m 755 x/y
chmod 2755 d; $T d/x
chmod 555 d; $T d/x
chmod 555 d; $T -p d/x/y
$T x/
$T -p x//y/
$T d x
$T -p x/../y
$T -- -x
$T -Z x
