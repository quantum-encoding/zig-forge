# zig_vmm

A small virtual machine monitor in Zig, for x86_64 guests on Linux's KVM and arm64 guests on
macOS's Hypervisor.framework: a library (`zig_vmm`) and a command line tool (`zvmm`). It boots Linux
and Zigix. No C and no packages.

```sh
zig build                          # zig-out/bin/zvmm (x86_64 Linux)
zvmm run --kernel bzImage --initrd initrd --cmdline "console=ttyS0" \
         --cpus 2 --memory 1024 --disk disk.img --tap tap0
zvmm run --protocol zigix --kernel zigix --disk zigix.img --tap tap0 --memory 1024
zvmm --help
```

On a Mac with Apple silicon and macOS 15 or later (tried on 27.3):

```sh
zig build -Dtarget=aarch64-macos.26.0 && tools/sign.sh zig-out/bin/zvmm    # ad hoc, for the entitlement
zvmm run --kernel Image --initrd initrd --cmdline "console=ttyAMA0" --cpus 2 --disk disk.img
zvmm run --virtio legacy --card unplugged --kernel zigix-aarch64 --disk zigix.img --memory 2048
```

## The x86_64 machine

| Part | What there is |
|---|---|
| Processors | 1 to 32, KVM's local APICs, I/O APIC, 8259s and 8254 timer |
| Memory | 32 MiB to 256 GiB, not reserved in advance; above 3 GiB it goes on at 4 GiB |
| Virtio 1.3 over PCI | block (at most 4), network (1), console (1 port), entropy; also the interface from before 1.0, which Zigix uses |
| Interrupts | MSI-X, or INTA# as a level |
| Others | 16550A serial port, CMOS clock, ACPI 6 tables, power off and restart |
| Boot | Linux's 64-bit boot protocol (bzImage, protocol 2.12 or later), PVH (ELF), Zigix's BootInfo (ELF) |

## The arm64 machine

Its addresses, interrupts and device tree are those of QEMU's `virt`.

| Part | What there is |
|---|---|
| Processors | 1 to 16 (tried with 1 and 2), started by PSCI; the framework's GICv3 and timers |
| Memory | 64 MiB to 60 GiB from 0x40000000, not reserved in advance |
| Virtio 1.3 over MMIO | block (at most 4), console (1 port), entropy, and a network card with no link; `--virtio legacy` is version 1, which Zigix needs |
| Others | PL011 serial port, PL031 clock, power off and restart by PSCI |
| Boot | Linux's Image, not compressed; ELF entered at a physical address (Zigix); a device tree in X0 |

## The guest is hostile

- Descriptors, ring indexes and headers are copied out of guest memory once and judged by the copy.
  Each buffer must lie wholly inside one region of RAM. A chain is at most as long as its queue.
  A driver that breaks these rules finds its device stopped until it resets it.
- The work of one request is bounded (64 MiB for a disk, 1 MiB of console output, 4 KiB of random
  bytes), and the lock over the devices is handed on, first come, first served, after 256 requests
  or 16 MiB.
- RAM has pages that cannot be touched on both sides.
- Before the guest's first instruction the process closes every descriptor that it does not need. On Linux
  it drops its capabilities, sets no_new_privs, makes itself non-dumpable, and enters a seccomp filter
  made from this machine's own descriptors. After that it can open nothing.
- On macOS it enters a sandbox that denies everything at that point: no files, network, other processes
  or system services. The call for this
  (`sandbox_init`) is one that Apple deprecated; if it fails, the guest does not run.
- Checks for overflow and bounds stay in the default build (ReleaseSafe). A failed one ends the process.

This is not a claim against flaws in KVM, Hypervisor.framework or the processor. Side channels are left to the host's
kernel. For more distance, run it as a user of its own, in a cgroup.

What the guest prints goes to standard output as it is, **escape sequences included**: do not
connect an untrusted guest to a terminal you care about; send the output to a file. While nobody reads the output,
the guest's devices wait, and so does Ctrl-A x.

## Not supported

- Hosts other than x86_64 Linux and arm64 macOS. (The device model compiles for freestanding x86_64
  and aarch64.)
- On macOS: a working network, compressed kernels, PCI, a guest hypervisor (EL2). A guest that reaches
  a device with an instruction whose access the processor does not describe (a load of a pair, say) is ended.
- Guests by firmware (BIOS, UEFI), 32-bit boot, bzImages without the 64-bit entry.
- Snapshots, migration, hot plug, memory balloon, vhost, passthrough, nested guests, graphics, USB.
- Disk formats other than raw; discard, write zeroes, more than one queue. Requests are served one at a time,
  by the processor that makes them.
