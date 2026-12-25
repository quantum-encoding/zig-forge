//! Tests of zip.zig against archives made by others: Go's test files, Info-ZIP and
//! CPython; what is in them, according to CPython and Info-ZIP, is in expected.txt
//! (test/expect.py). Hostile archives are made here by changing bytes of those.

const std = @import("std");
const zip = @import("zip.zig");
const t = std.testing;
const Writer = std.Io.Writer;

const expected = @embedFile("testdata/expected.txt");
const infozip = @embedFile("testdata/infozip.zip");
const go_test = @embedFile("testdata/go/test.zip");

const Vector = struct { name: []const u8, bytes: []const u8 };

const vectors = all: {
    @setEvalBranchQuota(200000);
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, expected, '\n');
    while (it.next()) |_| n += 1;
    var r: [n]Vector = undefined;
    it.reset();
    for (&r) |*x| {
        const l = it.next().?;
        const name = l[0..std.mem.indexOfScalar(u8, l, '\t').?];
        x.* = .{ .name = name, .bytes = vector(name) };
    }
    break :all r;
};

fn vector(comptime name: []const u8) []const u8 {
    return @embedFile("testdata/" ++ name);
}

/// Go's form of an archive that is mostly zeros; see its zip64_sparse_test.go.
const Sparse = struct {
    size: u64,
    spans: []const u8,

    fn unpack(a: std.mem.Allocator, packed_form: []const u8) !Sparse {
        var in: std.Io.Reader = .fixed(packed_form);
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
        const b = try d.reader.allocRemaining(a, .limited(64 << 20));
        return .{ .size = std.mem.readInt(u64, b[0..8], .little), .spans = b[12..] };
    }

    fn readAt(ctx: *anyopaque, off: u64, buf: []u8) error{ReadFailed}!void {
        const s: *const Sparse = @ptrCast(@alignCast(ctx));
        @memset(buf, 0);
        var b = s.spans;
        while (b.len >= 12) {
            const at = std.mem.readInt(u64, b[0..8], .little);
            const n = std.mem.readInt(u32, b[8..12], .little);
            const d = b[12..][0..n];
            b = b[12 + n ..];
            const from = @max(at, off);
            const to = @min(at + n, off + buf.len);
            if (from < to) @memcpy(buf[@intCast(from - off)..@intCast(to - off)], d[@intCast(from - at)..@intCast(to - at)]);
        }
    }

    fn source(s: *Sparse) zip.Source {
        return .{ .ctx = s, .size = s.size, .readAt = readAt };
    }
};

const Env = struct {
    arena: std.heap.ArenaAllocator,
    buffers: *zip.Buffers,

    fn init() !Env {
        return .{ .arena = .init(t.allocator), .buffers = try t.allocator.create(zip.Buffers) };
    }
    fn deinit(e: *Env) void {
        e.arena.deinit();
        t.allocator.destroy(e.buffers);
    }
    fn open(e: *Env, bytes: *const []const u8) !zip.Archive {
        return zip.Archive.open(e.arena.allocator(), zip.memorySource(bytes), .{});
    }
    fn read(e: *Env, z: *const zip.Archive, entry: *const zip.Entry) ![]const u8 {
        var w: Writer.Allocating = .init(e.arena.allocator());
        try z.extract(entry, &w.writer, e.buffers);
        return w.written();
    }
};

