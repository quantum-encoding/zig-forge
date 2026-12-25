//! The hybrid of run length encoding and bit packing: levels, dictionary indices and
//! booleans. Each call goes on where the one before ended.

const std = @import("std");
const bits = @import("bits.zig");

pub const Error = error{InvalidEncoding};

pub const Hybrid = struct {
    in: []const u8,
    /// At most 32.
    width: u7,
    at: usize = 0,
    /// Values left in the current run.
    left: usize = 0,
    run: union(enum) { repeated: u32, packed_: struct { bytes: []const u8, next: usize } } = .{ .repeated = 0 },

    pub fn init(in: []const u8, width: u8) Error!Hybrid {
        if (width > 32) return error.InvalidEncoding;
        return .{ .in = in, .width = @intCast(width) };
    }

    /// Fill all of `out`. A value that `T` cannot hold is an error.
    pub fn read(h: *Hybrid, comptime T: type, out: []T) Error!void {
        var i: usize = 0;
        while (i < out.len) {
            if (h.left == 0) try h.begin();
            const n = @min(h.left, out.len - i);
            switch (h.run) {
                .repeated => |v| @memset(out[i..][0..n], std.math.cast(T, v) orelse return error.InvalidEncoding),
                .packed_ => |*p| {
                    if (h.width > @bitSizeOf(T)) return error.InvalidEncoding;
                    bits.unpack(T, out[i..][0..n], p.bytes, p.next, h.width);
                    p.next += n;
                },
            }
            h.left -= n;
            i += n;
        }
    }

    fn begin(h: *Hybrid) Error!void {
        var head: u64 = 0;
        for (0..5) |k| {
            if (h.at == h.in.len) return error.InvalidEncoding;
            const c = h.in[h.at];
            h.at += 1;
            head |= @as(u64, c & 0x7f) << @intCast(7 * k);
            if (c < 0x80) break;
        } else return error.InvalidEncoding;
        // Runs have a length of 1 to 2^31 - 1, and a packed one comes in groups of eight.
        const length = if (head & 1 == 1) (head >> 1) * 8 else head >> 1;
        if (length == 0 or length > std.math.maxInt(i32)) return error.InvalidEncoding;
        const n: usize = @intCast(head >> 1);
        const rest = h.in[h.at..];
        if (head & 1 == 1) {
            if (h.width == 0) {
                h.run = .{ .repeated = 0 };
                h.left = n * 8;
                return;
            }
            // Some writers leave out the end of the last group, which no value needs.
            const size = @min(rest.len, n * h.width);
            h.left = @min(n * 8, size * 8 / h.width);
            h.run = .{ .packed_ = .{ .bytes = rest[0..size], .next = 0 } };
            h.at += size;
        } else {
            const size = (h.width + 7) / 8;
            if (rest.len < size) return error.InvalidEncoding;
            const v = std.mem.readVarInt(u32, rest[0..size], .little);
            if (h.width < 32 and v >> @intCast(h.width) != 0) return error.InvalidEncoding;
            h.run = .{ .repeated = v };
            h.left = n;
            h.at += size;
        }
    }
};

test "runs of both kinds, in pieces" {
    // Eight values of three bits from Encodings.md, then 300 times 5.
    const in = [_]u8{ 1 << 1 | 1, 0b10001000, 0b11000110, 0b11111010, 0xd8, 0x04, 5 };
    for (1..20) |piece| {
        var h: Hybrid = try .init(&in, 3);
        var out: [308]u8 = undefined;
        var i: usize = 0;
        while (i < out.len) : (i += @min(piece, out.len - i)) try h.read(u8, out[i..@min(i + piece, out.len)]);
        for (out, 0..) |v, k| try std.testing.expectEqual(if (k < 8) k else 5, v);
        try std.testing.expectError(error.InvalidEncoding, h.read(u8, out[0..1]));
    }
}

test "what is no run" {
    var out: [16]u8 = undefined;
    try std.testing.expectError(error.InvalidEncoding, Hybrid.init(&.{}, 33));
    const all = [_]struct { u8, []const u8 }{
        // Lengths of 0 of both kinds, and one of 2^31.
        .{ 1, &.{ 0, 1 } },
        .{ 1, &.{ 1, 1 } },
        .{ 1, &.{ 0x80, 0x80, 0x80, 0x80, 0x10, 1 } },
        .{ 1, &.{ 0x81, 0x80, 0x80, 0x80, 0x02, 1 } },
        // A length that does not end, one without a value, a group without a byte.
        .{ 1, &.{0x80} },
        .{ 1, &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 1 } },
        .{ 1, &.{8} },
        .{ 1, &.{3} },
        // Values of more bits than there should be, or than there is room for.
        .{ 1, &.{ 32, 2 } },
        .{ 9, &.{ 32, 0, 1 } },
        .{ 9, &.{ 3, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
    };
    for (all) |x| {
        var h: Hybrid = try .init(x[1], x[0]);
        try std.testing.expectError(error.InvalidEncoding, h.read(u8, out[0..1]));
    }
    // 2^31 - 1 is a length.
    var h: Hybrid = try .init(&.{ 0xfe, 0xff, 0xff, 0xff, 0x0f, 1 }, 1);
    try h.read(u8, &out);
    // The last group may be cut off behind the values that are needed.
    h = try .init(&.{ 5, 0xff }, 1);
    try h.read(u8, out[0..8]);
    try std.testing.expectError(error.InvalidEncoding, h.read(u8, out[0..1]));
}
