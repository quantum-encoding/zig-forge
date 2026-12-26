const std = @import("std");
const tar = @import("tar.zig");
const cpio = @import("cpio.zig");
const listing = @import("listing.zig");
const vectors = @import("vectors");
const guard = @import("guard");
const t = std.testing;
const Io = std.Io;

/// The part of an expected.txt that is about one archive.
fn expected(all: []const u8, name: []const u8) ![]const u8 {
    var buf: [128]u8 = undefined;
    const head = try std.fmt.bufPrint(&buf, "== {s}\n", .{name});
    const at = std.mem.indexOf(u8, all, head).? + head.len;
    return all[at..if (std.mem.indexOfPos(u8, all, at, "== ")) |i| i else all.len];
}

fn list(bytes: []const u8, cut: usize, options: tar.Options) ![]u8 {
    var out: Io.Writer.Allocating = .init(t.allocator);
    errdefer out.deinit();
    var in: Io.Reader = .fixed(bytes);
    var buf: [65536]u8 = undefined;
    try listing.all(t.allocator, &out.writer, &in, buf[0..cut], options);
    return out.toOwnedSlice();
}

test "archives of GNU tar, bsdtar, CPython, GNU cpio and busybox" {
    for (vectors.made) |v| if (!std.mem.endsWith(u8, v[0], ".zip")) for ([_]usize{ 7, 512, 65536 }) |cut| {
        const got = try list(v[1], cut, .{});
        defer t.allocator.free(got);
        try t.expectEqualStrings(try expected(vectors.made_expected, v[0]), got);
    };
}

/// Of the archives with which Go tests its reader, those that are refused here.
const refused = [_]struct { []const u8, tar.Error }{
    .{ "gnu-long-nul.tar", error.BadRecord }, // Something behind the NUL of a long name.
    .{ "gnu-multi-hdrs.tar", error.Ambiguous }, // Two long names; CPython takes one, libarchive the other.
    .{ "hdr-only.tar", error.Ambiguous }, // A directory with a size.
    .{ "invalid-go17.tar", error.Ambiguous }, // GNU's magic with a prefix, which only some heed.
    .{ "issue10968.tar", error.BadHeader },
    .{ "issue11169.tar", error.BadHeader },
    .{ "issue12435.tar", error.BadHeader },
    .{ "neg-size.tar", error.BadHeader },
    .{ "pax-bad-hdr-file.tar", error.BadRecord },
    .{ "pax-bad-mtime-file.tar", error.BadRecord },
    .{ "pax-global-records.tar", error.Ambiguous }, // One path for all.
    .{ "pax-multi-hdrs.tar", error.Ambiguous },
    .{ "pax-nul-path.tar", error.BadRecord },
    .{ "pax-path-hdr.tar", error.Truncated }, // Records for nothing.
    .{ "writer-big.tar", error.Truncated },
    .{ "writer-big-long.tar", error.Truncated },
    .{ "gnu-sparse-big.tar", error.Truncated }, // Reading 60 GB is another test's.
    .{ "pax-sparse-big.tar", error.Truncated },
};

test "archives of Go" {
    next: for (vectors.go) |v| {
        if (std.mem.endsWith(u8, v[0], ".zip")) continue;
        for (refused) |r| if (std.mem.eql(u8, r[0], v[0])) {
            if (std.mem.indexOf(u8, v[0], "big") == null)
                try t.expectError(r[1], list(v[1], 4096, .{ .allow_missing_end = true }));
            continue :next;
        };
        if (std.mem.eql(u8, v[0], "gnu-incremental.tar")) continue;
        const got = try list(v[1], 4096, .{ .allow_missing_end = true });
        defer t.allocator.free(got);
        // CPython loses the hole. Go's reader_test.go has 1000 bytes, all zeros.
        const want = if (std.mem.eql(u8, v[0], "pax-nil-sparse-hole.tar"))
            "file 0 0 0 - - 1000 0.000000000 541b3e9daa09b20bf85fa273e5cbd3e80185aa4ec298e765db87742b70138a53 sparse.db -\n"
        else
            try expected(vectors.go_expected, v[0]);
        try t.expectEqualStrings(want, got);
    }
}

fn vector(comptime set: []const u8, name: []const u8) []const u8 {
    for (@field(vectors, set)) |v| if (std.mem.eql(u8, v[0], name)) return v[1];
    unreachable;
}

test "sizes and maps that Go's reader_test.go gives" {
    // 60 GB that are almost all holes.
    for ([_][]const u8{ "gnu-sparse-big.tar", "pax-sparse-big.tar" }) |name| {
        var in: Io.Reader = .fixed(vector("go", name));
        var r: tar.Reader = .init(t.allocator, &in, .{ .allow_missing_end = true });
        defer r.deinit();
        const e = (try r.next()).?;
        try t.expectEqual(60000000000, e.size);
        var data: usize = 0;
        var holes: u64 = 0;
        var buf: [100]u8 = undefined;
        while (true) {
            holes += r.skipHole();
            const n = try r.read(&buf);
            if (n == 0) break;
            data += n;
        }
        try t.expectEqual(60000000000, holes + data);
        try t.expectEqual(null, try r.next());
    }
    // A dump of an incremental backup: a type of its own, with data.
    var in: Io.Reader = .fixed(vector("go", "gnu-incremental.tar"));
    var r: tar.Reader = .init(t.allocator, &in, .{ .allow_missing_end = true });
    defer r.deinit();
    var e = (try r.next()).?;
    try t.expectEqualStrings("test2/", e.name);
    try t.expectEqual('D', e.typeflag);
    try t.expectEqual(tar.Kind.other, e.kind);
    try t.expectEqual(14, e.size);
    try t.expectEqual(1441974501, e.atime.?.sec);
    try t.expectEqual(1441973436, e.ctime.?.sec);
    e = (try r.next()).?;
    try t.expectEqualStrings("test2/foo", e.name);
    e = (try r.next()).?;
    try t.expectEqualStrings("test2/sparse", e.name);
    try t.expectEqual(536870912, e.size);
    try t.expectEqual(536870912, r.skipHole());
    try t.expectEqual(null, try r.next());

    var in2: Io.Reader = .fixed(vector("go", "writer-big-long.tar"));
    var r2: tar.Reader = .init(t.allocator, &in2, .{});
    defer r2.deinit();
    try t.expectEqual(16 << 30, (try r2.next()).?.size);
    try t.expectError(error.Truncated, r2.next());
    try t.expectError(error.Truncated, r2.next());
}