test "archives of others have the entries that CPython and Info-ZIP find" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, expected, '\n');
    var refused: usize = 0;
    for (vectors) |v| {
        const name = v.name;
        errdefer std.debug.print("in {s}\n", .{name});
        const l = lines.next().?;
        var want = std.mem.splitScalar(u8, l[name.len + 1 ..], '\t');
        const bytes = v.bytes;
        var sparse: Sparse = undefined;
        const src = if (std.mem.endsWith(u8, name, ".zsparse")) s: {
            sparse = try .unpack(a, bytes);
            break :s sparse.source();
        } else zip.memorySource(&bytes);
        if (std.mem.eql(u8, want.peek().?, "refused")) {
            refused += 1;
            if (zip.Archive.open(a, src, .{})) |_| return error.TestAccepted else |_| {}
            continue;
        }
        const z = try zip.Archive.open(a, src, .{});
        for (z.entries) |*e| {
            const shown = try std.mem.replaceOwned(u8, a, e.name, "\x01", "^A");
            const got = try std.fmt.allocPrint(a, "{d}:{d}:{x:0>8}:{d}:{s}", .{ e.size, e.csize, e.crc, e.method, shown });
            try t.expectEqualStrings(want.next().?, got);
            // The CRC-32 is the one CPython read, so this checks the contents.
            if (e.size > 1 << 20) continue;
            if (e.method == 12) try t.expectError(error.Unsupported, env.read(&z, e)) else _ = try env.read(&z, e);
        }
        try t.expectEqual(null, want.next());
    }
    try t.expectEqual(3, refused);
}

test "contents, comment, attributes and times" {
    var env: Env = try .init();
    defer env.deinit();
    const bytes: []const u8 = go_test;
    const z = try env.open(&bytes);
    // From the table in Go's reader_test.go.
    try t.expectEqualStrings("This is a zipfile comment.", z.comment);
    try t.expectEqualStrings("This is a test text file.\n", try env.read(&z, &z.entries[0]));
    try t.expectEqual(0o100644, z.entries[0].unixMode().?);
    // 2010-09-05 12:12:01 +10:00
    try t.expectEqual(1283652721, z.entries[0].mtime().?);

    const link: []const u8 = @embedFile("testdata/go/symlink.zip");
    const y = try env.open(&link);
    try t.expectEqual(.link, y.entries[0].kind());
    try t.expectEqualStrings("../target", try env.read(&y, &y.entries[0]));

    const xp: []const u8 = @embedFile("testdata/go/winxp.zip");
    const x = try env.open(&xp);
    try t.expectEqual(.directory, x.entries[2].kind());
    try t.expectEqual(null, x.entries[0].unixMode());
    // 2011-12-08 10:04:24, by the clock of that computer.
    try t.expectEqual(zip.DosTime{ .year = 2011, .month = 12, .day = 8, .hour = 10, .min = 4, .sec = 24 }, zip.DosTime.from(x.entries[0].dos));
}

test "writing the entries of an Info-ZIP archive again gives its bytes" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    const bytes: []const u8 = infozip;
    const z = try env.open(&bytes);
    var out: Writer.Allocating = .init(a);
    const w = &out.writer;
    var news: std.ArrayListUnmanaged(zip.New) = .empty;
    for (z.entries) |*e| {
        const n: zip.New = .{
            .name = e.raw_name,
            .extra_local = try z.localExtra(a, e),
            .extra_central = e.extra,
            .flags = e.flags,
            .method = e.method,
            .dos = e.dos,
            .crc = e.crc,
            .csize = e.csize,
            .size = e.size,
            .offset = out.written().len,
            .internal = e.internal,
            .external = e.external,
        };
        try zip.writeLocal(w, &n);
        try z.copyRaw(e, w, env.buffers);
        try news.append(a, n);
    }
    const at = out.written().len;
    for (news.items) |*n| try zip.writeCentral(w, n);
    try zip.writeEnd(w, news.items.len, out.written().len - at, at, "", false);
    try t.expectEqualSlices(u8, bytes, out.written());
}

