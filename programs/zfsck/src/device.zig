//! Storage behind an interface, so the core runs without an operating system: the embedder
//! supplies reads and writes at byte offsets. `Overlay` is the only thing the checker ever
//! writes to; nothing reaches the real device until `repair.apply` copies it there.

const std = @import("std");

pub const Error = error{ InputOutput, OutOfBounds, ReadOnly, OutOfMemory };

pub const Device = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    /// Bytes. Fixed while the device is in use.
    size: u64,

    pub const VTable = struct {
        read: *const fn (ptr: *anyopaque, off: u64, buf: []u8) Error!void,
        write: *const fn (ptr: *anyopaque, off: u64, buf: []const u8) Error!void,
        flush: *const fn (ptr: *anyopaque) Error!void,
    };

    pub fn read(d: Device, off: u64, buf: []u8) Error!void {
        if (off > d.size or buf.len > d.size - off) return error.OutOfBounds;
        return d.vtable.read(d.ptr, off, buf);
    }

    pub fn write(d: Device, off: u64, buf: []const u8) Error!void {
        if (off > d.size or buf.len > d.size - off) return error.OutOfBounds;
        return d.vtable.write(d.ptr, off, buf);
    }

    pub fn flush(d: Device) Error!void {
        return d.vtable.flush(d.ptr);
    }
};

/// A device over a byte slice.
pub const Mem = struct {
    bytes: []u8,
    read_only: bool = false,

    pub fn device(m: *Mem) Device {
        return .{ .ptr = m, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = m.bytes.len };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const m: *Mem = @ptrCast(@alignCast(ptr));
        @memcpy(buf, m.bytes[@intCast(off)..][0..buf.len]);
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const m: *Mem = @ptrCast(@alignCast(ptr));
        if (m.read_only) return error.ReadOnly;
        @memcpy(m.bytes[@intCast(off)..][0..buf.len], buf);
    }

    fn flush(_: *anyopaque) Error!void {}
};

/// Copy-on-write view of a base device. Writes stay in memory, in `unit`-byte pieces.
pub const Overlay = struct {
    gpa: std.mem.Allocator,
    base: Device,
    pieces: std.AutoHashMapUnmanaged(u64, *[unit]u8) = .empty,
    /// A piece that may reach the base only after all others: the superblock of a journal
    /// that was replayed into the overlay.
    late: ?u64 = null,
    /// Set by every write that changes something; for the user to clear.
    altered: bool = false,

    pub const unit = 1024;

    pub fn init(gpa: std.mem.Allocator, base: Device) Overlay {
        return .{ .gpa = gpa, .base = base };
    }

    pub fn deinit(o: *Overlay) void {
        o.discard();
        o.pieces.deinit(o.gpa);
    }

    /// Forget every write.
    pub fn discard(o: *Overlay) void {
        var it = o.pieces.valueIterator();
        while (it.next()) |p| o.gpa.destroy(p.*);
        o.pieces.clearRetainingCapacity();
        o.late = null;
    }

    pub fn device(o: *Overlay) Device {
        return .{ .ptr = o, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = o.base.size };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const o: *Overlay = @ptrCast(@alignCast(ptr));
        try o.base.read(off, buf);
        if (o.pieces.count() == 0) return;
        var pos: usize = 0;
        while (pos < buf.len) {
            const at = off + pos;
            const in: usize = @intCast(at % unit);
            const n = @min(unit - in, buf.len - pos);
            if (o.pieces.get(at / unit)) |p| @memcpy(buf[pos..][0..n], p[in..][0..n]);
            pos += n;
        }
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const o: *Overlay = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const at = off + pos;
            const in: usize = @intCast(at % unit);
            const n = @min(unit - in, buf.len - pos);
            const p = try o.piece(at / unit);
            if (!std.mem.eql(u8, p[in..][0..n], buf[pos..][0..n])) {
                @memcpy(p[in..][0..n], buf[pos..][0..n]);
                o.altered = true;
            }
            pos += n;
        }
    }

    fn piece(o: *Overlay, index: u64) Error!*[unit]u8 {
        if (o.pieces.get(index)) |p| return p;
        const p = try o.gpa.create([unit]u8);
        errdefer o.gpa.destroy(p);
        const start = index * unit;
        const have: usize = @intCast(@min(unit, o.base.size - start));
        @memset(p[have..], 0);
        try o.base.read(start, p[0..have]);
        try o.pieces.put(o.gpa, index, p);
        return p;
    }

    fn flush(_: *anyopaque) Error!void {}

    /// The indices of the pieces that differ from the base, ascending. Caller frees.
    pub fn changed(o: *Overlay, gpa: std.mem.Allocator) Error![]u64 {
        var list: std.ArrayList(u64) = .empty;
        errdefer list.deinit(gpa);
        var it = o.pieces.iterator();
        var old: [unit]u8 = undefined;
        while (it.next()) |e| {
            const have = o.pieceLen(e.key_ptr.*);
            try o.base.read(e.key_ptr.* * unit, old[0..have]);
            if (!std.mem.eql(u8, old[0..have], e.value_ptr.*[0..have])) try list.append(gpa, e.key_ptr.*);
        }
        std.mem.sort(u64, list.items, {}, std.sort.asc(u64));
        return list.toOwnedSlice(gpa);
    }

    /// Bytes of piece `index` that exist on the base (short only at the end of the device).
    pub fn pieceLen(o: *const Overlay, index: u64) usize {
        return @intCast(@min(unit, o.base.size - index * unit));
    }
};

test "overlay: reads see writes, the base does not" {
    const gpa = std.testing.allocator;
    var bytes: [3000]u8 = @splat(1);
    var mem: Mem = .{ .bytes = &bytes, .read_only = true };
    var o: Overlay = .init(gpa, mem.device());
    defer o.deinit();
    const d = o.device();
    const nines: [100]u8 = @splat(9);
    try d.write(1000, &nines);
    try d.write(2900, &nines);
    try std.testing.expectError(error.OutOfBounds, d.write(2901, &nines));
    var buf: [3000]u8 = undefined;
    try d.read(0, &buf);
    for (buf, 0..) |b, i| try std.testing.expectEqual(@as(u8, if ((i >= 1000 and i < 1100) or i >= 2900) 9 else 1), b);
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 1));
    const ch = try o.changed(gpa);
    defer gpa.free(ch);
    try std.testing.expectEqualSlices(u64, &.{ 0, 1, 2 }, ch);
}
