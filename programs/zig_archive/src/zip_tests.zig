const std = @import("std");
const zip = @import("zip.zig");
const listing = @import("listing.zig");
const vectors = @import("vectors");
const guard = @import("guard");
const t = std.testing;
const Io = std.Io;

fn vector(comptime set: []const u8, name: []const u8) []const u8 {
    for (@field(vectors, set)) |v| if (std.mem.eql(u8, v[0], name)) return v[1];
    unreachable;
}

fn expected(all: []const u8, name: []const u8) ![]const u8 {
    var buf: [128]u8 = undefined;
    const head = try std.fmt.bufPrint(&buf, "== {s}\n", .{name});
    const at = std.mem.indexOf(u8, all, head).? + head.len;
    return all[at..if (std.mem.indexOfPos(u8, all, at, "== ")) |i| i else all.len];
}

fn list(gpa: std.mem.Allocator, bytes: []const u8, cut: usize, options: zip.Options) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const buf = try gpa.alloc(u8, cut);
    defer gpa.free(buf);
    try listing.zipAll(gpa, &out.writer, .fixed(&bytes), buf, options);
    return out.toOwnedSlice();
}

test "archives of Info-ZIP, 7z, bsdtar and CPython" {
    for (vectors.made) |v| if (std.mem.endsWith(u8, v[0], ".zip")) for ([_]usize{ 7, 65536 }) |cut| {
        const got = try list(t.allocator, v[1], cut, .{});
        defer t.allocator.free(got);
        // Go has no Zstandard. The same files are in another of CPython's archives.
        const zstd = std.mem.eql(u8, v[0], "cpython-zstd.zip");
        const want = try expected(vectors.made_expected, if (zstd) "cpython-pipe.zip" else v[0]);
        try t.expectEqualStrings(want, if (zstd) got[0..want.len] else got);
    };
}

/// Of the archives with which Go tests its reader, those that are refused here.
const refused = [_]struct { []const u8, zip.Error }{
    .{ "comment-truncated.zip", error.NotZip },
    .{ "test-badbase.zip", error.Ambiguous },
    .{ "test-baddirsz.zip", error.Ambiguous },
    .{ "test-trailing-junk.zip", error.TrailingData },
    .{ "test-prefix.zip", error.TrailingData },
    .{ "readme.zip", error.TrailingData },
};

test "archives of Go" {
    next: for (vectors.go) |v| if (std.mem.endsWith(u8, v[0], ".zip")) {
        for (refused) |r| if (std.mem.eql(u8, r[0], v[0])) {
            try t.expectError(r[1], list(t.allocator, v[1], 4096, .{}));
            continue :next;
        };
        // Unix without a mode, where Go leaves directories at 666.
        if (std.mem.eql(u8, v[0], "dupdir.zip")) continue;
        const got = try list(t.allocator, v[1], 4096, .{});
        defer t.allocator.free(got);
        try t.expectEqualStrings(try expected(vectors.go_expected, v[0]), got);
    };
    for ([_][]const u8{ "test-trailing-junk.zip", "test-prefix.zip", "readme.zip" }) |name| {
        const got = try list(t.allocator, vector("go", name), 4096, .{ .allow_trailing = true });
        defer t.allocator.free(got);
        try t.expectEqualStrings(try expected(vectors.go_expected, name), got);
    }
}

test "a large window for small contents" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const b: []const u8 = try make(arena.allocator(), &.{zstdEntry("\x28\xb5\x2f\xfd\x00\x88\x29\x00\x00hello")});
    var z: zip.Reader = try .init(t.allocator, .fixed(&b), .{});
    defer z.deinit();
    var room: std.heap.FixedBufferAllocator = .init(try arena.allocator().alloc(u8, 1 << 20));
    try t.expectEqualStrings("hello", try z.readAlloc(room.allocator(), &z.entries[0], 5));
}

fn times(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        @setEvalBranchQuota(200000);
        var b: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(b[i * s.len ..][0..s.len], s);
        const c = b;
        break :blk &c;
    };
}

// ── Archives made by hand ───────────────────────────────────────────────────

const Spec = struct {
    name: []const u8 = "a",
    data: []const u8 = "hello",
    method: u16 = 0,
    flags: u16 = 0,
    crc: ?u32 = null,
    size: ?u32 = null,
    compressed: ?u32 = null,
    extra: []const u8 = "",
    /// Behind the data.
    tail: []const u8 = "",
    host: u8 = 3,
    external: u32 = 0o100644 << 16,
    disk: u16 = 0,
    offset: ?u32 = null,
    dos: u32 = 0x5021_0000,
    /// What the local header has instead.
    l_name: ?[]const u8 = null,
    l_method: ?u16 = null,
    l_flags: ?u16 = null,
    l_crc: ?u32 = null,
    l_size: ?u32 = null,
    l_compressed: ?u32 = null,
    l_extra: []const u8 = "",
    l_sig: u32 = 0x04034b50,
};