// The directory of an archive of 4 GiB or more, made again, must hold the numbers in
// the same places as Info-ZIP's.
test "ZIP64 directory entries are those of Info-ZIP" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    inline for (.{ "deflate-zeros-5g", "offset-past-4g", "store-5g", "store-exact-4g", "store-4g-minus-2", "store-just-under-4g" }) |name| {
        errdefer std.debug.print("in {s}\n", .{name});
        var sparse: Sparse = try .unpack(a, vector("go/zip64/infozip-" ++ name ++ ".zsparse"));
        const z = try zip.Archive.open(a, sparse.source(), .{});
        var out: Writer.Allocating = .init(a);
        for (z.entries) |*e| {
            const big = zip.field(e.extra, 1) != null;
            try zip.writeCentral(&out.writer, &.{
                .name = e.raw_name,
                .extra_central = try zip.keptFields(a, e.extra),
                .host = e.host,
                .version = e.version,
                .flags = e.flags,
                .method = e.method,
                .dos = e.dos,
                .crc = e.crc,
                .csize = e.csize,
                .size = e.size,
                .offset = e.offset,
                .internal = e.internal,
                .external = e.external,
                .zip64 = big,
            });
        }
        const size = out.written().len;
        const at = z.entries[0].limit + (z.entries[z.entries.len - 1].limit - z.entries[0].limit);
        const got = out.written();
        const want = try a.alloc(u8, size);
        try Sparse.readAt(&sparse, at, want);
        // Info-ZIP puts the ZIP64 field after the others, so compare without order.
        var i: usize = 0;
        for (z.entries) |*e| {
            const fixed = 46 + e.raw_name.len;
            // For a large offset alone Info-ZIP asks for version 1.0 of the format. APPNOTE
            // 4.4.3.2 says 4.5 for anything ZIP64.
            if (e.offset >= 0xffffffff) want[i + 6] = 45;
            try t.expectEqualSlices(u8, want[i..][0..fixed], got[i..][0..fixed]);
            const n = std.mem.readInt(u16, got[i + 30 ..][0..2], .little);
            try t.expectEqualDeep(zip.field(want[i + fixed ..][0..n], 1), zip.field(got[i + fixed ..][0..n], 1));
            i += fixed + n;
        }
        try t.expectEqual(size, i);
    }
}

// ── Hostile archives ────────────────────────────────────────────────────────

const Build = struct {
    out: Writer.Allocating,
    news: std.ArrayListUnmanaged(zip.New) = .empty,

    fn add(b: *Build, n0: zip.New, data: []const u8) !void {
        var n = n0;
        n.offset = b.out.written().len;
        n.csize = data.len;
        n.size = data.len;
        n.crc = std.hash.Crc32.hash(data);
        try zip.writeLocal(&b.out.writer, &n);
        try b.out.writer.writeAll(data);
        try b.news.append(b.out.allocator, n);
    }
    fn end(b: *Build) ![]u8 {
        const at = b.out.written().len;
        for (b.news.items) |*n| try zip.writeCentral(&b.out.writer, n);
        try zip.writeEnd(&b.out.writer, b.news.items.len, b.out.written().len - at, at, "", false);
        return b.out.written();
    }
};

test "entries that share bytes are refused" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    var b: Build = .{ .out = .init(a) };
    try b.add(.{ .name = "a" }, "0123456789");
    try b.add(.{ .name = "b" }, "0123456789");
    const good = b.news.items[1];
    // The same data twice, one entry inside another, and data that runs into the directory.
    b.news.items[1].offset = 0;
    var bytes: []const u8 = try a.dupe(u8, try b.end());
    try t.expectError(error.Overlap, env.open(&bytes));
    inline for (.{ .{ 0, 11 }, .{ 1, 11 } }) |c| {
        var d: Build = .{ .out = .init(a) };
        try d.add(.{ .name = "a" }, "0123456789");
        try d.add(.{ .name = "b" }, "0123456789");
        d.news.items[c[0]].csize = c[1];
        d.news.items[c[0]].size = c[1];
        bytes = try d.end();
        try t.expectError(error.Overlap, env.open(&bytes));
    }
    // A longer name or extra field in the local header than the directory admits.
    var d: Build = .{ .out = .init(a) };
    try d.add(.{ .name = "a" }, "0123456789");
    try d.add(.{ .name = "b" }, "0123456789");
    d.out.written()[28] = 1;
    bytes = try d.end();
    const z = try env.open(&bytes);
    try t.expectError(error.Overlap, env.read(&z, &z.entries[0]));
    _ = good;
}

