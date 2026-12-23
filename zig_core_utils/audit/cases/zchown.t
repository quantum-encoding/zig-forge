!setup
echo a > a; echo b > b; mkdir -p d/s; echo x > d/x; ln -s a sl; ln -s nowhere dang; ln -s ../b d/bl; chmod 4755 a
!end
[root] $T 5 a
[root] $T 5:6 a
[root] $T :6 a
[root] $T daemon a
[root] $T daemon:bin a
[root] $T daemon: a
[root] $T :bin a
[root] $T daemon.bin a
[root] $T : a
[root] $T '' a
[root] $T nosuch a
[root] $T daemon:nosuch a
[root] $T :nosuch a
[root] $T -R 5:6 d
[root] $T -R 5:6 sl
[root] $T 5:6 sl
[root] $T -h 5:6 sl
[root] $T 5:6 dang
[root] $T -h 5:6 dang
[root] $T -RL 5:6 d
[root] $T -RP 5:6 d
[root] $T -RH 5:6 d
[root] $T -Rh 5:6 d
[root] $T -v 5:6 a
[root] $T -v 5:6 a; $T -v 5:6 a
[root] $T -c 5:6 a; $T -c 5:6 a
[root] $T -c 5 a
[root] $T -Rv 5:6 d
[root] $T --from=0:0 5:6 a
[root] $T --from=9 5:6 a
[root] $T --from=:9 5:6 a
[root] $T --from=0 5 a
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
$T t:t a
$T :t a
$T
$T 5
[root] $T 5: a
[root] ln -s .. d/up; $T -RL 5:6 d
[root] $T -RvH 5:6 d sl
[root] ln -s d dl; $T -RvH 5:6 dl
[root] ln -s d dl; $T -RvP 5:6 dl
[root] ln -s d dl; $T -RvL 5:6 dl
[root] ln -s d dl; $T -Rv 5:6 dl
[root] $T -R --dereference 5:6 d
[root] $T -RH --dereference 5:6 d
[root] $T -RHh 5:6 d
[root] $T -vh 5:6 sl
[root] $T -v 5:6 sl nofile
[root] $T -cR 5:6 d; $T -cR 5:6 d
[root] mkdir o; echo s > o/f; ln -s ../o d/ol; $T -R 5:6 d
[root] mkdir o; echo s > o/f; ln -s ../o d/ol; $T -RL 5:6 d
[root] p=d; for i in $(seq 1 60); do p=$p/n; mkdir $p; done; $T -R 5:6 d
[root] for i in $(seq 1 38); do mkdir q$i; ln -s ../q$((i+1)) q$i/n; done; mkdir q39; $T -RL 5:6 q1
[root] mkfifo p; mknod c c 1 3; $T -v 5:6 p c
[root] mkfifo p; $T --from=0 5:6 p
[root] $T -v --from=0:9 5:6 a
[root] $T -v --from=:0 5:6 a sl d
[root] $T -vR --from=0 5:6 d
[root] $T -vh --from=0 5:6 sl
[root] $T --from=nosuch 5:6 a
[root] $T --from=:nosuch 5:6 a
[root] $T --from=4294967295 5:6 a
[root] $T --from=0.0 5:6 a
[root] $T --from= 5:6 a
[root] chmod 6755 a; $T 5:6 a
[root] $T -v 5:6 a >/dev/full
[root] $T 5:6 d// a/
[root] $T -vf 5:6 nofile
$T -v 5:6 a
$T -vf 5:6 a
$T -vR 5:6 d
mkdir -p d/n/m; chmod 0 d/n; $T -vR 5:6 d
$T -vf 5:6 nofile
$T -v --reference=/etc/passwd a
$T -v --reference=/etc/passwd --from=1000 a
[root] $T --reference=b
[root] $T --reference
[root] $T -vh :6 sl
[root] $T -v :6 sl nofile
[root] mkfifo p; mknod c c 1 3; $T -v :6 p c
[root] $T -v --from=0:9 :6 a
[root] $T -v --from=:0 :6 a sl d
[root] $T -vR --from=0 :6 d
[root] $T -vh --from=0 :6 sl
[root] $T -v :6 a >/dev/full
[root] $T -vf :6 nofile
$T -v :6 a
$T -vf :6 a
$T -vR :6 d
mkdir -p d/n/m; chmod 0 d/n; $T -vR :6 d
$T -vf :6 nofile
[root] $T -v 5 a
[root] $T -v :6 a
[root] $T -v : a
[root] $T -v '' a
[root] $T -v daemon: a
[root] $T -v +5:+6 a
[root] $T -v 0 a
[root] $T -v :0 a
[root] $T -v root:0 a
[root] $T nosuch: a
[root] $T nosuch.bin a
[root] $T daemon.nosuch a
[root] $T 5.6 a
[root] $T .bin a
[root] $T 5:4294967295 a
[root] $T :4294967295 a
[root] $T 4294967294:4294967294 a
[root] $T 4294967296 a
[root] $T +4294967295 a
[root] $T ' 5' a
[root] $T 5x a
[root] $T + a
[root] $T daemon:bin:x a
# A name swapped for a link while -R runs must not reach the file outside.
[root,nofs,nostderr] mkdir o; echo s > o/f; touch go; (while [ -e go ]; do ln -sfn ../o d/r; rm -f d/r; mkdir d/r; rmdir d/r; ln -s ../o/f d/r; rm -f d/r; done) & for i in $(seq 150); do $T -R 5:6 d; done; rm go; wait; stat -c %u:%g o/f
