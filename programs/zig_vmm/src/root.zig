//! A small virtual machine monitor. The guest is hostile: see README.md.
//!
//! The device model needs no operating system: guest memory (`memory`), virtqueues
//! (`virtq`), virtio devices and their PCI transport, a UART, ACPI tables and the kernel
//! loaders. `Machine` puts them together: a PC on Linux's KVM (x86_64), or a machine like
//! QEMU's `virt` on macOS's Hypervisor.framework (arm64).

const builtin = @import("builtin");

pub const memory = @import("memory.zig");
pub const virtq = @import("virtq.zig");
pub const virtio = @import("virtio.zig");
pub const pci = @import("pci.zig");
pub const virtio_pci = @import("virtio_pci.zig");
pub const blk = @import("blk.zig");
pub const net = @import("net.zig");
pub const console = @import("console.zig");
pub const rng = @import("rng.zig");
pub const serial = @import("serial.zig");
pub const pc = @import("pc.zig");
pub const layout = @import("layout.zig");
pub const acpi = @import("acpi.zig");
pub const boot = @import("boot.zig");
pub const elf = @import("elf.zig");

pub const virtio_mmio = @import("virtio_mmio.zig");
pub const pl011 = @import("pl011.zig");
pub const fdt = @import("fdt.zig");
pub const layout_arm64 = @import("layout_arm64.zig");
pub const boot_arm64 = @import("boot_arm64.zig");

pub const psci = @import("psci.zig");
pub const input = @import("input.zig");
pub const abort = @import("abort.zig");

pub const on_kvm = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;
pub const on_hvf = builtin.os.tag == .macos and builtin.cpu.arch == .aarch64;
pub const Machine = if (on_kvm) @import("machine.zig") else if (on_hvf) @import("machine_hvf.zig") else struct {};
pub const sandbox = if (on_kvm) @import("sandbox.zig") else struct {};
pub const lock = if (on_kvm or on_hvf) @import("lock.zig") else struct {};

test {
    @import("std").testing.refAllDecls(@This());
    if (builtin.os.tag != .freestanding) {
        _ = @import("hostile_tests.zig");
        _ = @import("boot_tests.zig");
        _ = @import("arm64_tests.zig");
    }
}
