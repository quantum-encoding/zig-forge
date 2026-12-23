!ref sed
!setup
printf 'hello world\nfoo bar\nbaz foo foo\n\nlast\n' > f; printf 'x\ny' > g; printf 's/foo/F/\n2d\n' > s; chmod 640 f; mkdir d
mkdir q; printf 'a\nb\nc\n' > q/f; printf 'x\ny' > q/g; printf 'abc^.[*&n1\n' > q/h; seq 12 > q/n; printf 'a/b\\c]d[e|f\n' > q/b; printf 'one two\n' > q/w; : > q/e
!end
$T s/foo/X/ f
$T s/foo/X/g f
$T s/foo/X/2 f
$T 's/foo/X/2g' f
$T s/FOO/x/I f
$T -n s/foo/X/p f
$T -n 2p f
$T -n '$p' f
$T -n 2,3p f
$T -n '/foo/p' f
$T -n '/foo/,/last/p' f
$T -n '2,+1p' f
$T -n '1~2p' f
$T -n '0,/foo/p' f
$T -n '2,~4p' f
$T -n '2!p' f
$T 2d f
$T '$d' f
$T /foo/d f
$T '/foo/!d' f
$T 2q f
$T '2q5' f
$T 2Q f
$T 's/\(.*\) \(.*\)/\2 \1/' f
$T -E 's/(.*) (.*)/\2 \1/' f
$T -r 's/o+/0/g' f
$T 's/o/&&/' f
$T 's/o/\&/' f
$T 's/o/\n/' f
$T 's|o|/|' f
$T y/abc/xyz/ f
$T y/abc/xy/ f
$T '2a\
added' f
$T '2a added' f
$T '2i ins' f
$T '2c changed' f
$T '2,3c changed' f
$T '1r g' f
$T '1r nofile' f
$T 'w out' f
$T -n '/foo/w out' f
$T = f
$T -n '$=' f
$T N f
$T 'N;P;D' f
$T '$!N;s/\n/ /' f
$T G f
$T 'H;$!d;x' f
$T '1!G;h;$!d' f
$T x f
$T ':a;N;$!ba;s/\n/,/g' f
$T 's/foo/X/;t;s/^/N:/' f
$T 's/foo/X/;T;s/^/Y:/' f
$T -n l f
$T 's/^/\t/' f
$T -e s/foo/1/ -e s/bar/2/ f
$T -f s f
$T -f nofile f
$T -i s/foo/X/ f
$T -i.bak s/foo/X/ f
$T -i s/a/b/ f g
$T -i 's/x' f
$T -i d nofile f
$T -s -n '$p' f g
$T -n '$p' f g
$T -z 's/\n/,/g' f
$T p g
$T s/x/y/ < g
$T s/x/y/ nofile g
$T p d
$T
$T k f
$T 's/a/b' f
$T 's/\(/x/' f
$T 's/a/\1/' f
$T '{p' f
$T 'p}' f
$T '3,1p' f
$T 'b nolabel' f
$T --bogus p f
$T -n '/^$/=' f
$T 's/[aeiou]//g' f
$T 's/[[:space:]]/_/g' f
$T 's/\s/_/g;s/\w/W/' f
$T 's/hello/\U&/' f
$T 's/\b./\u&/g' f
$T 's/.*/\L\u&/' f
$T 's/x*/-/g' f
$T 's/$/!/' f
$T 's/foo/a\
b/' f
$T '1{p;d}' f
$T '/foo/{s//X/;p}' f
$T '#comment
p' f
$T -n '2{p;q}' f
$T --expression=p -n f
$T --debug p g 2>&1 | wc -l
$T 'e echo hi' g
$T 's/x/echo hi/e' g
$T s/foo/X/w/dev/stdout f
$T 2z f
$T 'F' g
$T -u p g
$T -l 5 -n l f
seq 1 300000 | $T -n '$p'
seq 1 300000 | $T 's/1/x/g' | md5sum
$T p f > /dev/full
seq 1 1000000 | $T 5q
seq 1 1000000 | $T p | head -1
printf 'a\0b\n' | $T s/a/x/ | od -c
printf 'h\377\n' | $T 's/h./X/' | od -c
ln -s f sl; $T -i s/foo/X/ sl; test -L sl; echo $?
ln -s f sl; $T -i --follow-symlinks s/foo/X/ sl; test -L sl; echo $?
chmod 444 f; $T -i s/foo/X/ f
chmod 555 .; $T -i s/foo/X/ f; chmod 755 .
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; head -c 40000 /dev/zero | tr '\0' a > m/f; $T -i 's/a/aa/g' m/f 2>/dev/null; echo $?; tr -d a < m/f | wc -c; wc -c < m/f; umount m
# A script in several pieces, missing newlines, in-place editing, reading ahead.
cd q; $T -e 'a\' -e '  foo' f
cd q; printf 'a foo\\' > s; $T -f s f
cd q; printf '#!/bin/sed -nf\n2p\n' > s; $T -f s f
cd q; echo p | $T -f - f
cd q; $T 'w o' g; cat o
cd q; $T -n 'W o' g; cat o
cd q; $T '2r /dev/stdin' f < g
cd q; $T 'R /dev/stdin' f < g
cd q; $T '2e cat' f < g
cd q; $T -i 2q f; cat f
cd q; $T -i 2Q f; cat f
cd q; $T -i -e '2w /dev/stdout' f; cat f
cd q; mkdir k; $T -i'k/*.o' d f; ls . k; cat k/f.o
cd q; $T -ib_* 1d f; cat b_f
cd q; $T -i.bak -s = f n; cat f f.bak
cd q; $T -i s/a/b/ nofile f; echo $?; cat f
cd q; $T -i F f; cat f
cd q; $T -i '1e echo hi' f; cat f
cd q; $T -i '1r f' f; cat f
cd q; $T -n -i.b '2{p;q}' f n; cat f n
cd q; $T -i 'x;G' g f; cat g f
cd q; $T -i 1d q; echo $?
cd q; chmod 4755 f; $T -i 1d f; stat -c %a f
[root] cd q; chown 1000:1000 f; chmod 6755 f; $T -i 1d f; stat -c '%a %u %g' f
cd q; ln f l; $T -i 1d f; cat l; stat -c %h f
[nostderr] cd q; mkdir ro; cp f ro; chmod 555 ro; $T -i p ro/f; echo $?; ls -A ro; chmod 755 ro
[nostderr] cd q; ln -s nowhere dl; $T -i p dl; echo $?; $T --follow-symlinks -i p dl
cd q; ($T 1q; cat) < f
cd q; ($T Q; echo x; cat) < f
cd q; cat f | ($T -u 1q; cat)
cd q; $T -s 'x;G' f f
cd q; $T -s -n 'H;${x;s/\n/,/g;p}' f f
cd q; $T -s -n '/b/,/x/=' f f
cd q; $T -s -n '0,/b/p' f f
cd q; $T -s '1R f' f f
cd q; $T -n '$p' f e
cd q; $T -n '$p' f nofile
cd q; $T -n '$p' e f e e
cd q; cat g | $T -n '$p' f - f
cd q; cat g | $T F - -
cd q; $T 'w /dev/full' f > /dev/null 2>&1; echo $?
cd q; POSIXLY_CORRECT=1 $T N f
cd q; POSIXLY_CORRECT=1 $T p f -n
cd q; $T G g
cd q; $T 'h;G' g
cd q; $T 'x;G' g
cd q; $T 'H;x' g
cd q; $T '1!G;$!h' g
cd q; $T '$s/y/echo hi/e' g
cd q; $T '$e echo hi' g
cd q; $T -z 's/a/b/;=;i x' f
cd q; printf 'a\0b\0' | $T -z 'N;l;s/^b/X/M;s/\x00/-/'
[utf8] printf 'h\303\251llo\n' | $T s/./X/g
[utf8] printf 'h\303\251llo\n' | $T 's/h./\U&/'
[utf8] printf 'h\303\251llo\n' | $T "$(printf 'y/\303\251l/eL/')"
[utf8] printf 'h\303\251llo\n' | $T "$(printf 'y/l/\303\251/')"
[utf8] printf 'h\303\251llo\n' | $T -n l
[utf8] printf 'h\351llo\n' | $T 's/./X/g;l'
[utf8] printf 'na\303\257ve caf\303\251\n' | $T 's/\<./[&]/g;s/\w*$/<&>/'
printf 'aaaaaaaaaaaaaaaaaaaa\\aaaaaaaaaaaaaaaaaaaa\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' | $T -n l
printf 'abc\\defgh\n' | $T -n 'l 5;l 4;l 3;l 2'
$T --help | grep -c -e --in-place
seq 1 100000 | $T -n '/^[0-9]*7$/{s/\([0-9]\)\([0-9]\)/\2\1/;p}' | md5sum
seq 1 100000 | $T 's/\(.\).*\1/<&>/' | md5sum
# Edge cases of single scripts.
cd q; $T --debug --posix -z p g
cd q; $T --debug -E s/\(a\|b\)+/\[\\1\]/gI f
cd q; $T --debug -i p f
cd q; $T --debug -n /b/\{=\;P\} f
cd q; $T --debug -s N\;d g g
cd q; $T --debug c\ x f
cd q; $T --debug q f
cd q; $T --debug s/b\\\(x\*\\\)/\&/\;tx\;x\;:x\;\$q\;n f
cd q; $T --in-place=.b p nofile
cd q; $T --line-length=3 -n l f
cd q; $T --null-data -n l f
cd q; $T --posix 0\,/a/p f
cd q; $T --posix N\;N\;N f
cd q; $T --posix a\ x f
cd q; $T --posix n\;d f
cd q; $T --posix s/\[\\n\]/X/ f
cd q; $T --posix s/\\x61/Z/ f
cd q; $T --posix s/a/\\U\&/ f
cd q; $T --posix s/a/\\n/ f
cd q; $T --posix s/a/\\t/ f
cd q; $T --posix s/a/x/I f
cd q; $T --posix s/a\\+/x/ f
cd q; $T --posix s/a\\\?/X/ f
cd q; $T --posix s/a\\\|b/X/ f
cd q; $T --sandbox e f
cd q; $T --sandbox r\ x f
cd q; $T --sandbox s/a/b/e f
cd q; $T --sandbox w\ x f
cd q; $T -E p
cd q; $T -E s.b\\..X. h
cd q; $T -E s/+b/X/ f
cd q; $T -E s/\(+b\)/X/ f
cd q; $T -E s/\(.\).\*\\1/\<\\1\>/ w
cd q; $T -E s/\(.\)\(.\)/\\2\\1/g w
cd q; $T -E s/\(/x/ f
cd q; $T -E s/\(\)/x/ f
cd q; $T -E s/\(\*b\)/X/ f
cd q; $T -E s/\(\[/\]\)/\<\\1\>/ b
cd q; $T -E s/\(a\|ab\)\(c\|bcd\)\?/\[\\1\]\[\\2\]/ h
cd q; $T -E s/\(o\|t\)+/X/g w
cd q; $T -E s/\(one\|on\)\(e\ two\)\?/\[\\1\|\\2\]/ w
cd q; $T -E s/\)/x/ f
cd q; $T -E s/\*a/x/ f
cd q; $T -E s/\[/\|\]b/X/ b
cd q; $T -E s/\\\</\</g\;s/\\\>/\>/g f
cd q; $T -E s/\^\(.\*\)\(\ .\*\)\$/\\2\\1/ w
cd q; $T -E s/\^\*/X/ f
cd q; $T -E s/\{/X/ f
cd q; $T -E s/a+\?/X/ f
cd q; $T -E s/a\*\*/x/ f
cd q; $T -E s/a\{/X/ f
cd q; $T -E s/a\{1/x/ f
cd q; $T -E s/a\{1\,2/X/ f
cd q; $T -E s/a\{1\}/x/ f
cd q; $T -E s/a\{1x\}/X/ f
cd q; $T -E s/a\{\,2\}/X/ f
cd q; $T -E s/a\{x/X/ f
cd q; $T -E s/a\|\*b/X/ f
cd q; $T -E s/a\|\|b/x/ f
cd q; $T -E s/a\|b/X/M f
cd q; $T -E s\(\\\(b\\\)\(X\( h
cd q; $T -E s\|b\\\|c\|X\| h
cd q; $T -Ez s/\\n\$/x/ f
cd q; $T -b p f
cd q; $T -e 1\{ -e p -e \} f
cd q; $T -e 1\{a\ x -e \} f
cd q; $T -e :a -e \$q\;N\;11\,\$D\;ba n
cd q; $T -e :a -e s/\^.\\\{1\,10\\\}\$/\ \&/\;ta f
cd q; $T -e \#n -e p f
cd q; $T -e \{ -e k f
cd q; $T -e a\ foo\\ -e bar f
cd q; $T -e a\\ -e foo f
cd q; $T -e p -e \#n f
cd q; $T -e p -e k f
cd q; $T -e r\\ f
cd q; $T -f
cd q; $T -i
cd q; $T -i p
cd q; $T -i p .
cd q; $T -i p /dev/null
cd q; $T -i.bak s/a/b/\;w\ /dev/stdout f
cd q; $T -l 0 l f
cd q; $T -l 1 l f
cd q; $T -l x l f
cd q; $T -n
cd q; $T -n --debug p f
cd q; $T -n /1/\,+1p n
cd q; $T -n /2/\,4p n
cd q; $T -n /5/\,+2p n
cd q; $T -n /a/\,+1p\; f f
cd q; $T -n /a/\,/a/p f
cd q; $T -n /a/\,2p f
cd q; $T -n /a/\,~2p f
cd q; $T -n /b/\,+0p f
cd q; $T -n /b/\,/x/p f f
cd q; $T -n /b/\,1p f
cd q; $T -n /b/\,\$\!p f
cd q; $T -n /b/\,~2p f
cd q; $T -n 0\,/a/\!p f
cd q; $T -n 0\,/b/p f
cd q; $T -n 0~0p f
cd q; $T -n 1\!\{0\,/b/p\} f
cd q; $T -n 1\!\{1\,3p\} f
cd q; $T -n 1\,/a/p f
cd q; $T -n 1\,1p f
cd q; $T -n 1\,2\{1d\;p\} f
cd q; $T -n 1\,3\{2d\}\;1\,2p f
cd q; $T -n 1\,~2p f
cd q; $T -n 1d\;1\,/x/p f
cd q; $T -n 1d\;1\,2p f
cd q; $T -n 2\!\{1\,2p\} f
cd q; $T -n 2\,/\[24\]/p n
cd q; $T -n 2\,/a/p f
cd q; $T -n 2\,1p f
cd q; $T -n 2\,1p\;n\;n\;2\,1p f
cd q; $T -n 2\,2p f
cd q; $T -n 2\,4\{=\;p\} n
cd q; $T -n 2\,\$p f
cd q; $T -n 2\,~0p f
cd q; $T -n 2\,~1p f
cd q; $T -n 2\{2\,3p\} f
cd q; $T -n 2\{p\;q\} f
cd q; $T -n 2d\;1\,/b/p f
cd q; $T -n 2d\;1\,2p f
cd q; $T -n 2~0p f
cd q; $T -n 3\,/5/\{p\} n
cd q; $T -n \$= f f
cd q; $T -n \$\!\{h\;b\}\;H\;g\;p f
cd q; $T -n \$\!\{h\;d\}\;H\;x\;l f
cd q; $T -n \$\!p f
cd q; $T -n \\%a%p f
cd q; $T -n n\;p f
cd q; $T -n q f
cd q; $T -n r\ . f
cd q; $T -n s/a/\\a\\f\\v\\r/\;l f
cd q; $T -n x\;l\;x\;G\;l\;H\;x\;l f
cd q; $T -s
cd q; $T -s -n \$= f n
cd q; $T -s F\;= f f
cd q; $T -s p g g
cd q; $T -u q f
cd q; $T -z l f
cd q; $T -z s/\^b/X/ f
cd q; $T -z s/\^b/X/M f
cd q; $T //Ip f
cd q; $T /\[/\]/\!d b
cd q; $T /\[/\]/p f
cd q; $T /\\\(a\\\)/s//\[\\1\]/ f
cd q; $T /\^\$/d\;G f
cd q; $T /a/II\ p f
cd q; $T /a/IMp f
cd q; $T /a/Mp f
cd q; $T /a/\,/b/\,/c/p f
cd q; $T /a/\,/zz/c\ X f
cd q; $T /a/\,~2p f
cd q; $T /a/s//\\1/ f
cd q; $T /a/s//x/ f
cd q; $T /a/s//x/I f
cd q; $T /a/~2p f
cd q; $T /a\\/b/p f
cd q; $T /a\\nb/p f
cd q; $T /b/\{N\;s/\\n/\ /\;P\;D\} f
cd q; $T /b/\{n\;s/c/D/\} f
cd q; $T /c/\,\$c\ X f
cd q; $T /x/I f
cd q; $T 0\!p f
cd q; $T 0\,+1p f
cd q; $T 0\,5p f
cd q; $T 0\,\$p f
cd q; $T 0\,~4p f
cd q; $T 0~2p f
cd q; $T 1 f
cd q; $T 1R\ f f
cd q; $T 1\ \,\ 2\ p f
cd q; $T 1\!G\;\$\!h g
cd q; $T 1\!\{\$\!d\} n
cd q; $T 1\!\{p\} f
cd q; $T 1\!\{x\;G\}\;h f
cd q; $T 1\!c\ X f
cd q; $T 1\, f
cd q; $T 1\,/a f
cd q; $T 1\,2\ \!p f
cd q; $T 1\,2\!c\ X f
cd q; $T 1\,2c\\ f
cd q; $T 1\,3\{/b/d\} f
cd q; $T 1\,p f
cd q; $T 1\,x f
cd q; $T 1\,~p f
cd q; $T 1\;2p f
cd q; $T 1\{/a/\{s//b/\;p\}\} f
cd q; $T 1a f
cd q; $T 1a\  f
cd q; $T 1a\ \ \ \\\ \ two f
cd q; $T 1a\ \\x f
cd q; $T 1a\ hello\\nworld\\tx\\\\y f
cd q; $T 1a\ x\\ f
cd q; $T 1a\ x\} f
cd q; $T 1a\\ f
cd q; $T 1a\\\ \ \\x f
cd q; $T 1a\\ttab f
cd q; $T 1c\\\ x f
cd q; $T 1d\;D f
cd q; $T 1e f
cd q; $T 1i\ \\\ \ \ x f
cd q; $T 1i\\ -e x f
cd q; $T 1i\\\ \ \ x f
cd q; $T 1q\;2p f
cd q; $T 1s/\$/\\r/\;l f
cd q; $T 1y/a/b/ f
cd q; $T 1~ f
cd q; $T 1~3\,3p f
cd q; $T 1~3d n
cd q; $T 2\!c\ X f
cd q; $T 2\,+99999999999999999999p f
cd q; $T 2\,1\!d f
cd q; $T 2\,1c\ X f
cd q; $T 2\,3\!d f
cd q; $T 2\,3\{d\;p\} f
cd q; $T 2\,99999999999999999999p f
cd q; $T 2\,9c\ X f
cd q; $T 2\,\$c\ X f
cd q; $T 2\{h\;d\}\;\$\{G\} f
cd q; $T 2q9 f
cd q; $T 2r\ f f
cd q; $T 2w\ /dev/stdout f
cd q; $T 5\!s/1/2/\;5q n
cd q; $T 99999999999999999999p f
cd q; $T :\ a f
cd q; $T :a\ b f
cd q; $T :a\;:a f
cd q; $T = -s f f
cd q; $T = g
cd q; $T F -
cd q; $T G\;s/\^\$/E/M\;s/a\$/T/M\;s/\\\`a/Q/M f
cd q; $T N\;/a\\nb/p f
cd q; $T N\;N\;D f
cd q; $T N\;N\;N f
cd q; $T N\;l\;D f
cd q; $T N\;s/./X/3 f
cd q; $T N\;s/\$/X/Mg f
cd q; $T N\;s/\[\^\\n\]/X/g f
cd q; $T N\;s/\[\^x\]\*/X/M f
cd q; $T N\;s/\^/X/Mg f
cd q; $T N\;s/a.b/X/M f
cd q; $T N\;s/a\$/X/ f
cd q; $T N\;s/a\$/X/M f
cd q; $T N\;s/a\\\'/X/M f
cd q; $T P f
cd q; $T Q3 f
cd q; $T R\ f f
cd q; $T \ p\ \;\ p\  f
cd q; $T \#foo f
cd q; $T \#n\ x f
cd q; $T \#n\;p f
cd q; $T \#no f
cd q; $T \$\!N\;P\;D f
cd q; $T \$\!N\;\$\!D n
cd q; $T \$\!\{1a\\ -e x -e \} f
cd q; $T \$\!d g
cd q; $T \$\!n\;d f
cd q; $T \$a\ end g
cd q; $T \$n\;s/c/X/ f
cd q; $T \$r\ nofile f
cd q; $T \$~2p f
cd q; $T \,2p f
cd q; $T \\ f
cd q; $T \\\,a\,p f
cd q; $T \\\\a\\p f
cd q; $T \{\;\;p\;\;\} f
cd q; $T \{ba\}\;:a f
cd q; $T \{p\;\} f
cd q; $T \{p\}\;p f
cd q; $T \{q\} f
cd q; $T \{s/a/b/\} f
cd q; $T \} f
cd q; $T a\ \ \\\ \ x f
cd q; $T a\ x g
cd q; $T a\\\ \ x f
cd q; $T a\\text f
cd q; $T b\ a\ \;\ :a\  f
cd q; $T b\;p f
cd q; $T ba\;:a\;p f
cd q; $T ba\} f
cd q; $T bx\;p\;:x f
cd q; $T c f
cd q; $T c\\ f
cd q; $T e\ printf\ hi f
cd q; $T i\ x g
cd q; $T l\ 0 f
cd q; $T l\ 1 f
cd q; $T n\;=\;n\;= f
cd q; $T n\;N\;s/\\n/-/ n
cd q; $T n\;d f
cd q; $T n\;n\;n\;p f
cd q; $T p .
cd q; $T p d/
cd q; $T p f nofile f
cd q; $T p g g
cd q; $T p#x f
cd q; $T p\} f
cd q; $T q f
cd q; $T q5\;p f
cd q; $T q\ 5 f
cd q; $T q\ \ 5\  f
cd q; $T q\;p f
cd q; $T q\} f
cd q; $T r\ /dev/null f
cd q; $T r\ f g
cd q; $T r\ f\;p f
cd q; $T r\ g f
cd q; $T s+b\\++X+ h
cd q; $T s.\\..X. h
cd q; $T s.b\\.c.X. h
cd q; $T s/.\*/\"\&\"/\;1s/\^/\[/\;\$s/\$/\]/ f
cd q; $T s//x/\;s/a/b/ f
cd q; $T s/A/x/Ig f
cd q; $T s/A/x/i f
cd q; $T s/\ \*\$//\;s/x\*\$/\!/ w
cd q; $T s/\$/X/g f
cd q; $T s/\$/\&\&/\;s/\^/\&x/ w
cd q; $T s/\$/\\Ufoo/2 f
cd q; $T s/\*a/x/ f
cd q; $T s/\[/ b
cd q; $T s/\[/\]/x/ f
cd q; $T s/\[\[.\].\]/\]/X/g b
cd q; $T s/\[\[.a.\]\]/X/ f
cd q; $T s/\[\[.xx.\]\]/X/ f
cd q; $T s/\[\[:alpha:/X/ f
cd q; $T s/\[\[:alpha:\]/\]/X/g b
cd q; $T s/\[\[=a=\]\]/X/ f
cd q; $T s/\[\\.\]/X/ h
cd q; $T s/\[\\/\]/X/g b
cd q; $T s/\[\\\\\]/X/g b
cd q; $T s/\[\\\\n\]/X/g h
cd q; $T s/\[\\\]/X/g b
cd q; $T s/\[\\\]\]/X/g b
cd q; $T s/\[\\\]a\]/X/ f
cd q; $T s/\[\\n/\]/X/g b
cd q; $T s/\[\\n\]/Z/\;s/\[\\t\]/Q/ f
cd q; $T s/\[\\w\]/X/g h
cd q; $T s/\[\\x0a\]/Z/g h
cd q; $T s/\[\\x24\]/Z/g h
cd q; $T s/\[\\x26\]/Z/g h
cd q; $T s/\[\\x2a\]/Z/g h
cd q; $T s/\[\\x2e\]/Z/g h
cd q; $T s/\[\\x31\]/Z/g h
cd q; $T s/\[\\x5b\]/Z/g h
cd q; $T s/\[\\x5c\]/Z/g h
cd q; $T s/\[\\x5d\]/Z/g h
cd q; $T s/\[\]/X/ f
cd q; $T s/\[\]/\]/X/g b
cd q; $T s/\[\]\]/X/ f
cd q; $T s/\[\^/\]/X/g b
cd q; $T s/\[\^\ \]\*\$/\<\&\>/ w
cd q; $T s/\[\^\\n\]/X/g f
cd q; $T s/\[\^\]/\]/X/g b
cd q; $T s/\[\^\]\]/X/ f
cd q; $T s/\[a-/\]/X/ b
cd q; $T s/\[a-\]/X/ f
cd q; $T s/\[a/X/ f
cd q; $T s/\[a/\]b/x/ f
cd q; $T s/\\%/X/ f
cd q; $T s/\\-/X/ f
cd q; $T s/\\B/X/g f
cd q; $T s/\\W/_/ w
cd q; $T s/\\\$/X/ h
cd q; $T s/\\\(.\*\\\)\\n\*\\1\$/X/ w
cd q; $T s/\\\(.\\\)/\\U\\1\\l\\1Z/ f
cd q; $T s/\\\(.\\\)\\\(.\\\)\*/\\2/ f
cd q; $T s/\\\(/X/ f
cd q; $T s/\\\(\*a\\\)/x/ f
cd q; $T s/\\\(\\\)/X/ f
cd q; $T s/\\\(\^\\\|\[\^0-9.\]\\\)\\\(\[0-9\]\*\\\)\\\(\[0-9\]\\\{3\\\}\\\)/\\1\\2\,\\3/g n
cd q; $T s/\\\(\^\\\|b\\\)c\*/X/2 f
cd q; $T s/\\\(\^a\\\)/x/ f
cd q; $T s/\\\(a\$\\\)/x/ f
cd q; $T s/\\\(a\\\)/x/\;s//\\1/ f
cd q; $T s/\\\(a\\\)\\\|b/\[\\1\]/g f
cd q; $T s/\\\(one\\\)\ \\\(two\\\)/\\2\ \\1/\;s/\\bo/O/\;s/\\Bn/N/ w
cd q; $T s/\\\(x\*\\\)\*/X/g f
cd q; $T s/\\\)/X/ f
cd q; $T s/\\\<./X/g f
cd q; $T s/\\\[/X/ b
cd q; $T s/\\\[/\]/ b
cd q; $T s/\\\\/X/ b
cd q; $T s/\\\\\[/\]/X/ b
cd q; $T s/\\\^/X/ h
cd q; $T s/\\\`o/X/\;s/o\\\'/Y/ w
cd q; $T s/\\\}/X/ f
cd q; $T s/\\b/X/g f
cd q; $T s/\\cx/x/ f
cd q; $T s/\\d046/Z/ h
cd q; $T s/\\d097/x/ f
cd q; $T s/\\n/X/ h
cd q; $T s/\\n/Z/ f
cd q; $T s/\\o056/Z/ h
cd q; $T s/\\o141/x/ f
cd q; $T s/\\q/X/ f
cd q; $T s/\\s\\+/\\n/g w
cd q; $T s/\\w\\+/\[\&\]/2 w
cd q; $T s/\\x0a/Z/g h
cd q; $T s/\\x2/Z/ h
cd q; $T s/\\x24/Z/g h
cd q; $T s/\\x26/Z/g h
cd q; $T s/\\x2a/Z/g h
cd q; $T s/\\x2e/Z/g h
cd q; $T s/\\x31/Z/g h
cd q; $T s/\\x5b/Z/g h
cd q; $T s/\\x5c/Z/g h
cd q; $T s/\\x5d/Z/g h
cd q; $T s/\\x5e/Z/ f
cd q; $T s/\\x61/Z/ f
cd q; $T s/\\xg/Z/ h
cd q; $T s/\^/X/g f
cd q; $T s/\^\*a/x/ f
cd q; $T s/\^\\+/X/ f
cd q; $T s/a.\*\\\(b\\\)\\\{0\,1\\\}/\[\\1\]/ h
cd q; $T s/a/\&\\\&/ f
cd q; $T s/a/\\U\&x\\Ey/ f
cd q; $T s/a/\\u\\Lxyz\ ABC/ f
cd q; $T s/a/\\ux\\uy\\E\\Uz/ f
cd q; $T s/a/b/#x f
cd q; $T s/a/b/3g3 f
cd q; $T s/a/b/99999999999999999999 f
cd q; $T s/a/b/IW\ x f
cd q; $T s/a/b/\ \;\ p f
cd q; $T s/a/b/\ p f
cd q; $T s/a/b/\;T\;q f
cd q; $T s/a/b/\;\;s/b/c/ f
cd q; $T s/a/b/\;s//x/ f
cd q; $T s/a/b/\;ta\;s/\$/\!/\;:a\;s/\$/\?/ f
cd q; $T s/a/b/\} f
cd q; $T s/a/b/e f
cd q; $T s/a/b/ee f
cd q; $T s/a/b/gI f
cd q; $T s/a/b/mM f
cd q; $T s/a/b/w\ /dev/stderr f
cd q; $T s/a/x/\;N\;t\;s/\$/\!/ f
cd q; $T s/a/x/\;n\;s/z/z/\;t\;s/\$/\!/ f
cd q; $T s/a/x\\/y/ f
cd q; $T s/a\$b/x/ f
cd q; $T s/a\*/x/g f
cd q; $T s/a\\+/x/ f
cd q; $T s/a\\/\[/\]\*b/X/ b
cd q; $T s/a\\\{1\,99999\\\}/x/ f
cd q; $T s/a\\\{1x\\\}/X/ f
cd q; $T s/a\\\{\,2\\\}/X/ f
cd q; $T s/a\\\{x\\\}/X/ f
cd q; $T s/a\\\|\\\|b/X/ f
cd q; $T s/a\\\|\^b/x/ f
cd q; $T s/a\^b/x/ h
cd q; $T s/b/\<\\x0a\>/ h
cd q; $T s/b/\<\\x24\>/ h
cd q; $T s/b/\<\\x26\>/ h
cd q; $T s/b/\<\\x2a\>/ h
cd q; $T s/b/\<\\x2e\>/ h
cd q; $T s/b/\<\\x31\>/ h
cd q; $T s/b/\<\\x5b\>/ h
cd q; $T s/b/\<\\x5c\>/ h
cd q; $T s/b/\<\\x5d\>/ h
cd q; $T s/b/\\c/ h
cd q; $T s/b/\\cM/ h
cd q; $T s/b/\\c\[/ h
cd q; $T s/b/\\c\\\\/ h
cd q; $T s/b/\\c\\d/ h
cd q; $T s/b/\\ca/ h
cd q; $T s/b/\\d300/ h
cd q; $T s/b/\\d9/ h
cd q; $T s/b/\\xg/ h
cd q; $T s/b/x\\ty\\x41\\o101\\d065\\cA/ f
cd q; $T s/b\*/x/2 f
cd q; $T s/b\*/x/3g f
cd q; $T s/b\\\|/x/g f
cd q; $T s/c\^/X/ h
cd q; $T s/e\ \*/X/g w
cd q; $T s/o\\\{2\,\\\}/X/ w
cd q; $T s/x\*\[/\]/\&\&/ b
cd q; $T s/x\\\{0\\\}/X/g f
cd q; $T s1b1\\11 h
cd q; $T s\$b\\\$\$X\$ h
cd q; $T s\&b\&\\\&\& h
cd q; $T s\(b\(X\( h
cd q; $T s\*b\\\*c\*X\* h
cd q; $T s\,\\\,\,X\, h
cd q; $T s\,a\,/\, f
cd q; $T s\,a\\\,b\,X\, f
cd q; $T s\,a\\\|b\,X\, f
cd q; $T s\^\\\^\^X\^ h
cd q; $T s\|\[\\\|\]\|X\|g b
cd q; $T s\|\[\|\]\|X\| h
cd q; $T s\|\[\|\]\|X\|g b
cd q; $T s\|a\\\|b\|X\| f
cd q; $T sa\[a\]aXa f
cd q; $T snb\\nnXn h
cd q; $T snbnXn h
cd q; $T sxaxb\\xx f
cd q; $T w\ . f
cd q; $T w\ /dev/stdout g
cd q; $T y/// f
cd q; $T y/\[/\]/ b
cd q; $T y/\\//x/ f
cd q; $T y/\\a/b/ f
cd q; $T y/a/\\\&/ f
cd q; $T y/a/\\x41/ f
cd q; $T y/a/b/\ \;\ p f
cd q; $T y/a/b/\;p\} f
cd q; $T y/a\\bc/xyzw/ f
cd q; $T y/a\\nb/x\\ty/ f
cd q; $T y/abc/ABC/\;s/./\&\&/2 f
cd q; $T y/abc/\\\\n\\\\/ f
cd q; $T y/abc/x\\/z/ f
cd q; $T y\,\\\,\,x\, f
cd q; $T z\;s/\^/x/ f
# standard streams closed: nothing meant for one may land in a file
printf 'a\n' > in1; $T -i -e s/a/b/ -e 'w out1' in1 <&-; cat in1 out1
printf 'a\n' > in1; $T -i -e s/a/b/ -e 'w out1' in1 >&-; cat in1 out1
printf 'a\n' > in1; $T -i -e s/a/b/ -e 'w out1' in1 2>&-; cat in1 out1
printf 'a\n' > in1; $T -i -e s/a/b/ -e 'w out1' in1 <&- >&- 2>&-; cat in1 out1
# With standard streams closed, no file takes their place.
cd q; $T -i 's/a/X/;w o' f >&-; cat f o
cd q; $T -n -i 'p;=;l' f >&-; cat f
cd q; $T p f >&-; echo $?; cat f
