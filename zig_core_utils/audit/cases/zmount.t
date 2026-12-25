# tmpfs, bind mounts, propagation and fstab without disks are in zmount/test/anchors.py;
# these mount real file systems from loop devices, with the images that audit/images.sh
# makes. For a test machine only.
!ref mount
!setup
mkdir m n
!end
!define
LO() { D=$(losetup -f --show "$@"); }; IMG() { cp /zcu-images/$1 i; LO i; }; C() { sed "s#$D#DEV#g; s#$PWD#HERE#g"; }
S() { grep " $PWD/" /proc/self/mountinfo | cut -d' ' -f4- | C; }; R() { "$@" 2>&1 | C; echo "${PIPESTATUS[0]}"; }
E() { while umount -l m 2>/dev/null; do true; done; while umount -l n 2>/dev/null; do true; done; losetup -d $D; }; export LC_ALL=C
!end
[root,nofs] IMG ext4; R $T $D m; S; cat m/file; E
[root,nofs] IMG ext3; R $T $D m; S; E
[root,nofs] IMG ext2; R $T $D m; S; E
[root,nofs] IMG vfat; R $T $D m; S; E
[root,nofs] IMG exfat; R $T $D m; S; E
[root,nofs] IMG xfs; R $T $D m; S; E
[root,nofs] IMG btrfs; R $T $D m; S; E
[root,nofs] IMG squashfs; R $T $D m; S; E
[root,nofs] IMG iso; R $T $D m; S; E
[root,nofs] IMG erofs; R $T $D m; S; E
[root,nofs] IMG ext4; R $T -t ext4 $D m; S; E
[root,nofs] IMG ext4; R $T -v -t ext4 $D m; S; E
[root,nofs] IMG ext4; R $T -t vfat $D m; S; E
[root,nofs] IMG ext4; R $T -t nosuchfs $D m; S; E
[root,nofs] IMG ext4; R $T -t auto $D m; S; E
[root,nofs] IMG ext4; R $T -r $D m; S; touch m/x; E
[root,nofs] IMG ext4; R $T -o ro,noload $D m; S; E
[root,nofs] IMG ext4; R $T -o nosuid,nodev,noexec,noatime $D m; S; E
[root,nofs] IMG ext4; R $T -o nosuid $D m; R $T -o remount,ro m; S; R $T -o remount,rw m; S; E
[root,nofs] IMG ext4; R $T -o data=journal $D m; S; E
[root,nofs] IMG ext4; R $T -o errors=remount-ro $D m; R $T -o remount,noexec $D m; S; E
[root,nofs] IMG ext4; R $T -o bogus $D m; S; E
[root,nofs] IMG vfat; R $T -o uid=1000,gid=1000,umask=077 $D m; S; stat -c '%u %g %a' m; E
[root,nofs] IMG vfat; R $T -o fmask=133,dmask=022,utf8 $D m; S; E
[root,nofs] IMG ext4; R $T $D m; R $T $D m; S; E
[root,nofs] IMG ext4; R $T $D m; R $T $D n; S; E
[root,nofs] IMG ext4; R $T $D m; R $T -r $D n; S; E
[root,nofs] IMG ext4; R $T --bind m n; R $T $D m; S; E
[root,nofs] IMG ext4; R $T --source $D --target m; S; E
[root,nofs] IMG ext4; echo "$D $PWD/m ext4 noatime 0 0" > t; R $T -T t $D; S; umount m; R $T -T t $PWD/m; S; E
[root,nofs] IMG ext4; echo "$D $PWD/m auto defaults 0 0" > t; R $T -T t -a; S; R $T -T t -av; E
[root,nofs] IMG ext4; echo "/dev/nosuch $PWD/m ext4 nofail 0 0" > t; R $T -T t -a; S; E
[root,nofs] IMG ext4; printf "/dev/nosuch $PWD/n ext4 defaults 0 0\n$D $PWD/m ext4 ro 0 0\n" > t; R $T -T t -a; S; E
[root,nofs] LO -r /zcu-images/ext4; R $T $D m; S; E
[root,nofs] LO -r /zcu-images/ext4; R $T -w $D m; S; E
[root,nofs] LO -r /zcu-images/vfat; R $T $D m; S; E
[root,nofs] (head -c 1024 /zcu-images/ext4; head -c 1024 /dev/zero; tail -c +2049 /zcu-images/ext4) > i; LO i; R $T $D m; S; E
[root,nofs] head -c 1000000 /dev/zero > i; LO i; R $T $D m; S; E
[root,nofs] IMG ext4; R $T $D nodir; E
[root,nofs] IMG ext4; touch f; R $T $D f; E
[root,nofs] IMG ext4; R $T -m $D new/dir; S; umount new/dir; E
[root,nofs] IMG ext4; R $T $D m; ln -s m l; R $T -o remount,ro l; S; E
[root,nofs] IMG ext4; R $T $D m; R $T -t ext4 | grep DEV; E
[root,nofs] IMG ext4; R $T $D m; R $T | grep DEV; E
[root,nofs] IMG ext4; R $T $D m; R $T --bind -o ro m n; S; touch n/x; touch m/x; E
[root,nofs] IMG ext4; R $T $D m; R $T --move m n; S; E
[root,nofs] IMG ext4; R $T $D m; exec 7> m/busy; R $T -o remount,ro m; S; exec 7>&-; E
$T -t tmpfs x m; echo $?
$T | grep -c ' on /proc '
$T -t proc | head -1
$T nofile; echo $?
$T a b c d; echo $?
$T --bogus; echo $?
$T -V | wc -l
