#!/usr/bin/env bash
# Make an arm64 guest for the tests, on any Debian machine: DIR/kernel (an Image) and
# DIR/initrd, from Debian's packages (busybox-static and a linux-image for arm64).
#   sudo dpkg --add-architecture arm64 && sudo apt-get update
#   tools/guest_arm64.sh DIR
set -euo pipefail; PATH=$PATH:/usr/sbin:/sbin
dir=$1; here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$dir"; root=$(mktemp -d); debs=$(mktemp -d)
image=$(apt-cache depends linux-image-cloud-arm64:arm64 | sed -n 's/.*Depends: \(linux-image-[^:]*\).*/\1/p' | head -1)
(cd "$debs" && apt-get download -q busybox-static:arm64 "$image:arm64")
sha256sum "$debs"/*.deb
for d in "$debs"/*.deb; do dpkg-deb -x "$d" "$debs/x"; done
mkdir -p "$root"/{bin,dev,proc,sys,tmp,modules}
cp "$debs/x/bin/busybox" "$root/bin/busybox"
cp "$here/guest-init.sh" "$root/init"; chmod 755 "$root/init"
version=${image#linux-image-}
depmod -b "$debs/x" "$version"
for m in virtio_mmio virtio_blk virtio_net virtio_console virtio-rng rtc-pl031 ext4; do
  modprobe -d "$debs/x" -S "$version" --show-depends "$m" > "$debs/list" 2>/dev/null ||
    { grep -q "/$m\.ko" "$debs/x/lib/modules/$version/modules.builtin" || echo "no module $m"; continue; }
  while read -r kind f _; do
    [ "$kind" = insmod ] || continue
    b=$(basename "$f"); [ -e "$root/modules/$b" ] && continue
    cp "$f" "$root/modules/$b"; echo "$b" >> "$root/modules/order"
  done < "$debs/list"
done
touch "$root/modules/order"
(cd "$root" && find . | cpio -o -H newc --quiet | gzip -1) > "$dir/initrd"
cp "$debs/x/boot/vmlinuz-$version" "$dir/kernel"
echo "$version: $(tr '\n' ' ' < "$root/modules/order")"
rm -r "$root" "$debs"
