#!/bin/sh
# Decode raw USB descriptors with usbutils' lsusb, without lsusb ever seeing a real device.
#
#     lsusb_ns.sh DIR LSUSB
#
# DIR/<n>/descriptors holds the bytes of device n (device descriptor, then configurations, as
# sysfs has them) and DIR/<n>/speed its speed in Mb/s. LSUSB is the binary to run:
# build it from usbutils; distributions confine theirs
# to the real /sys. Runs in a new user and mount namespace
# in which /dev, /sys/devices and /sys/bus/usb/devices are empty tmpfs holding only those made-up
# devices, so nothing on this machine can be seen or opened. (/sys itself has to stay the real
# sysfs: libusb checks the file system type.) Prints `lsusb -v`.
set -eu
[ $# -eq 2 ] || { echo "usage: $0 DIR LSUSB" >&2; exit 2; }
DIR=$(cd "$1" && pwd) LSUSB=$(realpath "$2") exec unshare -Urm sh -eu -c '
work=$(mktemp -d); mount -t tmpfs t "$work"; cp -r "$DIR" "$work/in"; cp "$LSUSB" "$work/lsusb"
mount -t tmpfs t /dev; mount -t tmpfs t /sys/devices; mount -t tmpfs t /sys/bus/usb/devices
mkdir -p /dev/bus/usb/001 /sys/devices/fake
[ -z "$(ls /sys/bus/usb/devices)" ]
for d in "$work"/in/*/; do
  n=$(basename "$d"); p=/sys/devices/fake/1-$n
  mkdir "$p"
  cp "$d/descriptors" "$p/descriptors"; cp "$d/speed" "$p/speed"
  echo 1 > "$p/busnum"; echo "$n" > "$p/devnum"; echo 1 > "$p/bConfigurationValue"
  ln -s ../../../bus/usb "$p/subsystem"
  printf "MAJOR=189\nMINOR=%d\nDEVNAME=bus/usb/001/%03d\nDEVTYPE=usb_device\nBUSNUM=001\nDEVNUM=%03d\n" "$n" "$n" "$n" > "$p/uevent"
  ln -s "../../../devices/fake/1-$n" "/sys/bus/usb/devices/1-$n"
  : > "/dev/bus/usb/001/$(printf %03d "$n")"
done
SYSTEMD_DEVICE_VERIFY_SYSFS=0 "$work/lsusb" -v 2>/dev/null
'