test "extended attributes and times" {
    var in: Io.Reader = .fixed(vector("go", "xattrs.tar"));
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    const e = (try r.next()).?;
    for (e.records) |x| {
        if (std.mem.eql(u8, x.key, "SCHILY.xattr.user.key")) try t.expectEqualStrings("value", x.value);
    }
    try t.expectEqual(6, e.records.len);
    try t.expectEqual(tar.Time{ .sec = 1386065770, .nsec = 448252320 }, e.mtime);
    try t.expectEqual(tar.Time{ .sec = 1389782991, .nsec = 419875220 }, e.atime.?);
    try t.expectEqual(tar.Time{ .sec = 1389782956, .nsec = 794414986 }, e.ctime.?);

    var in2: Io.Reader = .fixed(vector("made", "gnu-ustar.tar"));
    var r2: tar.Reader = .init(t.allocator, &in2, .{});
    defer r2.deinit();
    while (try r2.next()) |d| if (d.kind == .block_device) {
        try t.expectEqual(7, d.major);
        try t.expectEqual(200, d.minor);
        break;
    };
}

// ── Writing ─────────────────────────────────────────────────────────────────

test "what GNU tar wrote is written again, byte for byte" {
    for ([_]struct { []const u8, tar.Format }{
        .{ "gnu-ustar.tar", .ustar }, .{ "gnu-gnu.tar", .gnu }, .{ "gnu-pax-flat.tar", .pax }, .{ "gnu-base256.tar", .gnu },
    }) |v| {
        const from = vector("made", v[0]);
        var in: Io.Reader = .fixed(from);
        var r: tar.Reader = .init(t.allocator, &in, .{});
        defer r.deinit();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var w: tar.Writer = .init(t.allocator, &out.writer, .{ .format = v[1], .record = 512 });
        defer w.deinit();
        while (try r.next()) |e| {
            var x = e;
            x.records = &.{};
            try w.begin(x);
            var buf: [100]u8 = undefined;
            while (true) {
                const n = try r.read(&buf);
                if (n == 0) break;
                try w.write(buf[0..n]);
            }
        }
        try w.finish();
        try t.expectEqualSlices(u8, from, out.written());
    }
}

test "what GNU cpio and busybox wrote is written again, byte for byte" {
    for ([_][]const u8{ "gnu-newc.cpio", "busybox-newc.cpio" }) |name| {
        const from = vector("made", name);
        var in: Io.Reader = .fixed(from);
        var r: cpio.Reader = .init(t.allocator, &in, .{});
        defer r.deinit();
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        var w: cpio.Writer = .init(&out.writer, .{ .record = if (name[0] == 'g') 512 else 4 });
        while (try r.next()) |e| {
            try w.begin(e);
            var buf: [100]u8 = undefined;
            while (true) {
                const n = try r.read(&buf);
                if (n == 0) break;
                try w.write(buf[0..n]);
            }
        }
        try w.finish();
        // busybox gives the end mark another number of links.
        const n = if (name[0] == 'g') from.len else std.mem.indexOf(u8, from, "TRAILER!!!").? - 110;
        try t.expectEqualSlices(u8, from[0..n], out.written()[0..n]);
    }
}

test "everything that pax can hold comes back" {
    const long: [5000]u8 = @splat('p');
    const entries = [_]tar.Entry{
        .{ .name = &long, .size = 3, .uid = std.math.maxInt(i64), .gid = 1 << 40, .uname = long[0..32], .gname = long[0..500], .mtime = .{ .sec = -5, .nsec = 1 }, .atime = .{ .sec = 1 << 40, .nsec = 999_999_999 }, .ctime = .{ .sec = -1 }, .mode = 0o7777, .records = &.{ .{ .key = "SCHILY.xattr.user.a", .value = "\x00\n=" }, .{ .key = "comment", .value = "" } } },
        .{ .name = "l", .kind = .symlink, .link = long[0..101] },
        .{ .name = "d", .kind = .dir, .mtime = .{ .sec = std.math.minInt(i64), .nsec = 1 } },
        .{ .name = "c", .kind = .char_device, .major = 0o7777777, .minor = 5 },
    };
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: tar.Writer = .init(t.allocator, &out.writer, .{});
    defer w.deinit();
    for (entries) |e| {
        try w.begin(e);
        if (e.size > 0) try w.write("abc");
    }
    try w.finish();
    try t.expectEqual(0, out.written().len % 10240);

    var in: Io.Reader = .fixed(out.written());
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    for (entries) |e| {
        const g = (try r.next()).?;
        try t.expectEqualStrings(e.name, std.mem.trimEnd(u8, g.name, "/"));
        try t.expectEqualStrings(e.link, g.link);
        try t.expectEqualStrings(e.uname, g.uname);
        try t.expectEqualStrings(e.gname, g.gname);
        inline for (.{ "kind", "size", "uid", "gid", "mtime", "atime", "ctime", "mode", "major", "minor" }) |f| try t.expectEqual(@field(e, f), @field(g, f));
        for (e.records) |x| {
            for (g.records) |y| {
                if (std.mem.eql(u8, x.key, y.key)) break try t.expectEqualStrings(x.value, y.value);
            } else return error.Missing;
        }
    }
    try t.expectEqual(null, try r.next());
}

