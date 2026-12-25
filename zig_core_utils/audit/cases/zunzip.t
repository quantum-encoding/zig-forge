# Archives of other programs, hostile ones and the usual options are in
# zunzip/test/anchors.py; these are the command line, what is there already, and errors.
!ref unzip
!setup
mkdir -p a/b a/empty; seq 200 > a/one; echo two > a/two; echo x > a/b/deep; echo '#!' > a/run; chmod 755 a/run; chmod 600 a/two; chmod 700 a/b; ln -s one a/ln; printf 'k\n' > 'a/sp ace'; touch a/zero
export TZ=UTC; find a -exec touch -h -d '2001-02-03 04:05:06 UTC' {} +
(cd a; find * | sort | zip -qXy ../z.zip -@); (cd a; zip -qX0 ../s.zip one two); cp z.zip n.x; mkdir o; echo mine > o/two; touch -d '2010-01-01 UTC' o/two; mv a ..
!end
$T z.zip
$T z
$T n.x
$T n
$T nofile
$T
$T z.zip two
$T z.zip two b/deep
$T z.zip '*e*'
$T z.zip 'b/*'
$T z.zip '*' -x two
$T z.zip -x two 'b/*'
$T z.zip nomatch
$T z.zip two nomatch
$T z.zip -x nomatch
$T z.zip TWO
$T -C z.zip TWO
$T z.zip '[a-t]*'
$T -d o z.zip one
$T -d new z.zip
$T -d new/er z.zip two
$T z.zip -d new
$T z.zip -dnew
$T z.zip two -d new
$T z.zip -d
$T -d o -o z.zip; cat o/two
$T -d o -n z.zip; cat o/two
$T -n z.zip two -d o; cat o/two
$T -u -o -d o z.zip; cat o/two; ls -A o
$T -f -o -d o z.zip; cat o/two; ls -A o
touch -d '1999-01-01 UTC' o/two; $T -f -o -d o z.zip; cat o/two; ls -A o
touch -d '1999-01-01 UTC' o/two; $T -uo -d o z.zip; cat o/two; ls -A o
[nostderr] $T -d o z.zip < /dev/null; cat o/two
[nostderr] echo y | $T -d o z.zip two; cat o/two
[nostderr] echo n | $T -d o z.zip two; cat o/two
[nostderr] echo A | $T -d o z.zip; cat o/two
[nostderr] echo N | $T -d o z.zip; cat o/two
[nostderr] printf 'r\nthree\n' | $T -d o z.zip two; ls o; cat o/three
[nostderr] printf 'q\ny\n' | $T -d o z.zip two; cat o/two
$T -j z.zip
$T -jo z.zip b/deep
$T -q z.zip
$T -qq z.zip
$T -D z.zip; stat -c '%Y %n' * | sed -E 's/^1[0-9]{9}/NOW/'
$T -DD z.zip one; stat -c %Y one | cut -c1
$T -l z.zip
$T -l z.zip two
$T -l z.zip nomatch
$T -lq z.zip
$T -lqq z.zip
$T -v s.zip
$T -v s.zip one
$T -Z1 z.zip
$T -Z1 z.zip 'b*'
$T -t z.zip
$T -t z.zip two
$T -tq z.zip
$T -tqq z.zip
$T -t z.zip nomatch
$T -p z.zip two
$T -p z.zip two one | md5sum
$T -p z.zip nomatch
$T -p z.zip | md5sum
$T -p z.zip ln
$T -z z.zip
echo note | zip -qz z.zip; $T -z z.zip; $T -l z.zip | head -3
$T -p z.zip one > /dev/full
$T -l z.zip > /dev/full; echo $?
$T -d nodir/x/y z.zip two
$T -d z.zip z.zip
$T -d two z.zip
ln -s o l; $T -o -d l z.zip two; cat o/two
chmod 555 o; $T -o -d o z.zip one; chmod 755 o; ls o
chmod 444 o/two; $T -o -d o z.zip two; stat -c %a o/two
mkdir one; $T -o z.zip one; ls -d one
echo x > b; $T -o z.zip b/deep; cat b
ln o/two hard; $T -o -d o z.zip two; cat hard; stat -c %h o/two
umask 077; $T z.zip one run; stat -c '%a %n' one run
touch e.zip; $T e.zip
echo junk > e.zip; $T e.zip
head -c 300 z.zip > e.zip; $T e.zip
[nostderr] (echo front; cat z.zip) > e.zip; $T -t e.zip | tail -1
(cat z.zip; echo) > e.zip; $T -tq e.zip
[nostderr,nostdout] sed 's/two/tvo/' s.zip > e.zip; $T -tq e.zip
$T - < z.zip
$T z.zip z.zip
$T z.zip -- two
$T -- z.zip two
mv z.zip -z.zip; $T -l ./-z.zip | tail -1
mv z.zip 'z z.zip'; $T -l 'z z.zip'
mv z.zip 'z[1].zip'; $T -l 'z[1].zip' | tail -1
mv z.zip Z.ZIP; $T -l Z | tail -1
mkdir z; $T -l z | tail -1
mkdir q; mv z.zip q; $T q/z two
chmod 0 z.zip; $T z.zip
$T --bogus z.zip
$T -Q z.zip
UNZIP=-qq $T z.zip two
python3 -c 'import zipfile as z;f=z.ZipFile("p.zip","w");f.writestr(z.ZipInfo("a\\b"),"x");f.writestr("c:d","y");f.writestr("e\nf","w")'; [ -f p.zip ] && $T -o p.zip two
[root] chown -R 3:4 o; $T -o -d o z.zip two; stat -c '%u %g %a' o/two
[root] $T z.zip; stat -c '%u %g %a %n' *
[root] $T -X z.zip; stat -c '%u %g %a %n' *
[utf8] mkdir q; echo u > q/ü; touch -d 2001-01-01 q/ü; (cd q; zip -qX ../u.zip ü); $T u.zip; ls
[utf8] mkdir q; echo u > q/ü; touch -d 2001-01-01 q/ü; (cd q; zip -qX ../u.zip ü); $T -l u.zip
