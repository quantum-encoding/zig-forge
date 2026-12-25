//! The constants of RFC 8878.

pub const magic = 0xFD2FB528;
/// The low four bits are free.
pub const skippable_magic = 0x184D2A50;
pub const dictionary_magic = 0xEC30A437;

pub const block_max = 128 * 1024;
pub const window_min = 1024;
/// RFC 9659: the "zstd" content coding of HTTP goes no further.
pub const http_window_max = 8 * 1024 * 1024;

pub const length_log_max = 9;
pub const offset_log_max = 8;
pub const huffman_bits_max = 11;
pub const literal_codes = 36;
pub const match_codes = 53;
/// The format has no upper limit; offsets of 32 bits are enough for windows of 2 GiB.
pub const offset_codes = 32;

pub const Code = struct { base: u32, extra: u8 };

/// Section 3.1.1.3.2.1.1, the code of a number of literals.
pub const literal_code = blk: {
    const extra = [_]u8{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    var t: [literal_codes]Code = undefined;
    for (t[0..16], 0..) |*c, i| c.* = .{ .base = i, .extra = 0 };
    var base: u32 = 16;
    for (t[16..], extra) |*c, x| {
        // From 64 on the bases are powers of two.
        if (x == 6) base = 64;
        c.* = .{ .base = base, .extra = x };
        base += 1 << x;
    }
    break :blk t;
};

/// The same for the length of a match, which is at least 3.
pub const match_code = blk: {
    const extra = [_]u8{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    var t: [match_codes]Code = undefined;
    for (t[0..32], 0..) |*c, i| c.* = .{ .base = i + 3, .extra = 0 };
    var base: u32 = 35;
    for (t[32..], extra) |*c, x| {
        if (x == 7) base = 131;
        c.* = .{ .base = base, .extra = x };
        base += 1 << x;
    }
    break :blk t;
};

/// Section 3.1.1.3.2.2, where -1 is "less than one".
pub const literal_default = [36]i16{
    4,  3,  2,  2,  2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
    2,  2,  2,  2,  2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
    -1, -1, -1, -1,
};
pub const match_default = [53]i16{
    1,  4,  3,  2,  2,  2, 2, 2, 2, 1, 1, 1, 1, 1, 1,  1,
    1,  1,  1,  1,  1,  1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  1,
    1,  1,  1,  1,  1,  1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
    -1, -1, -1, -1, -1,
};
pub const offset_default = [29]i16{
    1, 1, 1, 1, 1, 1, 2, 2, 2,  1,  1,  1,  1,  1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
};
pub const literal_default_log = 6;
pub const match_default_log = 6;
pub const offset_default_log = 5;

pub const repeat_default = [3]u32{ 1, 4, 8 };

test "the tables are those of the RFC, as std has copied them" {
    const std = @import("std");
    const other = std.compress.zstd;
    for (literal_code, other.literals_length_code_table) |a, b| {
        try std.testing.expectEqual(b[0], a.base);
        try std.testing.expectEqual(b[1], a.extra);
    }
    for (match_code, other.match_length_code_table) |a, b| {
        try std.testing.expectEqual(b[0], a.base);
        try std.testing.expectEqual(b[1], a.extra);
    }
    try std.testing.expectEqualSlices(i16, &other.literals_length_default_distribution, &literal_default);
    try std.testing.expectEqualSlices(i16, &other.match_lengths_default_distribution, &match_default);
    try std.testing.expectEqualSlices(i16, &other.offset_codes_default_distribution, &offset_default);
}
