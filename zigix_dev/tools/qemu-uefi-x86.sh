#!/bin/sh
# Boot an x86_64 Zigix disk image under QEMU the way the cloud VM boots it:
# UEFI firmware (OVMF), the image on an NVMe controller, and a virtio network
# card (legacy transport, the one the kernel drives; in place of gVNIC) behind
# QEMU's user-mode network. zinit's boot self-tests run as on the VM; the
# serial console goes to a log file.
#
#   tools/qemu-uefi-x86.sh <disk.raw> <serial.log> [seconds] [cpus]
#
#   deploy_gce_image_x86.sh build                   # writes ./disk.raw
#   tools/qemu-uefi-x86.sh disk.raw /tmp/boot.log 400
#   grep -E 'test\] (Results|RESULTS)|login:' /tmp/boot.log
#
# Needs qemu-system-x86_64 and OVMF (Debian/Ubuntu: qemu-system-x86 ovmf).
# Runs on a Linux host or VM; with KVM on an x86_64 host it uses it,
# otherwise it emulates, which on an arm64 host is slow: allow several
# minutes for a boot through the self-tests. The image is opened with
# snapshot=on, so the file is not modified; SNAP=off keeps the writes.
set -eu
disk=$1; log=$2; secs=${3:-400}; smp=${4:-4}
code=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
vars_src=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
[ -f "$code" ] && [ -f "$vars_src" ] || { echo "UEFI firmware not found ($code)" >&2; exit 2; }
accel="-cpu max"
[ -w /dev/kvm ] && [ "$(uname -m)" = x86_64 ] && accel="-accel kvm -cpu host"
: > "$log"
rc=0
# shellcheck disable=SC2086
timeout "$secs" qemu-system-x86_64 \
  -machine q35 $accel -smp "$smp" -m 4G \
  -drive if=pflash,format=raw,readonly=on,file="$code" \
  -drive if=pflash,format=raw,file="$vars_src",snapshot=on \
  -drive file="$disk",format=raw,if=none,id=d0,snapshot="${SNAP:-on}" \
  -device nvme,drive=d0,serial=zigix \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0,disable-modern=on \
  -serial file:"$log" -display none -no-reboot </dev/null >/dev/null || rc=$?
# 124: the time limit ended the run, which is how a boot that reached login ends.
[ "$rc" = 124 ] && rc=0
exit "$rc"
