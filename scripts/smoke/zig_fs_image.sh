# a file goes into a new FAT32 image and comes out the same, and the image is clean
mkdir d; echo hello > "d/a long file name"; $OUT/bin/zfsimg mkfs fat32 --size 40M i.img; $OUT/bin/zfsimg put i.img d /d; $OUT/bin/zfsimg check i.img; $OUT/bin/zfsimg get i.img /d back; cmp "d/a long file name" "back/a long file name" && $OUT/bin/zfsimg ls -c i.img
