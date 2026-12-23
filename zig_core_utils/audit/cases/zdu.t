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
[sorted] $T --apparent-size d
$T -s -bh d
$T -sB KB d; $T -sB KiB d; $T -sB K d; $T -sB 1000 d; $T -sB 3 d
$T -sB 0 d
$T -sB x d
$T -sB 1x d
$T --block-size=99999999999999999999999 d
DU_BLOCK_SIZE=1 $T -s d; BLOCK_SIZE=2K $T -s d; BLOCKSIZE=human $T -s d; DU_BLOCK_SIZE=x $T -s d; POSIXLY_CORRECT=1 $T -s d
$T -B human -s d; $T -B si -s d; $T -h -k -s d; $T -k -h -s d
[sorted] $T -ac d
[sorted] $T -Sc d
[sorted] $T -aS d
[sorted] $T -al d
$T -cs d d
$T -cls d d
$T -cs d/a d/hard e
ln -s ../e d/ld; [ 1 ]; $T -s -L d; $T -s -L d e
[sorted] ln -s .. d/s1/up; $T -L d
[sorted] ln -s .. d/s1/up; $T -lL d
$T -D d/sl; $T -H d/sl; $T -P d/sl; $T -L d/sl; $T d/sl
ln -s nowhere dang; $T dang; $T -D dang; $T -L dang
[sorted] ln -s nowhere d/dang; $T -aL d
[sorted] $T -d 0 d; $T -d 5 d; $T -d 99999999999999999999999 d
$T -d -1 d
$T -d '' d
$T -s -d 0 d
[sorted] $T -a -d 1 d
$T -t 0 -s d; $T -t -0 -s d
$T -t x d
$T --threshold=1x d
[sorted] $T -a -t 5000 d; $T -a -t -5000 d
[sorted] $T --apparent-size -a -t 5K d
[sorted] $T --exclude=a -a d
[sorted] $T --exclude=d/a -a d
[sorted] $T --exclude='s1/*' -a d
[sorted] $T --exclude='*/s2' -a d
$T --exclude=d d
[sorted] printf 'a\n\nspar*\n' > x; $T -a -X x d
$T -X nofile d
[sorted] printf 'a\n' | $T -a -X - d
printf 'd\0\0nofile\0-\0' | $T --files0-from=- -s
printf 'd' > l; $T --files0-from=l -s
: > l; $T --files0-from=l -s; echo $?
$T --files0-from=l d
$T --files0-from=nofile
$T ''
$T -s d ''
[sorted] $T --inodes -a d
$T --inodes -s -h d; $T --inodes -s -c d e; $T --inodes -b -s d; $T --inodes -B 2 -s d; $T --inodes --si -s d
[sorted] find d -exec touch -h -d '2001-02-03 04:05:06' {} +; touch -d 2002-03-04 d/s1/s2/c; $T --time d; $T --time=ctime -s d | wc -l; $T --time -a --time-style=iso d
touch -d '2001-02-03 04:05:06.7' e; $T --time --time-style=full-iso e; $T --time --time-style=+%Y e; $T --time --time-style=long-iso e; TIME_STYLE=iso $T --time e; TIME_STYLE=locale $T --time e; $T --time --time-style=i e
$T --time --time-style=bogus e
$T --time=bogus e
touch -a -d 2003-01-01 e; $T --time=atime e; $T --time=use e
$T -0s d e | od -c
[sorted] chmod 000 d/s1; $T d
[sorted] chmod 000 d/s1; $T -a d
chmod 644 d/s1; $T -s d
[root] mkdir m; mount -t tmpfs tmpfs m; head -c 9000 /dev/zero > m/f; $T -sx --apparent-size .; $T -sx --apparent-size m; $T -s --apparent-size .; umount m
[root,sorted] mkdir m d/m; mount -t tmpfs tmpfs m; head -c 9000 /dev/zero > m/f; mount --bind m d/m; $T -xa d; $T --apparent-size d m; umount d/m m
[root,sorted] mkdir d/m; mount --bind d d/m; $T d; umount d/m
mkfifo p; $T p; $T --apparent-size p; $T -b /dev/null
truncate -s 4G big; $T -h --apparent-size big; $T -b big; rm big
[sorted] printf x > "$(printf 'd/n\nl')"; $T -a d
[sorted] printf x > "$(printf 'd/\033[31mred')"; $T -a d
p=d; for i in $(seq 1 60); do p=$p/n; mkdir $p; done; $T -d 3 -b d/n; $T -s d
$T -c nofile
$T --max d
$T -abz d
[sorted] $T d/ d//s1
[sorted] cd d; $T -a ./s1 ../e
