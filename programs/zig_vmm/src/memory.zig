//! Guest physical memory as the host sees it.
//!
//! The guest can write to its memory at any moment, also while a device reads it. So
//! nothing here hands out a typed pointer: control structures are copied out once with
//! `read` and judged by the copy, and bulk data is only ever moved, never interpreted in
//! place. A range that is not wholly inside one region is refused.

const std = @import("std");
const native = @import("builtin").cpu.arch.endian();

pub const Error = error{OutOfBounds};

pub const Region = struct {
    /// Guest physical address of bytes[0].
    base: u64,
    bytes: []u8,
};

pub const max_regions = 4;

pub const Memory = struct {
    regions: [max_regions]Region = undefined,
    count: usize = 0,

    pub const AddError = error{ TooManyRegions, Overlap, Empty, AddressOverflow };

    pub fn add(m: *Memory, r: Region) AddError!void {
        if (r.bytes.len == 0) return error.Empty;
        const end = std.math.add(u64, r.base, r.bytes.len) catch return error.AddressOverflow;
        for (m.regions[0..m.count]) |o| {
            if (r.base < o.base + o.bytes.len and o.base < end) return error.Overlap;
        }
        if (m.count == max_regions) return error.TooManyRegions;
        m.regions[m.count] = r;
        m.count += 1;
    }

    /// The host's view of [addr, addr + len). The guest may be changing it.
    pub fn slice(m: *const Memory, addr: u64, len: u64) Error![]u8 {
        for (m.regions[0..m.count]) |r| {
            if (addr < r.base) continue;
            const off = addr - r.base;
            if (off > r.bytes.len or len > r.bytes.len - off) continue;
            return r.bytes[@intCast(off)..][0..@intCast(len)];
        }
        return error.OutOfBounds;
    }

    pub fn contains(m: *const Memory, addr: u64, len: u64) bool {
        _ = m.slice(addr, len) catch return false;
        return true;
    }

    /// Copy `out.len` bytes out of the guest.
    pub fn copyOut(m: *const Memory, addr: u64, out: []u8) Error!void {
        @memcpy(out, try m.slice(addr, out.len));
    }

    /// Copy `in` into the guest.
    pub fn copyIn(m: *const Memory, addr: u64, in: []const u8) Error!void {
        @memcpy(try m.slice(addr, in.len), in);
    }

    pub fn write(m: *const Memory, comptime T: type, addr: u64, value: T) Error!void {
        store(T, try m.slice(addr, @sizeOf(T)), value);
    }

    pub fn read(m: *const Memory, comptime T: type, addr: u64) Error!T {
        return load(T, try m.slice(addr, @sizeOf(T)));
    }

    pub fn total(m: *const Memory) u64 {
        var n: u64 = 0;
        for (m.regions[0..m.count]) |r| n += r.bytes.len;
        return n;
    }
};

/// Read one little-endian integer from shared memory, exactly once.
pub fn load(comptime T: type, bytes: []const u8) T {
    const p: *align(1) const volatile T = @ptrCast(bytes[0..@sizeOf(T)]);
    return std.mem.littleToNative(T, p.*);
}

/// Write one little-endian integer to shared memory.
pub fn store(comptime T: type, bytes: []u8, value: T) void {
    const p: *align(1) volatile T = @ptrCast(bytes[0..@sizeOf(T)]);
    p.* = std.mem.nativeToLittle(T, value);
}

/// As `load`, and nothing after it is read earlier. `bytes` must be aligned for T.
pub fn loadAcquire(comptime T: type, bytes: []const u8) T {
    const p: *const T = @ptrCast(@alignCast(bytes[0..@sizeOf(T)]));
    return std.mem.littleToNative(T, @atomicLoad(T, p, .acquire));
}

/// As `store`, and everything before it is visible first. `bytes` must be aligned for T.
pub fn storeRelease(comptime T: type, bytes: []u8, value: T) void {
    const p: *T = @ptrCast(@alignCast(bytes[0..@sizeOf(T)]));
    @atomicStore(T, p, std.mem.nativeToLittle(T, value), .release);
}

var fence_word: std.atomic.Value(u32) = .init(0);

/// A full barrier: stores before it are visible before loads after it are done.
pub fn fence() void {
    if (@import("builtin").cpu.arch == .x86_64) {
        asm volatile ("mfence" ::: .{ .memory = true });
    } else if (@import("builtin").cpu.arch == .aarch64) {
        asm volatile ("dmb ish" ::: .{ .memory = true });
    } else {
        _ = fence_word.fetchAdd(1, .seq_cst);
    }
}

comptime {
    // Virtio 1.x is little-endian; so are both hosts. `load` and `store` swap if not.
    _ = native;
}

const testing = std.testing;

test "a range must be wholly inside one region" {
    var a: [64]u8 = @splat(1);
    var b: [32]u8 = @splat(2);
    var m: Memory = .{};
    try m.add(.{ .base = 0x1000, .bytes = &a });
    try m.add(.{ .base = 0x1040, .bytes = &b }); // directly after: still another region
    try testing.expectEqual(@as(usize, 64), (try m.slice(0x1000, 64)).len);
    try testing.expectError(error.OutOfBounds, m.slice(0x1000, 65));
    try testing.expectError(error.OutOfBounds, m.slice(0xfff, 1));
    try testing.expectError(error.OutOfBounds, m.slice(0x1060, 1));
    try testing.expectError(error.OutOfBounds, m.slice(std.math.maxInt(u64), 2));
    try testing.expectError(error.OutOfBounds, m.slice(0x1001, std.math.maxInt(u64)));
    try testing.expectEqual(@as(usize, 0), (try m.slice(0x1060, 0)).len);
}

test "regions may not overlap, wrap or be empty" {
    var a: [64]u8 = undefined;
    var m: Memory = .{};
    try m.add(.{ .base = 0x1000, .bytes = &a });
    try testing.expectError(error.Overlap, m.add(.{ .base = 0x103f, .bytes = &a }));
    try testing.expectError(error.Overlap, m.add(.{ .base = 0xfc1, .bytes = &a }));
    try testing.expectError(error.Empty, m.add(.{ .base = 0, .bytes = a[0..0] }));
    try testing.expectError(error.AddressOverflow, m.add(.{ .base = std.math.maxInt(u64) - 3, .bytes = &a }));
}
