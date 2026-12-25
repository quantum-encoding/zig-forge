//! Where things are in the arm64 machine's physical address space: the addresses of QEMU's
//! `virt` machine, which Zigix assumes when it is told nothing else.

pub const page = 4096;

pub const gic_distributor = 0x0800_0000;
pub const gic_distributor_size = 0x1_0000;
pub const gic_redistributors = 0x080a_0000;
pub const gic_redistributor_size = 0x2_0000;
pub const uart = 0x0900_0000;
pub const clock = 0x0901_0000;
pub const virtio = 0x0a00_0000;
pub const virtio_slots = 32;
pub const ram = 0x4000_0000;

/// Shared peripheral interrupts, counted from 0 as a device tree does.
pub const uart_spi = 1;
pub const clock_spi = 2;
pub const virtio_spi = 16;
/// The interrupt number of SPI 0.
pub const spi_base = 32;

pub const min_memory = 64 << 20;
/// What fits below the 64 GiB that every Apple processor's guests can address.
pub const max_memory = 60 << 30;
/// One cluster: affinity level 0 is the processor's number, and an SGI names 16 of them.
pub const max_cpus = 16;

comptime {
    const assert = @import("std").debug.assert;
    assert(gic_redistributors + max_cpus * gic_redistributor_size <= uart);
    assert(ram + max_memory <= 1 << 36);
}