test "what does not fit or makes no sense is not written" {
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const n101: [101]u8 = @splat('n');
    const f: tar.Entry = .{ .name = "f" };
    for ([_]struct { tar.Format, tar.WriteError, tar.Entry }{
        .{ .ustar, error.DoesNotFit, .{ .name = &n101 } },
        .{ .ustar, error.DoesNotFit, .{ .name = "l", .kind = .symlink, .link = &n101 } },
        .{ .ustar, error.DoesNotFit, .{ .name = "f", .uid = 1 << 21 } },
        .{ .ustar, error.DoesNotFit, .{ .name = "f", .size = 1 << 33 } },
        .{ .ustar, error.DoesNotFit, .{ .name = "f", .mtime = .{ .sec = -1 } } },
        .{ .ustar, error.DoesNotFit, .{ .name = "f", .uname = n101[0..32] } },
        .{ .ustar, error.DoesNotFit, .{ .name = "f", .records = &.{.{ .key = "a", .value = "b" }} } },
        .{ .pax, error.DoesNotFit, .{ .name = "c", .kind = .char_device, .major = 1 << 21 } },
        .{ .gnu, error.DoesNotFit, .{ .name = "f", .uid = 1 << 55 } },
        .{ .pax, error.BadEntry, .{ .name = "f", .atime = .{ .nsec = 1_000_000_000 } } },
        .{ .pax, error.BadEntry, .{ .name = "" } },
        .{ .pax, error.BadEntry, .{ .name = "a\x00b" } },
        .{ .pax, error.BadEntry, .{ .name = "f/" } },
        .{ .pax, error.BadEntry, .{ .name = "f", .link = "x" } },
        .{ .pax, error.BadEntry, .{ .name = "f", .kind = .symlink } },
        .{ .pax, error.BadEntry, .{ .name = "d", .kind = .dir, .size = 1 } },
        .{ .pax, error.BadEntry, .{ .name = "d", .kind = .other } },
        .{ .pax, error.BadEntry, .{ .name = "f", .records = &.{.{ .key = "path", .value = "b" }} } },
        .{ .pax, error.BadEntry, .{ .name = "f", .records = &.{.{ .key = "a=b", .value = "b" }} } },
    }) |x| {
        var w: tar.Writer = .init(t.allocator, &out.writer, .{ .format = x[0] });
        defer w.deinit();
        try t.expectError(x[1], w.begin(x[2]));
        try t.expectEqual(0, w.at);
    }
    var w: tar.Writer = .init(t.allocator, &out.writer, .{});
    defer w.deinit();
    var two = f;
    two.size = 2;
    try w.begin(two);
    try t.expectError(error.WrongSize, w.write("abc"));
    try w.write("a");
    try t.expectError(error.WrongSize, w.begin(f));
    try t.expectError(error.WrongSize, w.finish());

    var c: cpio.Writer = .init(&out.writer, .{});
    for ([_]cpio.Entry{
        .{ .name = "" },                               .{ .name = "a\x00" },               .{ .name = "TRAILER!!!" },
        .{ .name = "d", .mode = 0o040755, .size = 1 }, .{ .name = "l", .mode = 0o120777 }, .{ .name = "x", .mode = 0o644 },
    }) |e| try t.expectError(error.BadEntry, c.begin(e));
    try c.begin(.{ .name = "f", .size = 2 });
    try t.expectError(error.WrongSize, c.write("abc"));
    try t.expectError(error.WrongSize, c.finish());
    try t.expectError(error.WrongSize, c.begin(.{ .name = "g" }));
}

// ── Damaged and hostile tar ─────────────────────────────────────────────────

/// An archive put together by hand.
const Build = struct {
    b: std.ArrayList(u8) = .empty,

    const Header = struct { name: []const u8 = "f", flag: u8 = '0', size: []const u8 = "0", mode: []const u8 = "644", link: []const u8 = "", magic: []const u8 = "ustar\x0000", extra: []const struct { usize, []const u8 } = &.{} };

    fn header(x: *Build, h: Header) !void {
        var b: [512]u8 = @splat(0);
        @memcpy(b[0..h.name.len], h.name);
        @memcpy(b[100..][0..h.mode.len], h.mode);
        @memcpy(b[124..][0..h.size.len], h.size);
        b[156] = h.flag;
        @memcpy(b[157..][0..h.link.len], h.link);
        @memcpy(b[257..][0..h.magic.len], h.magic);
        for (h.extra) |e| @memcpy(b[e[0]..][0..e[1].len], e[1]);
        @memset(b[148..156], ' ');
        var sum: u32 = 0;
        for (b) |c| sum += c;
        _ = try std.fmt.bufPrint(b[148..155], "{o:0>6}\x00", .{sum});
        try x.b.appendSlice(t.allocator, &b);
    }

    fn data(x: *Build, s: []const u8) !void {
        try x.b.appendSlice(t.allocator, s);
        try x.b.appendNTimes(t.allocator, 0, (512 - s.len % 512) % 512);
    }

    /// Records, or a long name, before the next header.
    fn meta(x: *Build, flag: u8, s: []const u8) !void {
        var n: [12]u8 = undefined;
        try x.header(.{ .name = "m", .flag = flag, .size = try std.fmt.bufPrint(&n, "{o}", .{s.len}) });
        try x.data(s);
    }

    fn end(x: *Build) !void {
        try x.b.appendNTimes(t.allocator, 0, 1024);
    }

    /// Read all of it, and forget it.
    fn read(x: *Build, options: tar.Options) !usize {
        defer {
            x.b.deinit(t.allocator);
            x.b = .empty;
        }
        return count(x.b.items, options);
    }
};