fn make(a: std.mem.Allocator, specs: []const Spec) ![]u8 {
    var out: Io.Writer.Allocating = .init(a);
    var dir: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const d = &dir.writer;
    for (specs) |s| {
        const at: u32 = @intCast(out.written().len);
        const n: u32 = @intCast(s.data.len);
        const crc = s.crc orelse std.hash.Crc32.hash(s.data);
        const name = s.l_name orelse s.name;
        try w.writeInt(u32, s.l_sig, .little);
        for ([_]u16{ 20, s.l_flags orelse s.flags, s.l_method orelse s.method }) |x| try w.writeInt(u16, x, .little);
        for ([_]u32{ s.dos, s.l_crc orelse crc, s.l_compressed orelse n, s.l_size orelse s.size orelse n }) |x| try w.writeInt(u32, x, .little);
        for ([_]usize{ name.len, s.l_extra.len }) |x| try w.writeInt(u16, @intCast(x), .little);
        for ([_][]const u8{ name, s.l_extra, s.data, s.tail }) |x| try w.writeAll(x);

        try d.writeInt(u32, 0x02014b50, .little);
        for ([_]u16{ @as(u16, s.host) << 8 | 20, 20, s.flags, s.method }) |x| try d.writeInt(u16, x, .little);
        for ([_]u32{ s.dos, crc, s.compressed orelse n, s.size orelse n }) |x| try d.writeInt(u32, x, .little);
        for ([_]usize{ s.name.len, s.extra.len, 0, s.disk, 0 }) |x| try d.writeInt(u16, @intCast(x), .little);
        for ([_]u32{ s.external, s.offset orelse at }) |x| try d.writeInt(u32, x, .little);
        try d.writeAll(s.name);
        try d.writeAll(s.extra);
    }
    const at = out.written().len;
    try w.writeAll(dir.written());
    try w.writeAll("PK\x05\x06\x00\x00\x00\x00");
    for (0..2) |_| try w.writeInt(u16, @intCast(specs.len), .little);
    for ([_]usize{ dir.written().len, at }) |x| try w.writeInt(u32, @intCast(x), .little);
    try w.writeInt(u16, 0, .little);
    return out.written();
}

/// Everything that can be checked.
fn check(gpa: std.mem.Allocator, bytes: []const u8, options: zip.Options) zip.Error!void {
    var z: zip.Reader = try .init(gpa, .fixed(&bytes), options);
    defer z.deinit();
    for (z.entries) |*e| gpa.free(try z.readAlloc(gpa, e, 1 << 20));
    _ = try z.unlisted();
}

const hello_deflated = "\xcb\x48\xcd\xc9\xc9\x07\x00"; // Python: zlib.compress(b"hello", wbits=-15)
const hello_crc = 0x3610a686;
const crc_le = "\x86\xa6\x10\x36";

fn zstdEntry(comptime data: []const u8) Spec {
    return .{ .method = 93, .data = data, .crc = hello_crc, .size = 5 };
}

