//! The decoder against files from elsewhere: see vectors/README.md.

const std = @import("std");
const zstd = @import("root.zig");
const vectors = @import("vectors");
const testing = std.testing;
const Sha256 = std.crypto.hash.sha2.Sha256;

const limit = 32 << 20;

/// In one piece, straight into memory, and in small pieces of varying size.
pub fn expectDecodes(name: []const u8, data: []const u8, want: []const u8, options: zstd.Decoder.Options) !void {
    errdefer std.debug.print("file: {s}\n", .{name});
    const gpa = testing.allocator;
    const a = try zstd.decompressAlloc(gpa, data, limit, options);
    defer gpa.free(a);
    try testing.expect(std.mem.eql(u8, want, a));

    var d: zstd.Decoder = try .init(gpa, options);
    defer d.deinit();
    // No byte to spare, so that the last copies cannot go in whole pieces.
    const b = try gpa.alloc(u8, want.len);
    defer gpa.free(b);
    try testing.expectEqual(want.len, try d.decodeAll(data, b));
    try testing.expect(std.mem.eql(u8, want, b));

    d.reset();
    var prng: std.Random.DefaultPrng = .init(data.len);
    const r = prng.random();
    var from: usize = 0;
    var at: usize = 0;
    var piece: [777]u8 = undefined;
    while (true) {
        const n = @min(data.len - from, r.uintAtMost(usize, 900));
        const s = try d.decode(data[from..][0..n], piece[0..r.uintAtMost(usize, piece.len)]);
        try testing.expect(std.mem.eql(u8, want[at..][0..s.out], piece[0..s.out]));
        from += s.in;
        at += s.out;
        if (from == data.len and at == want.len and d.idle()) break;
    }
    try d.finish();
}

fn expectFails(name: []const u8, data: []const u8, options: zstd.Decoder.Options) !void {
    errdefer std.debug.print("file: {s}\n", .{name});
    const gpa = testing.allocator;
    if (zstd.decompressAlloc(gpa, data, limit, options)) |x| {
        gpa.free(x);
        return error.Accepted;
    } else |_| {}
    var d: zstd.Decoder = try .init(gpa, options);
    defer d.deinit();
    const b = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(b);
    if (d.decodeAll(data, b)) |_| return error.Accepted else |_| {}
    d.reset();
    var from: usize = 0;
    while (true) {
        const n = @min(data.len - from, 1000);
        const s = d.decode(data[from..][0..n], b) catch return;
        from += s.in;
        if (n == 0 and s.out == 0 and !s.frame_end) break;
    }
    if (d.finish()) return error.Accepted else |_| {}
}

test "files of zstd's golden-decompression" {
    for (vectors.golden) |v| {
        const gpa = testing.allocator;
        const x = try zstd.decompressAlloc(gpa, v.data, limit, .{});
        defer gpa.free(x);
        try expectSha(v.name, x, v.sha256);
        try expectDecodes(v.name, v.data, x, .{});
    }
}

fn expectSha(name: []const u8, data: []const u8, want: *const [64]u8) !void {
    var h: [32]u8 = undefined;
    Sha256.hash(data, &h, .{});
    testing.expectEqualStrings(want, &std.fmt.bytesToHex(h, .lower)) catch |e| {
        std.debug.print("file: {s}\n", .{name});
        return e;
    };
}

test "files of zstd's golden-decompression-errors are refused" {
    for (vectors.golden_errors) |v| try expectFails(v.name, v.data, .{});
}

test "damaged frames that zstd refuses, for each check here" {
    try testing.expect(vectors.damaged_zstd.len >= 100);
    for (vectors.damaged_zstd) |v| try expectFails(v.name, v.data, .{ .checksum = .ignore });
}

test "damaged frames that zstd lets through, but the RFC does not" {
    // Streams of Huffman codes that do not end where they have to (4.2.2), offsets beyond
    // the window (3.1.1.5), and content of another size than the header's (3.1.1.1.4).
    for (vectors.strict_zstd) |v| try expectFails(v.name, v.data, .{ .checksum = .ignore });
}