fn count(bytes: []const u8, options: tar.Options) !usize {
    var in: Io.Reader = .fixed(bytes);
    var r: tar.Reader = .init(t.allocator, &in, options);
    defer r.deinit();
    var n: usize = 0;
    var buf: [600]u8 = undefined;
    while (try r.next()) |e| {
        n += 1;
        var size: u64 = 0;
        while (true) {
            const k = try r.read(&buf);
            if (k == 0) break;
            size += k;
        }
        try t.expectEqual(e.size, size);
    }
    try t.expectEqual(null, try r.next());
    return n;
}

test "records that are refused" {
    for ([_][]const u8{
        "6 =bc\n", "6 abc\n",   "6 a=bc",   "+6 a=b\n", "0 a=b\n", "2 a=b\n",
        "7 a=b\n", "100 a=b\n", " 7 a=b\n", "123",      "5 a=b\n", "99999999999999999999 a=b\n",
    }) |x| try refusedRecords(error.BadRecord, x);

    for ([_]struct { []const []const u8, tar.Error }{
        .{ &.{"path=a\x00bc"}, error.BadRecord },
        .{ &.{"size=1_0"}, error.BadRecord },
        .{ &.{"size=+1"}, error.BadRecord },
        .{ &.{"size=18446744073709551616"}, error.BadRecord },
        .{ &.{"uid=-1"}, error.BadRecord },
        .{ &.{"mtime=1.x"}, error.BadRecord },
        .{ &.{"mtime=."}, error.BadRecord },
        .{ &.{"mtime=-"}, error.BadRecord },
        .{ &.{"mtime=9223372036854775808"}, error.BadRecord },
        // A map without what belongs to it, or in disorder.
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.offset=1" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.offset=1", "GNU.sparse.offset=2", "GNU.sparse.numbytes=0" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.offset=", "GNU.sparse.numbytes=0" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.numbytes=0" }, error.BadRecord },
        .{ &.{"GNU.sparse.name=ab"}, error.BadRecord },
        .{ &.{"GNU.sparse.major=1"}, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.major=2" }, error.Unsupported },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.major=1", "GNU.sparse.minor=1" }, error.Unsupported },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=1," }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=1" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=1,1" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=10,0" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=5,0,4,0" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=1,18446744073709551615" }, error.BadRecord },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.major=1", "GNU.sparse.minor=0", "GNU.sparse.map=1,0" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=1,0", "GNU.sparse.offset=1", "GNU.sparse.numbytes=0" }, error.Ambiguous },
        // What programs read differently.
        .{ &.{"path="}, error.Ambiguous },
        .{ &.{"linkpath="}, error.Ambiguous },
        .{ &.{"size="}, error.Ambiguous },
        .{ &.{"SCHILY.realsize=1"}, error.Ambiguous },
        .{ &.{"GNU.sparse.size=9"}, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.name=", "GNU.sparse.map=9,0" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.map=" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.major=1" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.numblocks=2", "GNU.sparse.map=9,0" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.realsize=8", "GNU.sparse.map=9,0" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.offset=9", "GNU.sparse.numbytes=0" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.offset=9", "GNU.sparse.numblocks=1", "GNU.sparse.numbytes=0" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.name=a", "GNU.sparse.map=9,0", "path=b" }, error.Ambiguous },
        .{ &.{ "GNU.sparse.size=9", "GNU.sparse.name=a/", "GNU.sparse.map=9,0" }, error.Ambiguous },
    }) |x| {
        const s = try records(x[0]);
        defer t.allocator.free(s);
        try refusedRecords(x[1], s);
    }
    const sparse = try records(&.{ "GNU.sparse.size=9", "GNU.sparse.map=9,0" });
    defer t.allocator.free(sparse);
    for ([_][]const u8{ "ustar\x0000", "ustar  ", "" }) |magic| {
        var b: Build = .{};
        try b.meta('x', sparse);
        try b.header(.{ .magic = magic });
        try b.end();
        if (magic.len == 8) try t.expectEqual(1, try b.read(.{})) else try t.expectError(error.Ambiguous, b.read(.{}));
    }
    // Only a file has holes.
    const s = try records(&.{ "GNU.sparse.size=0", "GNU.sparse.map=" });
    defer t.allocator.free(s);
    for ([_]u8{ '5', 'S' }, [_]tar.Error{ error.BadRecord, error.Ambiguous }) |flag, e| {
        var b: Build = .{};
        try b.meta('x', s);
        try b.header(.{ .flag = flag, .magic = if (flag == 'S') "ustar  " else "ustar\x0000", .extra = &.{.{ 483, "0" }} });
        try b.end();
        try t.expectError(e, b.read(.{}));
    }
}

/// Every "key=value" with its length before it.
fn records(list_of: []const []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(t.allocator);
    errdefer out.deinit();
    for (list_of) |s| {
        var n = s.len + 3;
        if (n > 9) n += 1;
        if (n > 99) n += 1;
        try out.writer.print("{d} {s}\n", .{ n, s });
    }
    return out.toOwnedSlice();
}

fn refusedRecords(e: tar.Error, s: []const u8) !void {
    var b: Build = .{};
    try b.meta('x', s);
    try b.header(.{});
    try b.end();
    t.expectError(e, b.read(.{})) catch |x| {
        std.debug.print("{s}\n", .{s});
        return x;
    };
}

