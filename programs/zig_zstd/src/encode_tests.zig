//! What the encoder writes is read by the decoder here and by std's, which is another
//! implementation. tools/interop.sh has zstd read much more.

const std = @import("std");
const zstd = @import("root.zig");
const vectors = @import("vectors");
const testing = std.testing;
const Encoder = zstd.Encoder;

fn expectStd(frame: []const u8, want: []const u8) !void {
    var in: std.Io.Reader = .fixed(frame);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var d: std.compress.zstd.Decompress = .init(&in, &.{}, .{ .window_len = 1 << 27 });
    _ = try d.reader.streamRemaining(&out.writer);
    try testing.expect(std.mem.eql(u8, want, out.written()));
}

fn expectRoundTrip(plain: []const u8, options: Encoder.Options) !void {
    errdefer std.debug.print("level {d}, {d} bytes\n", .{ options.level, plain.len });
    const gpa = testing.allocator;
    const dictionaries: []const *const zstd.Dictionary = if (options.dictionary) |d| &.{d} else &.{};
    const a = try zstd.compressAlloc(gpa, plain, options);
    defer gpa.free(a);
    try testing.expect(a.len <= Encoder.bound(plain.len));
    const back = try zstd.decompressAlloc(gpa, a, plain.len, .{ .dictionaries = dictionaries });
    defer gpa.free(back);
    try testing.expect(std.mem.eql(u8, plain, back));
    if (options.dictionary == null) try expectStd(a, plain);

    // In pieces, with a flush now and then.
    var e: Encoder = try .init(gpa, options);
    defer e.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(plain.len);
    const r = prng.random();
    var from: usize = 0;
    while (true) {
        const n = @min(plain.len - from, r.uintAtMost(usize, 200_000));
        const mode: Encoder.Mode = if (from + n == plain.len) .end else if (r.uintLessThan(u8, 8) == 0) .flush else .run;
        try out.ensureUnusedCapacity(gpa, 70_000);
        const s = try e.encode(plain[from..][0..n], out.unusedCapacitySlice()[0..r.uintAtMost(usize, 70_000)], mode);
        from += s.in;
        out.items.len += s.out;
        if (s.done and mode == .flush) {
            // Everything up to here can be decoded.
            var d: zstd.Decoder = try .init(gpa, .{ .dictionaries = dictionaries });
            defer d.deinit();
            const part = try gpa.alloc(u8, plain.len);
            defer gpa.free(part);
            var i: usize = 0;
            var k: usize = 0;
            while (true) {
                const x = try d.decode(out.items[i..], part[k..]);
                i += x.in;
                k += x.out;
                if (x.in == 0 and x.out == 0) break;
            }
            try testing.expect(std.mem.eql(u8, plain[0..from], part[0..k]));
        }
        if (s.done and mode == .end) break;
    }
    const again = try zstd.decompressAlloc(gpa, out.items, plain.len, .{ .dictionaries = dictionaries });
    defer gpa.free(again);
    try testing.expect(std.mem.eql(u8, plain, again));
}

const levels = [_]i32{ -5, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 16, 17, 18, 19 };

/// Text-like, with long repeats, runs and noise.
fn mixture(gpa: std.mem.Allocator, n: usize, seed: u64) ![]u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const b = try gpa.alloc(u8, n);
    var at: usize = 0;
    while (at < n) {
        const k = @min(n - at, 1 + r.uintLessThan(usize, @as(usize, 1) << r.uintLessThan(u5, 14)));
        switch (r.uintLessThan(u8, 8)) {
            0 => r.bytes(b[at..][0..k]),
            1 => @memset(b[at..][0..k], r.int(u8)),
            2, 3 => for (b[at..][0..k]) |*x| {
                x.* = "etaoin shrdlu"[r.uintLessThan(usize, 13)];
            },
            else => if (at > 0) {
                const back = 1 + r.uintLessThan(usize, @min(at, @as(usize, 1) << r.uintLessThan(u5, 22)));
                for (b[at..][0..k], b[at - back ..][0..k]) |*x, y| x.* = y;
            } else continue,
        }
        at += k;
    }
    return b;
}