test "damaged dictionaries" {
    // Each is refused by zstd -D as well: "Dictionary is corrupted" or the like.
    const v = vectors.dictionary.dictionary;
    const gpa = testing.allocator;
    const b = try gpa.dupe(u8, v);
    defer gpa.free(b);
    var d: zstd.Dictionary = try .init(gpa, b);
    const at = v.len - d.content.len;
    d.deinit(gpa);
    // Offsets to repeat that are 0, or before the start of the content.
    for (0..3) |i| for ([_]u32{ 0, @intCast(v.len - at + 1) }) |x| {
        std.mem.writeInt(u32, b[at - 12 + 4 * i ..][0..4], x, .little);
        try testing.expectError(error.Corrupt, zstd.Dictionary.init(gpa, b));
        @memcpy(b, v);
    };
    for ([_]usize{ 8, 9, 40, at - 13, at - 12, at - 1 }) |n| {
        try testing.expectError(error.Corrupt, zstd.Dictionary.init(gpa, b[0..n]));
    }
    // RFC 8878, 6: "It is not allowed to use 0".
    @memset(b[4..8], 0);
    try testing.expectError(error.Corrupt, zstd.Dictionary.init(gpa, b));
}

test "frames of decodecorpus" {
    for (vectors.corpus) |v| {
        const gpa = testing.allocator;
        const x = try zstd.decompressAlloc(gpa, v.data, limit, .{});
        defer gpa.free(x);
        try expectSha(v.name, x, v.sha256);
        try expectDecodes(v.name, v.data, x, .{});
    }
}

test "every cut-off frame is refused" {
    for (vectors.corpus[0..8]) |v| {
        const step = v.data.len / 200 + 1;
        var n: usize = 1;
        while (n < v.data.len) : (n += step) {
            if (zstd.decompressAlloc(testing.allocator, v.data[0..n], limit, .{})) |x| {
                testing.allocator.free(x);
                return error.Accepted;
            } else |_| {}
        }
    }
}

test "a dictionary of zstd's" {
    const v = vectors.dictionary;
    var d: zstd.Dictionary = try .init(testing.allocator, v.dictionary);
    defer d.deinit(testing.allocator);
    try testing.expectEqual(v.id, d.id);
    try expectDecodes("dictionary", v.data, v.want, .{ .dictionaries = &.{&d} });
    // The frame names its dictionary, so that nothing else will do.
    try testing.expectError(error.DictionaryMissing, zstd.decompressAlloc(testing.allocator, v.data, limit, .{}));
    var other: zstd.Dictionary = .raw(v.dictionary);
    try testing.expectError(error.DictionaryMissing, zstd.decompressAlloc(testing.allocator, v.data, limit, .{ .dictionaries = &.{&other} }));
}

test "content alone as a dictionary, across more than one window" {
    const v = vectors.raw_dictionary;
    var d: zstd.Dictionary = .raw(v.dictionary);
    try expectDecodes("raw dictionary", v.data, v.want, .{ .dictionaries = &.{&d} });
}

test "a window over the limit" {
    // The window descriptor 0x70 is 2^(10 + 14), without a content size.
    const head = "\x28\xb5\x2f\xfd\x04\x70";
    const empty = head ++ "\x01\x00\x00" ++ "\x99\xe9\xd8\x51";
    try testing.expectError(error.WindowTooLarge, zstd.decompressAlloc(testing.allocator, empty, 0, .{ .window_max = zstd.http_window_max }));
    try testing.expectError(error.WindowTooLarge, zstd.decompressAlloc(testing.allocator, empty, 0, .{ .window_max = (1 << 24) - 1 }));
    const x = try zstd.decompressAlloc(testing.allocator, empty, 0, .{ .window_max = 1 << 24 });
    defer testing.allocator.free(x);
}

test "contents of a known size need no more memory than that" {
    const all = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(all);
    // `printf hello | zstd --no-check`, with a window of 2^27.
    const hello = "\x28\xb5\x2f\xfd\x00\x88\x29\x00\x00hello";
    for ([_]?u64{ null, 4, 5 }, [_]?anyerror{ error.OutOfMemory, error.Corrupt, null }) |max, want| {
        var room: std.heap.FixedBufferAllocator = .init(all);
        const got = zstd.decompressAlloc(room.allocator(), hello, 5, .{ .content_max = max });
        if (want) |e| try testing.expectError(e, got) else try testing.expectEqualStrings("hello", try got);
    }
}

test "a wrong checksum, and leaving it be" {
    const good = "\x28\xb5\x2f\xfd\x04\x58\x01\x00\x00\x99\xe9\xd8\x51";
    try expectDecodes("empty", good, "", .{});
    var bad = good.*;
    bad[12] ^= 1;
    try testing.expectError(error.ChecksumMismatch, zstd.decompressAlloc(testing.allocator, &bad, 0, .{}));
    try expectDecodes("empty", &bad, "", .{ .checksum = .ignore });
}

