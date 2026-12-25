#!/usr/bin/env bash
# Whether Linux unpacks an initramfs written here. Boots KERNEL in QEMU with two archives
# joined, the second written from vectors/made/gnu-pax.tar, and compares what is there.
# usage: kernel.sh BIN WORKDIR KERNEL     with make in BIN; needs busybox-static, cpio, qemu
set -euo pipefail
export LC_ALL=C.UTF-8
bin=$1; w=$2; kernel=$3; here=$(cd "$(dirname "$0")/.." && pwd); mkdir -p "$w"; cd "$w"
root=$(mktemp -d); mkdir "$root/bin"; cp "$(command -v busybox)" "$root/bin/busybox"
cat > "$root/init" <<'I'
#!/bin/busybox sh
cd /x; echo; echo BEGIN
/bin/busybox find . ! -name . | /bin/busybox sort | while read -r f; do
  /bin/busybox stat -c '%F %a %u %g %Y %N' "$f"; [ -f "$f" ] && [ ! -L "$f" ] && /bin/busybox sha256sum < "$f"; done
echo END; /bin/busybox poweroff -f
I
chmod 755 "$root/init"; mkdir "$root/x"
(cd "$root" && find . | bsdtar --no-recursion --format=ustar -cf "$w/one.tar" -T -)
"$bin/make" newc one.tar one.cpio
# The second archive's names go below x.
d=$(mktemp -d); mkdir "$d/x"; sudo tar -C "$d/x" -xpf "$here/vectors/made/gnu-pax.tar" --numeric-owner --exclude=hard
sudo tar -C "$d" --format=pax --numeric-owner -cf two.tar x; "$bin/make" newc two.tar two.cpio
cat one.cpio two.cpio > initramfs
timeout 100 qemu-system-x86_64 -m 512 -nographic -no-reboot -kernel "$kernel" -initrd initramfs -append "console=ttyS0 quiet panic=-1" < /dev/null | tr -d '\r' > log
sed -n '/^BEGIN$/,/^END$/p' log | sed '1d;$d' > got
(cd "$d/x"; sudo find . ! -name . | sort | while read -r f; do sudo busybox stat -c '%F %a %u %g %Y %N' "$f"; if [ -f "$f" ] && [ ! -L "$f" ]; then sudo sha256sum < "$f"; fi; done) > want
# newc has no times before 1970.
sed -i -E "s/ -[0-9]+ ('?\\.\\/)/ 0 \\1/" want
diff want got && echo "the kernel unpacked the same $(grep -vc ' -$' got) files"