test "headers that are refused" {
    const H = Build.Header;
    for ([_]struct { H, tar.Error }{
        .{ .{ .size = "9" }, error.BadHeader },
        .{ .{ .size = "1 1" }, error.BadHeader },
        .{ .{ .size = "-1" }, error.BadHeader },
        .{ .{ .size = "" }, error.BadHeader },
        .{ .{ .size = "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff" }, error.BadHeader },
        .{ .{ .size = "\x80\x00\x00\x00\x80\x00\x00\x00\x00\x00\x00\x00" }, error.BadHeader },
        .{ .{ .size = "\x80\x00\x00\x00\x7f\xff\xff\xff\xff\xff\xff\xff" }, error.Truncated },
        .{ .{ .size = "777777777777" }, error.Truncated },
        .{ .{ .mode = "rw" }, error.BadHeader },
        .{ .{ .name = "" }, error.BadHeader },
        .{ .{ .flag = '1' }, error.BadHeader },
        .{ .{ .flag = '2' }, error.BadHeader },
        .{ .{ .flag = '1', .link = "a", .size = "1" }, error.Ambiguous },
        .{ .{ .flag = '2', .link = "a", .size = "1" }, error.Ambiguous },
        .{ .{ .flag = '5', .size = "1" }, error.Ambiguous },
        .{ .{ .flag = '6', .size = "1" }, error.Ambiguous },
        .{ .{ .name = "d/", .size = "1" }, error.Ambiguous },
        .{ .{ .flag = '3', .extra = &.{.{ 329, "x" }} }, error.BadHeader },
        // Maps of GNU's S.
        .{ .{ .flag = 'S', .magic = "ustar  " }, error.BadRecord },
        .{ .{ .flag = 'S', .magic = "ustar  ", .extra = &.{ .{ 483, "10" }, .{ 386, "0" }, .{ 398, "1" } } }, error.BadRecord },
        .{ .{ .flag = 'S', .magic = "ustar  ", .extra = &.{ .{ 483, "10" }, .{ 386, "x" }, .{ 398, "0" } } }, error.BadRecord },
        .{ .{ .flag = 'S', .magic = "ustar  ", .extra = &.{.{ 483, "10" }} }, error.Ambiguous },
        .{ .{ .flag = 'S', .magic = "ustar  ", .name = "d/", .extra = &.{ .{ 483, "10" }, .{ 386, "10" }, .{ 398, "0" } } }, error.Ambiguous },
        // The same map behind another magic, where it is something else.
        .{ .{ .flag = 'S', .extra = &.{ .{ 483, "10" }, .{ 386, "10" }, .{ 398, "0" } } }, error.Ambiguous },
        // A prefix where the format has none.
        .{ .{ .magic = "ustar  ", .extra = &.{.{ 345, "dir" }} }, error.Ambiguous },
        .{ .{ .magic = "", .extra = &.{.{ 345, "dir" }} }, error.Ambiguous },
        // It has ended, and is said to go on.
        .{ .{ .flag = 'S', .magic = "ustar  ", .extra = &.{ .{ 483, "10" }, .{ 482, "\x01" } } }, error.Ambiguous },
    }) |x| {
        var b: Build = .{};
        try b.header(x[0]);
        if (x[0].flag == 'S') {
            var more: [512]u8 = @splat(0);
            more[504] = 1;
            for (0..3) |_| try b.data(&more);
        }
        try b.end();
        t.expectError(x[1], b.read(.{})) catch |e| {
            std.debug.print("{any}\n", .{x[0]});
            return e;
        };
    }
}

test "headers that contradict each other" {
    const Meta = struct { u8, []const u8 };
    for ([_]struct { []const Meta, tar.Error }{
        .{ &.{ .{ 'L', "a\x00" }, .{ 'L', "b\x00" } }, error.Ambiguous },
        .{ &.{ .{ 'K', "a\x00" }, .{ 'K', "b\x00" } }, error.Ambiguous },
        .{ &.{ .{ 'x', "6 a=b\n" }, .{ 'x', "6 a=b\n" } }, error.Ambiguous },
        .{ &.{ .{ 'L', "a\x00" }, .{ 'x', "9 path=b\n" } }, error.Ambiguous },
        .{ &.{ .{ 'K', "a\x00" }, .{ 'x', "14 linkpath=b\n" } }, error.Ambiguous },
        // Go gives the global records to its caller, and what stood before them is lost.
        .{ &.{ .{ 'L', "a\x00" }, .{ 'g', "6 a=b\n" } }, error.Ambiguous },
        .{ &.{ .{ 'K', "a\x00" }, .{ 'g', "6 a=b\n" } }, error.Ambiguous },
        .{ &.{ .{ 'x', "6 a=b\n" }, .{ 'g', "6 a=b\n" } }, error.Ambiguous },
        .{ &.{.{ 'L', "\x00" }}, error.BadRecord },
        .{ &.{.{ 'L', "a\x00b\x00" }}, error.BadRecord },
        .{ &.{.{ 'g', "9 path=b\n" }}, error.Ambiguous },
        .{ &.{.{ 'g', "14 linkpath=b\n" }}, error.Ambiguous },
        .{ &.{.{ 'g', "9 size=1\n" }}, error.Ambiguous },
        .{ &.{.{ 'g', "22 GNU.sparse.major=1\n" }}, error.Ambiguous },
    }) |x| {
        var b: Build = .{};
        for (x[0]) |m| try b.meta(m[0], m[1]);
        try b.header(.{});
        try b.end();
        t.expectError(x[1], b.read(.{})) catch |e| {
            std.debug.print("{s}\n", .{x[0][0][1]});
            return e;
        };
    }
}

