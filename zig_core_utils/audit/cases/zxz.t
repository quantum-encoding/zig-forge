!ref xz
!setup
printf 'hello hello hello\n' > f; seq 1 50000 > b; : > e; mkdir d; xz -k f b e; xz -c b > c.xz; printf 'garbage' > g.xz; head -c 100 c.xz > t.xz; touch -d 2001-01-01 f; chmod 640 f; cp -p f u; cp b v
!end
[nofs] $T u; xz -dc u.xz; ls u*
[nofs] $T -k u; ls u*; stat -c '%a %Y' u.xz
$T -c b | xz -dc | md5sum
$T -d < c.xz | md5sum
$T -dc c.xz | md5sum
$T -dk c.xz; md5sum c
$T -d c.xz
$T -t c.xz
$T -t g.xz
$T -t t.xz
$T -dc t.xz | wc -c
$T -d g.xz
$T -d t.xz
$T -d f.xz < /dev/null; cat f
$T -df f.xz; cat f
[nofs] $T f < /dev/null; cat f | wc -c
$T -d f
$T nofile
$T d
$T -9 -c b | xz -dc | md5sum
$T -1 -c b | xz -dc | md5sum
$T -dc e.xz | wc -c
cat f.xz b.xz | $T -dc | md5sum
$T --bogus
$T -c b > /dev/full
$T -dc b.xz > /dev/full
head -c 20000000 /dev/zero | $T -c | xz -dc | md5sum
seq 1 2000000 | $T -c | xz -dc | md5sum
seq 1 2000000 | xz -c | $T -dc | md5sum
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; xz -c b > m/x.xz; $T -d m/x.xz; echo $?; ls m; umount m
[root] mkdir m; mount -t tmpfs -o size=8k tmpfs m; echo hi > m/s; $T -d -c b.xz > m/o; echo $?; umount m
$T -l b.xz | wc -l