test "a local header that contradicts the directory is refused" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    // Method, CRC, packed size, plain size and name, as they lie in the first header.
    for ([_]usize{ 0, 6, 8, 14, 18, 22, 30 }) |at| {
        errdefer std.debug.print("at {d}\n", .{at});
        const copy = try a.dupe(u8, go_test);
        copy[at] ^= 1;
        const bytes: []const u8 = copy;
        const z = try env.open(&bytes);
        try t.expectError(error.BadLocalHeader, env.read(&z, &z.entries[0]));
    }
}

test "an entry gives neither more nor less than it declared, and its CRC is checked" {
    var env: Env = try .init();
    defer env.deinit();
    const bytes: []const u8 = go_test;
    const z = try env.open(&bytes);
    for ([_]struct { i64, i64, u32, anyerror }{
        .{ -1, 0, 0, error.BadLocalHeader },
        .{ 0, 0, 1, error.BadLocalHeader },
    }) |c| {
        var e = z.entries[0];
        e.size = @intCast(@as(i64, @intCast(e.size)) + c[0]);
        e.crc ^= c[2];
        try t.expectError(c[3], env.read(&z, &e));
    }
    // Entries with a descriptor: the local header says nothing, the data must tell.
    const dd: []const u8 = @embedFile("testdata/go/dd.zip");
    const y = try env.open(&dd);
    var e = y.entries[0];
    _ = try env.read(&y, &e);
    e.size += 1;
    try t.expectError(error.BadLength, env.read(&y, &e));
    e.size -= 2;
    try t.expectError(error.BadLength, env.read(&y, &e));
    e.size += 1;
    e.crc ^= 1;
    try t.expectError(error.BadCheck, env.read(&y, &e));
    e.crc ^= 1;
    e.csize += 1;
    try t.expectError(error.BadLength, env.read(&y, &e));
    e.csize -= 2;
    if (env.read(&y, &e)) |_| return error.TestAccepted else |x| try t.expect(x == error.Truncated or x == error.Corrupt);
}

test "two end records that reach the end of the file" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    // An archive whose comment is another one.
    const comment = go_test;
    var bytes = try std.mem.concat(a, u8, &.{ infozip, comment });
    std.mem.writeInt(u16, bytes[infozip.len - 2 ..][0..2], comment.len, .little);
    const b: []const u8 = bytes;
    try t.expectError(error.Ambiguous, env.open(&b));
    // Merely one after the other is an archive with something in front.
    std.mem.writeInt(u16, bytes[infozip.len - 2 ..][0..2], 0, .little);
    const z = try env.open(&b);
    try t.expectEqual(infozip.len, z.before);
    try t.expectEqualStrings("test.txt", z.entries[0].name);
    _ = try env.read(&z, &z.entries[1]);
}

test "the directory is bounded" {
    var env: Env = try .init();
    defer env.deinit();
    const bytes: []const u8 = go_test;
    const src = zip.memorySource(&bytes);
    try t.expectError(error.DirectoryTooLarge, zip.Archive.open(env.arena.allocator(), src, .{ .max_directory = 167 }));
    _ = try zip.Archive.open(env.arena.allocator(), src, .{ .max_directory = 168 });
}

test "a wrong number of entries is refused" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    const copy = try a.dupe(u8, infozip);
    copy[copy.len - 14] += 1;
    copy[copy.len - 12] += 1;
    const bytes: []const u8 = copy;
    try t.expectError(error.BadDirectory, env.open(&bytes));
}