test "entries that are refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ones = 0xffffffff;
    const good = [_]Spec{
        .{},
        .{ .method = 8, .data = hello_deflated, .crc = hello_crc, .size = 5 },
        // Descriptors in all four forms, and one that repeats what the header has.
        .{ .flags = 8, .l_crc = 0, .l_size = 0, .l_compressed = 0, .tail = "PK\x07\x08" ++ crc_le ++ "\x05\x00\x00\x00" ++ "\x05\x00\x00\x00" },
        .{ .flags = 8, .l_crc = 0, .l_size = 0, .l_compressed = 0, .tail = crc_le ++ "\x05\x00\x00\x00\x05\x00\x00\x00" },
        .{ .flags = 8, .l_crc = 0, .l_size = 0, .l_compressed = 0, .tail = "PK\x07\x08" ++ crc_le ++ "\x05\x00\x00\x00\x00\x00\x00\x00\x05\x00\x00\x00\x00\x00\x00\x00" },
        .{ .flags = 8, .tail = crc_le ++ "\x05\x00\x00\x00\x00\x00\x00\x00\x05\x00\x00\x00\x00\x00\x00\x00" },
        // ZIP64 in both headers.
        .{ .size = ones, .compressed = ones, .offset = ones, .l_size = ones, .l_compressed = ones, .extra = "\x01\x00\x18\x00\x05" ++ times("\x00", 7) ++ "\x05" ++ times("\x00", 7) ++ times("\x00", 8), .l_extra = "\x01\x00\x10\x00\x05" ++ times("\x00", 7) ++ "\x05" ++ times("\x00", 7) },
        .{ .disk = 0xffff, .extra = "\x01\x00\x04\x00\x00\x00\x00\x00" },
        // A list of fields that ends in damage.
        .{ .extra = "\x55\x54\xff\x00", .l_extra = "\x00\x00\x00" },
    };
    for (good) |s| try check(t.allocator, try make(a, &.{s}), .{});

    const bad = [_]struct { zip.Error, Spec }{
        .{ error.BadHeader, .{ .l_sig = 0x04034b51 } },
        .{ error.Ambiguous, .{ .l_name = "b" } },
        .{ error.Ambiguous, .{ .l_name = "ab" } },
        .{ error.Ambiguous, .{ .name = times("x", 300), .l_name = times("x", 299) ++ "y" } },
        .{ error.Ambiguous, .{ .l_method = 8 } },
        .{ error.Ambiguous, .{ .l_flags = 1 } },
        .{ error.Ambiguous, .{ .l_flags = 1 << 11 } },
        .{ error.Ambiguous, .{ .l_flags = 1 << 13 } },
        .{ error.Ambiguous, .{ .l_crc = 1 } },
        .{ error.Ambiguous, .{ .l_size = 6 } },
        .{ error.Ambiguous, .{ .l_compressed = 4 } },
        // Zeros are for descriptors only.
        .{ error.Ambiguous, .{ .l_size = 0 } },
        .{ error.Ambiguous, .{ .flags = 8, .l_size = 4, .tail = crc_le ++ "\x05\x00\x00\x00\x05\x00\x00\x00" } },
        .{ error.Ambiguous, .{ .flags = 8 } },
        .{ error.Ambiguous, .{ .flags = 8, .tail = "PK\x07\x08" ++ crc_le ++ "\x05\x00\x00\x00\x06\x00\x00\x00" } },
        .{ error.Ambiguous, .{ .flags = 8, .tail = "PK\x07\x08" ++ crc_le ++ "\x06\x00\x00\x00\x05\x00\x00\x00" } },
        .{ error.Ambiguous, .{ .flags = 8, .tail = "PK\x07\x08\x00\x00\x00\x00\x05\x00\x00\x00\x05\x00\x00\x00" } },
        // ZIP64: other sizes than the directory's, too short, twice.
        .{ error.Ambiguous, .{ .l_size = ones, .l_extra = "\x01\x00\x08\x00\x06" ++ times("\x00", 7) } },
        .{ error.BadHeader, .{ .l_size = ones, .l_extra = "\x01\x00\x04\x00\x05\x00\x00\x00" } },
        .{ error.BadHeader, .{ .size = ones, .extra = "\x01\x00\x04\x00\x05\x00\x00\x00" } },
        .{ error.BadHeader, .{ .disk = 0xffff, .extra = "\x01\x00\x02\x00\x00\x00" } },
        .{ error.Ambiguous, .{ .extra = "\x01\x00\x00\x00\x01\x00\x00\x00" } },
        .{ error.Ambiguous, .{ .l_extra = "\x01\x00\x00\x00\x01\x00\x00\x00" } },
        .{ error.Overlap, .{ .offset = ones, .extra = "\x01\x00\x08\x00" ++ times("\xff", 8) } },
        // Another name for some programs.
        .{ error.Ambiguous, .{ .extra = "\x75\x70\x00\x00\x75\x70\x00\x00" } },
        .{ error.Ambiguous, .{ .name = "\x82", .l_extra = "\x75\x70\x07\x00\x01\x81\x0d\xb4\xd1\xc3\xa9" } },
        .{ error.Ambiguous, .{ .name = "\x82", .extra = "\x75\x70\x07\x00\x01\x81\x0d\xb4\xd1\xc3\xa9", .l_extra = "\x75\x70\x07\x00\x01\x81\x0d\xb4\xd1\xc3\xa8" } },
        .{ error.Ambiguous, .{ .name = "\x82", .extra = "\x75\x70\x07\x00\x01\x81\x0d\xb4\xd1\xc3\xa9", .l_extra = "\x75\x70\x08\x00\x01\x81\x0d\xb4\xd1\xc3\xa9c" } },
        .{ error.BadHeader, .{ .name = "" } },
        .{ error.BadHeader, .{ .name = "a\x00b" } },
        .{ error.BadHeader, .{ .extra = "\x75\x70\x08\x00\x01\x43\xbe\xb7\xe8b\x00c" } },
        .{ error.Unsupported, .{ .disk = 1 } },
        .{ error.Unsupported, .{ .method = 12 } },
        .{ error.Encrypted, .{ .flags = 1 } },
        .{ error.Encrypted, .{ .flags = 1 << 13 } },
        // Contents.
        .{ error.BadChecksum, .{ .crc = 1 } },
        .{ error.WrongSize, .{ .size = 4 } },
        .{ error.WrongSize, .{ .size = 6 } },
        .{ error.WrongSize, .{ .method = 8, .data = hello_deflated, .crc = hello_crc, .size = 4 } },
        .{ error.WrongSize, .{ .method = 8, .data = hello_deflated, .crc = hello_crc, .size = 6 } },
        .{ error.WrongSize, .{ .method = 8, .data = hello_deflated, .crc = hello_crc, .size = 7 * 1032 + 1 } },
        .{ error.WrongSize, .{ .method = 8, .data = hello_deflated ++ "x", .crc = hello_crc, .size = 5 } },
        .{ error.Truncated, .{ .method = 8, .data = hello_deflated[0..5], .crc = hello_crc, .size = 5 } },
        .{ error.Corrupt, .{ .method = 8, .data = "\x07\x00", .crc = hello_crc, .size = 5 } },
        .{ error.WrongSize, .{ .method = 8, .data = "", .crc = 0, .size = 5 } },
        .{ error.Truncated, .{ .method = 8, .data = "", .crc = 0, .size = 0 } },
        // `printf hello | zstd --no-check`, and damaged.
        .{ error.WrongSize, .{ .method = 93, .data = "\x28\xb5\x2f\xfd\x00\x58\x29\x00\x00hello", .crc = hello_crc, .size = 4 } },
        .{ error.Truncated, zstdEntry("\x28\xb5\x2f\xfd\x00\x58\x29\x00\x00hell") },
        .{ error.Corrupt, zstdEntry("\x28\xb5\x2f\xfd\x00\x58\x2f\x00\x00hello") },
        .{ error.LimitExceeded, zstdEntry("\x28\xb5\x2f\xfd\x00\xa0\x29\x00\x00hello") },
    };
    for (bad, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try t.expectError(x[0], check(t.allocator, try make(a, &.{x[1]}), .{}));
    }
    try check(t.allocator, try make(a, &.{zstdEntry("\x28\xb5\x2f\xfd\x00\x58\x29\x00\x00hello")}), .{});
    // An error stays.
    const b: []const u8 = try make(a, &.{.{ .crc = 1 }});
    var z: zip.Reader = try .init(t.allocator, .fixed(&b), .{});
    defer z.deinit();
    const c: *zip.Contents = try .open(t.allocator, &z, &z.entries[0]);
    defer c.close();
    var buf: [3]u8 = undefined;
    try t.expectEqual(3, try c.read(&buf));
    try t.expectError(error.BadChecksum, c.read(&buf));
    try t.expectError(error.BadChecksum, c.read(&buf));
}

