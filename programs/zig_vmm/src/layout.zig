//! Where things are in the x86_64 machine's physical address space.

pub const page = 4096;

/// Below 640 KiB: what the loaders leave for the guest. 0x8000 stays free, because
/// Zigix starts its other processors there.
pub const gdt = 0x500;
pub const start_info = 0x6000;
pub const boot_params = 0x7000;
pub const page_tables = 0x9000;
pub const page_tables_end = 0x10000;
pub const boot_info = 0x10000;
pub const cmdline = 0x20000;
pub const cmdline_max = 0x10000;
pub const stack_top = 0x90000;
pub const low_end = 0x9f000;

/// In the range in which a system without other word looks for the root pointer.
pub const acpi = 0xe0000;
pub const high_start = 0x100000;

/// RAM stops here and goes on at 4 GiB.
pub const pci_window = 0xc000_0000;
pub const pci_window_end = 0xfec0_0000;
pub const ioapic = 0xfec0_0000;
pub const lapic = 0xfee0_0000;
/// Four pages KVM needs for itself on Intel.
pub const kvm_identity_map = 0xfffb_c000;
pub const kvm_tss = 0xfffb_d000;
pub const above_4g = 0x1_0000_0000;

pub const max_memory = 256 << 30;
pub const min_memory = 32 << 20;
pub const max_cpus = 32;

pub const serial_port = 0x3f8;
pub const serial_irq = 4;
pub const sci_irq = 9;

/// Slot 0 is the host bridge.
pub const max_slots = 9;

/// INTA# of each slot. The same number at both kinds of interrupt controller.
pub fn irqOf(slot: u5) u8 {
    return ([4]u8{ 12, 11, 10, 5 })[slot % 4];
}
/// Those lines are levels, all others edges: the ELCR of the two 8259s.
pub const level_irqs: u16 = 1 << 12 | 1 << 11 | 1 << 10 | 1 << 5;

pub fn ioPorts(slot: u5) u32 {
    return 0xc000 + 0x100 * @as(u32, slot);
}
pub fn tableAt(slot: u5) u32 {
    return pci_window + 0x10000 * @as(u32, slot);
}
pub fn modernAt(slot: u5) u32 {
    return tableAt(slot) + 0x4000;
}