test "names that may be used" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [256]u8 = @splat('x');
    for ([_]struct { []const u8, zip.PathError![]const u8 }{
        .{ "a/b", "a/b" },
        .{ "/etc/passwd", "etc/passwd" },
        .{ "//a//./b/", "a/b" },
        .{ "..", error.Climbs },
        .{ "../a", error.Climbs },
        .{ "a/../b", error.Climbs },
        .{ "a/..", error.Climbs },
        .{ "a/b/../../../c", error.Climbs },
        .{ "...", "..." },
        .{ "..a/b..", "..a/b.." },
        .{ "a\x00b", error.Nul },
        .{ "", error.Empty },
        .{ "./", error.Empty },
        .{ &long, error.TooLong },
        .{ long[0..255], long[0..255] },
    }) |c| {
        errdefer std.debug.print("for {s}\n", .{c[0]});
        if (c[1]) |want| try t.expectEqualStrings(want, try zip.safePath(a, c[0])) else |want| try t.expectError(want, zip.safePath(a, c[0]));
    }
    var many: std.ArrayListUnmanaged(u8) = .empty;
    for (0..2049) |_| try many.appendSlice(a, "a/");
    try t.expectError(error.TooLong, zip.safePath(a, many.items));
}

test "links that stay below the directory" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "l", "f", true },
        .{ "a/l", "../f", true },
        .{ "a/b/l", "../../f", true },
        .{ "a/b/l", ".././../f", true },
        .{ "l", "a/b/", true },
        .{ "l", ".", true },
        .{ "l", "", false },
        .{ "l", "..", false },
        .{ "a/l", "../..", false },
        .{ "a/l", "../../a", false },
        .{ "l", "/etc", false },
        .{ "l", "//etc", false },
        // Harmless on paper; but "a" may be a link to "." or to anywhere deeper.
        .{ "l", "a/..", false },
        .{ "b/l", "a/../..", false },
        .{ "b/l", "a/..", false },
        .{ "l", "a\x00", false },
    }) |c| {
        errdefer std.debug.print("{s} -> {s}\n", .{ c[0], c[1] });
        try t.expectEqual(c[2], zip.linkStays(c[0], c[1]));
    }
}

test "sizes that deflate cannot reach" {
    var env: Env = try .init();
    defer env.deinit();
    const bytes: []const u8 = @embedFile("testdata/cpython.zip");
    const z = try env.open(&bytes);
    var e = z.entries[1];
    try t.expect(!zip.impossible(&e));
    e.size = e.csize * 1032;
    try t.expect(!zip.impossible(&e));
    e.size += 1;
    try t.expect(zip.impossible(&e));
    // The best that zlib does, 5 GiB of zeros, is possible.
    var sparse: Sparse = try .unpack(env.arena.allocator(), vector("go/zip64/infozip-deflate-zeros-5g.zsparse"));
    const y = try zip.Archive.open(env.arena.allocator(), sparse.source(), .{});
    try t.expect(!zip.impossible(&y.entries[0]));
}

test "code page 437 and separators of Windows" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    var b: Build = .{ .out = .init(a) };
    // CPython: bytes(range(0x80, 0x100)).decode("cp437") begins and ends so.
    try b.add(.{ .name = "\x80\x9d\xe1\xff", .host = 0 }, "");
    try b.add(.{ .name = "a\\b", .host = 0 }, "");
    try b.add(.{ .name = "a\\b", .host = 3 }, "");
    try b.add(.{ .name = "a/b\\c", .host = 0 }, "");
    const bytes: []const u8 = try b.end();
    const z = try env.open(&bytes);
    try t.expectEqualStrings("Ç¥ß\u{a0}", z.entries[0].name);
    try t.expectEqualStrings("a/b", z.entries[1].name);
    try t.expectEqualStrings("a\\b", z.entries[2].name);
    try t.expectEqualStrings("a/b\\c", z.entries[3].name);
}

test "the Unicode Path field counts only for the name it was made from" {
    var env: Env = try .init();
    defer env.deinit();
    const a = env.arena.allocator();
    var good: [11]u8 = "up\x07\x00\x01....\xc3\xa9".*;
    std.mem.writeInt(u32, good[5..9], std.hash.Crc32.hash("?"), .little);
    var b: Build = .{ .out = .init(a) };
    try b.add(.{ .name = "?", .extra_central = &good }, "");
    try b.add(.{ .name = "!", .extra_central = &good }, "");
    const bytes: []const u8 = try b.end();
    const z = try env.open(&bytes);
    try t.expectEqualStrings("é", z.entries[0].name);
    try t.expectEqualStrings("!", z.entries[1].name);
}

