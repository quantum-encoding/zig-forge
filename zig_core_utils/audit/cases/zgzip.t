!ref gzip
!setup
printf 'hello hello hello\n' > f; seq 1 50000 > b; : > e; mkdir d; gzip -k f b e; gzip -c b > c.gz; printf 'garbage' > g.gz; head -c 100 c.gz > t.gz; touch -d 2001-01-01 f; chmod 640 f; cp -p f u; cp b v
!end
[nofs] $T u; gzip -dc u.gz; ls u*
[nofs] $T -k u; ls u*; stat -c '%a %Y' u.gz
$T -c b | gzip -dc | md5sum
$T -d < c.gz | md5sum
$T -dc c.gz | md5sum
$T -dk c.gz; md5sum c
$T -d c.gz
$T -t c.gz
$T -t g.gz
$T -t t.gz
$T -dc t.gz | wc -c
$T -d g.gz
$T -d t.gz
$T -d f.gz < /dev/null; cat f
$T -df f.gz; cat f
[nofs] $T f < /dev/null; cat f | wc -c
$T -d f
$T nofile
$T d
$T -9 -c b | gzip -dc | md5sum
$T -1 -c b | gzip -dc | md5sum
$T -dc e.gz | wc -c
cat f.gz b.gz | $T -dc | md5sum
$T --bogus
$T -c b > /dev/full
$T -dc b.gz > /dev/full
head -c 20000000 /dev/zero | $T -c | gzip -dc | md5sum
seq 1 2000000 | $T -c | gzip -dc | md5sum
seq 1 2000000 | gzip -c | $T -dc | md5sum
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; gzip -c b > m/x.gz; $T -d m/x.gz; echo $?; ls m; umount m
[root] mkdir m; mount -t tmpfs -o size=8k tmpfs m; echo hi > m/s; $T -d -c b.gz > m/o; echo $?; umount m
$T -l b.gz | wc -l
