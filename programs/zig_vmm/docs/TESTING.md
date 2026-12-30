# How zig_vmm is tested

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
