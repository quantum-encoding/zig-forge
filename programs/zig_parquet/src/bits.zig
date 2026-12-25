//! Integers packed with a fixed number of bits each, the lowest bits first.

const std = @import("std");
const assert = std.debug.assert;

/// The bytes that `count` values take.
pub fn size(count: usize, width: u7) usize {
    return @intCast((@as(u128, count) * width + 7) / 8);
}

/// Values `first..first + out.len` of `in`, which has to hold them.
pub fn unpack(comptime T: type, out: []T, in: []const u8, first: usize, width: u7) void {
    assert(width <= @bitSizeOf(T));
    assert(size(first + out.len, width) <= in.len);
    if (width == 0) return @memset(out, 0);
    switch (width) {
        inline 1...@bitSizeOf(T) => |w| run(T, w, out, in, first),
        else => unreachable,
    }
}

fn run(comptime T: type, comptime width: u7, out: []T, in: []const u8, first: usize) void {
    var i: usize = 0;
    var bit = first * width;
    // Up to a value that begins with a byte: from there eight take `width` bytes.
    while (i < out.len and bit % 8 != 0) : (i += 1) {
        out[i] = one(T, width, in, bit);
        bit += width;
    }
    var at = bit / 8;
    const reach = comptime reach: {
        var most: usize = 0;
        for (0..8) |k| most = @max(most, k * width / 8 + if (width + k * width % 8 > 64) 9 else 8);
        break :reach most;
    };
    while (out.len - i >= 8 and in.len - at >= reach) {
        const b = in[at..][0..reach];
        inline for (0..8) |k| {
            const start = comptime k * width / 8;
            const shift = comptime k * width % 8;
            var v = std.mem.readInt(u64, b[start..][0..8], .little) >> shift;
            if (comptime width + shift > 64) v |= @as(u64, b[start + 8]) << (64 - shift);
            out[i + k] = @truncate(v & mask(width));
        }
        i += 8;
        at += width;
    }
    bit = at * 8;
    while (i < out.len) : (i += 1) {
        out[i] = one(T, width, in, bit);
        bit += width;
    }
}

fn mask(width: u7) u64 {
    return if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
}

fn one(comptime T: type, width: u7, in: []const u8, bit: usize) T {
    const from = bit / 8;
    const end = (bit + width + 7) / 8;
    var v: u128 = 0;
    for (in[from..end], 0..) |c, k| v |= @as(u128, c) << @intCast(8 * k);
    return @truncate(@as(u64, @truncate(v >> @intCast(bit % 8))) & mask(width));
}

/// The deprecated order: values follow each other from the highest bit to the lowest.
pub fn unpackHighFirst(out: []u8, in: []const u8, first: usize, width: u4) void {
    assert(width <= 8 and size(first + out.len, width) <= in.len);
    var bit = first * width;
    for (out) |*o| {
        var v: u8 = 0;
        for (0..width) |_| {
            v = v << 1 | (in[bit / 8] >> @intCast(7 - bit % 8) & 1);
            bit += 1;
        }
        o.* = v;
    }
}

test "the examples of Encodings.md" {
    // The numbers 0 to 7 with three bits, in both orders.
    const want = [8]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var out: [8]u8 = undefined;
    unpack(u8, &out, &.{ 0b10001000, 0b11000110, 0b11111010 }, 0, 3);
    try std.testing.expectEqualSlices(u8, &want, &out);
    unpackHighFirst(&out, &.{ 0b00000101, 0b00111001, 0b01110111 }, 0, 3);
    try std.testing.expectEqualSlices(u8, &want, &out);
}

test "every width, start and count, against bits read singly" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    inline for (.{ u8, u16, u32, u64 }) |T| {
        for (0..@bitSizeOf(T) + 1) |width| for (0..60) |_| {
            var in: [600]u8 = undefined;
            r.bytes(&in);
            var out: [40]T = undefined;
            const n = r.uintLessThan(usize, 41);
            const first = r.uintLessThan(usize, 20);
            unpack(T, out[0..n], in[0..size(first + n, @intCast(width))], first, @intCast(width));
            for (out[0..n], first..) |v, k| {
                var want: u64 = 0;
                for (0..width) |j| {
                    const bit = k * width + j;
                    want |= @as(u64, in[bit / 8] >> @intCast(bit % 8) & 1) << @intCast(j);
                }
                try std.testing.expectEqual(want, v);
            }
        };
    }
}
