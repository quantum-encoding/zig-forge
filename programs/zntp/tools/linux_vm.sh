#!/bin/sh
# Run zntp as root on a real Linux kernel in a throwaway VM whose clock starts in 2020.
#
#   tools/linux_vm.sh <kernel> <Alpine initramfs> <static zntp> <work dir> [aarch64|x86_64]
#
# Needs qemu-system-<machine> and tools/farm.py running on the host. The guest has no disk;
# its console is printed, ending with "vm-check done".
set -eu
kernel=$1; base=$2; bin=$3; work=$4; machine=${5:-aarch64}
root=$work/root
mkdir -p "$root/zntp"
cp "$bin" "$root/zntp/zntp"
cat > "$root/zntp/conf" <<'CONF'
server 10.0.2.2 port 21201
server 10.0.2.2 port 21202
server 10.0.2.2 port 21203
server 10.0.2.2 port 21204
minpoll 4
driftfile /zntp/drift
CONF
echo "-12.345 0.1" > "$root/zntp/drift"
cat > "$root/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox --install -s
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
modprobe virtio_pci; modprobe virtio_net; modprobe virtio_rng
ip link set lo up; ip link set eth0 up; ip addr add 10.0.2.15/24 dev eth0
sleep 1
Z="/zntp/zntp -c /zntp/conf"
say() { echo "vm-check $*"; }
say "clock before: $(date -u +%Y-%m-%dT%H:%M:%S)"
$Z query; say "query exit $?"
say "clock after query: $(date -u +%Y-%m-%dT%H:%M:%S)"
$Z once; say "once exit $?"
say "clock after once: $(date -u +%s) $(date -u +%Y-%m-%dT%H:%M:%S)"
say "kernel after once: $(adjtimex | tr -s ' \n' ' ')"
adjtimex -q -t 10040; sleep 5; adjtimex -q -t 10000
$Z query; $Z once; say "slewing for 10 s"; sleep 10; $Z query
$Z daemon &
keeper=$!
sleep 6
net=$(pgrep -P $keeper)
say "keeper $(grep -E '^Uid' /proc/$keeper/status | tr '\t' ' ')"
say "network $(grep -E '^(Uid|Gid|Groups|CapEff|CapPrm)' /proc/$net/status | tr '\t\n' '  ')"
say "sockets of keeper: $(ls -l /proc/$keeper/fd | grep -c socket)"
su -s /bin/sh nobody -c "$Z once"; say "once as nobody: exit $?"
kill $keeper; sleep 1
say "left running after kill: $(pgrep zntp | wc -l)"
say done
poweroff -f
INIT
chmod +x "$root/init"
(cd "$root" && find . | cpio -o -H newc 2>/dev/null | gzip -1) > "$work/extra.gz"
cat "$base" "$work/extra.gz" > "$work/initrd"
case $machine in
aarch64) set -- -machine virt -accel hvf -accel tcg; console=ttyAMA0 ;;
x86_64) set -- -accel kvm -accel tcg; console=ttyS0 ;;
esac
exec "qemu-system-$machine" "$@" -cpu max -m 512 -smp 1 -nographic -no-reboot \
  -rtc base=2020-01-01T00:00:00 -kernel "$kernel" -initrd "$work/initrd" -append "console=$console quiet" \
  -netdev user,id=n0,restrict=off -device virtio-net-pci,netdev=n0 -device virtio-rng-pci </dev/null
