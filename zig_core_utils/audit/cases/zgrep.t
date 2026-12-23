!ref grep
!setup
printf 'hello world\nfoo bar\nHello again\n\nabc123\nfoo.bar\n' > f; printf 'nothing\nfoo\n' > g; mkdir -p d/s; echo foo > d/x; echo foo > d/s/y; echo bar > d/z.c; printf 'bin\0foo\n' > b; : > e; printf 'foo' > n; printf 'foo\nabc\n' > pats
mkdir q; (cd q; printf 'hello world\nfoo bar\nHello again\n\nabc123\nfoo.bar\n' > f; printf 'nothing\nfoo\n' > g; mkdir -p d/s; echo foo > d/x; echo foo > d/s/y; echo bar > d/z.c; printf 'bin\0foo\n' > b; : > e; printf 'foo' > n; printf 'foo\nabc\n' > pats; printf 'x\377foo\nfoo\nbar\n' > i; printf 'l1\nfoo1\nl3\nl4\nfoo2\nfoo3\nl7\nl8\nl9\nfoo4\nl11\n' > c; printf 'a\0b\nfoo\nzfoo\0foo\nend\n' > b2; ln -s f sl; ln -s nowhere dl; ln -s d ds; printf 'a\nb\0c\nd\0' > z; printf 'foobar barfoo foo\nfoo_x foo-x xfoo\n' > w; printf 'caf\303\251 na\303\257ve\n\303\211t\303\251\nplain\n' > u)
!end
$T foo f
$T foo f g
$T -i hello f
$T -v foo f
$T -c foo f g
$T -n foo f
$T -l foo f g e
$T -L foo f g e
$T -o 'o*' f
$T -o foo f g
$T -w foo f
$T -w oo f
$T -x foo f g
$T -q foo f
$T -q nomatch f
$T nomatch f
$T foo nofile
$T foo nofile f
$T -s foo nofile f
$T foo d
$T -r foo d
[sorted] $T -r foo d
[sorted] $T -rn foo d
[sorted] $T -r foo
[sorted] $T -r --include='*.c' bar d
[sorted] $T -r --exclude='*.c' . d
[sorted] $T -r --exclude-dir=s foo d
$T -h foo f g
$T -H foo f
$T -E 'foo|abc' f
$T 'foo\|abc' f
$T -E '^(a|h).*' f
$T -E '[0-9]+' f
$T -E 'a{1,2}b' f
$T 'o\{2\}' f
$T -F foo.bar f
$T foo.bar f
$T -F -x foo g
$T '^$' f
$T -c '^$' f
$T '' f
$T -e foo -e abc f
$T -f pats f
$T -f e f
$T -f nofile f
$T -A 1 foo f
$T -B 1 foo f
$T -C 1 abc f
$T -A1 -n foo f
$T --no-group-separator -A0 foo f
$T -A 0 foo f
$T -m 1 foo f
$T -m 0 foo f
$T -b foo f
$T -bo foo f
$T --color=always foo f
$T --color=always -n foo f g
$T foo b
$T -a foo b
$T -c foo b
$T -I foo b
$T --binary-files=text foo b
$T foo n
$T foo < f
$T foo - < f
$T -H foo < f
$T --label=X -H foo < f
$T '[[:digit:]]' f
$T '[[:bogus:]]' f
$T '[a' f
$T -E '(' f
$T -E ')' f
$T -E '*a' f
$T '*a' f
$T 'a\{1' f
$T '\(foo\).*\1' f
printf 'abab\nabba\n' | $T '\(ab\)\1'
printf 'abab\nabba\n' | $T -E '(a)(b)\2\1'
$T '\bfoo\b' f
$T '\<foo\>' f
$T '\w\+' -o f
$T -P 'foo(?=\.)' f
$T -P '\d+' f
$T
$T foo f --bogus
$T -E 'x*' f
$T -o 'x*' f
$T -z foo b | od -c
$T -Z -l foo f | od -c
$T -T foo f
$T -y hello f
$T -nv foo f
$T -vc foo f
$T --include='*.c' foo f
$T -A x foo f
$T -1 abc f
$T -m1 -A1 foo f
seq 1 1000000 | $T -c 7
seq 1 1000000 | $T 7 | md5sum
awk 'BEGIN{for(i=0;i<300000;i++)printf "x"; print "foo"}' | $T -c foo
awk 'BEGIN{for(i=0;i<30;i++)printf "a"; print ""}' | $T -E '(a*)*b'
awk 'BEGIN{for(i=0;i<40;i++)printf "a"; print ""}' | $T -cE '(a|aa)+$'
printf 'a\r\nb\r\n' | $T 'a$'
[utf8] printf 'h\303\251llo\n' | $T -o 'h.l'
printf 'h\303\251llo\n' | $T -a -o 'h..l'
[utf8] printf '\303\211\n' | $T -i "$(printf '\303\251')"
printf 'x\377foo\n' | $T foo
$T foo f > /dev/full
$T foo f >> f
yes foo | $T -m 3 foo
yes foo | $T foo | head -2
$T -E 'a|' f
$T -E '^*h' f
$T -- -x f
$T 'h[^a-z]' f
$T -E '[]a]' f
$T -E 'fo{2}' f
$T -E 'fo{,2}' f
$T -i '[A-C]' f
$T -xv foo g
$T -lv foo f g e
$T -R foo d | sort
# Recorded situations, in q.
cd q; $T foo b < /dev/null
cd q; $T -c foo b < /dev/null
cd q; $T -v foo b < /dev/null
cd q; $T -vc foo b < /dev/null
cd q; $T -n foo b2 < /dev/null
cd q; $T -a -n foo b2 < /dev/null
cd q; $T -c foo b2 < /dev/null
cd q; $T -vc foo b2 < /dev/null
cd q; $T -o foo b2 < /dev/null
cd q; $T -l foo b < /dev/null
cd q; $T -L foo b < /dev/null
cd q; $T -q foo b < /dev/null
cd q; $T -I foo b < /dev/null
cd q; $T -Iv foo b < /dev/null
cd q; $T -L -I foo b < /dev/null
cd q; $T foo i < /dev/null
cd q; $T -c foo i < /dev/null
cd q; $T -n o i < /dev/null
cd q; $T . i < /dev/null
cd q; $T -a . i < /dev/null
cd q; LC_ALL=C.UTF-8 $T foo i
cd q; LC_ALL=C.UTF-8 $T -n . i
cd q; LC_ALL=C.UTF-8 $T -c . i
cd q; LC_ALL=C.UTF-8 $T -v bar i
cd q; LC_ALL=C.UTF-8 $T bar i
cd q; LC_ALL=C.UTF-8 $T -o "x." i
cd q; LC_ALL=C.UTF-8 $T -a . i
cd q; $T --binary-files=foo x f < /dev/null
cd q; $T --binary-files=without-match foo b < /dev/null
cd q; $T -U foo b < /dev/null
cd q; $T foo b f < /dev/null
cd q; $T -h foo b f < /dev/null
cd q; $T -u foo f < /dev/null
cd q; $T -s foo d nofile < /dev/null
cd q; $T -C1 foo c < /dev/null
cd q; $T -A1 foo c < /dev/null
cd q; $T -B1 foo c < /dev/null
cd q; $T -n -C1 foo c < /dev/null
cd q; $T -Hn -C1 foo c < /dev/null
cd q; $T -b -C1 foo c < /dev/null
cd q; $T -m2 -A1 foo c < /dev/null
cd q; $T -m2 -A5 foo c < /dev/null
cd q; $T -m1 foo c < /dev/null
cd q; $T -m2 -v foo c < /dev/null
cd q; $T -c -m2 foo c < /dev/null
cd q; $T -o -A1 foo c < /dev/null
cd q; $T -on -C1 foo c < /dev/null
cd q; $T --group-separator=XX -A0 foo c < /dev/null
cd q; $T --no-group-separator -A0 foo c < /dev/null
cd q; $T --group-separator= -A0 foo c < /dev/null
cd q; $T -1 foo1 c < /dev/null
cd q; $T -10 foo1 c < /dev/null
cd q; $T -C1 foo c g < /dev/null
cd q; $T -c -A1 foo c < /dev/null
cd q; $T -l -A1 foo c < /dev/null
cd q; $T -v -A1 l c < /dev/null
cd q; $T -vA1 foo c < /dev/null
cd q; $T -m0 foo c < /dev/null
cd q; $T -m-1 foo c < /dev/null
cd q; $T -m x foo c < /dev/null
cd q; $T -A -1 foo c < /dev/null
cd q; $T -A 99999999999999999999 foo1 c < /dev/null
cd q; $T -m 99999999999999999999 foo1 c < /dev/null
cd q; $T -vo foo c < /dev/null
cd q; $T -L foo c g e < /dev/null
cd q; $T -lv foo f g e < /dev/null
cd q; $T -lc foo f < /dev/null
cd q; $T -lq foo f < /dev/null
cd q; $T -Lv foo f g < /dev/null
cd q; $T -cv foo f g e < /dev/null
cd q; $T -co foo c < /dev/null
cd q; $T -zo foo z < /dev/null
cd q; $T -zc . z < /dev/null
cd q; $T -z \^c z < /dev/null
cd q; $T -z b\$ z < /dev/null
cd q; $T -z a z < /dev/null
cd q; $T -zx a z < /dev/null
cd q; $T -z a.b z < /dev/null
cd q; $T -zP x z < /dev/null
cd q; $T -zv a z < /dev/null
cd q; $T -w foo w < /dev/null
cd q; $T -ow foo w < /dev/null
cd q; $T -wn foo\* w < /dev/null
cd q; $T -w '' w < /dev/null
cd q; $T -w x\* w < /dev/null
cd q; $T -c -w '' f < /dev/null
cd q; $T -wo foo\\\|foobar w < /dev/null
cd q; $T -x foo\ bar f < /dev/null
cd q; $T -x foo\\\|foo\ bar f < /dev/null
cd q; $T -xF foo\ bar f < /dev/null
cd q; $T -wF foo w < /dev/null
cd q; $T -w foo_ w < /dev/null
cd q; $T -xw foo g < /dev/null
cd q; $T -x '' f < /dev/null
cd q; $T -xv '' f < /dev/null
cd q; $T -F '' f < /dev/null
cd q; $T -F o\ b f < /dev/null
cd q; $T -Fi HELLO f < /dev/null
cd q; $T -oF -e foo -e foo\ b f < /dev/null
cd q; $T -o -e fo -e foo f < /dev/null
cd q; $T -Ff e f < /dev/null
cd q; $T -vf e f < /dev/null
cd q; $T -cf e f < /dev/null
cd q; $T -xf e f < /dev/null
cd q; $T -f - f < /dev/null
cd q; $T -E foo\| f < /dev/null
cd q; $T -on '' f < /dev/null
cd q; $T -o b\* f < /dev/null
cd q; $T -ob b f < /dev/null
cd q; $T -bn foo f < /dev/null
cd q; $T -bv foo f < /dev/null
cd q; $T -b o c g < /dev/null
cd q; $T -T foo f < /dev/null
cd q; $T -Tn foo f < /dev/null
cd q; $T -THnb foo f < /dev/null
cd q; $T -THZ foo f < /dev/null
cd q; $T -Tl foo f < /dev/null
cd q; $T -Z foo f g < /dev/null
cd q; $T -cZ foo f g < /dev/null
cd q; $T -lZ foo f g < /dev/null
cd q; $T -HZn foo f < /dev/null
cd q; $T -nZ foo f < /dev/null
cd q; $T --color=always foo f < /dev/null
cd q; $T --color=always -n foo f g < /dev/null
cd q; $T --color=always -v foo f < /dev/null
cd q; $T --color=always -o foo f < /dev/null
cd q; $T --color=always -C1 -n foo c < /dev/null
cd q; $T --color=always -c foo f g < /dev/null
cd q; $T --color=always -l foo f < /dev/null
cd q; $T --color=always '' f < /dev/null
cd q; $T --color=always -i h f < /dev/null
cd q; $T --color=always o\* g < /dev/null
cd q; $T --color=always -b foo f < /dev/null
cd q; $T --color=always -T -n foo f < /dev/null
cd q; $T --color=always -Z -H foo f < /dev/null
cd q; $T --color=always -vn -A1 l c < /dev/null
cd q; $T --color=always foo b < /dev/null
cd q; $T --color=always -x foo g < /dev/null
cd q; $T --color=bad foo f < /dev/null
cd q; $T --color foo f < /dev/null
cd q; $T --colour=never foo f < /dev/null
cd q; $T --color=always -m1 foo c < /dev/null
cd q; $T --color=always foo\$ g < /dev/null
cd q; GREP_COLORS="mt=01;34" $T --color=always foo f
cd q; GREP_COLORS="ms=01;34:mc=01;35:sl=1:cx=2:fn=3:ln=4:bn=5:se=6" $T --color=always -nHb -C1 foo c
cd q; GREP_COLORS="rv:sl=1:cx=2" $T --color=always -v foo g
cd q; GREP_COLORS="ne" $T --color=always foo g
cd q; GREP_COLOR=7 $T --color=always foo g
cd q; GREP_COLORS="sl=1" $T --color=always bar f
cd q; $T foo d < /dev/null
[sorted] cd q; $T -r foo d ds < /dev/null
[sorted] cd q; $T -r foo d/ < /dev/null
[sorted] cd q; $T -r foo ds < /dev/null
[sorted] cd q; $T -r foo ds/ < /dev/null
[sorted] cd q; $T -R foo ds < /dev/null
[sorted] cd q; $T -rh foo d < /dev/null
[sorted] cd q; $T -rl foo d < /dev/null
[sorted] cd q; $T -rc foo d < /dev/null
[sorted] cd q; $T -r foo d f < /dev/null
cd q; $T -d skip foo d f < /dev/null
[sorted] cd q; $T -d recurse foo d < /dev/null
cd q; $T -d read foo d < /dev/null
cd q; $T -d x foo d < /dev/null
cd q; $T --devices=read foo f < /dev/null
[sorted] cd q; $T --include=x -r foo d < /dev/null
cd q; $T --include=\*.c foo f g < /dev/null
cd q; $T --exclude=f foo f g < /dev/null
[sorted] cd q; $T --exclude-dir=s -r foo d < /dev/null
[sorted] cd q; $T --exclude-dir=d -r foo d < /dev/null
[sorted] cd q; $T --exclude-dir=s/ -r foo d < /dev/null
[sorted] cd q; $T --exclude=d/x -r foo d < /dev/null
[sorted] cd q; $T --exclude=\*x --include=x -r foo d < /dev/null
[sorted] cd q; $T --include=x --exclude=x -r foo d < /dev/null
[sorted] cd q; $T --exclude=\*/x -r foo d < /dev/null
[sorted] cd q; $T -r foo dl < /dev/null
cd q; $T foo dl < /dev/null
cd q; $T foo sl < /dev/null
[sorted] cd q; $T -r foo sl < /dev/null
cd q; $T -s foo nofile < /dev/null
cd q; $T -q foo nofile f < /dev/null
cd q; $T -q foo f nofile < /dev/null
[sorted] cd q; $T -r --exclude-from=pats foo d < /dev/null
cd q; $T --exclude-from=nofile foo f < /dev/null
cd q; $T foo '' < /dev/null
[sorted] cd q; $T -r nomatch d < /dev/null
cd q; $T -L nomatch d f < /dev/null
[sorted] cd q; $T -r bar --include=\*.c < /dev/null
cd q; $T < /dev/null
cd q; $T -E < /dev/null
cd q; $T -e < /dev/null
cd q; $T -f < /dev/null
cd q; $T -A < /dev/null
cd q; $T --bogus < /dev/null
cd q; $T --colo foo f < /dev/null
cd q; $T --in foo f < /dev/null
cd q; $T --context foo f < /dev/null
cd q; $T --context=1 foo1 c < /dev/null
cd q; $T -E -F foo f < /dev/null
cd q; $T -F -E a\|b f < /dev/null
cd q; $T -G -E foo\|x f < /dev/null
cd q; $T foo f -i < /dev/null
cd q; POSIXLY_CORRECT=1 $T foo f -i
cd q; $T -ei hello f < /dev/null
cd q; $T -hc foo f g < /dev/null
cd q; $T --null -l foo f < /dev/null
cd q; $T --only-matching foo f < /dev/null
cd q; $T --line-buffered foo f < /dev/null
cd q; $T --no-messages foo f < /dev/null
[sorted] cd q; $T -nr --line-number foo d < /dev/null
cd q; $T -y FOO f < /dev/null
cd q; $T -i --no-ignore-case FOO f < /dev/null
cd q; $T --no-ignore-case -i FOO f < /dev/null
cd q; $T --initial-tab foo f < /dev/null
cd q; $T -E \\d f < /dev/null
cd q; $T \\d f < /dev/null
cd q; $T a\\ f < /dev/null
cd q; $T a\\c f < /dev/null
cd q; $T -E a\{1 f < /dev/null
cd q; $T -E a\{1\,2 f < /dev/null
cd q; $T -E a\{2\,1\} f < /dev/null
cd q; $T -E \{1\}a f < /dev/null
cd q; $T -E a\{\,\} f < /dev/null
cd q; $T -E \( f < /dev/null
cd q; $T -E \) f < /dev/null
cd q; $T \\\( f < /dev/null
cd q; $T \\\) f < /dev/null
cd q; $T -E \(\) g < /dev/null
cd q; $T -E \|foo g < /dev/null
cd q; $T -E foo\*\* g < /dev/null
cd q; $T -E +foo g < /dev/null
cd q; $T foo\\\{1\,99999\\\} g < /dev/null
cd q; $T \[ f < /dev/null
cd q; $T \[\] f < /dev/null
cd q; $T \[\[:foo:\]\] f < /dev/null
cd q; $T \[:space:\] f < /dev/null
cd q; $T \[\[:space:\] f < /dev/null
cd q; $T \[z-a\] f < /dev/null
cd q; $T \[\[.a.\]\] f < /dev/null
cd q; $T \[\[=a=\]\] f < /dev/null
cd q; $T x\\\{1 f < /dev/null
cd q; $T \\1 f < /dev/null
cd q; $T -E \(a\)\\2 f < /dev/null
cd q; $T \\\(o\\\)\\1 f < /dev/null
cd q; $T -c \\s f < /dev/null
cd q; $T -c \[\[:space:\]\] f < /dev/null
cd q; $T -c \\S f < /dev/null
cd q; $T -c \\W f < /dev/null
cd q; $T o\\\?b f < /dev/null
cd q; $T o\\+\  f < /dev/null
cd q; $T \*foo f < /dev/null
cd q; $T foo\* g < /dev/null
cd q; $T \^\* f < /dev/null
cd q; $T -E a\^b f < /dev/null
cd q; $T a\^b f < /dev/null
cd q; $T a\$b f < /dev/null
cd q; $T -E \(\^foo\|3\$\) f < /dev/null
cd q; $T \\\(\^foo\\\) f < /dev/null
cd q; $T \\\`h f < /dev/null
cd q; $T n\\\' f < /dev/null
cd q; $T . e < /dev/null
cd q; $T -v . e < /dev/null
cd q; $T -c x e < /dev/null
cd q; $T -E x\{0\} e < /dev/null
cd q; $T foo - < /dev/null
cd q; $T - f < /dev/null
cd q; $T foo < f
cd q; $T -c foo - f < f
[sorted] cd q; $T -r foo - < f
cd q; $T -H foo - < f
cd q; $T -L foo < f
cd q; $T -l foo < f
cd q; $T --label=LL -c foo - f < f
cd q; cat f | $T -l foo -
cd q; $T -q foo < f; echo $?
cd q; ($T -m1 foo; cat) < f
cd q; ($T -m1 -A1 foo; cat) < f
cd q; ($T -q foo; cat) < f
cd q; cat f | ($T -m1 foo; cat)
cd q; $T foo n; echo $?; $T -c foo n; $T -z foo n
cd q; printf "foo" | $T -n foo; printf "a\nfoo" | $T -v a
[utf8] cd q; $T caf. u < /dev/null
[utf8] cd q; $T -o . u < /dev/null
[utf8] cd q; $T -i É u < /dev/null
[utf8] cd q; $T -i ÉTÉ u < /dev/null
[utf8] cd q; $T -o é u < /dev/null
[utf8] cd q; $T -w caf u < /dev/null
[utf8] cd q; $T -w café u < /dev/null
[utf8] cd q; $T -o \\w\* u < /dev/null
[utf8] cd q; $T \[é-ï\] u < /dev/null
[utf8] cd q; $T -o \[\^a-z\ \] u < /dev/null
[utf8] cd q; $T --color=always na.ve u < /dev/null
[utf8] cd q; $T -F é u < /dev/null
[utf8] cd q; $T -Fi É u < /dev/null
[utf8] cd q; $T -Fw caf u < /dev/null
[utf8] cd q; $T -x é.. u < /dev/null
[utf8] cd q; $T -ob ve u < /dev/null
[utf8] cd q; $T -E é\{1\}t\|É u < /dev/null
[utf8] cd q; $T \[\[:alpha:\]\]\* -o u < /dev/null
[utf8] cd q; $T \[\[:upper:\]\] u < /dev/null
[utf8] cd q; $T -c \\W u < /dev/null
[utf8] cd q; $T -oE .\{3\}\$ u < /dev/null
# The pieces that searching by the buffer could get wrong.
seq 1 200000 > n; $T -c 9 n; $T -n -B2 -A1 '^1[0-9]*99$' n | md5sum; $T -vc 1 n; $T -m 3 -A 2 99999 n; rm n
seq 1 200000 > n; $T -b '7777$' n | tail -3; $T -o -b '7[0-9]*7' n | md5sum; $T -B100000 -c 150000 n; $T -B70000 150000 n | md5sum; rm n
awk 'BEGIN{for(i=0;i<200000;i++)printf "x"; print ""; print "foo"; for(i=0;i<200000;i++)printf "y"; print "foo"}' > n; $T -c foo n; $T -n '^foo' n; $T -b '^foo' n; $T -A1 '^foo' n | wc -c; rm n
seq 1 100000 > n; $T -Ff f n; seq 5 7 100 > w; $T -wFf w n; $T -xFf w n | wc -l; rm n w
printf '%s\n' one two three | $T -e tw -e '\(e\)\1' -n
printf 'aa bb\nab\ncc\n' | $T -o -e '\(.\)\1' -e ab
{ seq 1 30000; printf 'bin\0'; seq 1 10; } | $T 29999
{ seq 1 30000; printf 'bin\0'; seq 1 10; } | $T bin
cd q; $T foo f nofile > /dev/null; echo $?
cd q; $T foo nofile f > /dev/null; echo $?
cd q; cp f f2; $T foo f2 >> f2; echo $?; cat f2
cd q; printf 'x y\n' | $T -T -n y; $T -Tn 1 c; $T -Tb 1 c
# With standard streams closed, no file takes their place.
[nostderr] cd q; $T foo f >&-; echo $?; cat f
# Perl-compatible patterns.
cd q; $T -P 'foo(?=\.)' f
cd q; $T -oP 'foo(?!\.).*' f
cd q; $T -oP '(?<=l)o' f
cd q; $T -oP '(?<!l)o' f
cd q; $T -oP '\d+' f
cd q; $T -oP '\w+?' f | head -4
cd q; $T -noP '[a-z]+\K\d' c
cd q; $T -P '^(?i)HELLO' f
cd q; $T -iP 'HELLO\b' f
cd q; $T -P '^\s*$' f
cd q; $T -cP '' f
cd q; $T -vP 'o' f
cd q; $T -wP 'foo' w
cd q; $T -owP 'foo|foobar' w
cd q; $T -xP 'foo|foo bar' f
cd q; $T -oP '(\w)\1' f
cd q; $T -oP '(?<c>l)\k<c>' f
cd q; $T -oP '(?:foo|bar)+' w
cd q; $T -oP 'l{2}|o{1,}' f
cd q; $T -oP '[^\W\d]+' f
cd q; $T -oP '[[:alpha:]]+(?=\d)' f
cd q; $T -P 'a|' f
cd q; $T -P 'foo$' g
cd q; $T -bP 'foo' f
cd q; $T -A1 -P '1$' c
cd q; $T --color=always -P 'o+' f
cd q; $T -P '\x66oo' f
cd q; $T -P '\Qfoo.b\E' f
cd q; $T -P 'f(o)(?1)' f 2> /dev/null
cd q; $T -P '(' f
cd q; $T -P '*a' f
cd q; $T -P '[z-a]' f
cd q; $T -P 'a' -e b f
cd q; $T -P 'foo
abc' f
cd q; $T -zP 'a\nb' z | od -c
cd q; $T -P 'foo' b
printf 'aaaa\n' | $T -oP 'a{2}'
printf 'aaaa\n' | $T -oP 'a++a'
printf '<a><b>\n' | $T -oP '<.+?>'
printf 'x=1;y=22\n' | $T -oP '\w=\K\d+'
printf '2024-01-05 x\n' | $T -oP '(?<y>\d{4})-(\d\d)-\d\d'
printf 'password123\nabc\nlongenough1\n' | $T -P '^(?=.*\d)(?=.*[a-z]).{8,}$'
[utf8] cd q; $T -oP '\w+' u
[utf8] cd q; $T -oP 'caf.' u
[utf8] cd q; $T -oiP 'É' u
[utf8] cd q; $T -oP '(?<=f)é' u
seq 1 20000 | $T -cP '^(\d)\d*\1$'
