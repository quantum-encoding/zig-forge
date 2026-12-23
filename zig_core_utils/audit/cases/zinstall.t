!setup
printf 'hello\n' > a; printf 'b\n' > b; mkdir d; chmod 600 a; touch -d 2001-01-01 a; ln -s a sl
!end
$T a c
$T a b
$T a b d
$T a d
$T -m 644 a c
$T -m u=rwx,go=r a c
$T -m 4755 a c
$T -m bogus a c
$T -d x/y/z
$T -d -m 700 x/y
$T -d d
$T -dv x/y
$T -D a x/y/c
$T -D -t x/y a b
$T -t d a b
$T -t nodir a
$T -p a c
$T -v a c
$T -v a b
$T -b a b
$T -S .x a b
$T -C a b; $T -C a b
$T -T a d
$T a nodir/c
$T nofile c
$T a
$T
$T d c
$T sl c
ln -s b tl; $T a tl
$T a a
[root] $T -o 3 -g 4 a c
[root] $T -o daemon -g daemon a c
[root] $T -o nosuchuser a c
[root] $T -d -o daemon x/y
$T -g nosuch a c
$T -s /usr/bin/true c; test $(stat -c %s c) -le $(stat -c %s /usr/bin/true) && echo ok; rm c
$T --bogus a c
$T a b c
umask 077; $T a c; $T -d q/r
$T /dev/null c
echo x | $T /dev/stdin c
ln b hb; $T a b; cat hb
$T -m 755 a /dev/full/x
$T a ./a; cat a
ln a h; $T a h; cat a
$T a sl; cat a