test "entries that share bytes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try check(t.allocator, try make(a, &.{ .{}, .{ .name = "b" } }), .{});
    for ([_][2]Spec{
        .{ .{}, .{ .offset = 0 } },
        // The second is within the first's data, as in the bombs without recursion.
        .{ .{ .compressed = 41, .size = 41 }, .{ .name = "b" } },
        .{ .{}, .{ .name = "b", .compressed = 6, .size = 6 } },
        .{ .{}, .{ .name = "b", .offset = 40 } },
        // Only the local header tells that it reaches into the next.
        .{ .{ .l_extra = "" }, .{ .name = "b", .offset = 35 } },
    }) |s| try t.expectError(error.Overlap, check(t.allocator, try make(a, &s), .{}));
    const b = try make(a, &.{ .{}, .{ .name = "b" } });
    b[28] = 1;
    try t.expectError(error.Overlap, check(t.allocator, b, .{}));

    // What is between entries is told of.
    const c: []const u8 = try make(a, &.{ .{ .tail = "PK\x03\x04 hidden" }, .{ .name = "b" } });
    var z: zip.Reader = try .init(t.allocator, .fixed(&c), .{});
    defer z.deinit();
    try t.expectEqual(11, try z.unlisted());
    try t.expect((try z.find("b")).? == &z.entries[1]);
    try t.expectEqual(null, try z.find("c"));
    const d: []const u8 = try make(a, &.{ .{}, .{} });
    var z2: zip.Reader = try .init(t.allocator, .fixed(&d), .{});
    defer z2.deinit();
    try t.expectError(error.Ambiguous, z2.find("a"));
    try t.expectError(error.LimitExceeded, z2.readAlloc(t.allocator, &z2.entries[0], 4));
}

fn patched(a: std.mem.Allocator, from: []const u8, at: usize, to: []const u8) ![]u8 {
    const b = try a.dupe(u8, from);
    @memcpy(b[at..][0..to.len], to);
    return b;
}