test "sparse files that programs read differently" {
    // GNU tar 1.34 lists "hidden", and libarchive 3.6 and CPython 3.11 do not.
    const map = [_]struct { usize, []const u8 }{ .{ 386, "00000000000" }, .{ 398, "00000001000" }, .{ 482, "\x01" }, .{ 483, "00000001000" } };
    var b: Build = .{};
    try b.header(.{ .flag = 'S', .magic = "ustar  ", .size = "1000", .extra = &map });
    try b.data(&@as([512]u8, @splat(0)));
    try b.header(.{ .name = "hidden" });
    try b.end();
    try t.expectError(error.Ambiguous, b.read(.{}));

    // GNU tar passes over the first three of the entries behind the first of these. Of the
    // second libarchive gives 512 bytes, and with GNU's magic 4096.
    for ([_][]const u8{ "ustar", "" }, [_]?tar.Error{ null, error.Ambiguous }) |magic, e| {
        try b.meta('x', "22 GNU.sparse.major=1\n22 GNU.sparse.minor=0\n28 GNU.sparse.realsize=4096\n");
        try b.header(.{ .size = "2000", .magic = magic });
        var data: [1024]u8 = @splat(0);
        @memcpy(data[0..8], "1\n0\n512\n");
        try b.data(&data);
        for (0..12) |_| try b.header(.{});
        try b.end();
        if (e) |x| try t.expectError(x, b.read(.{})) else try t.expectEqual(13, try b.read(.{}));
    }
    for ([_][]const u8{ "ustar  ", "ustar", "" }, [_]?tar.Error{ null, error.Ambiguous, error.Ambiguous }) |magic, e| {
        try b.header(.{ .flag = 'S', .magic = magic, .size = "1000", .extra = &.{ map[0], map[1], .{ 483, "00000010000" } } });
        try b.data(&@as([512]u8, @splat('z')));
        try b.end();
        if (e) |x| try t.expectError(x, b.read(.{})) else try t.expectEqual(1, try b.read(.{}));
    }
}

test "star's headers have a shorter prefix, and times behind it" {
    const p: [131]u8 = @splat('p');
    var b: Build = .{};
    try b.header(.{ .extra = &.{ .{ 345, &p }, .{ 476, "00000000017 " }, .{ 488, "00000000020 " }, .{ 508, "tar" } } });
    defer b.b.deinit(t.allocator);
    var in: Io.Reader = .fixed(b.b.items);
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    const e = (try r.next()).?;
    try t.expectEqualStrings(p ++ "/f", e.name);
    try t.expectEqual(tar.Time{ .sec = 15 }, e.atime.?);
    try t.expectEqual(tar.Time{ .sec = 16 }, e.ctime.?);
}

test "nothing is read after an error" {
    var b: Build = .{};
    try b.header(.{ .size = "x" });
    try b.header(.{});
    try b.end();
    defer b.b.deinit(t.allocator);
    var in: Io.Reader = .fixed(b.b.items);
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    for (0..2) |_| try t.expectError(error.BadHeader, r.next());
    var one: [1]u8 = undefined;
    try t.expectError(error.BadHeader, r.read(&one));
}

test "something in the padding of records and long names" {
    for ("xgLK") |flag| {
        var b: Build = .{};
        const s = if (flag == 'x' or flag == 'g') "6 a=b\n" else "abcde\x00";
        try b.header(.{ .name = "m", .flag = flag, .size = "6" });
        var both: [15]u8 = undefined;
        try b.data(try std.fmt.bufPrint(&both, "{s}9 path=b\n", .{s}));
        try b.header(.{});
        try b.end();
        try t.expectError(error.Ambiguous, b.read(.{}));
    }
}

test "records that belong to nothing" {
    var b: Build = .{};
    try b.meta('x', "6 a=b\n");
    try b.end();
    try t.expectError(error.BadHeader, b.read(.{}));
}

test "the size in a record counts, not the header's" {
    // Readers that went by the header would find another entry in the contents.
    var b: Build = .{};
    try b.meta('x', "12 size=512\n");
    try b.header(.{ .name = "outer" });
    try b.header(.{ .name = "inner" });
    try b.end();
    try t.expectEqual(1, try b.read(.{}));
    // It is not the size of what stands between.
    try b.meta('x', "12 size=512\n");
    try b.meta('L', "long\x00");
    try b.header(.{ .name = "outer" });
    try b.header(.{ .name = "inner" });
    try b.end();
    try t.expectEqual(1, try b.read(.{}));
}

test "global records hold until they are changed or taken back" {
    var b: Build = .{};
    try b.meta('g', "9 uid=77\n12 comment=\n");
    try b.header(.{});
    try b.meta('x', "7 uid=\n");
    try b.header(.{});
    try b.meta('g', "9 uid=78\n");
    try b.header(.{});
    try b.end();
    defer b.b.deinit(t.allocator);
    var in: Io.Reader = .fixed(b.b.items);
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    for ([_]u64{ 77, 0, 78 }) |uid| try t.expectEqual(uid, (try r.next()).?.uid);
}

