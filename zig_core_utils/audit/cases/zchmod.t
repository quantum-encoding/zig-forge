!setup
echo a > a; echo b > b; mkdir -p d/s; echo x > d/x; ln -s a sl; ln -s nowhere dang; ln -s ../b d/bl; chmod 644 a b d/x
!end
$T 755 a
$T 0600 a b
$T +x a
$T u+x a
$T a-r a
$T u=rw,g=r,o= a
$T u=g a
$T g=u,o-r a
$T u+s a
$T g+s d
$T +t d
$T 4755 a
$T 1777 d
$T 2755 d; $T 755 d
$T 2755 d; $T 0755 d
$T 2755 d; $T 00755 d
$T 2755 d; $T =755 d
$T a+X a d
$T u+x a; $T a+X a
$T -R 700 d
$T -R go-rwx d
$T -R a+X d
$T -Rv 700 d
$T -Rc 700 d
$T -v 644 a
$T -v 600 a
$T -c 644 a
$T -c 600 a
$T -f 600 nofile
$T 600 nofile
$T 600 nofile a
$T 600 sl
$T 600 dang
$T -R 600 sl
$T -h 600 sl
$T 999 a
$T 77777 a
$T bogus a
$T u+q a
$T
$T 644
$T --reference=b a
chmod 600 b; $T --reference=b a
$T --reference=nofile a
$T -x a
$T -w a
$T -rwx a
$T -- -r a
umask 077; $T +x a
umask 022; $T +w a
umask 022; $T =rwx a
umask 022; $T -w a
$T u+rwx,g+rx,o+r a
$T ug+w,o-r a
$T ug=o a
$T u+x-w a
$T +s a
$T o+s a
$T u= a
$T = a
$T --preserve-root -R 700 d
$T -R 000 d
$T /dev/null 644
$T 600 /etc/passwd
$T -R 755 nofile d
$T --bogus
$T 7 a
$T '' a
$T u+x, a
$T a+rw a b d
$T -P 700 sl
$T -P u-x sl
$T -vP u-x sl
$T -vh 600 sl
$T -vh 600 a
$T -vh 600 dang
$T -v --dereference 600 sl
$T -v --dereference 600 dang
$T -RP 700 dl
$T -RvP 700 dl
$T -RvH 700 dl
$T -Rv 700 dl
$T -RvL 700 dl
$T -RvL 700 d
$T -Rvh 700 d
$T -Rvh 700 dl
$T -RvhL 700 d
$T -Rv --dereference 700 d
$T -RvH --dereference 700 d
$T -RvP --dereference 700 d
ln -s .. d/up; $T -RvL 700 d
$T -v 600 nofile
$T -fv 600 nofile
$T -v 600 dang
$T -Rv 000 d
mkdir -p d/n/m; chmod 0 d/n; $T -Rv a-x d
mkdir -p d/n/m; chmod 0 d/n; $T -Rv u+rwX d
$T -v 4600 a
$T -c 2755 d; $T -c 755 d; $T -c 00755 d; $T -c g-s d
$T -Rv 700 d//
$T -Rv 700 d/.
$T -v 700 d/ a/
$T -w -x a
$T -w,+x a
$T -v -w a
umask 077; $T -v +w a
$T -Rw a
$T -r --reference=b a
$T --reference=b
$T -c --reference=d a
$T --reference=sl b
$T -v -- -w a
$T -v a=u a
$T -v u=s,g=s,o=t a
$T +4000 a
$T u+4000 a
$T +8 a
$T 07777 d; $T 0 d
$T -v u+X,g=u,o=g,o-x a
$T 644 a >/dev/full
$T -v 600 a >/dev/full
$T --rec 700 d
$T --re 700 d
$T --no 700 d
$T -v
$T --verbose=1 600 a
$T -Rv 700 a d sl dang nofile
touch 'a b' "it's"; $T -v 600 'a b' "it's"
printf x > "$(printf 'n\nl')"; $T -v 600 n*
mkfifo p; $T -v 600 p
$T -v 1777 a
$T -v 600 a a
umask 022; $T +w,-x a
umask 0; $T +w a
umask 077; $T =r a b d
umask 022; $T -R =rwX d
umask 027; $T -Rv +w d
ln -s ../a d/al; $T -R 777 d
mkdir o; echo s > o/f; ln -s ../o d/ol; $T -R 777 d
mkdir o; echo s > o/f; ln -s ../o d/ol; $T -RL 700 d
p=d; for i in $(seq 1 60); do p=$p/n; mkdir $p; done; $T -R 711 d
p=d; for i in $(seq 1 60); do p=$p/n; mkdir $p; done; $T -Rv go= d
p=d; for i in $(seq 1 38); do mkdir q$i; ln -s ../q$((i+1)) q$i/n; done; mkdir q39; $T -RL 711 q1
[root] $T -R 700 d
[root] $T -Rv 6755 d
[root] $T -Rv ug+s d
[root] chown 1000 a; $T -v 600 a
[root] mknod c c 1 3; $T -v 600 c
[root] $T -Rv --preserve-root 700 d
$T -R --preserve-root bogus /
$T 600 /etc/passwd /etc/group a
$T -v 600 /etc/passwd
$T -c 600 /etc/passwd
$T -f 600 /etc/passwd
# A name swapped for a link while -R runs must not reach the file outside.
[nofs,nostderr] mkdir o; echo s > o/f; chmod 600 o/f; touch go; (while [ -e go ]; do ln -sfn ../o/f d/r; rm -f d/r; echo > d/r; done) & for i in $(seq 150); do $T -R 777 d; done; rm go; wait; stat -c %a o/f
[nofs,nostderr] mkdir o; echo s > o/f; chmod 600 o/f; touch go; (while [ -e go ]; do ln -sfn ../o d/r; rm -f d/r; mkdir d/r; rmdir d/r; done) & for i in $(seq 150); do $T -R 777 d; done; rm go; wait; stat -c %a o/f
