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
# Operands
$T -T a
$T -T a b c
$T -T -t d a
$T -t d -t d a
$T -t b a
$T -d
$T -d -s x
$T -d -t d x
$T a b nodir
$T a b sl
$T a d b; ls d
$T '' c
$T a ''
$T a c/
$T a d/
# Modes, owners, backups
umask 077; $T -m +x a c
umask 077; $T -m =rw a c
$T -m 2755 a c
$T -m '' a c
$T -m u+x -d d x
chmod 2750 d; $T -d d
chmod 2750 d; $T -d -m 700 d
chmod 2750 d; $T -d -m 00700 d
chmod 2750 d; $T -d d/x; $T -d -m 750 d/y
[root] $T -o 5 -g 6 -m 6755 a c
[root] $T -o daemon -m 4755 a c
[root] $T -o 4294967295 a c
[root] $T -g 99999999999 a c
[root] $T -o +5 a c
[root] $T -d -o 5 -g 6 -m 2770 x/y
[root] $T -d -o 5 d
$T -o root a c
$T -d -o root x
$T -bv a b
$T --backup=numbered a b; $T --backup=numbered a b
$T -S .old a b
$T -b a sl
$T --backup=numbered b d; $T --backup=numbered a d/b
$T -vD a x/y/c
$T -vD -t x/y a b
$T -vd x/y x/z d
$T -Dv a c
$T -D a b/c
# What is replaced and what is not
ln -s a l; $T b l; cat a
ln b hb; $T a b; stat -c %h hb
chmod 444 b; $T a b
chmod 555 d; $T a d
chmod 555 d; $T -d d/x
mkfifo p; (echo hi > p) & $T p c; wait; cat c
mkfifo p; $T a p
$T d a c d2
$T a d nofile b d
chmod 000 a; $T a c
$T -v a a2 >/dev/full
mkdir e; echo 2 > e/a; $T a e/a d
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; head -c 200000 /dev/zero > big; $T big m/f; stat -c '%a' m/f; umount m
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; head -c 200000 /dev/zero > big; echo old > m/f; $T -b big m/f; ls m; umount m
# Comparing
$T -C a c; touch -d 2002-02-02 c; $T -Cv a c; stat -c %Y c
$T -C a c; echo hallo > c; $T -Cv a c
$T -m 600 a c; $T -Cv a c
$T -C -p a c
$T -C -s a c
$T -C -m 4755 a c
# Stripping
$T --strip-program=true a c
$T -s --strip-program=true a c
$T -s --strip-program=false a c; ls
$T -s --strip-program=/nonexistent a c; ls
$T -s --strip-program=true -p -m 750 a c; stat -c %Y c
printf '#!/bin/sh\nstat -c %%a "$1"\n' > st; chmod 755 st; $T -s --strip-program=./st -m 4755 a c
$T -s --strip-program=true a -- -x
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 <&-; cat out1
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 >&-; cat out1
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 2>&-; cat out1
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 <&- >&- 2>&-; cat out1
