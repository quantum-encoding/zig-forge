$T
$T x
$T u:r:t:s0 nofile
echo > a; $T u:r:t:s0 a
$T --bogus
!setup
echo > a; mkdir -p d/s; ln -s a sl; ln -s nowhere dang
!end
[root] $T u:r:t:s0 a; getfattr --only-values -n security.selinux a | od -c
[root] $T u:r:t:s0 a; $T -t x -v a; getfattr --only-values -n security.selinux a
[root] $T u:r:t:s0:c1.c2 a; $T -u q -l s1 a; getfattr --only-values -n security.selinux a
[root] $T -t x a
[root] $T -R u:r:t:s0 d; getfattr --only-values -n security.selinux d/s
[root] $T u:r:t:s0 sl; getfattr --only-values -n security.selinux a
[root] $T -h u:r:t:s0 sl; getfattr -h --only-values -n security.selinux sl
[root] $T u:r:t:s0 a; $T --reference=a d; getfattr --only-values -n security.selinux d
[root] $T --reference=nofile a
[root] $T --reference=a d
[root] $T u:r:t:s0 a; $T --reference=a -t x d
[root] $T -t x
[root] $T u:r:t:s0 dang
[root] $T -Rv u:r:t:s0 d sl nofile
[root] $T -R --dereference u:r:t d
[root] $T -RH -h u:r:t d
[root] $T bad a; getfattr --only-values -n security.selinux a
$T -R u:r:t:s0 d
