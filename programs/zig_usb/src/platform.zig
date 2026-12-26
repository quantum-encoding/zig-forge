//! What the embedder supplies: DMA memory, a monotonic clock, a pause, and (for xHCI) MMIO.
//! The library never calls an OS, never allocates outside these two doors (`Platform` for
//! memory the controller reads and writes, `std.mem.Allocator` for everything else), and never
//! blocks except in the bounded waits of the controller's own reset.

const std = @import("std");
const builtin = @import("builtin");

/// Memory the controller can reach. `phys` is the bus address of `bytes[0]`; the whole range is
/// physically contiguous and coherent with the CPU (map it uncached on a machine whose DMA is
/// not coherent).
pub const Dma = struct {
    bytes: []u8,
    phys: u64,
};

pub const Platform = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Zeroed memory of at least `len` bytes, aligned to `alignment` (a power of two, at
        /// most 4096) in both address spaces, and not crossing a 64 KiB boundary when `len` is
        /// 64 KiB or less. Null when there is none.
        dmaAlloc: *const fn (ctx: *anyopaque, len: usize, alignment: usize) ?Dma,
        /// Takes back what `dmaAlloc` returned; `mem.bytes` is cut to the length asked for.
        dmaFree: *const fn (ctx: *anyopaque, mem: Dma) void,
        /// Monotonic nanoseconds. Never goes backwards.
        nowNs: *const fn (ctx: *anyopaque) u64,
        /// Called in bounded busy-waits. May spin, yield, or sleep up to about a millisecond;
        /// time must advance across calls.
        relax: *const fn (ctx: *anyopaque) void,
        /// The controller neither halts nor resets, and memory it was told of is about to be
        /// given back: keep it from the bus (PCI: clear Bus Master Enable). Null where that
        /// cannot be done.
        cutOff: ?*const fn (ctx: *anyopaque) void = null,
    };

    pub fn dmaAlloc(self: Platform, len: usize, alignment: usize) error{OutOfDma}!Dma {
        const mem = self.vtable.dmaAlloc(self.ctx, len, alignment) orelse return error.OutOfDma;
        return .{ .bytes = mem.bytes[0..len], .phys = mem.phys };
    }

    pub fn dmaFree(self: Platform, mem: Dma) void {
        self.vtable.dmaFree(self.ctx, mem);
    }

    pub fn nowNs(self: Platform) u64 {
        return self.vtable.nowNs(self.ctx);
    }

    pub fn cutOff(self: Platform) void {
        if (self.vtable.cutOff) |f| f(self.ctx);
    }

    pub fn relax(self: Platform) void {
        self.vtable.relax(self.ctx);
    }
};

/// A controller's register window. Offsets are bytes from its start; the driver checks every
/// offset it derives from a register against `len` before using it.
pub const Mmio = struct {
    ctx: *anyopaque,
    len: usize,
    read32Fn: *const fn (ctx: *anyopaque, offset: usize) u32,
    write32Fn: *const fn (ctx: *anyopaque, offset: usize, value: u32) void,

    pub fn read32(self: Mmio, offset: usize) u32 {
        return self.read32Fn(self.ctx, offset);
    }

    pub fn write32(self: Mmio, offset: usize, value: u32) void {
        self.write32Fn(self.ctx, offset, value);
    }

    /// A window the CPU can address directly (the usual case in a kernel).
    pub fn direct(base: usize, len: usize) Mmio {
        const S = struct {
            fn read(ctx: *anyopaque, offset: usize) u32 {
                const p: *const volatile u32 = @ptrFromInt(@intFromPtr(ctx) + offset);
                return std.mem.littleToNative(u32, p.*);
            }
            fn write(ctx: *anyopaque, offset: usize, value: u32) void {
                const p: *volatile u32 = @ptrFromInt(@intFromPtr(ctx) + offset);
                p.* = std.mem.nativeToLittle(u32, value);
            }
        };
        return .{ .ctx = @ptrFromInt(base), .len = len, .read32Fn = S.read, .write32Fn = S.write };
    }
};

/// Orders memory writes the device will read before the register write that tells it to look,
/// and register or DMA reads before the reads that depend on them.
pub inline fn fence() void {
    switch (builtin.cpu.arch) {
        .x86_64, .x86 => asm volatile ("mfence" ::: .{ .memory = true }),
        .aarch64 => asm volatile ("dsb sy" ::: .{ .memory = true }),
        .riscv64 => asm volatile ("fence iorw, iorw" ::: .{ .memory = true }),
        else => @compileError("zig_usb: no DMA fence for this architecture"),
    }
}

pub const ns_per_ms: u64 = 1_000_000;