test "end records that are refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try make(a, &.{ .{}, .{ .name = "b" } });
    const end = g.len - 22;
    const dir = end - 2 * 47;
    for ([_]struct { zip.Error, []const u8 }{
        .{ error.NotZip, "" },
        .{ error.NotZip, g[0..21] },
        .{ error.NotZip, g[0 .. g.len - 1] },
        .{ error.NotZip, try patched(a, g, g.len - 2, "\x01") },
        .{ error.TrailingData, try std.mem.concat(a, u8, &.{ g, "x" }) },
        .{ error.Unsupported, try patched(a, g, end + 4, "\x01") },
        .{ error.Unsupported, try patched(a, g, end + 6, "\x01") },
        .{ error.Unsupported, try patched(a, g, end + 8, "\x01") },
        .{ error.BadHeader, try patched(a, g, end + 8, "\x01\x00\x01") },
        .{ error.BadHeader, try patched(a, g, end + 8, "\x03\x00\x03") },
        .{ error.BadHeader, try patched(a, g, end + 14, "\x01") },
        .{ error.BadHeader, try patched(a, g, end + 18, "\x01") },
        .{ error.BadHeader, try patched(a, g, end + 12, "\x5f") },
        .{ error.BadHeader, try patched(a, g, dir, "x") },
        // The name of the last entry goes beyond the directory.
        .{ error.BadHeader, try patched(a, g, end - 47 + 28, "\x02") },
        // Two archives in one, with the directory of the first where the offset says.
        .{ error.Ambiguous, try patched(a, try std.mem.concat(a, u8, &.{ g, g }), 2 * g.len - 6, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(dir)))) },
        // A comment that is an end record, and one that only begins like one.
        .{ error.Ambiguous, try patched(a, try std.mem.concat(a, u8, &.{ g, g[end..] }), g.len - 2, "\x16") },
        .{ error.Ambiguous, try patched(a, try std.mem.concat(a, u8, &.{ g, "PK\x05\x06" ++ times("\x01", 20) }), g.len - 2, "\x18") },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try t.expectError(x[0], check(t.allocator, x[1], .{}));
    }
    try t.expectError(error.LimitExceeded, check(t.allocator, g, .{ .max_directory = 93 }));
    try check(t.allocator, g, .{ .max_directory = 94, .max_entries = 2 });
    try t.expectError(error.LimitExceeded, check(t.allocator, g, .{ .max_entries = 1 }));
    const far = try make(a, &.{.{ .offset = 0xffffffff, .extra = "\x01\x00\x08\x00" ++ times("\xff", 8) }});
    try t.expectError(error.BadHeader, check(t.allocator, try std.mem.concat(a, u8, &.{ "in front", far }), .{}));
    // With something in front, offsets are too small by its size.
    const front: []const u8 = try std.mem.concat(a, u8, &.{ "#!/bin/sh\n", g });
    var z: zip.Reader = try .init(t.allocator, .fixed(&front), .{});
    defer z.deinit();
    try t.expectEqual(10, z.before);
    try t.expectEqual(0, try z.unlisted());
    const b = try z.readAlloc(t.allocator, &z.entries[1], 5);
    defer t.allocator.free(b);
    try t.expectEqualStrings("hello", b);
}

test "names" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var high: [128]u8 = undefined;
    for (&high, 0x80..) |*c, i| c.* = @intCast(i);
    // CPython: bytes(range(128, 256)).decode("cp437")
    const cp437 = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}";
    const of_a = "\x75\x70\x07\x00\x01\x43\xbe\xb7\xe8\xc3\xa9"; // zlib.crc32(b"a") and "é"
    const field = "\x75\x70\x07\x00\x01\x81\x0d\xb4\xd1\xc3\xa9"; // zlib.crc32(b"\x82") and "é"
    for ([_]struct { Spec, []const u8 }{
        .{ .{ .name = &high, .host = 0 }, cp437 },
        .{ .{ .name = &high, .host = 3 }, &high },
        .{ .{ .name = &high, .host = 19 }, &high },
        .{ .{ .name = &high, .host = 0, .flags = 1 << 11 }, &high },
        .{ .{ .name = "\x82", .extra = field, .l_extra = field }, "é" },
        // The sum is of another name, which was changed since.
        .{ .{ .name = "b", .extra = field, .l_extra = field }, "b" },
        .{ .{ .extra = "\x75\x70\x07\x00\x02\x43\xbe\xb7\xe8\xc3\xa9" }, "a" },
        .{ .{ .extra = "\x75\x70\x07\x00\x01\x43\xbe\xb7\xe8\xc3\x28" }, "a" },
        .{ .{ .name = "a\\b", .host = 0 }, "a/b" },
        .{ .{ .name = "a\\b/c", .host = 0 }, "a\\b/c" },
        .{ .{ .name = "a\\b", .host = 3 }, "a\\b" },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const b: []const u8 = try make(a, &.{x[0]});
        var z: zip.Reader = try .init(t.allocator, .fixed(&b), .{});
        defer z.deinit();
        try t.expectEqualStrings(x[1], z.entries[0].name);
        try t.expectEqualStrings(x[0].name, z.entries[0].raw_name);
    }
    // Two names that programs would choose from.
    const as_a = "\x75\x70\x06\x00\x01\x81\x0d\xb4\xd1\x61"; // "\x82" as "a"
    const as_dir = "\x75\x70\x09\x00\x01\x81\x0d\xb4\xd1\xc3\xa9\x2f\x61"; // "\x82" as "é/a"
    for ([_]Spec{
        .{ .extra = of_a, .l_extra = of_a },
        .{ .name = "\x82", .extra = field, .l_extra = field, .flags = 1 << 11 },
        .{ .name = "\x82", .extra = as_a, .l_extra = as_a },
        .{ .name = "\x82", .extra = as_dir, .l_extra = as_dir },
    }) |x| {
        const b: []const u8 = try make(a, &.{x});
        try t.expectError(error.Ambiguous, zip.Reader.init(t.allocator, .fixed(&b), .{}));
    }
}

