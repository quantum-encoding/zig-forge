#!/usr/bin/env bash
# Make a guest for the tests from this Debian machine's own packages: DIR/kernel (its
# kernel), DIR/vmlinux (the same, not compressed) and DIR/initrd (static busybox, the kernel's virtio modules, and an init that
# runs what the kernel's command line names: check=NAME[,NAME...]).
#   tools/guest.sh DIR [KERNEL-VERSION]
set -euo pipefail; PATH=$PATH:/usr/sbin:/sbin
dir=$1; version=${2:-$(uname -r)}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$dir"; root=$(mktemp -d)
mkdir -p "$root"/{bin,dev,proc,sys,tmp,modules}
cp "$(command -v busybox)" "$root/bin/busybox"
cp "$here/guest-init.sh" "$root/init"; chmod 755 "$root/init"
for m in virtio_pci virtio_blk virtio_net virtio_console virtio-rng ext4; do
  modprobe -S "$version" --show-depends "$m" >/dev/null  # says so if there is no such module
  for f in $(modprobe -S "$version" --show-depends "$m" 2>/dev/null | awk '$1=="insmod"{print $2}'); do
    b=$(basename "$f"); [ -e "$root/modules/$b" ] && continue
    cp "$f" "$root/modules/$b"; echo "$b" >> "$root/modules/order"
  done
done
touch "$root/modules/order"
(cd "$root" && find . | cpio -o -H newc --quiet | gzip -1) > "$dir/initrd"
sudo cat "/boot/vmlinuz-$version" > "$dir/kernel"
rm -r "$root"
# The ELF file inside, which has the PVH entry (boot.rst: payload_offset and payload_length).
python3 -I - "$dir" <<'END'
import struct, subprocess, sys
k = open(sys.argv[1] + "/kernel", "rb").read()
offset, length = struct.unpack_from("<II", k, 0x248)
start = (k[0x1f1] + 1) * 512 + offset
data = k[start:start + length]
tool = {b"\xfd7zX": ["xz", "-dc", "--single-stream"], b"\x02\x21\x4c\x18": ["lz4", "-dc"]}[data[:4]]
if tool[0] == "lz4":
    data = data[:-4]  # the size, which the kernel's build appends
elf = subprocess.run(tool, input=data, capture_output=True, check=True).stdout
assert elf[:4] == b"\x7fELF"
open(sys.argv[1] + "/vmlinux", "wb").write(elf)
END
echo "$version: $(wc -l < <(zcat "$dir/initrd" | cpio -t --quiet)) files in the initrd"