test "limits" {
    var many: Io.Writer.Allocating = .init(t.allocator);
    defer many.deinit();
    for (0..300) |i| try many.writer.print("9 {d:0>3}=ab\n", .{i});
    var b: Build = .{};
    try b.meta('g', many.written());
    try b.header(.{});
    try b.end();
    try t.expectError(error.LimitExceeded, b.read(.{}));
    // The same record again and again, too.
    for (0..100) |_| try b.meta('g', "9 uid=77\n");
    try b.header(.{});
    try b.end();
    try t.expectError(error.LimitExceeded, b.read(.{ .limits = .{ .global_bytes = 499 } }));

    try b.meta('x', many.written());
    try b.header(.{});
    try b.end();
    const whole = b;
    try t.expectError(error.LimitExceeded, count(whole.b.items, .{ .limits = .{ .meta = 2699 } }));
    try t.expectEqual(1, try b.read(.{ .limits = .{ .meta = 2700 } }));
    for (0..3) |_| try b.meta('g', "");
    try b.header(.{});
    try b.end();
    try t.expectError(error.LimitExceeded, b.read(.{ .limits = .{ .meta = 1000 } }));

    const map = "21 GNU.sparse.size=9\n30 GNU.sparse.map=1,0,1,0,3,0\n";
    try b.meta('x', map);
    try b.header(.{});
    try b.end();
    try t.expectError(error.LimitExceeded, count(b.b.items, .{ .limits = .{ .segments = 2 } }));
    try t.expectEqual(1, try b.read(.{ .limits = .{ .segments = 3 } }));
    for ([_][]const u8{ "3\n1\n0\n2\n0\n3\n0\n", "99999999999999999999999\n", "1\n1\n", "x\n" }, [_]tar.Error{ error.LimitExceeded, error.BadRecord, error.BadRecord, error.BadRecord }) |s, e| {
        try b.meta('x', "26 GNU.sparse.realsize=99\n22 GNU.sparse.major=1\n22 GNU.sparse.minor=0\n");
        try b.header(.{ .size = "1000" });
        try b.data(s);
        try b.end();
        try t.expectError(e, b.read(.{ .limits = .{ .segments = 2 } }));
    }
    // The size leaves no room for a map.
    try b.meta('x', "26 GNU.sparse.realsize=99\n22 GNU.sparse.major=1\n22 GNU.sparse.minor=0\n");
    try b.header(.{ .size = "100" });
    try b.data("0\n");
    try b.end();
    try t.expectError(error.BadRecord, b.read(.{}));
    for ([_]usize{ 1, 2 }, [_]?tar.Error{ error.LimitExceeded, null }) |segments, e| {
        try b.meta('x', "21 GNU.sparse.size=9\n26 GNU.sparse.numblocks=2\n23 GNU.sparse.offset=1\n25 GNU.sparse.numbytes=0\n23 GNU.sparse.offset=1\n25 GNU.sparse.numbytes=0\n");
        try b.header(.{});
        try b.end();
        const o: tar.Options = .{ .limits = .{ .segments = @intCast(segments) } };
        if (e) |x| try t.expectError(x, b.read(o)) else try t.expectEqual(1, try b.read(o));
    }
    try b.header(.{ .flag = 'S', .magic = "ustar  ", .extra = &.{ .{ 483, "10" }, .{ 386, "0" }, .{ 398, "0" }, .{ 410, "0" }, .{ 422, "0" } } });
    try b.end();
    try t.expectError(error.LimitExceeded, b.read(.{ .limits = .{ .segments = 1 } }));
}

test "the end of a tar archive" {
    const one = vector("made", "gnu-v7.tar");
    const n = try count(one, .{});
    const end = std.mem.trimEnd(u8, one, "\x00").len;
    const body = one[0 .. (end + 511) / 512 * 512];
    var buf: [1 << 16]u8 = @splat(0);
    @memcpy(buf[0..body.len], body);
    try t.expectError(error.Truncated, count(body, .{}));
    try t.expectEqual(n, try count(body, .{ .allow_missing_end = true }));
    try t.expectError(error.Truncated, count(buf[0 .. body.len + 512], .{}));
    try t.expectEqual(n, try count(buf[0 .. body.len + 512], .{ .allow_missing_end = true }));
    try t.expectError(error.Truncated, count(buf[0 .. body.len + 100], .{ .allow_missing_end = true }));
    try t.expectEqual(n, try count(buf[0 .. body.len + 1024], .{}));
    try t.expectEqual(n, try count(&buf, .{}));
    buf[body.len + 5000] = 1;
    try t.expectError(error.TrailingData, count(&buf, .{}));
    try t.expectEqual(n, try count(&buf, .{ .trailing = .leave }));
    // One block of zeros, and then another entry.
    @memcpy(buf[body.len + 512 ..][0..512], one[0..512]);
    try t.expectError(error.BadHeader, count(&buf, .{}));
    try t.expectError(error.Truncated, count("", .{}));
    try t.expectError(error.BadHeader, count(&@as([512]u8, @splat('a')), .{}));
}

test "checksums of signed characters" {
    var b = vector("made", "gnu-gnu.tar")[0..1024].*;
    b[5] = 0xe9;
    @memset(b[148..156], ' ');
    var sum: i32 = 0;
    for (b[0..512]) |c| sum += @as(i8, @bitCast(c));
    _ = try std.fmt.bufPrint(b[148..155], "{o:0>6}\x00", .{@as(u32, @intCast(sum))});
    var in: Io.Reader = .fixed(&b);
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    _ = (try r.next()).?;
    b[0] +%= 1;
    in = .fixed(&b);
    var r2: tar.Reader = .init(t.allocator, &in, .{});
    defer r2.deinit();
    try t.expectError(error.BadHeader, r2.next());
}

// ── Damaged and hostile cpio ────────────────────────────────────────────────

fn countCpio(gpa: std.mem.Allocator, bytes: []const u8, options: cpio.Options, read: bool) !usize {
    var in: Io.Reader = .fixed(bytes);
    var r: cpio.Reader = .init(gpa, &in, options);
    defer r.deinit();
    var n: usize = 0;
    var buf: [100]u8 = undefined;
    while (try r.next()) |_| {
        n += 1;
        if (read) while (try r.read(&buf) > 0) {};
    }
    return n;
}