test "kinds and times" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Spec, zip.Kind, ?i64 }{
        .{ .{}, .file, null },
        .{ .{ .external = 0 }, .file, null },
        .{ .{ .external = 0o120777 << 16 }, .symlink, null },
        .{ .{ .external = 0o120777 << 16, .host = 0 }, .file, null },
        .{ .{ .external = 0o010644 << 16 }, .other, null },
        .{ .{ .name = "a/" }, .other, null },
        .{ .{ .name = "a/", .data = "" }, .other, null },
        .{ .{ .name = "a/", .data = "", .external = 0o040755 << 16 }, .dir, null },
        .{ .{ .name = "a/", .external = 0o040755 << 16 }, .other, null },
        .{ .{ .name = "a/", .data = "", .host = 0 }, .dir, null },
        .{ .{ .data = "", .external = 0o040755 << 16 }, .dir, null },
        .{ .{ .external = 0o040755 << 16 }, .other, null },
        .{ .{ .extra = "\x55\x54\x05\x00\x01\xff\xff\xff\xff" }, .file, -1 },
        .{ .{ .extra = "\x55\x54\x05\x00\x02\xff\xff\xff\xff" }, .file, null },
        .{ .{ .extra = "\x55\x54\x01\x00\x01" }, .file, null },
        .{ .{ .extra = "\x55\x58\x08\x00\x01\x00\x00\x00\x02\x00\x00\x00" }, .file, 2 },
        // 1601 and 1970, from the difference that Microsoft gives.
        .{ .{ .extra = "\x0a\x00\x20\x00\x00\x00\x00\x00\x01\x00\x18\x00" ++ times("\x00", 24) }, .file, -11644473600 },
        .{ .{ .extra = "\x0a\x00\x20\x00\x00\x00\x00\x00\x01\x00\x18\x00" ++ "\x00\x80\x3e\xd5\xde\xb1\x9d\x01" ++ times("\x00", 16) }, .file, 0 },
        .{ .{ .extra = "\x0a\x00\x20\x00\x00\x00\x00\x00\x01\x00\x18\x00" ++ times("\xff", 24) }, .file, 1833029933770 },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const b: []const u8 = try make(a, &.{x[0]});
        var z: zip.Reader = try .init(t.allocator, .fixed(&b), .{});
        defer z.deinit();
        try t.expectEqual(x[1], z.entries[0].kind());
        try t.expectEqual(x[2], z.entries[0].mtime());
    }
}

// ── Writing ─────────────────────────────────────────────────────────────────

const methods = [_]@FieldType(zip.New, "method"){ .stored, .deflate, .zstd };

test "what is written is read again" {
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: zip.Writer = .init(t.allocator, &out.writer);
    defer w.deinit();
    var data: [200000]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    for (&data, 0..) |*c, i| c.* = if (i < 5000) prng.random().int(u8) else @truncate(i / 100);
    const sizes = [_]usize{ 0, 1, 5000, 65536, data.len };
    for (methods) |m| for (sizes) |n| {
        try w.add(.{ .name = "add", .method = m, .mtime = 1766690000, .mode = 0o4751 }, data[0..n]);
        for ([_]?u64{ n, null }) |known| {
            try w.begin(.{ .name = "größe", .method = m, .level = 1, .comment = "of it" }, known);
            var at: usize = 0;
            while (at < n) {
                const k = @min(n - at, 777);
                try w.write(data[at..][0..k]);
                at += k;
            }
            try w.end();
        }
    };
    try w.add(.{ .name = "d/", .kind = .dir, .mtime = -5 }, "");
    try w.add(.{ .name = "l", .kind = .symlink, .method = .zstd }, "d/" ++ times("x", 100));
    try w.finish("the end");

    const b: []const u8 = out.written();
    var z: zip.Reader = try .init(t.allocator, .fixed(&b), .{});
    defer z.deinit();
    try t.expectEqualStrings("the end", z.comment);
    try t.expectEqual(0, try z.unlisted());
    try t.expectEqual(3 * 3 * sizes.len + 2, z.entries.len);
    for (z.entries[0 .. 9 * sizes.len], 0..) |*e, i| {
        const n = sizes[i / 3 % sizes.len];
        const got = try z.readAlloc(t.allocator, e, data.len);
        defer t.allocator.free(got);
        try t.expectEqualSlices(u8, data[0..n], got);
        if (i % 3 == 0) {
            try t.expectEqual(1766690000, e.mtime());
            try t.expectEqual(0o104751, e.mode());
            // Not larger than it was.
            try t.expect(e.compressed <= n);
        } else {
            try t.expectEqualStrings("größe", e.name);
            try t.expectEqualStrings("of it", e.comment);
            try t.expectEqual(1 << 11 | 1 << 3, e.flags);
        }
        if (n > 65536) try t.expect((e.compressed < n / 4) == (i >= 3 * sizes.len));
    }
    const d = z.entries[z.entries.len - 2];
    try t.expectEqual(zip.Kind.dir, d.kind());
    try t.expectEqual(null, d.mtime());
    try t.expectEqual(315532800, zip.DosTime.from(d.dos).seconds());
    const l = z.entries[z.entries.len - 1];
    try t.expectEqual(zip.Kind.symlink, l.kind());
    try t.expectEqual(zip.Method.stored, l.method);
    try t.expectEqual(0o120777, l.mode());
}

