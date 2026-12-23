!ref sed
!setup
printf 'hello world\nfoo bar\nbaz foo foo\n\nlast\n' > f; printf 'x\ny' > g; printf 's/foo/F/\n2d\n' > s; chmod 640 f; mkdir d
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
