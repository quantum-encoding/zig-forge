# Members, headers, levels and sizes of 4 GiB are in zzip/test/anchors.py; these are the
# command line, changes to an archive that exists, and errors. Archives are shown with
# unzip, as each program compresses in its own way.
!ref zip
!setup
mkdir -p a/b a/empty; seq 200 > a/one; echo two > a/two; echo x > a/b/deep; echo '#!' > a/run; chmod 755 a/run; chmod 600 a/two; ln -s one a/ln; printf 'k\n' > 'a/sp ace'; touch a/zero; echo h > a/.hid
export TZ=UTC; find a -exec touch -h -d '2001-02-03 04:05:06 UTC' {} +; cp -a a ..; (cd a; find * .hid | sort | zip -qXy ../z.zip -@); seq 5000 > new; touch -d '2010-01-01 UTC' new
!end
!define
L() { for x in "${@:-z.zip}"; do unzip -Z1 $x; unzip -v $x | awk 'NF>7{print $1,$5,$6,$7}'; unzip -Zl $x | grep '^[-dl]' | cut -c1-19; done; }
!end
[nofs] $T n.zip new; L n.zip
[nofs] $T n new; ls; L n.zip
[nofs] $T n.x new; ls; L n.x
[nofs,sorted] $T -r n.zip a; L n.zip
[nofs,sorted] $T -ry n.zip a; L n.zip
[nofs] $T n.zip a; L n.zip
[nofs] $T n.zip a/one a/two; L n.zip
[nofs] $T -j n.zip a/one a/b/deep; L n.zip
[nofs,sorted] $T -rj n.zip a/b; L n.zip
[nofs,sorted] $T -rD n.zip a; L n.zip
[nofs,sorted] $T -r n.zip a -x 'a/b*'; L n.zip
[nofs,sorted] $T -r n.zip a -x a/one a/two; L n.zip
[nofs,sorted] $T -r n.zip a -i '*e*'; L n.zip
[nofs,sorted] $T -r n.zip . -x n.zip z.zip; L n.zip
[nofs,sorted] $T -r n.zip ./a; L n.zip
[nofs,sorted] cd a; $T -r ../n.zip ../a/b; cd ..; L n.zip
[nofs,sorted] $T -r n.zip $PWD/a/b; unzip -Z1 n.zip | grep -c '^/'
[nofs] $T -q n.zip new; L n.zip
[nofs] $T -0 n.zip a/one; unzip -v n.zip | grep one
[nofs] $T -X n.zip a/one; L n.zip
[nofs] $T -9 n.zip new; unzip -p n.zip | cmp - new
[nofs] $T -1 n.zip new; unzip -p n.zip | cmp - new
[nofs] $T z.zip new; L
[nofs] cp new one; $T z.zip one; L; unzip -p z.zip one | cmp - new
[nofs,sorted] cd a; $T -r ../z.zip .; cd ..; L
[nofs] cp new one; $T -u z.zip one; L
[nofs] cp new one; touch -d 1999-01-01 one; $T -u z.zip one; echo $?; L
[nofs] cp new one; $T -f z.zip one new; L
[nofs] cp new one; $T -f z.zip; echo $?; L
[nofs] cp new one; $T -u z.zip; echo $?; L
[nofs] cp new one; touch -d 1999-01-01 one; $T -f z.zip one; echo $?; L
[nofs] $T -f z.zip; echo $?; L
[nofs] $T -f z.zip nomatch; echo $?
[nofs] $T -d z.zip one; L
[nofs] $T -d z.zip 'b*'; L
[nofs] $T -d z.zip one nomatch; echo $?; L
[nofs] $T -d z.zip nomatch; echo $?; L
[nofs] $T -d nofile.zip one; echo $?; ls
[nofs] $T -d z.zip '*' -x two; L
[nofs] echo note | zip -qz z.zip; $T z.zip new; unzip -z z.zip
[nofs] $T - new > n.zip; L n.zip
[nofs] cat new | $T n.zip -; unzip -p n.zip | cmp - new
[nofs] cat new | $T - - > n.zip; unzip -p n.zip | cmp - new
[nofs] printf 'new\na/one\n' | $T n.zip -@; L n.zip
[nofs] $T n.zip nofile; echo $?; ls
[nofs] $T n.zip new nofile; echo $?; ls
[nofs] $T z.zip nofile; echo $?; L
[nofs] $T n.zip; echo $?; ls
$T --bogus n.zip new
$T -K n.zip new
[nofs] $T n.zip new new; L n.zip
[nofs] $T -j n.zip a/one a/b/../one; L n.zip
[nofs] mkfifo p; $T n.zip new p; echo $?; ls
[nofs,sorted] mkfifo p; timeout 10 $T -r n.zip . -x '*.zip'; echo $?; L n.zip
[nofs,sorted] chmod 0 a/one; $T -r n.zip a; echo $?; L n.zip
[nofs,sorted] ln -s nofile a/bad; $T -r n.zip a; echo $?; L n.zip
[nofs,sorted] ln -s .. a/up; timeout 20 $T -ry n.zip a; echo $?; L n.zip
echo junk > z.zip; $T z.zip new; echo $?; cat z.zip
head -c 300 z.zip > e.zip; $T e.zip new; echo $?; wc -c e.zip
touch e.zip; $T e.zip new; echo $?; wc -c < e.zip | cut -c1
[nofs] chmod 444 z.zip; $T z.zip new; echo $?; stat -c %a z.zip; unzip -Z1 z.zip | wc -l
[nofs] chmod 600 z.zip; $T z.zip new; echo $?; stat -c %a z.zip
[nofs,nostdout] chmod 555 .; $T z.zip new; echo $?; chmod 755 .; ls -A; unzip -tqq z.zip
[nofs] chmod 555 .; $T n.zip new; echo $?; chmod 755 .; ls -A
[nofs] ln -s z.zip l.zip; $T l.zip new; ls -l l.zip | cut -c1; unzip -Z1 z.zip | wc -l
[nofs] ln z.zip h.zip; $T z.zip new; stat -c %h z.zip; unzip -Z1 h.zip | wc -l
[nofs] mkdir d.zip; $T d.zip new; echo $?; ls -A
[nofs] $T nodir/n.zip new; echo $?; ls -A
[nofs] $T /dev/full new; echo $?
[nofs] $T - new > /dev/full; echo $?
[nofs] umask 077; $T n.zip new; stat -c %a n.zip
[nofs,root] chown 3:4 z.zip; $T z.zip new; stat -c '%u %g %a' z.zip
[nofs] mv new -new; $T n.zip -- -new; L n.zip
[nofs] mv new 'n w'; $T n.zip 'n w'; L n.zip
[nofs] mv new '[x]'; $T n.zip '[x]'; L n.zip
[nofs] touch -d '1970-01-05 UTC' new; $T n.zip new; L n.zip
[nofs] touch -d '2050-01-05 UTC' new; $T n.zip new; L n.zip
[nofs] touch -d '2150-01-05 UTC' new; $T n.zip new; echo $?; ls
[nofs] touch e; $T n.zip e; L n.zip
[nofs] $T n.zip /proc/self/status > /dev/null; echo $?; unzip -p n.zip | grep -c .
[nofs,sorted] $T -r n.zip a; $T -r n.zip a; L n.zip
[nofs] $T -m n.zip new; ls
[nofs] $T -T n.zip new; echo $?
