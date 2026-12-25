# Texts, styles and white space options are compared at random by zdiff/test/compare_gnu.py;
# these are the command line, names, folders, links, special files and errors.
!ref diff
!setup
seq 20 > a; seq 20 | sed 's/^5$/five/; 12d; 18a\new' > b; cp a same; printf 'x\ny' > nonl; printf 'x\ny\n' > nl; touch e; printf 'a\0b\n' > bin; printf 'a\0c\n' > bin2
mkdir -p d1/sub d2/sub d1/only; cp a d1/f; cp b d2/f; cp a d1/s; cp a d2/s; echo 1 > d1/one; echo 2 > d2/two; echo k > d1/only/k; cp a d1/sub/g; cp b d2/sub/g; echo x > d1/kind; mkdir d2/kind
ln -s a la; ln -s b lb; ln -s nofile ld; ln -s d1 ldir; printf '*.o\nf\n' > pats
printf 'int f(void)\n{\n\n\n\n\n  return 1;\n}\n' > c1; printf 'int f(void)\n{\n\n\n\n\n  return 2;\n}\n' > c2
find . -exec touch -h -d '2001-02-03 04:05:06.789 UTC' {} +; export TZ=UTC
!end
$T a b
$T a same
$T -s a same
$T -q a b
$T -q a same
$T -sq a b
$T a a
$T --normal a b
$T -u a b
$T -c a b
$T -U1 a b
$T -U 0 a b
$T -C1 a b
$T -C 0 a b
$T --unified a b
$T --unified=2 a b
$T --context a b
$T --context=2 a b
$T -1 -u a b
$T -u5 a b
$T -12u a b
$T -5 a b
$T -u -c a b
$T -u --normal a b
$T -U x a b
$T -U -1 a b
$T -U '' a b
$T -U 99999999999999999999999 a b
$T --label L1 -u a b
$T --label L1 --label L2 -u a b
$T --label L1 --label L2 --label L3 -u a b
$T --label L1 --label L2 -q a b
$T --label L1 --label L2 -s a same
$T -L L1 -L L2 -c a b
$T -p -u c1 c2
$T -up -U1 c1 c2
$T -F '^int' -U1 c1 c2
$T -F '[' -u c1 c2
$T -I '^five$' a b
$T -I 'five\|new\|^[0-9]*$' a b
$T -I '[' a b
$T a nofile
$T nofile a
$T nofile nofile
$T nofile nofile2
$T -N a nofile
$T -N nofile a | head -3
$T -N nofile nofile2
$T -P a nofile
$T a
$T
$T a b c
$T --bogus a b
$T --unif a b
$T --no-such=1 a b
$T --brief=1 a b
$T -K a b
$T a d1
$T d1/f d2
$T d1 a
$T d1 f
$T nl d1
$T d1 d2
$T d1 d1
$T -s d1 d1
$T -r d1 d2
$T -rq d1 d2
$T -rs d1 d2
$T -ru d1 d2
$T -rN d1 d2
$T -ruN d1 d2
$T -rP d1 d2
$T -ruP d1 d2
$T -rx f d1 d2
$T -rx 'on*' d1 d2
$T -r -x f -x sub d1 d2
$T -rX pats d1 d2
$T -rX nofile d1 d2
$T -X - -r d1 d2 < pats
$T -r -S one d1 d2
$T -r -S s d1 d2
$T -r --label x --label y -u d1 d2
$T d1/ d2/
$T -r d1/ d2//
$T -r d1 nofile
$T -rN d1 nofile
$T -rN nofile d1
$T -ruN d1/only nofile
$T la a
$T la lb
$T -u la lb
$T --no-dereference la lb
$T --no-dereference la la
$T --no-dereference la a
$T --no-dereference -u la lb
$T ld a
$T --no-dereference ld a
$T -r ldir d1
$T --no-dereference ldir d1
ln -s ../a d1/k; ln -s ../b d2/k; $T -r d1 d2
ln -s ../a d1/k; ln -s ../b d2/k; $T -r --no-dereference d1 d2
ln -s ../a d1/k; ln -s ../a d2/k; $T -rs --no-dereference d1 d2
ln -s . d1/loop; ln -s . d2/loop; $T -r d1 d2 | head -20
ln -s .. d1/sub/up; ln -s .. d2/sub/up; $T -rq d1 d2 2>&1 | head -5
$T nl nonl
$T nonl nl
$T -u nl nonl
$T -c nonl nl
$T e a | head -4
$T -u e a | head -5
$T -u a e | tail -3
$T bin bin2
$T bin bin
$T -q bin bin2
$T -a bin bin2
$T --text -u bin bin2
$T bin a
$T -s bin bin
$T - a < b
$T a - < b
$T - - < a
$T -u - a < b | sed 1d
$T - d1 < a
$T - d1/f < a
$T a - <&-
$T <(cat a) <(cat b)
$T a <(cat a)
mkfifo p; cat a > p & $T a p
mkfifo d1/p d2/p; $T -r d1 d2
mkfifo d1/p; $T -r d1 d2
$T a /dev/null | head -3
$T -u /dev/null a | sed 2d | head -5
$T /dev/null /dev/null
$T a b > /dev/full
$T a same > /dev/full
$T -s a same > /dev/full
$T -q a b > /dev/full
$T a b >&-
chmod 0 b; $T a b
chmod 0 b; $T -q a b
chmod 0 d2/f; $T -r d1 d2
chmod 0 d2/sub; $T -r d1 d2; chmod 755 d2/sub
chmod 0 d2/sub; $T -rN d1 d2; chmod 755 d2/sub
$T --color a b
$T --color=always a b
$T --color=always -u a b
$T --color=always -c a b
$T --color=never a b
$T --color=auto a b
$T --color=bad a b
$T --color=always -r d1 d2
$T --color=always --palette='ad=33:de=35' a b
$T --color=always --palette='rs=0:hd=1;4:ad=33:de=35:ln=36' -u a b
$T --color=always --palette=bad a b
$T --color=always --palette='zz=1' a b
$T --color=always --palette='ad' a b
printf 'a\tb\n' > t1; printf 'a\tc\n' > t2; $T -t t1 t2
printf 'a\tb\n' > t1; printf 'a\tc\n' > t2; $T -T t1 t2
printf 'a\tb\n' > t1; printf 'a\tc\n' > t2; $T -tT --tabsize=3 -u --label 1 --label 2 t1 t2
$T --tabsize=0 a b
$T --tabsize=x a b
$T --horizon-lines=5 a b
$T --horizon-lines=x a b
$T --speed-large-files a b
$T -H a b
$T -d a b
$T --minimal a b
$T --strip-trailing-cr a <(sed 's/$/\r/' a)
$T a <(sed 's/$/\r/' a) | head -3
$T -i <(echo ABC) <(echo abc)
$T -w <(echo 'a b') <(echo 'ab')
$T -b <(echo 'a  b ') <(echo 'a b')
$T -B <(printf 'a\n\n\nb\n') <(printf 'a\nb\n')
$T -Z <(echo 'a ') <(echo a)
$T -E <(printf 'a\tb\n') <(echo 'a       b')
$T -v | head -1 | wc -l
$T --help > /dev/null
$T --help > /dev/full
mv a 'a b'; $T -u 'a b' b
mv a $'a\tb'; $T -u $'a\tb' b
mv a $'a\nb'; $T -u $'a\nb' b
mv a 'a"b'; $T -u 'a"b' b
mv a 'a\b'; $T -c 'a\b' b
mv a é; $T -u é b
[utf8] mv a é; $T -u é b
mv a $'\xff'; $T -u $'\xff' b
mv d1 'd 1'; $T -r 'd 1' d2
mv d1 "d'1"; $T -r "d'1" d2
mv d1/one $'d1/o\nne'; $T -r d1 d2
$T -- a b
mv a -a; $T -- -a b
mv a -a; $T ./-a b
$T a b --
$T a -q b
POSIXLY_CORRECT=1 $T -u a b | head -2
POSIXLY_CORRECT=1 $T a -q b
TZ=America/New_York $T -u a b | head -2
TZ=Asia/Kolkata $T -c a b | head -2
TZ=Nowhere/Bogus $T -u a b | head -2
touch -d '1950-01-01 UTC' a; $T -u a b | head -2
touch -d '2300-01-01 UTC' a; $T -u a b | head -2
$T -u /proc/self/status /dev/null > /dev/null
$T /proc/cpuinfo /proc/cpuinfo
$T -q /proc/meminfo /dev/null
$T --from-file=a b same
$T --ignore-file-name-case -r d1 d2
echo z > d1/ABC; echo y > d2/abc; $T -r d1 d2
echo z > d1/ABC; echo y > d2/abc; $T --ignore-file-name-case -r d1 d2
echo z > d1/ABC; echo y > d2/abc; $T --ignore-file-name-case --no-ignore-file-name-case -r d1 d2
mkdir d1/.h; echo h > d1/.h/x; $T -r d1 d2
$T -ruN d1 d2 | (cp -r d1 w; cd w; mv kind ..; patch -sp1; echo $?; diff -r . ../d2)
[nostderr] ulimit -v 200000; head -c 600000000 /dev/zero | $T - a > /dev/null
head -c 3000000 /dev/zero | tr '\0' x > w1; (cat w1; echo) > w2; $T w1 w2 | wc -c
seq 200000 > w1; seq 0 3 600000 > w2; $T w1 w2 | wc -l > /dev/null; echo ${PIPESTATUS[@]}
seq 100000 | awk '{print $1%7}' > w1; seq 100000 | awk '{print $1%11}' > w2; timeout 20 $T -q w1 w2; timeout 20 $T w1 w2 > o; echo $?
seq 300000 > w1; $T w1 e | head -1
