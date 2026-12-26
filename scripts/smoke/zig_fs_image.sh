# a file goes into new FAT32 and exFAT images and comes out the same, and the images are clean
mkdir d; echo hello > "d/a long file name"; for t in fat32 exfat; do $OUT/bin/zfsimg mkfs $t --size 40M $t.img; $OUT/bin/zfsimg put $t.img d /d; $OUT/bin/zfsimg check $t.img; $OUT/bin/zfsimg get $t.img /d $t; cmp "d/a long file name" "$t/a long file name" && $OUT/bin/zfsimg ls -c $t.img; done
# the same directory packed as SquashFS and ISO 9660
for t in squashfs iso; do $OUT/bin/zfsimg pack --type $t d $t.img; $OUT/bin/zfsimg check $t.img; $OUT/bin/zfsimg get $t.img / $t; cmp "d/a long file name" "$t/a long file name" && $OUT/bin/zfsimg ls -c $t.img; done
