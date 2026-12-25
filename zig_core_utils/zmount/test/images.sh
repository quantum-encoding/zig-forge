#!/bin/bash
# Write src/testdata: the first 68 KiB of small file systems made by e2fsprogs, exfatprogs,
# squashfs-tools and mkisofs, and what blkid of util-linux says about them. Run from zmount;
# needs no rights. FAT16 is an image that newfs_msdos of macOS made, given as $1.
set -e
export PATH=$PATH:/usr/sbin:/sbin
d=$(mktemp -d); out=src/testdata; mkdir -p $out; : > $out/blkid.txt
U=0f3a2b1c-4d5e-6f70-8192-a3b4c5d6e7f8
truncate -s 8M $d/ext2 $d/ext3 $d/ext4 $d/journal $d/exfat
mke2fs -q -t ext2 -U $U -L "two words" $d/ext2; mke2fs -q -t ext3 -U $U $d/ext3
mke2fs -q -t ext4 -U $U -L sixteen-letters- $d/ext4; mke2fs -q -O journal_dev -b 4096 -U $U $d/journal 1024
mkfs.exfat -q -L exlabel $d/exfat > /dev/null
mksquashfs src $d/squashfs -quiet -no-progress > /dev/null; mkisofs -quiet -V DISC -o $d/iso9660 src
[ -n "$1" ] && cp "$1" $d/fat16
for f in ext2 ext3 ext4 exfat squashfs iso9660 fat16 journal; do
    tag() { blkid -p -s "$1" -o value $d/$f || true; }
    printf '%s\t%s\t%s\t%s\n' $f "$(tag TYPE)" "$(tag UUID)" "$(tag LABEL)" >> $out/blkid.txt
    head -c 69632 $d/$f | gzip -9n > $out/$f.gz
done
rm -r "$d"
