//! Decoding of the raw Snappy format (google/snappy, format_description.txt).

const std = @import("std");
const copy = @import("copy.zig");

pub const Error = error{Corrupt};

/// The length that the data says it has when decoded, and where the elements begin.
fn preamble(in: []const u8) Error!struct { len: u32, at: usize } {
    var v: u64 = 0;
    for (0..5) |i| {
        if (i == in.len) return error.Corrupt;
        v |= @as(u64, in[i] & 0x7f) << @intCast(7 * i);
        if (in[i] < 0x80) return .{ .len = std.math.cast(u32, v) orelse return error.Corrupt, .at = i + 1 };
    }
    return error.Corrupt;
}

/// The most that `n` bytes can become: an element of three bytes gives 64 bytes.
pub fn most(n: usize) usize {
    return n *| 22;
}

/// Decode all of `in` to exactly `out`.
pub fn decode(in: []const u8, out: []u8) Error!void {
    const head = try preamble(in);
    if (head.len != out.len) return error.Corrupt;
    var i = head.at;
    var at: usize = 0;
    while (i < in.len) {
        const tag = in[i];
        i += 1;
        if (tag & 3 == 0) {
            var n: usize = tag >> 2;
            if (n >= 60) {
                const bytes = n - 59;
                if (in.len - i < bytes) return error.Corrupt;
                n = std.mem.readVarInt(u32, in[i..][0..bytes], .little);
                i += bytes;
            }
            n += 1;
            if (n > in.len - i or n > out.len - at) return error.Corrupt;
            copy.literal(out, at, in, i, n);
            i += n;
            at += n;
            continue;
        }
        var n: usize = (tag >> 2) + 1;
        var offset: usize = undefined;
        switch (@as(u2, @truncate(tag))) {
            0 => unreachable,
            1 => {
                if (i == in.len) return error.Corrupt;
                n = (tag >> 2 & 7) + 4;
                offset = @as(usize, tag >> 5) << 8 | in[i];
                i += 1;
            },
            2 => {
                if (in.len - i < 2) return error.Corrupt;
                offset = std.mem.readInt(u16, in[i..][0..2], .little);
                i += 2;
            },
            3 => {
                if (in.len - i < 4) return error.Corrupt;
                offset = std.mem.readInt(u32, in[i..][0..4], .little);
                i += 4;
            },
        }
        if (offset == 0 or offset > at or n > out.len - at) return error.Corrupt;
        copy.match(out, at, offset, n);
        at += n;
    }
    if (at != out.len) return error.Corrupt;
}

test "elements of the format description" {
    // "xababab" is its own example: the literal "xab" and a copy, offset 2, length 4.
    var out: [7]u8 = undefined;
    try decode(&.{ 7, 2 << 2, 'x', 'a', 'b', 0b000_000_01, 2 }, &out);
    try std.testing.expectEqualStrings("xababab", &out);
    try decode(&.{ 7, 2 << 2, 'x', 'a', 'b', 3 << 2 | 2, 2, 0 }, &out);
    try std.testing.expectEqualStrings("xababab", &out);
    try decode(&.{ 7, 2 << 2, 'x', 'a', 'b', 3 << 2 | 3, 2, 0, 0, 0 }, &out);
    try std.testing.expectEqualStrings("xababab", &out);

    // "an uncompressed length of 2097150 (0x1FFFFE) would be stored as 0xFE 0xFF 0x7F"
    try std.testing.expectEqual(2097150, (try preamble(&.{ 0xfe, 0xff, 0x7f })).len);

    // Offsets of zero and offsets before the beginning are not allowed.
    try std.testing.expectError(error.Corrupt, decode(&.{ 7, 2 << 2, 'x', 'a', 'b', 1, 0 }, &out));
    try std.testing.expectError(error.Corrupt, decode(&.{ 7, 2 << 2, 'x', 'a', 'b', 1, 4 }, &out));
    // The elements give the seven bytes, but not the length before them.
    try std.testing.expectError(error.Corrupt, decode(&.{ 6, 2 << 2, 'x', 'a', 'b', 1, 2 }, &out));
    // Literals whose length, less one, has one to four bytes.
    var long: [300]u8 = undefined;
    for (1..5) |bytes| {
        const n: usize = if (bytes == 1) 200 else 300;
        var in: [310]u8 = undefined;
        in[0..2].* = .{ @truncate(n | 0x80), @intCast(n >> 7) };
        in[2] = @intCast((59 + bytes) << 2);
        std.mem.writeInt(u32, in[3..7], @intCast(n - 1), .little);
        for (in[3 + bytes ..][0..n], 0..) |*b, i| b.* = @truncate(i * 7);
        try decode(in[0 .. 3 + bytes + n], long[0..n]);
        try std.testing.expectEqualSlices(u8, in[3 + bytes ..][0..n], long[0..n]);
    }
}
