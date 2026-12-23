!setup
echo a > a; echo b > b; mkdir -p d/s; echo x > d/x; ln -s a sl; ln -s nowhere dang; ln -s ../b d/bl; chmod 4755 a
!end
[root] $T 5 a
[root] $T 6 a
[root] $T bin a
[root] $T '' a
[root] $T nosuch a
[root] $T -R 6 d
[root] $T -R 6 sl
[root] $T 6 sl
[root] $T -h 6 sl
[root] $T 6 dang
[root] $T -h 6 dang
[root] $T -RL 6 d
[root] $T -RP 6 d
[root] $T -RH 6 d
[root] $T -Rh 6 d
[root] $T -v 6 a
[root] $T -v 6 a; $T -v 6 a
[root] $T -c 6 a; $T -c 6 a
[root] $T -c 5 a
[root] $T -Rv 6 d
[root] $T --reference=b a
[root] chown 7:8 b; $T --reference=b a
[root] $T --reference=nofile a
[root] $T 5 nofile
[root] $T 5 nofile a
[root] $T -f 5 nofile
[root] $T 4294967295 a
[root] $T 99999999999 a
[root] $T -1 a
[root] $T +5:+6 a
[root] $T --preserve-root -R 5 d
[root] $T --bogus
$T 5 a
$T root a
$T t a
$T
$T 5