test "cpio that is refused" {
    const good = vector("made", "gnu-crc.cpio");
    const n = try countCpio(t.allocator, good, .{}, false);
    const b = try t.allocator.dupe(u8, good);
    defer t.allocator.free(b);
    const contents = std.mem.indexOf(u8, good, "\n399\n400\n").?;
    for ([_]struct { usize, []const u8, cpio.Error }{
        .{ 0, "070707", error.BadHeader },
        .{ 0, "070703", error.BadHeader },
        .{ 6, "0000000g", error.BadHeader },
        .{ 6, "+0000001", error.BadHeader },
        .{ 6, " 0000001", error.BadHeader },
        .{ 94, "00000000", error.BadHeader }, // No name.
        .{ 94, "00000001", error.BadHeader }, // An empty one.
        .{ 94, "00000003", error.BadHeader }, // Its NUL is not the last byte.
        .{ 94, "00001002", error.LimitExceeded },
        .{ 94, "FFFFFFFF", error.LimitExceeded },
        .{ 54, "00000001", error.Ambiguous }, // A directory with contents.
        .{ contents + 1, "8", error.BadChecksum },
        .{ std.mem.indexOf(u8, good, "TRAILER!!!").? - 110, "070701", error.Ambiguous }, // Not the kind of the first.
    }) |x| for ([_]bool{ false, true }) |read| {
        @memcpy(b, good);
        @memcpy(b[x[0]..][0..x[1].len], x[1]);
        try t.expectError(x[2], countCpio(t.allocator, b, .{}, read));
    };
    // The end.
    const newc = vector("made", "gnu-newc.cpio");
    const mark = std.mem.indexOf(u8, newc, "TRAILER!!!").?;
    try t.expectError(error.Truncated, countCpio(t.allocator, newc[0 .. mark - 110], .{}, true));
    try t.expectError(error.Truncated, countCpio(t.allocator, newc[0 .. mark + 5], .{}, true));
    const joined = vector("made", "joined.cpio");
    try t.expectError(error.TrailingData, countCpio(t.allocator, joined, .{}, true));
    try t.expectEqual(n, try countCpio(t.allocator, joined, .{ .trailing = .leave }, true));
    try t.expectEqual(2 * n, try countCpio(t.allocator, joined, .{ .trailing = .join }, true));
    @memcpy(b, good);
    b[b.len - 3] = '0';
    try t.expectError(error.TrailingData, countCpio(t.allocator, b, .{ .trailing = .join }, true));
    @memcpy(b, good);
    @memcpy(b[std.mem.indexOf(u8, b, "TRAILER!!!").? - 110 + 54 ..][0..8], "00000001");
    try t.expectError(error.Ambiguous, countCpio(t.allocator, b, .{}, true));
    @memcpy(b[std.mem.indexOf(u8, b, "TRAILER!!!").? - 110 + 14 ..][0..8], "000081A4");
    try t.expectError(error.Ambiguous, countCpio(t.allocator, b, .{}, true));

    // A name that goes on behind a NUL is refused by itself, whatever follows.
    @memcpy(b, good);
    @memcpy(b[94..][0..8], "00000004");
    @memcpy(b[110..114], "a\x00b\x00");
    var in: Io.Reader = .fixed(b);
    var r: cpio.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    try t.expectError(error.BadHeader, r.next());
}

// ── Memory ──────────────────────────────────────────────────────────────────

fn readGuarded(comptime place: guard.Place, bytes: []const u8) !void {
    const gpa = comptime place.allocator();
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    const buf = try gpa.alloc(u8, 37);
    defer gpa.free(buf);
    var sink: Io.Writer.Discarding = .init(&.{});
    var in: Io.Reader = .fixed(copy);
    listing.all(gpa, &sink.writer, &in, buf, .{ .allow_missing_end = true, .limits = .{ .segments = 1000 } }) catch |e| if (e == error.OutOfMemory) return e;
}

test "guarded: archives that are whole, cut off and damaged" {
    if (!guard.supported) return error.SkipZigTest;
    var random: std.Random.DefaultPrng = .init(1);
    inline for (.{ .end, .start }) |place| {
        for (vectors.made) |v| {
            try readGuarded(place, v[1]);
            var b: [1 << 16]u8 = undefined;
            for (0..12) |_| {
                const n = random.random().uintAtMost(usize, v[1].len);
                @memcpy(b[0..n], v[1][0..n]);
                try readGuarded(place, b[0..n]);
            }
        }
        for (vectors.go) |v| if (std.mem.indexOf(u8, v[0], "big") == null and !std.mem.eql(u8, v[0], "gnu-incremental.tar")) try readGuarded(place, v[1]);
    }
}

fn listAll(gpa: std.mem.Allocator, bytes: []const u8) !void {
    var sink: Io.Writer.Discarding = .init(&.{});
    var in: Io.Reader = .fixed(bytes);
    var buf: [4096]u8 = undefined;
    try listing.all(gpa, &sink.writer, &in, &buf, .{});
}

test "memory that runs out" {
    for ([_][]const u8{ "gnu-sparse-1.0.tar", "gnu-sparse-0.0.tar", "gnu-global.tar", "bsd-newc.cpio" }) |name|
        t.checkAllAllocationFailures(t.allocator, listAll, .{vector("made", name)}) catch |e| switch (e) {
            // An arena that cannot get one larger piece at a reset keeps its pieces.
            error.SwallowedOutOfMemoryError => {},
            else => return e,
        };
}
