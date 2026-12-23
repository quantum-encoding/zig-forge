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