test "what a header and a block may not have" {
    const gpa = testing.allocator;
    // Something else, a reserved bit, a reserved kind of block, and more in a block than
    // the window of 1 KiB has: RFC 8878, 3.1.1, 3.1.1.1.1.4, 3.1.1.2.2 and 3.1.1.2.4.
    try testing.expectError(error.NotZstd, zstd.decompressAlloc(gpa, "\x51\x2a\x4d\x19\x00\x00\x00\x00", limit, .{}));
    try testing.expectError(error.NotZstd, zstd.decompressAlloc(gpa, "\x40\x2a\x4d\x18\x00\x00\x00\x00", limit, .{}));
    try testing.expectError(error.Corrupt, zstd.decompressAlloc(gpa, "\x28\xb5\x2f\xfd\x08\x00\x01\x00\x00", limit, .{}));
    try testing.expectError(error.Corrupt, zstd.decompressAlloc(gpa, "\x28\xb5\x2f\xfd\x00\x00\x07\x00\x00", limit, .{}));
    const head = "\x28\xb5\x2f\xfd\x00\x00";
    const most = head ++ "\x01\x20\x00" ++ @as([1024]u8, @splat(7));
    const x = try zstd.decompressAlloc(gpa, most, limit, .{});
    defer gpa.free(x);
    try testing.expectEqual(1024, x.len);
    try expectFails("raw", head ++ "\x09\x20\x00" ++ @as([1025]u8, @splat(7)), .{});
    // As compressed data, more than there is a buffer for.
    try expectFails("compressed", "\x28\xb5\x2f\xfd\x00\x78\x0d\x00\x10" ++ @as([(1 << 17) + 1]u8, @splat(7)), .{});
}

test "a compressed block larger than the window" {
    // Its contents fit, as literals without sequences: only its own size is too much.
    const head = "\x28\xb5\x2f\xfd\x00\x00";
    const good = head ++ "\x05\x20\x00" ++ "\xd4\x3f" ++ @as([1021]u8, @splat(7)) ++ "\x00";
    try expectDecodes("1024", good, &@as([1021]u8, @splat(7)), .{});
    try expectFails("1027", head ++ "\x1d\x20\x00" ++ "\x04\x40" ++ @as([1024]u8, @splat(7)) ++ "\x00", .{});
}

test "more than the header says" {
    const gpa = testing.allocator;
    var count: usize = 0;
    for (vectors.corpus) |v| {
        const h = (try zstd.frame.Header.parse(v.data)).zstd;
        // One less in a field of four bytes is a valid size.
        if (h.content == null or v.data[4] >> 6 != 2) continue;
        const b = try gpa.dupe(u8, v.data);
        defer gpa.free(b);
        std.mem.writeInt(u32, b[h.bytes - 4 ..][0..4], @intCast(h.content.? - 1), .little);
        try expectFails(v.name, b, .{ .checksum = .ignore });
        count += 1;
    }
    try testing.expect(count > 0);
}

test "in one piece: cuts, room, window and checksum" {
    const v = vectors.golden[0];
    const gpa = testing.allocator;
    const want = try zstd.decompressAlloc(gpa, v.data, limit, .{});
    defer gpa.free(want);
    const out = try gpa.alloc(u8, want.len);
    defer gpa.free(out);
    var d: zstd.Decoder = try .init(gpa, .{});
    defer d.deinit();
    const skippable = "\x50\x2a\x4d\x18\x03\x00\x00\x00abc";
    const both = try std.mem.concat(gpa, u8, &.{ skippable, v.data });
    defer gpa.free(both);
    try testing.expectEqual(want.len, try d.decodeAll(both, out));
    for (1..both.len) |n| if (n != skippable.len and (n < 40 or n + 40 > both.len or n % 101 == 0)) {
        try testing.expectError(error.Truncated, d.decodeAll(both[0..n], out));
    };
    try testing.expectError(error.NoSpaceLeft, d.decodeAll(v.data, out[0 .. out.len - 1]));

    const empty = "\x28\xb5\x2f\xfd\x04\x70\x01\x00\x00\x99\xe9\xd8\x51";
    try testing.expectEqual(0, try d.decodeAll(empty, out));
    for (1..4) |n| try testing.expectError(error.Truncated, d.decodeAll(empty[0 .. empty.len - n], out));
    d.options.window_max = 1 << 23;
    try testing.expectError(error.WindowTooLarge, d.decodeAll(empty, out));
    var bad = empty.*;
    bad[5] = 0;
    bad[9] ^= 1;
    try testing.expectError(error.ChecksumMismatch, d.decodeAll(&bad, out));
    // The size is known, but there is no room for so much.
    const sized = "\x28\xb5\x2f\xfd\x20\x05\x01\x00\x00";
    try testing.expectError(error.NoSpaceLeft, d.decodeAll(sized, out[0..4]));
}
