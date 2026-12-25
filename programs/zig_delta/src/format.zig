//! The patch format; FORMAT.md describes it in full. Everything that is read here may
//! have been made by an attacker.

const std = @import("std");

pub const magic = "zdelta\x00\x01";
pub const header_len = 92;
/// Of one segment without its head, which the applier has to hold.
pub const segment_max = 1 << 20;
pub const pieces_max = 1 << 16;
pub const segment_head_len = 16;
/// The largest window of the compressed body.
pub const window_log_max = 23;
/// Offsets have to fit a signed number with room for one addition.
pub const size_max = 1 << 62;

pub const Hash = [32]u8;
pub const Sha256 = std.crypto.hash.sha2.Sha256;

pub fn hashOf(b: []const u8) Hash {
    var h: Hash = undefined;
    Sha256.hash(b, &h, .{});
    return h;
}

pub const Header = struct {
    source_size: u64,
    source_hash: Hash,
    result_size: u64,
    result_hash: Hash,

    pub fn write(h: *const Header) [header_len]u8 {
        var b: [header_len]u8 = undefined;
        b[0..8].* = magic.*;
        std.mem.writeInt(u64, b[8..16], h.source_size, .little);
        b[16..48].* = h.source_hash;
        std.mem.writeInt(u64, b[48..56], h.result_size, .little);
        b[56..88].* = h.result_hash;
        b[88..92].* = hashOf(b[0..88])[0..4].*;
        return b;
    }

    pub fn read(b: *const [header_len]u8) error{ NotPatch, Corrupt }!Header {
        if (!std.mem.eql(u8, b[0..8], magic)) return error.NotPatch;
        if (!std.mem.eql(u8, b[88..92], hashOf(b[0..88])[0..4])) return error.Corrupt;
        const h: Header = .{
            .source_size = std.mem.readInt(u64, b[8..16], .little),
            .source_hash = b[16..48].*,
            .result_size = std.mem.readInt(u64, b[48..56], .little),
            .result_hash = b[56..88].*,
        };
        if (h.source_size > size_max or h.result_size > size_max) return error.Corrupt;
        return h;
    }
};

pub const Segment = struct {
    pieces: u32,
    controls: u32,
    extra: u32,
    differences: u32,

    pub fn len(s: Segment) usize {
        return @as(usize, s.controls) + s.extra + s.differences;
    }

    pub fn write(s: Segment) [segment_head_len]u8 {
        var b: [segment_head_len]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], s.pieces, .little);
        std.mem.writeInt(u32, b[4..8], s.controls, .little);
        std.mem.writeInt(u32, b[8..12], s.extra, .little);
        std.mem.writeInt(u32, b[12..16], s.differences, .little);
        return b;
    }

    pub fn read(b: *const [segment_head_len]u8) error{Corrupt}!Segment {
        const s: Segment = .{
            .pieces = std.mem.readInt(u32, b[0..4], .little),
            .controls = std.mem.readInt(u32, b[4..8], .little),
            .extra = std.mem.readInt(u32, b[8..12], .little),
            .differences = std.mem.readInt(u32, b[12..16], .little),
        };
        if (s.pieces == 0 or s.pieces > pieces_max) return error.Corrupt;
        if (@as(u64, s.controls) + s.extra + s.differences > segment_max) return error.Corrupt;
        return s;
    }
};

/// Numbers take seven bits per byte, the lowest first; all but the last byte have the
/// highest bit set. There is one way to write each.
pub const number_max = 10;

pub fn putNumber(b: *[number_max]u8, value: u64) []u8 {
    var v = value;
    var n: usize = 0;
    while (v >= 128) : (v >>= 7) {
        b[n] = @as(u8, @truncate(v)) | 128;
        n += 1;
    }
    b[n] = @intCast(v);
    return b[0 .. n + 1];
}

