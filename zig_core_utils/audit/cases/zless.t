# Keys and screens are compared at random with less by zless/test/compare_less.py, and pipes,
# signals and hostile text checked by zless/test/behaviour.py; these are the command line,
# output that is no terminal, LESS, several files, and what cannot be read.
!ref less
!setup
seq 1 60 > f; seq 101 112 > g; printf 'x' > n; mkdir d; touch e; printf 'a\n\n\n\nb\n\n\nc\n' > s; printf '\0\1\2bin' > bin
printf 'a\tb\n\033[31mred\033[0m\n' > c; python3 -c 'print("x" * 100 + "\n" + "y" * 40 + "\nz" * 8)' > w; seq 3 > t; printf 'one Foo\ntwo foo\nthree\n' > p
!end
# Not on a terminal everything is copied.
$T f
$T f g
$T < f
cat f | $T
cat f | $T -
cat f | $T g -
$T n
$T e
$T bin
$T bin c | md5sum
$T -f bin
$T c
$T -R c
$T d
$T d g
$T -f d
$T nofile
$T nofile g
$T f nofile
$T +5 f
$T +/2. f
$T -N f
$T -S w
$T -s s
$T -x4 c
$T -p 5 f
$T -E f
$T -e f
$T -F f
$T -X f
$T -M f
$T -- f
$T f -N
$T --bogus f < /dev/null
$T -Y f < /dev/null
$T -x f < /dev/null
$T --version | wc -l | sed 's/[1-9][0-9]*/n/'
$T --help > /dev/null
$T f > /dev/full
$T f >&-
$T f | head -1
$T <&-
chmod 0 f; $T f
LESS=-N $T f
LESS=N $T f
LESS='-N$-S' $T f
LESS=-Y $T f < /dev/null
LESSOPEN='|echo opened %s' $T g
LESSOPEN='touch opened' $T g; ls
PAGER=cat LESSCLOSE='touch closed' $T g; ls
yes | $T | head -c 10
head -c 50000000 /dev/zero | tr '\0' x | $T | wc -c
seq 300000 | $T | md5sum
mkfifo q; seq 9 > q & $T q
ln -s f l; $T l
ln -s nofile l; $T l
$T /proc/self/status | wc -l | sed 's/[1-9][0-9]*/n/'
# On a terminal: the first screen, a few keys, and how it ends.
python3 $AUDIT/screen.py 8 60 'q' $T f
python3 $AUDIT/screen.py 8 60 ' bGgq' $T f
python3 $AUDIT/screen.py 8 60 'q' $T -N f
python3 $AUDIT/screen.py 8 60 'q' $T -S w
python3 $AUDIT/screen.py 8 60 'q' $T w
python3 $AUDIT/screen.py 8 60 'q' $T -s s
python3 $AUDIT/screen.py 8 60 'q' $T -M f
python3 $AUDIT/screen.py 8 60 'q' $T -m f
python3 $AUDIT/screen.py 8 60 'q' $T +20 f
python3 $AUDIT/screen.py 8 60 'q' $T +G f
python3 $AUDIT/screen.py 8 60 'q' $T +/33 f
python3 $AUDIT/screen.py 8 60 'q' $T -p 33 f
python3 $AUDIT/screen.py 8 60 'q' $T -i -p foo p
python3 $AUDIT/screen.py 8 60 'q' $T -x4 c
python3 $AUDIT/screen.py 8 60 'q' $T -R c
python3 $AUDIT/screen.py 8 60 'nq' $T bin
python3 $AUDIT/screen.py 8 60 'q' $T -f bin
python3 $AUDIT/screen.py 8 60 '' $T -F t
python3 $AUDIT/screen.py 8 60 'q' $T -F f
python3 $AUDIT/screen.py 8 60 '' $T -FX t
python3 $AUDIT/screen.py 8 60 '  ' $T -E t
python3 $AUDIT/screen.py 8 60 'G  ' $T -e f
python3 $AUDIT/screen.py 8 60 'q' $T e
python3 $AUDIT/screen.py 8 60 'q' $T n
python3 $AUDIT/screen.py 8 60 ':n:pq' $T f g
python3 $AUDIT/screen.py 8 60 ':xq' $T f g
python3 $AUDIT/screen.py 8 60 '\rq' $T nofile f
python3 $AUDIT/screen.py 8 60 '' $T nofile
python3 $AUDIT/screen.py 8 60 '' $T d
python3 $AUDIT/screen.py 8 60 'q' $T '-~' t
python3 $AUDIT/screen.py 8 60 '/55\rnq' $T f
python3 $AUDIT/screen.py 8 60 '/zzz\r\rq' $T f
python3 $AUDIT/screen.py 8 60 '50%q' $T f
python3 $AUDIT/screen.py 8 60 '=q' $T f
LESS=-N python3 $AUDIT/screen.py 8 60 'q' $T f
LESS=-F python3 $AUDIT/screen.py 8 60 '' $T t
seq 60 > a; python3 $AUDIT/screen.py 8 60 'q' sh -c 'cat a | $T'
python3 $AUDIT/screen.py 8 60 'Gq' sh -c 'seq 60 | $T -N'
python3 $AUDIT/screen.py 3 20 ' q' $T w
[utf8] printf 'h\303\251llo \344\270\255\346\226\207\n\377\n' > u; python3 $AUDIT/screen.py 8 60 'q' $T u
