//! The parts of Linux's KVM interface that the machine uses (linux/kvm.h, x86_64).
//! Numbers and layouts were taken from the C compiler; see tools/kvm_layout.py.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{ Refused, Interrupted };

pub fn ioctl(fd: linux.fd_t, request: u32, arg: usize) Error!usize {
    const rc = linux.ioctl(fd, request, arg);
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .INTR, .AGAIN => error.Interrupted,
        else => error.Refused,
    };
}

pub const GET_API_VERSION = 0xae00;
pub const CREATE_VM = 0xae01;
pub const CHECK_EXTENSION = 0xae03;
pub const GET_VCPU_MMAP_SIZE = 0xae04;
pub const GET_SUPPORTED_CPUID = 0xc008ae05;
pub const CREATE_VCPU = 0xae41;
pub const SET_USER_MEMORY_REGION = 0x4020ae46;
pub const SET_TSS_ADDR = 0xae47;
pub const SET_IDENTITY_MAP_ADDR = 0x4008ae48;
pub const CREATE_IRQCHIP = 0xae60;
pub const IRQ_LINE = 0x4008ae61;
pub const GET_IRQCHIP = 0xc208ae62;
pub const SET_IRQCHIP = 0x8208ae63;
pub const CREATE_PIT2 = 0x4040ae77;
pub const SIGNAL_MSI = 0x4020aea5;
pub const RUN = 0xae80;
pub const SET_REGS = 0x4090ae82;
pub const GET_REGS = 0x8090ae81;
pub const GET_SREGS = 0x8138ae83;
pub const SET_SREGS = 0x4138ae84;
pub const SET_MSRS = 0x4008ae89;
pub const SET_FPU = 0x41a0ae8d;
pub const SET_CPUID2 = 0x4008ae90;

pub const CAP_MAX_VCPUS = 66;
pub const CAP_TSC_DEADLINE_TIMER = 72;
pub const CAP_SIGNAL_MSI = 77;

pub const Exit = enum(u32) {
    io = 2,
    hlt = 5,
    mmio = 6,
    shutdown = 8,
    fail_entry = 9,
    intr = 10,
    internal_error = 17,
    system_event = 24,
    _,
};

pub const MemoryRegion = extern struct { slot: u32, flags: u32 = 0, guest: u64, size: u64, host: u64 };
pub const IrqLevel = extern struct { irq: u32, level: u32 };
pub const Msi = extern struct { address_lo: u32, address_hi: u32, data: u32, flags: u32 = 0, devid: u32 = 0, pad: [12]u8 = @splat(0) };
pub const PitConfig = extern struct { flags: u32, pad: [15]u32 = @splat(0) };

pub const IrqChip = extern struct {
    chip: u32,
    pad: u32 = 0,
    state: [512]u8 = @splat(0),
    /// In the state of an 8259: which lines are levels.
    pub const elcr = 14;
};

pub const Regs = extern struct {
    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    rsp: u64 = 0,
    rbp: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rip: u64 = 0,
    rflags: u64 = 2,
};

pub const Segment = extern struct {
    base: u64 = 0,
    limit: u32 = 0xffff_ffff,
    selector: u16,
    type: u8,
    present: u8 = 1,
    dpl: u8 = 0,
    db: u8 = 0,
    s: u8 = 1,
    l: u8 = 0,
    g: u8 = 1,
    avl: u8 = 0,
    unusable: u8 = 0,
    padding: u8 = 0,
};

pub const Table = extern struct { base: u64, limit: u16, padding: [3]u16 = @splat(0) };

pub const Sregs = extern struct {
    cs: Segment,
    ds: Segment,
    es: Segment,
    fs: Segment,
    gs: Segment,
    ss: Segment,
    tr: Segment,
    ldt: Segment,
    gdt: Table,
    idt: Table,
    cr0: u64,
    cr2: u64,
    cr3: u64,
    cr4: u64,
    cr8: u64,
    efer: u64,
    apic_base: u64,
    interrupt_bitmap: [4]u64,
};

pub const Fpu = extern struct { head: [128]u8 = @splat(0), fcw: u16 = 0x37f, body: [278]u8 = @splat(0), mxcsr: u32 = 0x1f80, pad: u32 = 0 };

pub const CpuidEntry = extern struct {
    function: u32,
    index: u32,
    flags: u32,
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
    padding: [3]u32 = @splat(0),
};

pub const Cpuid = extern struct {
    pub const max = 256;
    count: u32 = max,
    padding: u32 = 0,
    entries: [max]CpuidEntry = undefined,
};

pub const Msr = extern struct { index: u32, reserved: u32 = 0, data: u64 };
pub fn Msrs(comptime n: u32) type {
    return extern struct { count: u32 = n, pad: u32 = 0, entries: [n]Msr };
}

/// The page shared with KVM. The guest cannot reach it.
pub const Run = extern struct {
    request_interrupt_window: u8,
    immediate_exit: u8,
    padding1: [6]u8,
    exit_reason: u32,
    ready: u8,
    if_flag: u8,
    flags: u16,
    cr8: u64,
    apic_base: u64,
    exit: extern union {
        io: extern struct { direction: u8, size: u8, port: u16, count: u32, data_offset: u64 },
        mmio: extern struct { address: u64, data: [8]u8, len: u32, is_write: u8 },
        /// Of fail_entry and internal_error.
        detail: [2]u64,
        padding: [256]u8,
    },
};

comptime {
    const assert = std.debug.assert;
    assert(@sizeOf(MemoryRegion) == 32);
    assert(@sizeOf(IrqLevel) == 8);
    assert(@sizeOf(Msi) == 32);
    assert(@sizeOf(PitConfig) == 64);
    assert(@sizeOf(IrqChip) == 520);
    assert(@sizeOf(Regs) == 144);
    assert(@sizeOf(Segment) == 24);
    assert(@sizeOf(Table) == 16);
    assert(@sizeOf(Sregs) == 312);
    assert(@offsetOf(Sregs, "gdt") == 192);
    assert(@offsetOf(Sregs, "cr0") == 224);
    assert(@offsetOf(Sregs, "efer") == 264);
    assert(@sizeOf(Fpu) == 416);
    assert(@offsetOf(Fpu, "fcw") == 128);
    assert(@offsetOf(Fpu, "mxcsr") == 408);
    assert(@sizeOf(CpuidEntry) == 40);
    assert(@offsetOf(Cpuid, "entries") == 8);
    assert(@sizeOf(Msr) == 16);
    assert(@offsetOf(Run, "exit_reason") == 8);
    assert(@offsetOf(Run, "exit") == 32);
}
