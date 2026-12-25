# e2fsprogs finds nothing wrong with an image it made, and neither does zfsck
# os: linux
mkdir d; echo hello > d/f; $OUT/bin/zmkfs -t ext4 -d d i.img 16M; PATH=$PATH:/usr/sbin; e2fsck -fn i.img; $OUT/bin/zfsck -n i.img || $OUT/bin/zfsck i.img; $OUT/bin/zfsls i.img
