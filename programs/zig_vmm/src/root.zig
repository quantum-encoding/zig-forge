//! A small virtual machine monitor. The guest is hostile: see README.md.
//!
//! The device model needs no operating system: guest memory (`memory`), virtqueues
//! (`virtq`), virtio devices and their PCI transport, a UART, ACPI tables and the kernel
//! loaders. `Machine` puts them together on Linux's KVM (x86_64).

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

pub const on_kvm = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;
pub const Machine = if (on_kvm) @import("machine.zig") else struct {};
pub const sandbox = if (on_kvm) @import("sandbox.zig") else struct {};
pub const lock = if (on_kvm) @import("lock.zig") else struct {};

test {
    @import("std").testing.refAllDecls(@This());
    if (builtin.os.tag != .freestanding) {
        _ = @import("hostile_tests.zig");
        _ = @import("boot_tests.zig");
    }
}