/// Zeros, and then what is in memory.
const Far = struct {
    zeros: u64,
    bytes: []const u8,

    fn at(ctx: *anyopaque, from: u64, buf: []u8) error{ReadFailed}!void {
        const f: *const Far = @ptrCast(@alignCast(ctx));
        for (buf, from..) |*c, i| c.* = if (i < f.zeros) 0 else f.bytes[@intCast(i - f.zeros)];
    }

    fn source(f: *Far) zip.Source {
        return .{ .ctx = f, .size = f.zeros + f.bytes.len, .readAt = at };
    }
};

test "ZIP64" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // An entry that begins beyond 4 GiB.
    var out: Io.Writer.Allocating = .init(a);
    var w: zip.Writer = .init(t.allocator, &out.writer);
    defer w.deinit();
    w.at = 5 << 30;
    try w.add(.{ .name = "far", .mtime = 7 }, "hello");
    try w.finish("");
    var far: Far = .{ .zeros = 5 << 30, .bytes = out.written() };
    var z: zip.Reader = try .init(t.allocator, far.source(), .{});
    defer z.deinit();
    try t.expectEqual(5 << 30, z.entries[0].offset);
    try t.expectEqual(5 << 30, try z.unlisted());
    try t.expectEqual(7, z.entries[0].mtime());
    const got = try z.readAlloc(t.allocator, &z.entries[0], 5);
    defer t.allocator.free(got);
    try t.expectEqualStrings("hello", got);

    // More entries than 16 bits count.
    var out2: Io.Writer.Allocating = .init(a);
    var w2: zip.Writer = .init(t.allocator, &out2.writer);
    defer w2.deinit();
    for (0..65535) |_| try w2.add(.{ .name = "a", .method = .stored }, "");
    try w2.finish("");
    const g: []const u8 = out2.written();
    var z2: zip.Reader = try .init(t.allocator, .fixed(&g), .{});
    defer z2.deinit();
    try t.expectEqual(65535, z2.entries.len);

    const end = g.len - 22;
    const locator = end - 20;
    const big = locator - 56;
    const dir_len = std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(65535 * 47)));
    for ([_]struct { ?zip.Error, usize, []const u8 }{
        .{ null, end + 12, "\xff\xff\xff\xff\xff\xff\xff\xff" },
        .{ null, end + 12, &dir_len },
        .{ error.Ambiguous, end + 10, "\xfe" },
        .{ error.Ambiguous, end + 12, "\x01" },
        .{ error.Ambiguous, end + 16, "\x01" },
        .{ error.Unsupported, locator + 4, "\x01" },
        .{ error.Unsupported, locator + 16, "\x02" },
        // Not where it should be, but where it usually is.
        .{ null, locator + 8, "\x00" },
        .{ null, locator + 15, "\x01" },
        .{ error.BadHeader, big, "x" },
        .{ error.BadHeader, big + 4, "\x2b" },
        .{ error.BadHeader, big + 4, "\x2d" },
        .{ error.BadHeader, big + 4, times("\xff", 8) },
        .{ error.Unsupported, big + 16, "\x01" },
        .{ error.Unsupported, big + 20, "\x01" },
        .{ error.Unsupported, big + 24, "\x01" },
        .{ error.BadHeader, big + 24, times("\x00", 16) },
        .{ error.Ambiguous, big + 47, "\x01" },
        .{ error.Ambiguous, big + 55, "\x01" },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const b: []const u8 = try patched(a, g, x[1], x[2]);
        if (zip.Reader.init(t.allocator, .fixed(&b), .{})) |r| {
            var y = r;
            y.deinit();
            try t.expectEqual(null, x[0]);
        } else |e| try t.expectEqual(x[0], @as(?zip.Error, e));
        a.free(b);
    }
    // Where the end record leaves it to this one.
    for ([_]usize{ big + 47, big + 55 }) |at| {
        const b: []const u8 = try patched(a, try patched(a, g, end + 12, times("\xff", 8)), at, "\x01");
        try t.expectError(error.BadHeader, zip.Reader.init(t.allocator, .fixed(&b), .{}));
    }
}

