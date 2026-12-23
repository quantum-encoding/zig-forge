!ref grep
!setup
printf 'hello world\nfoo bar\nHello again\n\nabc123\nfoo.bar\n' > f; printf 'nothing\nfoo\n' > g; mkdir -p d/s; echo foo > d/x; echo foo > d/s/y; echo bar > d/z.c; printf 'bin\0foo\n' > b; : > e; printf 'foo' > n; printf 'foo\nabc\n' > pats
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
