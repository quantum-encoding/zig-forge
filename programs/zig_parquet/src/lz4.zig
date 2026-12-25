//! Decoding of LZ4 blocks (lz4/doc/lz4_Block_format.md), and of the frames that Hadoop
//! puts around them; and LZ4 frames (lz4/doc/lz4_Frame_format.md).

const std = @import("std");
const copy = @import("copy.zig");

pub const Error = error{Corrupt};

/// The most that `n` bytes can become: each byte of a length stands for at most 255.
pub fn most(n: usize) usize {
    return n *| 255 +| 64;
}

fn length(in: []const u8, i: *usize, nibble: usize) Error!usize {
    var n = nibble;
    if (nibble < 15) return n;
    while (true) {
        if (i.* == in.len) return error.Corrupt;
        const c = in[i.*];
        i.* += 1;
        n += c;
        if (c != 255) return n;
    }
}

/// Decode a block. Returns how much of `out` it fills.
pub fn decode(in: []const u8, out: []u8) Error!usize {
    return after(in, out, 0);
}

/// The same behind the first `from` bytes of `out`, which matches may refer to. Returns the end.
fn after(in: []const u8, out: []u8, from: usize) Error!usize {
    var i: usize = 0;
    var at = from;
    while (true) {
        if (i == in.len) return error.Corrupt;
        const token = in[i];
        i += 1;
        const literals = try length(in, &i, token >> 4);
        if (literals > in.len - i or literals > out.len - at) return error.Corrupt;
        copy.literal(out, at, in, i, literals);
        i += literals;
        at += literals;
        // Only the last sequence has no match.
        if (i == in.len) return at;
        if (in.len - i < 2) return error.Corrupt;
        const offset = std.mem.readInt(u16, in[i..][0..2], .little);
        i += 2;
        const n = try length(in, &i, token & 15) + 4;
        if (offset == 0 or offset > at or n > out.len - at) return error.Corrupt;
        copy.match(out, at, offset, n);
        at += n;
    }
}

/// Decode one frame, which has to fill all of `out`, and has to be all of `in`.
pub fn decodeFrame(in: []const u8, out: []u8) Error!void {
    const Hash = std.hash.XxHash32;
    if (in.len < 7 or std.mem.readInt(u32, in[0..4], .little) != 0x184d2204) return error.Corrupt;
    const flags: packed struct(u8) { dictionary: bool, reserved: u1, content_checksum: bool, content_size: bool, block_checksum: bool, independent: bool, version: u2 } = @bitCast(in[4]);
    const size = in[5] >> 4 & 7;
    if (flags.version != 1 or flags.reserved != 0 or flags.dictionary or in[5] & 0x8f != 0 or size < 4) return error.Corrupt;
    const block_max = @as(usize, 1) << @intCast(8 + 2 * size);
    var i: usize = if (flags.content_size) 14 else 6;
    if (in.len <= i or in[i] != @as(u8, @truncate(Hash.hash(0, in[4..i]) >> 8))) return error.Corrupt;
    if (flags.content_size and std.mem.readInt(u64, in[6..14], .little) != out.len) return error.Corrupt;
    i += 1;
    var at: usize = 0;
    while (true) {
        if (in.len - i < 4) return error.Corrupt;
        const head = std.mem.readInt(u32, in[i..][0..4], .little);
        i += 4;
        if (head == 0) break;
        const n = head & 0x7fffffff;
        const tail: usize = if (flags.block_checksum) 4 else 0;
        if (n > block_max or in.len - i < n + tail) return error.Corrupt;
        const block = in[i..][0..n];
        i += n;
        if (flags.block_checksum and std.mem.readInt(u32, in[i..][0..4], .little) != Hash.hash(0, block)) return error.Corrupt;
        i += tail;
        const room = out[0..@min(out.len, at + block_max)];
        if (head != n) {
            if (n > room.len - at) return error.Corrupt;
            @memcpy(out[at..][0..n], block);
            at += n;
        } else if (flags.independent) {
            at += try decode(block, room[at..]);
        } else at = try after(block, room, at);
    }
    if (flags.content_checksum) {
        if (in.len - i < 4 or std.mem.readInt(u32, in[i..][0..4], .little) != Hash.hash(0, out[0..at])) return error.Corrupt;
        i += 4;
    }
    if (i != in.len or at != out.len) return error.Corrupt;
}

/// What the codec "LZ4" of Parquet means depends on who wrote it. Hadoop's codec has
/// blocks with the decoded and the encoded size before each, big endian; others wrote
/// one plain block. This fills all of `out`, or fails.
pub fn decodeHadoop(in: []const u8, out: []u8) Error!void {
    if (framed(in, out)) return;
    if (try decode(in, out) != out.len) return error.Corrupt;
}

