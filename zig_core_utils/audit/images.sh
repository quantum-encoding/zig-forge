#!/bin/bash
# images.sh: make small images of real file systems in /zcu-images, for the cases of zmount
# and zumount. Run it as root on the disposable machine that parity.py asks for.
# Needs e2fsprogs, dosfstools, exfatprogs, xfsprogs, btrfs-progs, squashfs-tools,
# genisoimage and erofs-utils.
set -e
[ -e /etc/zcu-test-vm ] || { echo "images.sh: not a test machine" >&2; exit 1; }
mkdir -p /zcu-images/one
cd /zcu-images
echo hello > one/file
u=11111111-2222-3333-4444-55555555555
empty() { head -c "$2" /dev/zero > "$1"; }
empty ext4 32M; mkfs.ext4 -q -d one -U ${u}4 -L zcu-ext4 ext4
empty ext3 32M; mkfs.ext3 -q -U ${u}3 ext3
empty ext2 8M; mkfs.ext2 -q -U ${u}2 ext2
empty vfat 34M; mkfs.vfat -F 32 -i 12345678 -n ZCUFAT vfat
empty exfat 8M; mkfs.exfat -q exfat
empty xfs 300M; mkfs.xfs -q xfs
empty btrfs 120M; mkfs.btrfs -q btrfs
mksquashfs one squashfs -quiet -noappend
genisoimage -quiet -R -V ZCUISO -o iso one
mkfs.erofs --quiet erofs one
