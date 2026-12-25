//! A bounded reader over bytes that nobody vouches for. Little-endian, as are both
//! architectures this library knows.

const std = @import("std");

pub const Error = error{
    /// The data ends before what it announces.
    Truncated,
    /// The data contradicts itself or its format.
    Malformed,
};

pub const Cursor = struct {
    b: []const u8,
    at: usize = 0,

    /// Starts at an offset that comes from the data itself.
    pub fn from(b: []const u8, start: u64) Error!Cursor {
        if (start > b.len) return error.Truncated;
        return .{ .b = b, .at = @intCast(start) };
    }

    pub fn left(c: *const Cursor) usize {
        return c.b.len - c.at;
    }

    pub fn take(c: *Cursor, n: u64) Error![]const u8 {
        if (n > c.left()) return error.Truncated;
        const s = c.b[c.at..][0..@intCast(n)];
        c.at += s.len;
        return s;
    }

    pub fn skip(c: *Cursor, n: u64) Error!void {
        _ = try c.take(n);
    }

    pub fn int(c: *Cursor, comptime T: type) Error!T {
        const n = @divExact(@bitSizeOf(T), 8);
        const s = try c.take(n);
        return std.mem.readInt(T, s[0..n], .little);
    }

    /// An integer of 1 to 8 bytes.
    pub fn sized(c: *Cursor, n: u8) Error!u64 {
        if (n > 8) return error.Malformed;
        var v: u64 = 0;
        for (try c.take(n), 0..) |x, i| v |= @as(u64, x) << @intCast(8 * i);
        return v;
    }

    /// An offset in 32-bit or 64-bit DWARF.
    pub fn offset(c: *Cursor, wide: bool) Error!u64 {
        return if (wide) try c.int(u64) else try c.int(u32);
    }

    /// Up to the NUL, which is taken as well.
    pub fn string(c: *Cursor) Error![]const u8 {
        const rest = c.b[c.at..];
        const n = std.mem.findScalar(u8, rest, 0) orelse return error.Truncated;
        c.at += n + 1;
        return rest[0..n];
    }

    /// Padding with zero bits is legal at any length; bits beyond 64 are not.
    pub fn uleb(c: *Cursor) Error!u64 {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const x = try c.int(u8);
            const bits: u64 = x & 0x7f;
            if (shift < 64) {
                const s: u6 = @intCast(shift);
                if ((bits << s) >> s != bits) return error.Malformed;
                v |= bits << s;
                shift += 7;
            } else if (bits != 0) return error.Malformed;
            if (x & 0x80 == 0) return v;
        }
    }

    pub fn sleb(c: *Cursor) Error!i64 {
        var v: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const x = try c.int(u8);
            const bits: u64 = x & 0x7f;
            if (shift < 63) {
                v |= bits << @intCast(shift);
            } else {
                // Only the sign is left to say.
                if (bits != 0 and bits != 0x7f) return error.Malformed;
                if (shift == 63) v |= bits << 63 else if ((bits != 0) != (v >> 63 != 0)) return error.Malformed;
            }
            if (shift < 70) shift += 7;
            if (x & 0x80 == 0) {
                if (shift < 64 and x & 0x40 != 0) v |= @as(u64, std.math.maxInt(u64)) << @intCast(shift);
                return @bitCast(v);
            }
        }
    }
};

/// The text at an offset of a string table; null when it does not end inside it.
pub fn stringAt(table: []const u8, offset: u64) ?[]const u8 {
    if (offset >= table.len) return null;
    const rest = table[@intCast(offset)..];
    return rest[0 .. std.mem.findScalar(u8, rest, 0) orelse return null];
}

test "LEB128, DWARF 5 section 7.6, tables 7.7 and 7.8" {
    const U = struct { []const u8, u64 };
    for ([_]U{ .{ "\x02", 2 }, .{ "\x7f", 127 }, .{ "\x80\x01", 128 }, .{ "\x81\x01", 129 }, .{ "\xb9\x64", 12857 } }) |t| {
        var c: Cursor = .{ .b = t[0] };
        try std.testing.expectEqual(t[1], try c.uleb());
        try std.testing.expectEqual(0, c.left());
    }
    const S = struct { []const u8, i64 };
    for ([_]S{ .{ "\x02", 2 }, .{ "\x7e", -2 }, .{ "\xff\x00", 127 }, .{ "\x81\x7f", -127 }, .{ "\x80\x01", 128 }, .{ "\x80\x7f", -128 }, .{ "\x81\x01", 129 }, .{ "\xff\x7e", -129 } }) |t| {
        var c: Cursor = .{ .b = t[0] };
        try std.testing.expectEqual(t[1], try c.sleb());
        try std.testing.expectEqual(0, c.left());
    }
}

test "LEB128 at the edge of 64 bits, padded, and beyond" {
    const ff9 = "\xff\xff\xff\xff\xff\xff\xff\xff\xff";
    var c: Cursor = .{ .b = ff9 ++ "\x01" };
    try std.testing.expectEqual(std.math.maxInt(u64), try c.uleb());
    c = .{ .b = ff9 ++ "\x03" };
    try std.testing.expectError(error.Malformed, c.uleb());
    c = .{ .b = "\x85\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x00" };
    try std.testing.expectEqual(5, try c.uleb());
    c = .{ .b = "\x80\x80" };
    try std.testing.expectError(error.Truncated, c.uleb());
    c = .{ .b = "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x7f" };
    try std.testing.expectEqual(std.math.minInt(i64), try c.sleb());
    c = .{ .b = ff9 ++ "\x00" };
    try std.testing.expectEqual(std.math.maxInt(i64), try c.sleb());
    c = .{ .b = "\xfe\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x7f" };
    try std.testing.expectEqual(-2, try c.sleb());
    c = .{ .b = ff9 ++ "\x01" };
    try std.testing.expectError(error.Malformed, c.sleb());
}
