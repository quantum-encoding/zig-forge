#!/bin/sh
# Record what x86_64 Linux answers: boot a stock distribution kernel under
# QEMU with an initramfs that holds only oracle/init.zig (as /init) and
# zconform, and write the lines zconform --record prints to <out>.
#
#   oracle/record-x86_64.sh <zconform> <oracle-init> <out>
#
#   zig build -Darch=x86_64 --prefix /tmp/zc         # in userspace/zconform
#   zig build-exe oracle/init.zig -target x86_64-linux-none -OReleaseSmall \
#       -femit-bin=/tmp/zc/oracle-init
#   oracle/record-x86_64.sh /tmp/zc/bin/zconform /tmp/zc/oracle-init golden-x86_64.txt
#
# Runs on Linux with qemu-system-x86_64, python3, wget and dpkg-deb. The
# kernel is Ubuntu's 6.8.0-31 package, fetched once into /tmp/zc-oracle-x86.
# Each run works in a new directory there and deletes nothing. Keep the two
# comment lines at the top of the golden file when replacing it.
#
# aarch64 needs none of this on an aarch64 Linux machine: run
# `sudo zconform-aarch64 --record` from an absolute path.
set -eu
zc=$1; init=$2; out=$3
here=$(cd "$(dirname "$0")" && pwd)
work=/tmp/zc-oracle-x86
mkdir -p "$work"; cd "$work"
deb=linux-image-6.8.0-31-generic_6.8.0-31.31_amd64.deb
[ -f "$deb" ] || wget -q "http://archive.ubuntu.com/ubuntu/pool/main/l/linux-signed/$deb"
[ -f vmlinuz ] || { dpkg-deb -x "$deb" k && cp k/boot/vmlinuz-* vmlinuz; }
run=$(mktemp -d "$work/run.XXXXXX")
python3 "$here/mkcpio.py" "$run/initrd.gz" "$init" "$zc"
timeout 300 qemu-system-x86_64 -cpu max -m 1G -kernel vmlinuz -initrd "$run/initrd.gz" \
  -append "console=ttyS0 loglevel=3 panic=-1" -serial file:"$run/serial.log" \
  -display none -no-reboot </dev/null >/dev/null 2>&1 || true
tr -d '\r' < "$run/serial.log" \
  | awk '/^ZCONFORM-RECORD-BEGIN/{f=1;next} /^ZCONFORM-RECORD-END/{f=0} f' > "$out"
echo "serial log: $run/serial.log; lines recorded: $(wc -l < "$out")"