test "what does not fit or makes no sense is not written" {
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: zip.Writer = .init(t.allocator, &out.writer);
    defer w.deinit();
    const long = times("x", 65536);
    for ([_]zip.New{
        .{ .name = "" },                .{ .name = long },                 .{ .name = "a\x00" }, .{ .name = "a/" },
        .{ .name = "a", .kind = .dir }, .{ .name = "a", .comment = long },
    }) |e| {
        try t.expectError(error.BadEntry, w.add(e, ""));
        try t.expectError(error.BadEntry, w.begin(e, 0));
    }
    try t.expectError(error.BadEntry, w.add(.{ .name = "a/", .kind = .dir }, "x"));
    try t.expectError(error.BadEntry, w.add(.{ .name = "a", .kind = .symlink }, ""));
    try t.expectError(error.BadEntry, w.begin(.{ .name = "a", .kind = .symlink }, 0));
    try t.expectError(error.WrongSize, w.write("x"));
    try t.expectError(error.WrongSize, w.end());
    try w.begin(.{ .name = "a" }, 2);
    try t.expectError(error.WrongSize, w.add(.{ .name = "b" }, ""));
    try t.expectError(error.WrongSize, w.begin(.{ .name = "b" }, 0));
    try t.expectError(error.WrongSize, w.finish(""));
    try t.expectError(error.WrongSize, w.write("xyz"));
    try w.write("x");
    try t.expectError(error.WrongSize, w.end());
    try w.write("y");
    try w.end();
    try t.expectError(error.BadEntry, w.finish(long));
    const whole = out.written().len;
    try t.expectError(error.BadEntry, w.finish("PK\x05\x06"));
    // The number of the comment's bytes is "PK".
    var c: [0x4b50]u8 = @splat(6);
    c[0] = 5;
    try t.expectError(error.BadEntry, w.finish(&c));
    // The directory went out with every attempt; only the last counts.
    out.shrinkRetainingCapacity(whole);
    w.at = whole;
    try w.finish("x");
    const b: []const u8 = out.written();
    try check(t.allocator, b, .{});
    // Names that are neither ASCII nor UTF-8 stay as they are, without the flag.
    var o2: Io.Writer.Allocating = .init(t.allocator);
    defer o2.deinit();
    var w2: zip.Writer = .init(t.allocator, &o2.writer);
    defer w2.deinit();
    try w2.add(.{ .name = "\xff" }, "");
    try w2.finish("");
    const b2: []const u8 = o2.written();
    var z: zip.Reader = try .init(t.allocator, .fixed(&b2), .{});
    defer z.deinit();
    try t.expectEqualStrings("\xff", z.entries[0].name);
    try t.expectEqual(0, z.entries[0].flags);
}

// ── Whatever happens ────────────────────────────────────────────────────────

test "zip: guarded, whole and cut anywhere" {
    inline for (.{ guard.Place.end, guard.Place.start }) |place| {
        const g = comptime place.allocator();
        for ([_][]const u8{ "infozip.zip", "infozip-pipe.zip", "cpython-zstd.zip", "cpython-zip64.zip" }) |name| {
            const b = try g.dupe(u8, vector("made", name));
            defer g.free(b);
            g.free(try list(g, b, 100, .{}));
            var i: usize = 0;
            while (i < b.len) : (i += 7) {
                const c = try g.dupe(u8, b[0..i]);
                defer g.free(c);
                try t.expectError(error.NotZip, list(g, c, 100, .{}));
            }
        }
    }
}

fn everything(gpa: std.mem.Allocator, bytes: []const u8) !void {
    // The listing's writer only fails without memory.
    gpa.free(list(gpa, bytes, 100, .{}) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else e);
    var room: [4096]u8 = undefined;
    var out: Io.Writer = .fixed(&room);
    var w: zip.Writer = .init(gpa, &out);
    defer w.deinit();
    for (methods) |m| {
        try w.add(.{ .name = "a", .method = m, .level = 1 }, "aaaaaaaaaaaaaaaaaaaaaa");
        try w.begin(.{ .name = "b", .method = m, .level = 1 }, 1);
        try w.write("b");
        try w.end();
    }
    try w.finish("");
}

test "zip: memory that runs out" {
    try t.checkAllAllocationFailures(t.allocator, everything, .{vector("made", "cpython-zstd.zip")});
}

test "zip: a source or an output that fails" {
    const whole = vector("made", "infozip.zip");
    const Failing = struct {
        bytes: []const u8,
        left: usize,
        fn at(ctx: *anyopaque, from: u64, buf: []u8) error{ReadFailed}!void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            if (f.left == 0) return error.ReadFailed;
            f.left -= 1;
            @memcpy(buf, f.bytes[@intCast(from)..][0..buf.len]);
        }
    };
    var n: usize = 0;
    while (true) : (n += 1) {
        var f: Failing = .{ .bytes = whole, .left = n };
        var sink: Io.Writer.Discarding = .init(&.{});
        var buf: [100]u8 = undefined;
        listing.zipAll(t.allocator, &sink.writer, .{ .ctx = &f, .size = whole.len, .readAt = Failing.at }, &buf, .{}) catch |e| {
            try t.expectEqual(error.ReadFailed, e);
            continue;
        };
        break;
    }
    try t.expect(n > 20);

    var room: [600]u8 = undefined;
    for (0..room.len) |k| {
        var out: Io.Writer = .fixed(room[0..k]);
        everythingInto(&out) catch |e| {
            try t.expectEqual(error.WriteFailed, e);
            continue;
        };
        return;
    }
    return error.TestUnexpectedResult;
}

fn everythingInto(out: *Io.Writer) !void {
    var w: zip.Writer = .init(t.allocator, out);
    defer w.deinit();
    try w.add(.{ .name = "a" }, "aaaaaaaaaaaaaaaaaaaaaa");
    try w.begin(.{ .name = "b" }, null);
    try w.write("b");
    try w.end();
    try w.finish("c");
}
