//! Big-endian reads that cannot leave their slice.
//!
//! Every font table is read through `Data`. A read past the end gives 0, an offset of 0 or past
//! the end gives the empty table, and a count is clamped to what fits, so a damaged font turns
//! into "no such rule" at the damaged spot and never into a fault. Nothing is aligned or cast.
const std = @import("std");

pub const Data = struct {
    b: []const u8,

    pub const empty: Data = .{ .b = "" };

    pub fn u8At(d: Data, off: usize) u8 {
        return if (off < d.b.len) d.b[off] else 0;
    }

    pub fn u16At(d: Data, off: usize) u16 {
        if (off >= d.b.len or d.b.len - off < 2) return 0;
        return std.mem.readInt(u16, d.b[off..][0..2], .big);
    }

    pub fn i16At(d: Data, off: usize) i16 {
        return @bitCast(d.u16At(off));
    }

    pub fn u24At(d: Data, off: usize) u24 {
        if (off >= d.b.len or d.b.len - off < 3) return 0;
        return std.mem.readInt(u24, d.b[off..][0..3], .big);
    }

    pub fn u32At(d: Data, off: usize) u32 {
        if (off >= d.b.len or d.b.len - off < 4) return 0;
        return std.mem.readInt(u32, d.b[off..][0..4], .big);
    }

    /// Everything from `off` on.
    pub fn from(d: Data, off: usize) Data {
        return .{ .b = d.b[@min(off, d.b.len)..] };
    }

    pub fn sub(d: Data, off: usize, len: usize) Data {
        const t = d.from(off);
        return .{ .b = t.b[0..@min(len, t.b.len)] };
    }

    /// The table an Offset16 at `field` points to, relative to this one. 0 is "none".
    pub fn at16(d: Data, field: usize) Data {
        const o = d.u16At(field);
        return if (o == 0) empty else d.from(o);
    }

    /// The same for an Offset32.
    pub fn at32(d: Data, field: usize) Data {
        const o = d.u32At(field);
        return if (o == 0) empty else d.from(o);
    }

    /// `count` as declared, or as many `size`-byte records as fit from `off`.
    pub fn clamp(d: Data, off: usize, count: usize, size: usize) usize {
        if (off >= d.b.len) return 0;
        return @min(count, (d.b.len - off) / size);
    }

    pub fn isEmpty(d: Data) bool {
        return d.b.len == 0;
    }
};

pub const Tag = u32;

pub fn tag(comptime s: *const [4]u8) Tag {
    return comptime std.mem.readInt(u32, s, .big);
}

test "reads past the end are zero, offsets past the end are empty" {
    const d: Data = .{ .b = &.{ 0x12, 0x34, 0x56 } };
    try std.testing.expectEqual(0x1234, d.u16At(0));
    try std.testing.expectEqual(0, d.u16At(2));
    try std.testing.expectEqual(0, d.u32At(0));
    try std.testing.expectEqual(0x123456, d.u24At(0));
    try std.testing.expectEqual(0, d.u8At(std.math.maxInt(usize)));
    try std.testing.expect(d.from(4).isEmpty());
    try std.testing.expect(d.at16(0).isEmpty());
    try std.testing.expectEqual(1, d.clamp(1, 9, 2));
}
