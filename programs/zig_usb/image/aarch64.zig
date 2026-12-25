//! aarch64 on QEMU's `virt`: MMU on with an identity map, GICv2 with its MSI frame (v2m), the
//! architected timer, PCIe through ECAM.

const std = @import("std");

comptime {
    asm (
        \\.section .text.boot,"ax"
        \\.global _start
        \\_start:
        \\  msr daifset, #15
        \\  adrp x0, stack_top
        \\  add x0, x0, :lo12:stack_top
        \\  mov sp, x0
        \\  mov x0, #(3 << 20)         // floating point and SIMD on
        \\  msr cpacr_el1, x0
        \\  adrp x0, vectors
        \\  add x0, x0, :lo12:vectors
        \\  msr vbar_el1, x0
        \\  isb
        \\  mov x29, xzr
        \\  bl kmain
        \\1: wfi
        \\  b 1b
        \\.balign 2048
        \\vectors:
        \\.rept 5
        \\  mov x0, sp
        \\  bl onFault
        \\  .balign 128
        \\.endr
        \\  // IRQ, current level, own stack pointer
        \\  stp x0, x1, [sp, #-32]!
        \\  stp x2, x3, [sp, #16]
        \\  mov x0, #0x08010000        // GIC CPU interface
        \\  ldr w1, [x0, #0x0c]        // acknowledge
        \\  str w1, [x0, #0x10]        // end
        \\  adrp x2, interrupt_count
        \\  add x2, x2, :lo12:interrupt_count
        \\  ldr w3, [x2]
        \\  add w3, w3, #1
        \\  str w3, [x2]
        \\  dsb sy
        \\  ldp x2, x3, [sp, #16]
        \\  ldp x0, x1, [sp], #32
        \\  eret
        \\  .balign 128
        \\.rept 10
        \\  mov x0, sp
        \\  bl onFault
        \\  .balign 128
        \\.endr
        \\.section .bss
        \\.balign 4096
        \\.skip 65536
        \\stack_top:
    );
}

pub export var interrupt_count: u32 = 0;

fn reg(address: usize) *volatile u32 {
    return @ptrFromInt(address);
}

pub fn putByte(c: u8) void {
    while (reg(0x09000018).* & 0x20 != 0) {}
    reg(0x09000000).* = c;
}

pub fn nowNs() u64 {
    const count = asm volatile ("isb; mrs %[v], cntvct_el0"
        : [v] "=r" (-> u64),
    );
    const hz = asm volatile ("mrs %[v], cntfrq_el0"
        : [v] "=r" (-> u64),
    );
    return @intCast(@as(u128, count) * 1_000_000_000 / hz);
}

pub fn relax() void {
    asm volatile ("yield");
}

/// Sleeps until an interrupt, unless one came since `seen` was read. WFI also returns for an
/// interrupt that is pending while masked, so none is lost in between.
pub fn sleep(seen: u32) void {
    asm volatile ("msr daifset, #2");
    if (@as(*volatile u32, &interrupt_count).* == seen) asm volatile ("dsb sy; wfi");
    asm volatile ("msr daifclr, #2; isb");
}

var level1: [512]u64 align(4096) = @splat(0);

/// The interrupt number the MSI frame gives its first message.
const spi = 80;

pub fn init() void {
    // 1 GiB blocks: the first and the high ECAM window are devices, RAM starts at 1 GiB.
    const block: u64 = 1 | 1 << 10; // valid, accessed
    level1[0] = block | 0 << 2 | 1 << 54;
    for (level1[1..4], 1..) |*e, i| e.* = @as(u64, i) << 30 | block | 1 << 2 | 3 << 8;
    level1[256] = 256 << 30 | block | 0 << 2 | 1 << 54;
    asm volatile (
        \\dsb sy
        \\msr mair_el1, %[mair]
        \\msr tcr_el1, %[tcr]
        \\msr ttbr0_el1, %[table]
        \\isb
        \\tlbi vmalle1
        \\dsb sy
        \\isb
        \\mrs x9, sctlr_el1
        \\orr x9, x9, #1
        \\orr x9, x9, #4
        \\orr x9, x9, #0x1000
        \\bic x9, x9, #2
        \\msr sctlr_el1, x9
        \\isb
        :
        : [mair] "r" (@as(u64, 0xff00)),
          // 39-bit addresses, write-back walks, no TTBR1, 40-bit physical.
          [tcr] "r" (@as(u64, 25 | 1 << 8 | 1 << 10 | 3 << 12 | 1 << 23 | 2 << 32)),
          [table] "r" (@intFromPtr(&level1)),
        : .{ .x9 = true, .memory = true });

    const distributor = 0x08000000;
    reg(distributor).* = 1;
    reg(distributor + 0x100 + spi / 32 * 4).* = 1 << (spi % 32); // enable
    const target: *volatile u8 = @ptrFromInt(distributor + 0x800 + spi);
    target.* = 1;
    reg(distributor + 0xc00 + spi / 16 * 4).* |= 2 << (spi % 16 * 2); // edge
    reg(0x08010004).* = 0xff;
    reg(0x08010000).* = 1;
    asm volatile ("msr daifclr, #2; isb");
}

pub const msi_address: u64 = 0x08020040;
pub const msi_data: u32 = spi;

const ecam = 0x40_1000_0000;

fn config(bus: u8, slot: u8, function: u8, offset: u8) *volatile u32 {
    return reg(ecam + (@as(usize, bus) << 20 | @as(usize, slot) << 15 | @as(usize, function) << 12 | (offset & 0xfc)));
}
pub fn configRead(bus: u8, slot: u8, function: u8, offset: u8) u32 {
    return config(bus, slot, function, offset).*;
}
pub fn configWrite(bus: u8, slot: u8, function: u8, offset: u8, v: u32) void {
    config(bus, slot, function, offset).* = v;
}

/// Without firmware nobody has placed the BARs; this is the 32-bit PCI memory window.
pub const bar_window: ?u64 = 0x10000000;

export fn onFault(_: usize) noreturn {
    const esr = asm volatile ("mrs %[v], esr_el1"
        : [v] "=r" (-> u64),
    );
    const elr = asm volatile ("mrs %[v], elr_el1"
        : [v] "=r" (-> u64),
    );
    const far = asm volatile ("mrs %[v], far_el1"
        : [v] "=r" (-> u64),
    );
    @import("main.zig").print("PANIC: exception esr {x} elr {x} far {x}\n", .{ esr, elr, far });
    halt();
}

pub fn halt() noreturn {
    while (true) asm volatile ("msr daifset, #15; wfi");
}
