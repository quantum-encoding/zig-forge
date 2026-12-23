!setup
printf 'hello\n' > a; printf 'old content that is longer\n' > b; chmod 640 a; touch -d '2001-02-03 04:05:06.123456789' a
mkdir -p d/sub e; echo x > d/x; echo y > d/sub/y; ln -s x d/lnk; ln -s nowhere dang; ln -s a sl; ln -s d dl
touch -d '2002-01-01' d/x; : > empty; ln d/x d/hard; chmod 700 d/sub
!end
$T a c
$T a b
$T -p a c
$T --preserve=mode a c
$T --preserve=timestamps a c
$T -a d dcopy
$T -r d dcopy
$T -R d e
$T -r d/. e
$T d e
$T a a
$T a sl
$T sl a; cat a
$T -f sl a; cat a
$T -P sl a; cat a
$T -a sl a; cat a
$T --remove-destination sl a; cat a
$T -b a sl; cat a
$T -s a sl
$T -sf a a; cat a
$T -lf a a; cat a
ln a h2; $T --remove-destination a h2; cat a h2
ln a h2; $T --remove-destination sl a; cat a h2
$T -b sl a; cat a; ls
$T -bP sl a; ls
$T -f a a; cat a
$T -bf a a; ls
$T --remove-destination a a; cat a
$T sl c
$T -P sl c
$T -d sl c
$T -L dang c
$T -r dang c
$T dl e
$T -rL d c
$T -rH dl c
$T -rP dl c
$T a b c
$T a b e
$T a b e -v
$T -v a c
$T -rv d c | sort
$T a nodir/c
$T a nodir/
$T a e/
$T nofile c
$T nofile a e
$T
$T a
$T -t e a b
$T -t nodir a
$T -T a e
$T -T d e -r
$T -n a b
$T -n a b; cat b
$T -u a b
$T -u b a
$T -i a b < /dev/null
echo y | $T -i a b
echo n | $T -i a b
$T -f a b
chmod 000 b; $T a b
chmod 000 b; $T -f a b
$T --remove-destination a sl
$T -b a b
$T --backup=numbered a b; $T --backup=numbered a b
$T -S .bak a b
$T -l a c
$T -s a c
$T -r -l d c
$T --parents d/sub/y e
[nofs] $T -r d d/sub
[nofs] $T -r d d
$T a dang
$T empty c
$T /dev/null c
$T -r /dev/null c
mkfifo p; $T -r p c
$T --attributes-only a b
$T --sparse=always a c
truncate -s 5M sp; $T --sparse=always sp c; test $(stat -c %b c) -lt 100 && echo sparse
truncate -s 5M sp; echo x >> sp; $T sp c; test $(stat -c %b c) -lt 100 && echo sparse
$T --reflink=auto a c
$T --reflink=never a c
$T -- a c
printf x > -x; $T -- -x c
$T --bogus a c
$T -Z a c
$T a c d
$T -x -r d c
$T a a e
$T a d/../a e
chmod 000 a; $T a c
chmod 000 d/sub; $T -r d c
chmod 555 e; $T a e
$T -r d/sub d/x e; ls -R e
$T --no-preserve=mode -p a c
$T --preserve=links -r d c
$T --preserve=all -r d c
$T --preserve=bogus a c
$T --strip-trailing-slashes -r d/ c
$T --update=none a b
$T --update=older b a
$T a /dev/full
$T -r a d c
mkdir c; echo z > c/d; $T -r d c
mkdir -p c/a; $T a c
[root] chown 5:6 a; $T a c
[root] chown 5:6 a; $T -p a c
[root] chmod 4755 a; chown 5:6 a; $T -p a c
chmod 4755 a; $T a c
chmod 4755 a; $T -p a c
[root] mknod n c 1 3; $T -r n c
[root] mknod n c 1 3; $T -a n c
head -c 3000000 /dev/zero | tr '\0' q > big; $T big c; cmp big c
echo data | $T /dev/stdin c
$T a e/new; $T a e/new/
umask 077; $T a c; $T -r d c2
$T --debug nofile c 2>/dev/null
$T sl dl/
$T -r dl c
$T -r dl/ c
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 <&-; cat out1
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 >&-; cat out1
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 2>&-; cat out1
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 <&- >&- 2>&-; cat out1
mkdir q1; echo 1 > q1/a; echo 2 > q1/b; $T -rv q1 q2 <&- >&- 2>&-; cat q2/a q2/b
# With standard streams closed, no file takes their place.
cd d 2>/dev/null; echo data > in1; $T -v in1 out1 >&-; cat out1; $T -v in1 out2 <&- >&- 2>&-; cat out2