- Network offloads (checksum, segmentation), mergeable buffers, more than one queue pair. The guest's
  frames go to the TAP device as they are: filter there.
- More than one console port; a console size.
- Moving a PCI BAR works, but turning off bus mastering does not stop a device.
- macOS delays the timers of a program with a low priority, and zvmm inherits it from what started it. A
  guest's 10 ms sleep took 85 ms under a background service on macOS 27.3; plain programs there wait as long.
- Zigix's BootInfo is written in the layout of version 3, but only version 1 (the public
  `zigix_dev` kernel, which reads its first 104 bytes) was booted.
- Of Zigix for arm64 the public `zigix_dev` kernel was booted, with 1 and 2 processors, the latter to its login
  prompt with every start-up test passing. One call in its own tests was left out for this
  (`syncCodePage` in `boot.zig`): it touches an address that is not mapped, which an M5 refuses and emulators do not.
  That kernel takes 2 GiB of RAM for granted, whatever the device tree says.
- A process runs one machine and ends with it; `Machine` does not free what it made.

## Tests

```sh
zig build test                     # unit and hostile-driver tests, freestanding compile check
zig build unit -Dfuzz-seeds=20000 -Dfilter=random      # more random drivers
bash tools/guest.sh ~/guest        # a guest made from this Debian machine's packages
bash tools/tap.sh                  # zvmm0 and zvmm1 (sudo)
python3 -I tools/check_linux.py zig-out/bin/zvmm ~/guest
python3 -I tools/check_zigix.py zig-out/bin/zvmm KERNEL DISK
python3 -I tools/kvm_layout.py     # src/kvm.zig against linux/kvm.h and the C compiler
python3 -I tools/compare_qemu.py zig-out/bin/zvmm ~/guest
python3 -I tools/mutate.py ZIG     # MUTATIONS.md
zig build print-fdt > tree.dtb && python3 -I tools/check_fdt.py tree.dtb   # against QEMU's tree, and dtc

bash tools/guest_arm64.sh DIR      # on Debian; copy DIR to the Mac, and there:
python3 -I tools/check_macos.py zig-out/bin/zvmm DIR
python3 -I tools/hvf_layout.py     # src/hvf.zig against Apple's headers
python3 -I tools/compare_qemu.py zig-out/bin/zvmm DIR
```

What the answers come from: Debian 12's Linux 6.1 drivers and its own view of the devices; `e2fsck`
and the host's reading of the disk image; `iasl`, which reads the ACPI tables and compiles its own
source of the DSDT again; Zigix's start-up tests; the C compiler for KVM's numbers; the kernel, for
the sandbox (`/proc` and real system calls; `lsof` and `sandbox_check` on macOS); QEMU's device tree.
`tools/hostile_arm64.S` is a guest that does only odd things. The rules of virtio 1.3 are tests written from the text
(https://docs.oasis-open.org/virtio/virtio/v1.3/virtio-v1.3.html), not a suite from elsewhere.

## Boot time

Measured 25 Dec 2026 with `tools/compare_qemu.py` (8 rounds, taking turns) on a Google Cloud
n2-standard-4 with nested virtualization, so all three are slower than on real hardware. Debian's
6.1.0-59-cloud-amd64, 512 MiB, one processor, a disk and an entropy device; zvmm also has a console
device. Seconds from starting the monitor, median (least to most):

| Monitor | init's first line | guest switched off |
|---|---|---|
| zvmm (ReleaseSafe) | 0.528 (0.522 to 0.543) | 0.606 (0.579 to 0.624) |
| QEMU 7.2.22 `-M microvm,pcie=on,rtc=on` | 0.567 (0.555 to 0.577) | 0.647 (0.644 to 0.657) |
| QEMU 7.2.22 `-M pc` | 0.680 (0.665 to 0.687) | 0.758 (0.737 to 0.784) |

0.2 s of each is a sleep in the guest's init. QEMU does far more than zvmm; this compares only the boot of
one small guest. Disk and network throughput were not measured.

On an Apple M5 Max with macOS 27.3.1, the same script with Debian's 6.1.0-59-cloud-arm64, 6 rounds, while
other work kept the Mac busy (load average 43 on 18 processors), so the spread is wide and the two are not told apart:

| Monitor | init's first line | guest switched off |
|---|---|---|
| zvmm (ReleaseSafe) | 0.939 (0.701 to 1.166) | 0.950 (0.710 to 1.173) |
| QEMU 11.1.4 `-M virt -accel hvf` | 0.944 (0.860 to 1.102) | 0.952 (0.869 to 1.142) |
