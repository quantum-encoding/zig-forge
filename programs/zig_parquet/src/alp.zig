//! ALP, adaptive lossless floating point (AlpEncoding.md): decimals as packed integers,
//! and the values that are none as exceptions.

const std = @import("std");
const bits = @import("bits.zig");

pub const Error = error{InvalidEncoding};

/// The powers of ten that a decoder has to multiply with, one after the other.
fn Powers(comptime F: type) type {
    return struct {
        const most = if (F == f32) 10 else 18;
        const up: [most + 1]F = .{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10 } ++
            (if (F == f32) .{} else .{ 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18 });
        const down: [most + 1]F = .{ 1e0, 1e-1, 1e-2, 1e-3, 1e-4, 1e-5, 1e-6, 1e-7, 1e-8, 1e-9, 1e-10 } ++
            (if (F == f32) .{} else .{ 1e-11, 1e-12, 1e-13, 1e-14, 1e-15, 1e-16, 1e-17, 1e-18 });
    };
}

pub fn Alp(comptime F: type) type {
    const U = if (F == f32) u32 else u64;
    const I = if (F == f32) i32 else i64;
    const head = 7;
    return struct {
        /// From the offsets on.
        in: []const u8,
        log: u4,
        left: usize,
        /// The next vector, and how much was given out of the one in `values`.
        next: usize = 0,
        values: []F,
        len: usize = 0,
        used: usize = 0,

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator, in: []const u8) (Error || error{OutOfMemory})!Self {
            if (in.len < head) return error.InvalidEncoding;
            const n = std.mem.readInt(u32, in[3..7], .little);
            if (in[0] != 0 or in[1] != 0 or in[2] < 3 or in[2] > 15 or n > std.math.maxInt(i32)) return error.InvalidEncoding;
            const log: u4 = @intCast(in[2]);
            const size = @as(usize, 1) << log;
            const vectors = (@as(usize, n) + size - 1) >> log;
            if (vectors > (in.len - head) / 4) return error.InvalidEncoding;
            return .{ .in = in[head..], .log = log, .left = n, .values = try gpa.alloc(F, @min(n, size)) };
        }

        pub fn deinit(a: *Self, gpa: std.mem.Allocator) void {
            gpa.free(a.values);
            a.* = undefined;
        }

        /// Fill all of `out`.
        pub fn read(a: *Self, out: []F) Error!void {
            var i: usize = 0;
            while (i < out.len) {
                if (a.used == a.len) try a.vector();
                const n = @min(out.len - i, a.len - a.used);
                @memcpy(out[i..][0..n], a.values[a.used..][0..n]);
                a.used += n;
                i += n;
            }
        }

        fn vector(a: *Self) Error!void {
            if (a.left == 0) return error.InvalidEncoding;
            const count = @min(a.left, @as(usize, 1) << a.log);
            const from = std.mem.readInt(u32, a.in[4 * a.next ..][0..4], .little);
            if (from > a.in.len) return error.InvalidEncoding;
            const b = a.in[from..];
            const fixed = 4 + @sizeOf(F) + 1;
            if (b.len < fixed) return error.InvalidEncoding;
            const powers = Powers(F);
            const exponent = b[0];
            const factor = b[1];
            if (exponent > powers.most or factor > exponent) return error.InvalidEncoding;
            const exceptions: usize = std.mem.readInt(u16, b[2..4], .little);
            const base = std.mem.readInt(U, b[4..][0..@sizeOf(F)], .little);
            const width = b[fixed - 1];
            if (width > @bitSizeOf(F)) return error.InvalidEncoding;
            const size = bits.size(count, @intCast(width));
            if (b.len - fixed < size + exceptions * (2 + @sizeOf(F))) return error.InvalidEncoding;

            const values = a.values[0..count];
            const whole: []U = @ptrCast(values);
            bits.unpack(U, whole, b[fixed..][0..size], 0, @intCast(width));
            const up = powers.up[factor];
            const down = powers.down[exponent];
            for (whole, values) |w, *v| {
                const x: F = @floatFromInt(@as(I, @bitCast(w +% base)));
                v.* = x * up * down;
            }
            const positions = b[fixed + size ..][0 .. 2 * exceptions];
            const originals = b[fixed + size + 2 * exceptions ..][0 .. @sizeOf(F) * exceptions];
            for (0..exceptions) |k| {
                const at = std.mem.readInt(u16, positions[2 * k ..][0..2], .little);
                if (at >= count) return error.InvalidEncoding;
                values[at] = @bitCast(std.mem.readInt(U, originals[@sizeOf(F) * k ..][0..@sizeOf(F)], .little));
            }
            a.left -= count;
            a.next += 1;
            a.len = count;
            a.used = 0;
        }
    };
}

