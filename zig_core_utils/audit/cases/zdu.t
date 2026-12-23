!setup
mkdir -p d/s1/s2 e; head -c 10000 /dev/zero > d/a; head -c 5000 /dev/zero > d/s1/b; echo x > d/s1/s2/c; ln d/a d/hard; ln -s a d/sl; truncate -s 1M d/sparse
!end
[sorted] $T d
$T -s d
[sorted] $T -a d
$T -sb d
[sorted] $T -ab d
$T -sh d
$T -sk d
$T -sm d
[sorted] $T -d 1 d
[sorted] $T --max-depth=0 d
[sorted] $T -S d
$T -c -s d e
[sorted] $T -l d
$T --apparent-size -s d
$T -B 1 -s d
$T -B 1K -s d
$T -BM -s d
$T d/a
$T d/a d/hard
$T d d
$T -s d d/s1
$T -s d/s1 d
$T nofile
$T nofile d/a
[sorted] $T --exclude='s*' d
[sorted] $T -t 8K d
[sorted] $T -t -8K d
$T -s -L d
[sorted] $T -0 d | tr '\0' '\n' | sort
[sorted] $T
$T --bogus
$T -s -a d
$T -d x d
$T -s -d 1 d
chmod 000 d/s1; $T -s d
$T -x -s d
[sorted] $T --inodes d
$T --si -s d
printf 'd\0e\0' | $T --files0-from=- -s
$T d -s > /dev/full
$T --time -s d | awk '{print NF}'
$T -D -s d/sl
