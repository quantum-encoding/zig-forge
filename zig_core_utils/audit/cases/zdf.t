$T / | awk '{print $1,$2,$6}'
$T -h / | awk '{print $1,$2,$6}'
$T -H / | awk '{print $1,$2,$6}'
$T -T / | awk '{print $1,$2,$3,$7}'
$T -k /proc
$T -i / | awk '{print $1,$2,$6}'
$T -P / | head -1
$T -a | sort | awk '{print $1,$NF}' | sort | md5sum
$T | awk '{print $1,$NF}' | sort
$T --total / /tmp | awk '{print $1,$2,$6}'
$T -t tmpfs | awk '{print $1,$NF}' | sort
$T -x tmpfs | awk '{print $1,$NF}' | sort
$T -t nosuchfs
$T nofile
$T nofile / | wc -l
$T --output=source,target /
$T --output=fstype /
$T --output=bogus /
$T -B 1M / | head -1
$T -BG / | awk '{print $1,$2,$6}'
$T -l / | awk '{print $1}'
$T --bogus
$T /dev/null | awk '{print $1,$NF}'
$T /etc/passwd | awk '{print $1,$NF}'
$T -B 1 / | head -1; $T -B 1000 / | head -1; $T -B 1024 / | head -1; $T -B 1500 / | head -1; $T -B 1MB / | head -1; $T -B KB / | head -1; $T -B 10M / | head -1; $T -B 1024000 / | head -1
$T -P -B 1M / | head -1; $T -Ph / | head -1; $T -Pi / | head -1; POSIXLY_CORRECT=1 $T -P / | head -1; POSIXLY_CORRECT=1 $T / | head -1
$T -ih / | awk '{print $1,$2,$6}'
$T -iH / | awk '{print $1,$2,$6}'
$T --output | head -1
$T --output=size,pcent,avail,used / | head -1; $T -h --output=size,pcent,avail,used / | head -1; $T -BM --output=size / | head -1
$T --output=source,source /
$T --output= /
$T --output=file,target / /tmp /etc/passwd
$T --output=target,file /proc
$T -i --output /
$T --output -P /
$T --output -T /
$T -T --output /
$T -t tmpfs -x tmpfs
$T -t ext4 -x tmpfs | awk '{print $1,$NF}'
$T -t proc
$T -t proc /proc
$T -t tmpfs /
$T -x ext4 /
$T -a -t proc
$T -i -a -t sysfs
$T -a -h -t proc
$T -l | awk '{print $1,$NF}' | sort
$T -al | awk '{print $1,$NF}' | sort | md5sum
$T -aT | awk '{print $1,$2,$NF}' | sort | md5sum
$T / / | wc -l
$T --total / / | awk '{print $1,$NF}'
$T --total --output=target /
$T --total --output=fstype,size,pcent / | awk '{print NF}'
$T --total -i / | awk '{print $1,$NF}'
$T $(findmnt -no SOURCE /) | awk '{print $1,$NF}'
$T --output=file $(findmnt -no SOURCE /)
$T /dev/zero | awk '{print $1,$NF}'
$T ''
$T -B 0 /
$T -B x /
$T --block-size=1x /
DF_BLOCK_SIZE=M $T / | head -1; BLOCK_SIZE=si $T / | head -1; DF_BLOCK_SIZE=x $T / | head -1
$T --sync / | head -1
$T -v / | head -1
$T -T /proc /sys
$T / >/dev/full
[root] mkdir m; mount -t tmpfs -o size=1M,nr_inodes=100 tmpfs m; head -c 100000 /dev/zero > m/f; D=$(basename $PWD); $T m | sed "s#$W/$D#X#"; $T -h m | tail -1 | awk '{print $2,$3,$4,$5}'; $T -H m | tail -1 | awk '{print $2,$3,$4,$5}'; $T -i m | tail -1 | awk '{print $2,$3,$4,$5}'; $T -B 3000 m | tail -1 | awk '{print $2,$3,$4,$5}'; $T -BK m | tail -1 | awk '{print $2,$3,$4,$5}'; $T --total m m | tail -1; umount m
[root] mkdir m; mount -t tmpfs -o size=64k tmpfs m; head -c 65536 /dev/zero > m/f; $T m | awk '{print $2,$3,$4,$5}'; umount m
[root] mkdir 'm n' b; mount -t tmpfs tmpfs 'm n'; mount --bind 'm n' b; $T | grep -c "$(basename $PWD)/"; $T -a | grep -c "$(basename $PWD)/"; $T b | grep -c 'm n$\|/b$'; umount b 'm n'
[root] mkdir m; mount -t tmpfs one m; mount -t tmpfs two m; $T | grep -c '^one\|^two'; $T -a | grep '^one\|^two' | awk '{print $1,$2}'; umount m; umount m
[root] mkdir "$(printf 'm\nn')"; mount -t tmpfs tmpfs m*; $T | grep -c 'm?n'; umount m*
[root] chroot / $T -t nosuch
$T -a /proc
$T /proc/1/cwd
$T nofile nofile2
$T a b --total