test "the worked example of AlpEncoding.md" {
    // 1500, NaN, 2500 and 333.5 with e = 4, f = 3: 11665, 11665, 21665 and 0 above 3335.
    const packed_: u64 = 11665 | 11665 << 15 | 21665 << 30;
    const nan: f64 = @bitCast(@as(u64, 0x7ff8000000000123));
    const in = [_]u8{ 0, 0, 10, 4, 0, 0, 0 } ++ .{ 4, 0, 0, 0 } ++ .{ 4, 3, 1, 0 } ++ .{ 0x07, 0x0d, 0, 0, 0, 0, 0, 0, 15 } ++
        std.mem.toBytes(packed_) ++ .{ 1, 0 } ++ std.mem.toBytes(nan);
    try std.testing.expectEqual(7 + 4 + 31, in.len);
    var a: Alp(f64) = try .init(std.testing.allocator, &in);
    defer a.deinit(std.testing.allocator);
    var out: [4]f64 = undefined;
    try a.read(out[0..3]);
    try a.read(out[3..]);
    for ([_]f64{ 1500, nan, 2500, 333.5 }, out) |w, g| try std.testing.expectEqual(@as(u64, @bitCast(w)), @as(u64, @bitCast(g)));
    try std.testing.expectError(error.InvalidEncoding, a.read(out[0..1]));
}

test "vectors that are none" {
    const gpa = std.testing.allocator;
    // One value, 1.5, as 15 with e = 1 and f = 0, and then as an exception.
    const good = [_]u8{ 0, 0, 3, 1, 0, 0, 0 } ++ .{ 4, 0, 0, 0 } ++ .{ 1, 0, 1, 0 } ++ .{ 15, 0, 0, 0, 1 } ++ .{0} ++ .{ 0, 0 } ++ .{ 0, 0, 0x20, 0x40 };
    var out: [2]f32 = undefined;
    {
        var a: Alp(f32) = try .init(gpa, &good);
        defer a.deinit(gpa);
        try a.read(out[0..1]);
        try std.testing.expectEqual(2.5, out[0]);
        try std.testing.expectError(error.InvalidEncoding, a.read(out[0..1]));
    }
    // Where a byte is changed, and to what: the modes, the size of the vectors, the number of
    // values, the offset, exponent, factor, exceptions, width and position.
    const heads = [_][2]u8{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 2 }, .{ 2, 16 }, .{ 6, 0x80 }, .{ 4, 1 } };
    const bodies = [_][2]u8{ .{ 7, 200 }, .{ 7, 20 }, .{ 11, 11 }, .{ 12, 2 }, .{ 13, 2 }, .{ 19, 33 }, .{ 20 + 1, 1 } };
    for (heads) |c| {
        var b = good;
        b[c[0]] = c[1];
        try std.testing.expectError(error.InvalidEncoding, Alp(f32).init(gpa, &b));
    }
    for (bodies) |c| {
        var b = good;
        b[c[0]] = c[1];
        var a: Alp(f32) = try .init(gpa, &b);
        defer a.deinit(gpa);
        try std.testing.expectError(error.InvalidEncoding, a.read(out[0..1]));
    }
    try std.testing.expectError(error.InvalidEncoding, Alp(f32).init(gpa, good[0..6]));

    // A width of 33 bits with enough bytes behind it, and no values but a vector.
    var wide = good ++ @as([8]u8, @splat(0));
    wide[19] = 33;
    var a: Alp(f32) = try .init(gpa, &wide);
    defer a.deinit(gpa);
    try std.testing.expectError(error.InvalidEncoding, a.read(out[0..1]));
    var empty: Alp(f32) = try .init(gpa, &([_]u8{ 0, 0, 3 } ++ @as([40]u8, @splat(0))));
    defer empty.deinit(gpa);
    try empty.read(out[0..0]);
    try std.testing.expectError(error.InvalidEncoding, empty.read(out[0..1]));
}
