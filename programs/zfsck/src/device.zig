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

/// Reads ahead, for a device where every read is a trip to the disk: small reads are answered
/// from the last few segments. Writes go straight through.
pub const Cached = struct {
    base: Device,
    slots: []Slot,

    pub const segment = 64 * 1024;
    pub const Slot = struct {
        /// The segment held, plus one; 0 for none, which is how to start.
        holds: u64,
        bytes: [segment]u8,
    };

    pub fn device(c: *Cached) Device {
        return .{ .ptr = c, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = c.base.size };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const c: *Cached = @ptrCast(@alignCast(ptr));
        const index = off / segment;
        const in: usize = @intCast(off % segment);
        if (buf.len > segment - in) return c.base.read(off, buf);
        const slot = &c.slots[@intCast(index % c.slots.len)];
        if (slot.holds != index + 1) {
            const len: usize = @intCast(@min(segment, c.base.size - index * segment));
            slot.holds = 0;
            // A sector that cannot be read must not take its neighbours with it.
            c.base.read(index * segment, slot.bytes[0..len]) catch return c.base.read(off, buf);
            slot.holds = index + 1;
        }
        @memcpy(buf, slot.bytes[in..][0..buf.len]);
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const c: *Cached = @ptrCast(@alignCast(ptr));
        if (buf.len == 0) return;
        // Forgotten before the write, which may fail halfway.
        const last = (off + buf.len - 1) / segment;
        for (c.slots) |*s| if (s.holds != 0 and s.holds - 1 >= off / segment and s.holds - 1 <= last) {
            s.holds = 0;
        };
        return c.base.write(off, buf);
    }

    fn flush(ptr: *anyopaque) Error!void {
        const c: *Cached = @ptrCast(@alignCast(ptr));
        return c.base.flush();
    }
};

/// For a base that takes whole sectors only. What a write covers in part is read first; the
/// base is `size` long, a multiple of `sector`.
pub const Sectors = struct {
    base: Device,

    pub const sector = 512;

    pub fn device(s: *Sectors) Device {
        return .{ .ptr = s, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = s.base.size };
    }

    /// The next stretch: whole sectors that go straight through, or what one buffer holds.
    fn step(at: u64, left: usize) struct { whole: bool, in: usize, n: usize } {
        const in: usize = @intCast(at % sector);
        if (in == 0 and left >= sector) return .{ .whole = true, .in = 0, .n = left - left % sector };
        return .{ .whole = false, .in = in, .n = @min(left, sector - in) };
    }

    fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
        const s: *Sectors = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const x = step(off + pos, buf.len - pos);
            const to = buf[pos..][0..x.n];
            if (x.whole) {
                try s.base.read(off + pos, to);
            } else {
                var one: [sector]u8 = undefined;
                try s.base.read(off + pos - x.in, &one);
                @memcpy(to, one[x.in..][0..x.n]);
            }
            pos += x.n;
        }
    }

    fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
        const s: *Sectors = @ptrCast(@alignCast(ptr));
        var pos: usize = 0;
        while (pos < buf.len) {
            const x = step(off + pos, buf.len - pos);
            const from = buf[pos..][0..x.n];
            if (x.whole) {
                try s.base.write(off + pos, from);
            } else {
                var one: [sector]u8 = undefined;
                try s.base.read(off + pos - x.in, &one);
                @memcpy(one[x.in..][0..x.n], from);
                try s.base.write(off + pos - x.in, &one);
            }
            pos += x.n;
        }
    }

    fn flush(ptr: *anyopaque) Error!void {
        const s: *Sectors = @ptrCast(@alignCast(ptr));
        return s.base.flush();
    }
};