test "the descriptor is that of the program that made dd.zip" {
    var env: Env = try .init();
    defer env.deinit();
    const bytes: []const u8 = @embedFile("testdata/go/dd.zip");
    const z = try env.open(&bytes);
    const e = &z.entries[0];
    var b: [16]u8 = undefined;
    var w: Writer = .fixed(&b);
    try zip.writeDescriptor(&w, &.{ .name = "", .crc = e.crc, .csize = e.csize, .size = e.size });
    try t.expectEqualSlices(u8, bytes[@intCast(e.limit - 16)..@intCast(e.limit)], w.buffered());
}

test "the order of ZIP64 numbers" {
    // APPNOTE 4.5.3: original size, compressed size, offset, each only if it is needed.
    var b: [128]u8 = undefined;
    var w: Writer = .fixed(&b);
    try zip.writeCentral(&w, &.{ .name = "n", .size = 1 << 40, .csize = 1 << 39, .offset = 1 << 38, .zip64 = true });
    const f = zip.field(w.buffered()[47..], 1).?;
    try t.expectEqual(24, f.len);
    for ([_]u64{ 1 << 40, 1 << 39, 1 << 38 }, 0..) |want, i| try t.expectEqual(want, std.mem.readInt(u64, f[i * 8 ..][0..8], .little));
}

/// Open and read everything; any error is fine, a crash or endless work is not.
fn chew(env: *Env, bytes: []const u8) void {
    _ = env.arena.reset(.retain_capacity);
    const z = env.open(&bytes) catch return;
    var budget: u64 = 1 << 22;
    for (z.entries) |*e| {
        _ = zip.safePath(env.arena.allocator(), e.name) catch {};
        _ = e.kind();
        _ = e.mtime();
        _ = zip.impossible(e);
        _ = z.localExtra(env.arena.allocator(), e) catch {};
        var none: Writer.Discarding = .init(&.{});
        z.extract(e, &none.writer, env.buffers) catch {};
        std.debug.assert(none.fullCount() <= e.size);
        budget = std.math.sub(u64, budget, none.fullCount()) catch return;
    }
}

test "damaged archives do no harm" {
    var env: Env = try .init();
    defer env.deinit();
    var prng: std.Random.DefaultPrng = .init(0x5a4950);
    const r = prng.random();
    for (vectors) |v| {
        if (!std.mem.endsWith(u8, v.name, ".zip")) continue;
        const bytes = v.bytes;
        const copy = try t.allocator.alloc(u8, bytes.len);
        defer t.allocator.free(copy);
        for (0..400) |round| {
            @memcpy(copy, bytes);
            for (0..1 + r.uintLessThan(usize, 6)) |_| {
                // The headers are at the end more often than not.
                const i = if (r.boolean()) r.uintLessThan(usize, copy.len) else copy.len - 1 - r.uintLessThan(usize, @min(copy.len, 200));
                copy[i] = switch (r.uintLessThan(u8, 4)) {
                    0 => 0,
                    1 => 0xff,
                    2 => copy[i] ^ @as(u8, 1) << r.int(u3),
                    else => r.int(u8),
                };
            }
            chew(&env, if (round % 8 == 0) copy[0..r.uintAtMost(usize, copy.len)] else copy);
        }
        for (0..@min(bytes.len, 300)) |n| chew(&env, bytes[n..]);
    }
}

test "fuzz" {
    const F = struct {
        fn one(_: void, s: *t.Smith) !void {
            var env: Env = try .init();
            defer env.deinit();
            var b: [4096]u8 = undefined;
            chew(&env, b[0..s.slice(&b)]);
        }
    };
    try t.fuzz({}, F.one, .{ .corpus = &.{ go_test, @embedFile("testdata/go/dd.zip"), @embedFile("testdata/go/zip64.zip") } });
}
