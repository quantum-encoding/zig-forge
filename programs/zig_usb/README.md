# zig_usb

`zig_usb` is a USB host stack in pure Zig, being built in milestones: so far descriptor parsing,
device enumeration, hubs, and HID and mass-storage class drivers, run against simulated devices
only. **There is no hardware controller driver yet** (xHCI is the next milestone), so nothing
here talks to a real machine.

```sh
zig build test             # descriptors as lsusb reads them, simulated devices, hostile input
zig build freestanding     # the stack for x86_64, aarch64 and riscv64 freestanding
```
