!ref zstd
!setup
printf 'hello hello hello\n' > f; seq 1 50000 > b; : > e; mkdir d; zstd -q -k f b e; zstd -q -c b > c.zst; printf 'garbage' > g.zst; head -c 100 c.zst > t.zst; touch -d 2001-01-01 f; chmod 640 f; cp -p f u; cp b v
!end
[nofs] $T -q u; zstd -dc u.zst; ls u*
[nofs] $T -q -k u; ls u*; stat -c '%a %Y' u.zst
$T -q -c b | zstd -dc | md5sum
$T -q -d < c.zst | md5sum
$T -q -dc c.zst | md5sum
$T -q -dk c.zst; md5sum c
$T -q -d c.zst
$T -q -t c.zst
$T -q -t g.zst
$T -q -t t.zst
$T -q -dc t.zst | wc -c
$T -q -d g.zst
$T -q -d t.zst
$T -q -d f.zst < /dev/null; cat f
$T -q -df f.zst; cat f
[nofs] $T -q f < /dev/null; cat f | wc -c
$T -q -d f
$T -q nofile
$T -q d
$T -q -9 -c b | zstd -dc | md5sum
$T -q -1 -c b | zstd -dc | md5sum
$T -q -dc e.zst | wc -c
cat f.zst b.zst | $T -q -dc | md5sum
$T --bogus
$T -q -c b > /dev/full
$T -q -dc b.zst > /dev/full
head -c 20000000 /dev/zero | $T -q -c | zstd -dc | md5sum
seq 1 2000000 | $T -q -c | zstd -dc | md5sum
seq 1 2000000 | zstd -q -c | $T -q -dc | md5sum
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; zstd -q -c b > m/x.zst; $T -q -d m/x.zst; echo $?; ls m; umount m
[root] mkdir m; mount -t tmpfs -o size=8k tmpfs m; echo hi > m/s; $T -q -d -c b.zst > m/o; echo $?; umount m
$T -q -l b.zst | wc -l