test "small data on every level" {
    for (levels) |level| {
        try expectRoundTrip("", .{ .level = level });
        try expectRoundTrip("a", .{ .level = level, .checksum = false });
        try expectRoundTrip(vectors.http, .{ .level = level });
        for ([_]usize{ 5, 20, 100, 255, 256, 257, 1000, 1023, 1025, 5000 }) |n| {
            const b = try mixture(testing.allocator, n, n);
            defer testing.allocator.free(b);
            try expectRoundTrip(b, .{ .level = level });
        }
        try expectRoundTrip(vectors.dictionary.want, .{ .level = level });
    }
}

test "more than a block, and more than the window" {
    const b = try mixture(testing.allocator, 1_300_000, 7);
    defer testing.allocator.free(b);
    for (levels) |level| {
        try expectRoundTrip(b[0..300_000], .{ .level = level });
        try expectRoundTrip(b[0 .. 131072 * 2], .{ .level = level });
        try expectRoundTrip(b, .{ .level = level, .window_log = if (level & 1 == 0) 10 else 17 });
    }
}

test "long matches" {
    const b = try mixture(testing.allocator, 1_300_000, 8);
    defer testing.allocator.free(b);
    @memcpy(b[1_100_000..][0..150_000], b[1000..][0..150_000]);
    for ([_]i32{ 1, 3, 7, 13, 17, 19 }) |level| {
        try expectRoundTrip(b, .{ .level = level, .long = true });
        try expectRoundTrip(b, .{ .level = level, .long = true, .window_log = 18 });
    }
}

test "with dictionaries" {
    const v = vectors.dictionary;
    const gpa = testing.allocator;
    var d: zstd.Dictionary = try .init(gpa, v.dictionary);
    defer d.deinit(gpa);
    var missing: zstd.Dictionary = try .init(gpa, vectors.missing_symbols);
    defer missing.deinit(gpa);
    const raw: zstd.Dictionary = .raw(vectors.raw_dictionary.dictionary);
    const b = try mixture(gpa, 400_000, 9);
    defer gpa.free(b);
    @memcpy(b[0..v.want.len], v.want);
    for (levels) |level| {
        for ([_]*const zstd.Dictionary{ &d, &missing, &raw }) |x| {
            try expectRoundTrip(v.want, .{ .level = level, .dictionary = x });
            try expectRoundTrip(vectors.http, .{ .level = level, .dictionary = x });
            try expectRoundTrip(b, .{ .level = level, .dictionary = x, .window_log = 15 });
        }
        const with = try zstd.compressAlloc(gpa, v.want, .{ .level = level, .dictionary = &d });
        defer gpa.free(with);
        const without = try zstd.compressAlloc(gpa, v.want, .{ .level = level });
        defer gpa.free(without);
        try testing.expect(with.len < without.len);
    }
}

test "a size that is not right" {
    var out: [1000]u8 = undefined;
    for ([_]u64{ 4, 6 }) |n| {
        var e: Encoder = try .init(testing.allocator, .{ .content_size = n });
        defer e.deinit();
        try testing.expectError(error.SizeMismatch, e.encode("hello", &out, .end));
    }
}

test "a decoder needs no more memory than the window that was asked for" {
    const gpa = testing.allocator;
    const plain = try gpa.alloc(u8, 100_000);
    defer gpa.free(plain);
    for (plain, 0..) |*x, i| x.* = @truncate(i * i >> 7);
    for ([_]?u64{ null, plain.len }) |size| {
        const a = try zstd.compressAlloc(gpa, plain, .{ .window_log = 12, .content_size = size });
        defer gpa.free(a);
        try testing.expectEqual(1 << 12, (try zstd.frame.Header.parse(a)).zstd.window);
        const b = try zstd.decompressAlloc(gpa, a, plain.len, .{ .window_max = 1 << 12 });
        defer gpa.free(b);
        try testing.expect(std.mem.eql(u8, plain, b));
    }
}