/// Reads one column of the controls.
pub const Numbers = struct {
    b: []const u8,
    at: usize = 0,

    pub fn next(r: *Numbers) error{Corrupt}!u64 {
        var v: u64 = 0;
        for (0..number_max) |i| {
            if (r.at == r.b.len) return error.Corrupt;
            const c = r.b[r.at];
            r.at += 1;
            if (i == number_max - 1 and c > 1) return error.Corrupt;
            v |= @as(u64, c & 127) << @intCast(7 * i);
            if (c < 128) {
                if (c == 0 and i > 0) return error.Corrupt;
                return v;
            }
        }
        return error.Corrupt;
    }
};

/// Signed numbers alternate: 0, -1, 1, -2, ...
pub fn fold(v: i64) u64 {
    return @bitCast((v << 1) ^ (v >> 63));
}

pub fn unfold(v: u64) i64 {
    return @bitCast((v >> 1) ^ (0 -% (v & 1)));
}

test "numbers" {
    var b: [number_max]u8 = undefined;
    for ([_]u64{ 0, 1, 127, 128, 16383, 16384, 1 << 62, std.math.maxInt(u64) }) |v| {
        const s = putNumber(&b, v);
        var r: Numbers = .{ .b = s };
        try std.testing.expectEqual(v, try r.next());
        try std.testing.expectEqual(s.len, r.at);
        var short: Numbers = .{ .b = s[0 .. s.len - 1] };
        try std.testing.expectError(error.Corrupt, short.next());
    }
    // The examples of LEB128 in DWARF 5, section 7.6, figure 25.
    try std.testing.expectEqualSlices(u8, &.{2}, putNumber(&b, 2));
    try std.testing.expectEqualSlices(u8, &.{127}, putNumber(&b, 127));
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 1 }, putNumber(&b, 128));
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 1 }, putNumber(&b, 129));
    try std.testing.expectEqualSlices(u8, &.{ 0xb9, 0x64 }, putNumber(&b, 12857));
    for ([_][]const u8{ "\x80\x00", "\xff\xff\xff\xff\xff\xff\xff\xff\xff\x02", "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01" }) |bad| {
        var r: Numbers = .{ .b = bad };
        try std.testing.expectError(error.Corrupt, r.next());
    }
    for ([_]i64{ 0, -1, 1, -2 }, 0..) |v, i| try std.testing.expectEqual(i, fold(v));
    for ([_]i64{ 0, 5, -5, std.math.maxInt(i64), std.math.minInt(i64) }) |v| try std.testing.expectEqual(v, unfold(fold(v)));
}

test "a header and its limits" {
    const t = std.testing;
    const fine: Header = .{ .source_size = size_max, .source_hash = hashOf("a"), .result_size = size_max, .result_hash = hashOf("b") };
    try t.expectEqual(fine, try Header.read(&fine.write()));
    var h = fine;
    h.source_size += 1;
    try t.expectError(error.Corrupt, Header.read(&h.write()));
    h = fine;
    h.result_size += 1;
    try t.expectError(error.Corrupt, Header.read(&h.write()));
    var other = fine.write();
    other[7] = 2;
    other[88..92].* = hashOf(other[0..88])[0..4].*;
    try t.expectError(error.NotPatch, Header.read(&other));
}

test "the head of a segment and its limits" {
    const t = std.testing;
    const fine: Segment = .{ .pieces = pieces_max, .controls = segment_max - 3, .extra = 1, .differences = 2 };
    try t.expectEqual(fine, try Segment.read(&fine.write()));
    for ([_]Segment{
        .{ .pieces = 0, .controls = 3, .extra = 1, .differences = 0 },
        .{ .pieces = pieces_max + 1, .controls = 3, .extra = 1, .differences = 0 },
        .{ .pieces = 1, .controls = segment_max - 2, .extra = 1, .differences = 2 },
        .{ .pieces = 1, .controls = 0xffffffff, .extra = 0xffffffff, .differences = 0xffffffff },
    }) |s| try t.expectError(error.Corrupt, Segment.read(&s.write()));
}
