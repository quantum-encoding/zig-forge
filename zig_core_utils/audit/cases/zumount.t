# Without disks: zmount/test/anchors.py. These detach real file systems, with the images
# that audit/images.sh makes. For a test machine only.
!ref umount
!setup
mkdir m n
!end
!define
C() { sed "s#$D#DEV#g; s#$PWD#HERE#g"; }; S() { grep " $PWD/" /proc/self/mountinfo | cut -d' ' -f4- | C; }
R() { "$@" 2>&1 | C; echo "${PIPESTATUS[0]}"; }; E() { while umount -l m 2>/dev/null; do true; done; while umount -l n 2>/dev/null; do true; done; losetup -d $D 2>/dev/null; }
UP() { cp /zcu-images/ext4 i; D=$(losetup -f --show i); mount $D m; }; export LC_ALL=C
!end
[root,nofs] UP; R $T m; S; E
[root,nofs] UP; R $T $D; S; E
[root,nofs] UP; R $T -v m; S; E
[root,nofs] UP; R $T $PWD/m/; S; E
[root,nofs] UP; ln -s m l; R $T l; S; E
[root,nofs] UP; R $T m m; S; E
[root,nofs] UP; R $T n; S; E
[root,nofs] UP; R $T -q n; S; E
[root,nofs] UP; R $T m n; S; E
[root,nofs] UP; R $T nofile; S; E
[root,nofs] UP; exec 7< m/file; R $T m; S; exec 7<&-; E
[root,nofs] UP; exec 7< m/file; R $T -l m; S; cat <&7; exec 7<&-; E
[root,nofs] UP; exec 7< m/file; R $T -r m; S; exec 7<&-; E
[root,nofs] UP; (cd m; R $T ../m; R $T .); S; E
[root,nofs] UP; mount $D n; R $T $D; S; E
[root,nofs] UP; mount $D n; R $T -A $D; S; E
[root,nofs] UP; mount $D n; R $T -A m; S; E
[root,nofs] UP; mkdir m/d; mount -t tmpfs x m/d; R $T m; S; umount m/d; E
[root,nofs] UP; mkdir m/d; mount -t tmpfs x m/d; R $T -R m; S; E
[root,nofs] UP; mount -t tmpfs x m; R $T m; S; E
[root,nofs] UP; mount --bind m n; R $T n; S; E
[root,nofs] UP; R $T -d m; S; losetup $D 2>&1 | wc -l; E
[root,nofs] UP; losetup -d $D; R $T m; losetup $D 2>&1 | wc -l; E
[root,nofs] UP; R $T --fake -v m; S; E
[root,nofs] UP; echo x > m/new; R $T m; mount $D n; cat n/new; E
[root,nofs] UP; unshare -m --propagation private bash -c '$T -a -t ext4 -O nosuchopt; echo $?; grep -c /m /proc/self/mountinfo'; E
$T nofile; echo $?
$T; echo $?
$T --bogus; echo $?
$T -a x; echo $?
$T -V | wc -l