fn framed(in: []const u8, out: []u8) bool {
    var i: usize = 0;
    var at: usize = 0;
    while (i < in.len) {
        if (in.len - i < 8) return false;
        const plain = std.mem.readInt(u32, in[i..][0..4], .big);
        const size = std.mem.readInt(u32, in[i + 4 ..][0..4], .big);
        i += 8;
        if (size > in.len - i or plain > out.len - at) return false;
        const n = decode(in[i..][0..size], out[at..][0..plain]) catch return false;
        if (n != plain) return false;
        i += size;
        at += plain;
    }
    return at == out.len;
}

test "a sequence of each kind" {
    // One literal, a match of 4 + 15 + 3 from one back, and the last literals.
    var out: [28]u8 = undefined;
    try std.testing.expectEqual(28, try decode(&.{ 0x1f, 'a', 1, 0, 3, 0x50, 'b', 'c', 'd', 'e', 'f' }, &out));
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaabcdef", &out);
    try std.testing.expectError(error.Corrupt, decode(&.{ 0x1f, 'a', 0, 0, 3, 0x50, 'b', 'c', 'd', 'e', 'f' }, &out));
    try std.testing.expectError(error.Corrupt, decode(&.{ 0x1f, 'a', 2, 0, 3, 0x50, 'b', 'c', 'd', 'e', 'f' }, &out));
    // A length whose bytes do not end, no offset, and nothing at all.
    for ([_][]const u8{ &.{0xf0}, &.{ 0xf0, 0xff }, &.{ 0x1f, 'a', 1, 0 }, &.{ 0x1f, 'a', 1 }, &.{} }) |in| {
        try std.testing.expectError(error.Corrupt, decode(in, &out));
    }
}

test "frames" {
    // By `pyarrow.compress(b, codec="lz4")`, pyarrow 27.0.0.
    try decodeFrame("\x04\x22\x4d\x18\x60\x40\x82\x00\x00\x00\x00", &.{});
    const plain = "abcabcabcabcabcabcabcabcabcabcabc-end";
    const in = "\x04\x22\x4d\x18\x60\x40\x82\x0d\x00\x00\x00\x3f\x61\x62\x63\x03\x00\x0a\x50\x63\x2d\x65\x6e\x64\x00\x00\x00\x00";
    var out: [plain.len + 1]u8 = undefined;
    try decodeFrame(in, out[0..plain.len]);
    try std.testing.expectEqualStrings(plain, out[0..plain.len]);
    try std.testing.expectError(error.Corrupt, decodeFrame(in, &out));
    try std.testing.expectError(error.Corrupt, decodeFrame(in, out[0 .. plain.len - 1]));
    for (0..in.len) |n| try std.testing.expectError(error.Corrupt, decodeFrame(in[0..n], out[0..plain.len]));
    try std.testing.expectError(error.Corrupt, decodeFrame(in ++ "\x00", out[0..plain.len]));

    // By the format's document: everything that a header can ask for, and a second block that
    // refers to the first. The checksums are those of std.
    const Hash = std.hash.XxHash32;
    var b: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try w.writeAll("\x04\x22\x4d\x18\x5c\x40");
    try w.writeInt(u64, 12, .little);
    try w.writeByte(@truncate(Hash.hash(0, b[4..14]) >> 8));
    for ([_][]const u8{ "abc", "\x01\x03\x00\x40wxyz" }, [_]u32{ 1 << 31, 0 }) |block, mark| {
        try w.writeInt(u32, @as(u32, @intCast(block.len)) | mark, .little);
        try w.writeAll(block);
        try w.writeInt(u32, Hash.hash(0, block), .little);
    }
    try w.writeInt(u32, 0, .little);
    try w.writeInt(u32, Hash.hash(0, "abcabcabwxyz"), .little);
    const all = w.buffered();
    // Another version, the reserved bits, a dictionary, and sizes of blocks that do not exist,
    // each with the right checksum.
    for ([_][2]u8{ .{ 4, 0x9c }, .{ 4, 0x1c }, .{ 4, 0x5e }, .{ 4, 0x5d }, .{ 5, 0xc0 }, .{ 5, 0x41 }, .{ 5, 0x30 }, .{ 5, 0x00 } }) |x| {
        var other: [64]u8 = undefined;
        @memcpy(other[0..all.len], all);
        other[x[0]] = x[1];
        other[14] = @truncate(Hash.hash(0, other[4..14]) >> 8);
        try std.testing.expectError(error.Corrupt, decodeFrame(other[0..all.len], out[0..12]));
    }
    try decodeFrame(all, out[0..12]);
    try std.testing.expectEqualStrings("abcabcabwxyz", out[0..12]);
    // Every bit of it matters: the size of blocks could be larger, but not its checksum.
    for (all) |*x| for (0..8) |k| {
        x.* ^= @as(u8, 1) << @intCast(k);
        try std.testing.expectError(error.Corrupt, decodeFrame(all, out[0..12]));
        x.* ^= @as(u8, 1) << @intCast(k);
    };
}
