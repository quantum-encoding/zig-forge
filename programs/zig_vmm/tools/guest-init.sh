#!/bin/busybox sh
# Runs inside the guest as process 1. Each check prints "check NAME: ok" or what it saw.
b=/bin/busybox
$b mount -t proc proc /proc; $b mount -t sysfs sys /sys; $b mount -t devtmpfs dev /dev
$b dmesg -n 1
$b --install -s /bin; export PATH=/bin
while read m; do insmod /modules/$m 2>/dev/null; done < /modules/order
say() { echo "check $1: $2"; }
is() { if [ "$2" = "$3" ]; then say "$1" ok; else say "$1" "got [$2], expected [$3]"; fi; }
arg() { tr ' ' '\n' < /proc/cmdline | sed -n "s/^$1=//p"; }
sleep 0.2
echo "up $(cut -d' ' -f1 /proc/uptime)"
for c in $(arg check | tr , ' '); do case $c in
  cpus) is cpus "$(grep -c ^processor /proc/cpuinfo)" "$(arg cpus)";;
  date) say date "$(date -u +%s)";;
  pci) for d in /sys/bus/pci/devices/*; do
         echo "pci $(basename $d) $(cat $d/vendor $d/device $d/class $d/irq | tr '\n' ' ') $(basename $(readlink $d/driver) 2>/dev/null) $(ls $d/msi_irqs 2>/dev/null | wc -l)"; done;;
  virtio) for d in /sys/bus/virtio/devices/*; do
         n=0; on=; for bit in $(fold -w1 $d/features); do [ $bit = 1 ] && on="$on $n"; n=$((n+1)); done
         echo "virtio-dev $(cat $d/device) negotiated$on"; done;;
  meminfo) grep MemTotal /proc/meminfo;;
  irqs) cat /proc/interrupts;;
  dmesg) dmesg;;
  acpi) for t in DSDT FACP APIC; do echo "begin $t"; base64 /sys/firmware/acpi/tables/$t; echo "end $t"; done
        dmesg | grep -iE 'acpi.*(error|warn|bug|invalid)';;
  # vda is written, read back past the page cache, and compared; the host looks at it too.
  disk) is size "$(cat /sys/block/vda/size)" "$(arg sectors)"
        dd if=/dev/urandom of=/tmp/r bs=1M count=24 2>/dev/null
        dd if=/tmp/r of=/dev/vda bs=1M seek=3 conv=fsync 2>/dev/null
        echo 3 > /proc/sys/vm/drop_caches
        is readback "$(dd if=/dev/vda bs=1M skip=3 count=24 2>/dev/null | sha256sum)" "$(sha256sum < /tmp/r)"
        echo "written $(sha256sum < /tmp/r | cut -c1-64)"
        cat /sys/block/vda/serial; echo;;
  readonly) is ro "$(cat /sys/block/vdb/ro)" 1
        echo "vdb $(sha256sum < /dev/vdb | cut -c1-64)";;
  fs)   mkdir /tmp/m; mount -t ext4 /dev/vda /tmp/m && cp -r /bin /tmp/m/ && sync && umount /tmp/m && say fs ok;;
  rng)  is rng-driver "$(cat /sys/class/misc/hw_random/rng_current)" virtio_rng.0
        is rng "$(dd if=/dev/hwrng bs=4096 count=8 2>/dev/null | wc -c)" 32768
        is rng-differs "$(dd if=/dev/hwrng bs=64 count=2 2>/dev/null | xxd -p -c 64 | sort -u | wc -l)" 2;;
  net)  ip link set eth0 up; ip addr add 10.77.0.2/24 dev eth0
        is mac "$(cat /sys/class/net/eth0/address)" "$(arg mac)"
        ping -c 3 -W 2 10.77.0.1 >/dev/null && say ping ok || say ping lost
        wget -q -O - http://10.77.0.1:8077/data | sha256sum | sed 's/^/fetched /';;
  hvc)  echo "check hvc: ok" > /dev/hvc0;;
  type) echo ready; read -t 20 line; is typed "$line" "$(arg type)";;
  hvctype) echo ready; read -t 20 line < /dev/hvc0; is typed "$line" "$(arg type)";;
  reboot) reboot -f;;
  crash) echo c > /proc/sysrq-trigger;;
  hang) sleep 1000;;
esac; done
sync; poweroff -f
