//! x86_64 under QEMU's -kernel (PVH, 32-bit entry): long mode with everything identity mapped,
//! a local APIC for the MSI-X interrupt, the TSC calibrated against the PIT.

const std = @import("std");

comptime {
    asm (
        \\.section .note.Xen,"a",@note
        \\.long 4, 4, 18              // XEN_ELFNOTE_PHYS32_ENTRY
        \\.asciz "Xen"
        \\.long _start
        \\.section .text.boot,"ax"
        \\.code32
        \\.global _start
        \\_start:
        \\  cli
        \\  cld
        \\  movl $stack_top, %esp
        \\  movl $pdpt + 3, pml4       // 512 pages of 1 GiB: address = virtual address
        \\  xorl %ecx, %ecx
        \\1:
        \\  movl %ecx, %eax
        \\  shll $30, %eax
        \\  orl $0x83, %eax
        \\  movl %eax, pdpt(,%ecx,8)
        \\  movl %ecx, %eax
        \\  shrl $2, %eax
        \\  movl %eax, pdpt+4(,%ecx,8)
        \\  incl %ecx
        \\  cmpl $512, %ecx
        \\  jne 1b
        \\  movl $pml4, %eax
        \\  movl %eax, %cr3
        \\  movl %cr4, %eax
        \\  orl $0x620, %eax           // PAE, SSE
        \\  movl %eax, %cr4
        \\  movl $0xc0000080, %ecx
        \\  rdmsr
        \\  orl $0x100, %eax           // long mode
        \\  wrmsr
        \\  movl %cr0, %eax
        \\  andl $0xfffffffb, %eax
        \\  orl $0x80000003, %eax
        \\  movl %eax, %cr0
        \\  lgdt gdt_pointer
        \\  ljmp $8, $2f
        \\.code64
        \\2:
        \\  movw $16, %ax
        \\  movw %ax, %ds
        \\  movw %ax, %es
        \\  movw %ax, %ss
        \\  movabsq $stack_top, %rsp
        \\  xorl %ebp, %ebp
        \\  call kmain
        \\3: hlt
        \\  jmp 3b
        \\.global usb_interrupt
        \\usb_interrupt:
        \\  pushq %rax
        \\  incl interrupt_count(%rip)
        \\  movl $0xfee000b0, %eax
        \\  movl $0, (%rax)            // end of interrupt
        \\  popq %rax
        \\  iretq
        \\.global fault
        \\fault:
        \\  movq %rsp, %rdi
        \\  andq $-16, %rsp
        \\  call onFault
        \\.balign 8
        \\gdt: .quad 0, 0x00af9a000000ffff, 0x00cf92000000ffff
        \\gdt_pointer: .word 23
        \\  .long gdt
        \\.section .bss
        \\.balign 4096
        \\pml4: .skip 4096
        \\pdpt: .skip 4096
        \\.skip 65536
        \\stack_top:
    );
}

extern fn usb_interrupt() callconv(.c) void;
extern fn fault() callconv(.c) void;
pub export var interrupt_count: u32 = 0;

pub fn out8(port: u16, v: u8) void {
    asm volatile ("outb %[v], %[port]"
        :
        : [v] "{al}" (v),
          [port] "{dx}" (port),
    );
}
fn in8(port: u16) u8 {
    return asm volatile ("inb %[port], %[v]"
        : [v] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}
fn out32(port: u16, v: u32) void {
    asm volatile ("outl %[v], %[port]"
        :
        : [v] "{eax}" (v),
          [port] "{dx}" (port),
    );
}
fn in32(port: u16) u32 {
    return asm volatile ("inl %[port], %[v]"
        : [v] "={eax}" (-> u32),
        : [port] "{dx}" (port),
    );
}

pub fn putByte(c: u8) void {
    while (in8(0x3fd) & 0x20 == 0) {}
    out8(0x3f8, c);
}

fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return @as(u64, hi) << 32 | lo;
}

var tsc_per_ms: u64 = 1;

pub fn nowNs() u64 {
    return @intCast(@as(u128, rdtsc()) * 1_000_000 / tsc_per_ms);
}

pub fn relax() void {
    asm volatile ("pause");
}

/// Sleeps until an interrupt, unless one came since `seen` was read.
pub fn sleep(seen: u32) void {
    asm volatile ("cli");
    if (@as(*volatile u32, &interrupt_count).* == seen) asm volatile ("sti; hlt") else asm volatile ("sti");
}

const Gate = packed struct(u128) { low: u16, selector: u16, ist: u8 = 0, kind: u8 = 0x8e, high: u48, _: u32 = 0 };
var idt: [256]Gate align(16) = undefined;

pub fn init() void {
    // PIT channel 2, one shot of 10 ms.
    out8(0x61, in8(0x61) & 0xfc | 1);
    out8(0x43, 0xb0);
    out8(0x42, 11932 & 0xff);
    out8(0x42, 11932 >> 8);
    const start = rdtsc();
    while (in8(0x61) & 0x20 == 0) {}
    tsc_per_ms = (rdtsc() - start) / 10;

    for (&idt, 0..) |*g, i| {
        const at = @intFromPtr(if (i == 0x40) &usb_interrupt else &fault);
        g.* = .{ .low = @truncate(at), .selector = 8, .high = @truncate(at >> 16) };
    }
    const pointer: [10]u8 = @bitCast(packed struct(u80) { limit: u16, base: u64 }{ .limit = @sizeOf(@TypeOf(idt)) - 1, .base = @intFromPtr(&idt) });
    asm volatile ("lidt (%[p])"
        :
        : [p] "r" (&pointer),
        : .{ .memory = true });
    out8(0x21, 0xff); // the old interrupt controllers stay quiet
    out8(0xa1, 0xff);
    const spurious: *volatile u32 = @ptrFromInt(0xfee000f0);
    spurious.* = 0x1ff;
    asm volatile ("sti");
}

/// Where an MSI write must go to raise the interrupt `init` prepared.
pub const msi_address: u64 = 0xfee00000;
pub const msi_data: u32 = 0x40;

pub fn configRead(bus: u8, slot: u8, function: u8, offset: u8) u32 {
    out32(0xcf8, configAddress(bus, slot, function, offset));
    return in32(0xcfc);
}
pub fn configWrite(bus: u8, slot: u8, function: u8, offset: u8, v: u32) void {
    out32(0xcf8, configAddress(bus, slot, function, offset));
    out32(0xcfc, v);
}
fn configAddress(bus: u8, slot: u8, function: u8, offset: u8) u32 {
    return 1 << 31 | @as(u32, bus) << 16 | @as(u32, slot) << 11 | @as(u32, function) << 8 | (offset & 0xfc);
}

/// SeaBIOS has placed the BARs.
pub const bar_window: ?u64 = null;

export fn onFault(frame: [*]const u64) noreturn {
    @import("main.zig").print("PANIC: exception, stack {x} {x} {x}\n", .{ frame[0], frame[1], frame[2] });
    halt();
}

pub fn halt() noreturn {
    while (true) asm volatile ("cli; hlt");
}
