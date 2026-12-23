!setup
printf 'hello\n' > a; printf 'old b\n' > b; touch -d '2001-02-03 04:05:06' a
mkdir -p d/sub e f/d; echo x > d/x; ln -s a sl; ln -s nowhere dang; ln a hard; ln -s d dl
!end
$T a c
$T a b
$T a e
$T a b e
$T d e
$T d f
echo q > f/d/q; $T d f
$T a a
$T a hard
$T a sl
$T sl a; cat a
$T -f sl a; cat a
$T -b sl a; cat a
$T sl c
$T dang c
$T a dang
$T d d
$T d d/sub
$T d d/sub/new
$T a d/
$T a nodir/
$T a nodir/x
$T nofile c
$T nofile a e
$T a d/x
$T d a
$T d b
$T
$T a
$T a b c
$T -n a b
$T -u a b
$T -u b a
echo n | $T -i a b
echo y | $T -i a b
$T -f a b
$T -v a c
$T -v a b e
$T -t e a b
$T -T a e
$T -T d e
$T -T d f
$T -b a b
$T --backup=numbered a b
$T --backup=simple -S .o a b
$T --backup a e; echo n > a; $T --backup a e
$T --strip-trailing-slashes d/ g
$T d/ g
$T dl/ g
$T dl g
$T a b nodir
$T --bogus
$T --update=none a b
$T --exchange a b
$T --no-copy a c
$T a ./a
$T a d/../a
chmod 555 e; $T a e
chmod 444 b; $T a b < /dev/null
$T a /dev/shm/zcu-$$; cat /dev/shm/zcu-$$; stat -c '%a %Y' /dev/shm/zcu-$$; rm /dev/shm/zcu-$$
$T d /dev/shm/zcu-$$; (cd /dev/shm/zcu-$$; find . | sort; ls -l x | cut -c1-10); rm -r /dev/shm/zcu-$$
$T sl /dev/shm/zcu-$$; readlink /dev/shm/zcu-$$; rm /dev/shm/zcu-$$
mkdir g; ln d/x g/h; ln g/h g/i; $T g /dev/shm/zcu-$$; stat -c %h /dev/shm/zcu-$$/h; rm -r /dev/shm/zcu-$$
mkfifo p; $T p /dev/shm/zcu-$$; stat -c %F /dev/shm/zcu-$$; rm /dev/shm/zcu-$$
chmod 000 d/x; $T d /dev/shm/zcu-$$; echo $?; ls d; rm -rf /dev/shm/zcu-$$
[nostderr] mkdir /dev/shm/zcu-$$; echo keep > /dev/shm/zcu-$$/k; $T -T d /dev/shm/zcu-$$; echo $?; find d | sort; ls /dev/shm/zcu-$$; rm -r /dev/shm/zcu-$$
echo old > /dev/shm/zcu-$$; $T a /dev/shm/zcu-$$; cat /dev/shm/zcu-$$; rm /dev/shm/zcu-$$
[root] chown 7:8 a; chmod 4711 a; $T a /dev/shm/zcu-$$; stat -c '%u %g %a' /dev/shm/zcu-$$; rm /dev/shm/zcu-$$
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; head -c 200000 /dev/zero > big; $T big m/big; echo $?; ls -l big | cut -d' ' -f5; umount m
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; mkdir bd; head -c 200000 /dev/zero > bd/big; echo k > bd/a; $T bd m/; echo $?; ls bd; umount m
$T -- a c
$T -Z a c
$T -h
$T a b d e -v
$T d/x d/sub
$T -fi a b < /dev/null
$T -if a b < /dev/null
$T -in a b < /dev/null; cat b
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 <&-; cat out1; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 >&-; cat out1; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 2>&-; cat out1; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 out1 <&- >&- 2>&-; cat out1; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 /dev/shm/zmv-${PWD##*/} <&-; cat /dev/shm/zmv-${PWD##*/}; rm -f /dev/shm/zmv-${PWD##*/}; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 /dev/shm/zmv-${PWD##*/} >&-; cat /dev/shm/zmv-${PWD##*/}; rm -f /dev/shm/zmv-${PWD##*/}; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 /dev/shm/zmv-${PWD##*/} 2>&-; cat /dev/shm/zmv-${PWD##*/}; rm -f /dev/shm/zmv-${PWD##*/}; ls in1 2>&1 | wc -l
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 /dev/shm/zmv-${PWD##*/} <&- >&- 2>&-; cat /dev/shm/zmv-${PWD##*/}; rm -f /dev/shm/zmv-${PWD##*/}; ls in1 2>&1 | wc -l
# With standard streams closed, no file takes their place.
echo data > in1; $T -v in1 out1 >&-; cat out1
