#!/bin/sh
# Boot an aarch64 Zigix disk image under QEMU the way the cloud VM boots it:
# UEFI firmware, the image on an NVMe controller, a GICv3 with an ITS, the PCI
# config window at 0x3f000000, and a virtio network card (in place of gVNIC)
# behind QEMU's user-mode network. zinit's boot self-tests run as on the VM;
# the serial console goes to a log file.
#
#   tools/qemu-uefi-arm64.sh <disk.raw> <serial.log> [seconds] [cpus]
#
#   deploy_gce_image.sh build                       # writes ./disk.raw
#   tools/qemu-uefi-arm64.sh disk.raw /tmp/boot.log 300
#   grep -E 'test\] (Results|RESULTS)|login:' /tmp/boot.log
#
# Needs qemu-system-aarch64 and the AAVMF firmware (Debian/Ubuntu:
# qemu-system-arm qemu-efi-aarch64). Runs on a Linux host or VM; with KVM on
# an arm64 host it uses it, otherwise it emulates (a full boot with the
# self-tests takes a few minutes on 4 emulated CPUs). The image is opened
# with snapshot=on, so the file is not modified; SNAP=off keeps the writes
# (to run a filesystem checker on the result).
set -eu
disk=$1; log=$2; secs=${3:-300}; smp=${4:-4}
code=${AAVMF_CODE:-/usr/share/AAVMF/AAVMF_CODE.fd}
vars_src=${AAVMF_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}
[ -f "$code" ] && [ -f "$vars_src" ] || { echo "UEFI firmware not found ($code)" >&2; exit 2; }
vars=$(mktemp)
trap 'rm -f "$vars"' EXIT
cp "$vars_src" "$vars"
accel="-cpu cortex-a72"
[ -w /dev/kvm ] && [ "$(uname -m)" = aarch64 ] && accel="-accel kvm -cpu host"
: > "$log"
rc=0
# shellcheck disable=SC2086
timeout "$secs" qemu-system-aarch64 \
  -M virt,gic-version=3,its=on,highmem-ecam=off $accel -smp "$smp" -m 4G \
  -drive if=pflash,format=raw,readonly=on,file="$code" \
  -drive if=pflash,format=raw,file="$vars" \
  -drive file="$disk",format=raw,if=none,id=d0,snapshot="${SNAP:-on}" \
  -device nvme,drive=d0,serial=zigix \
  -netdev user,id=n0 -device virtio-net-device,netdev=n0 \
  -serial file:"$log" -display none -no-reboot </dev/null >/dev/null || rc=$?
# 124: the time limit ended the run, which is how a boot that reached login ends.
[ "$rc" = 124 ] && rc=0
exit "$rc"
