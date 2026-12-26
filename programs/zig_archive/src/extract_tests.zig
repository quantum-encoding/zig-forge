const std = @import("std");
const extract = @import("extract.zig");
const tar = @import("tar.zig");
const cpio = @import("cpio.zig");
const zip = @import("zip.zig");
const vectors = @import("vectors");
const t = std.testing;
const Io = std.Io;
const Dir = Io.Dir;
const io = t.io;
const Extractor = extract.Extractor;

/// A directory in /tmp, as names here should not get into the source tree. What is extracted
/// goes to `in` within it.
const Scratch = struct {
    path_buf: [64]u8 = undefined,
    path: []const u8 = "",
    dir: Dir = undefined,
    in: Dir = undefined,

    fn make(s: *Scratch) !void {
        while (true) {
            s.path = try std.fmt.bufPrint(&s.path_buf, "/tmp/zig_archive-test-{d}", .{Io.Clock.real.now(io).nanoseconds});
            Dir.cwd().createDir(io, s.path, .fromMode(0o700)) catch |e| if (e == error.PathAlreadyExists) continue else return e;
            break;
        }
        s.dir = try Dir.cwd().openDir(io, s.path, .{});
        try s.dir.createDir(io, "in", .default_dir);
        s.in = try s.dir.openDir(io, "in", .{ .iterate = true });
        try s.dir.writeFile(io, .{ .sub_path = "outside", .data = "untouched" });
    }

    fn drop(s: *Scratch) void {
        s.in.close(io);
        s.dir.close(io);
        Dir.cwd().deleteTree(io, s.path) catch {};
    }

    fn untouched(s: *Scratch) !void {
        var b: [20]u8 = undefined;
        try t.expectEqualStrings("untouched", try s.dir.readFile(io, "outside", &b));
        // Nothing else was made beside it.
        const d = try s.dir.openDir(io, ".", .{ .iterate = true });
        defer d.close(io);
        var it = d.iterate();
        var n: usize = 0;
        while (try it.next(io)) |_| n += 1;
        try t.expectEqual(2, n);
    }

    /// One line for everything below `in`, in order.
    fn tree(s: *Scratch, a: std.mem.Allocator) ![]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        try walk(a, s.in, "", &lines);
        std.mem.sortUnstable([]const u8, lines.items, {}, struct {
            fn f(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.f);
        return std.mem.join(a, "\n", lines.items);
    }

    fn walk(a: std.mem.Allocator, d: Dir, prefix: []const u8, lines: *std.ArrayList([]const u8)) !void {
        var it = d.iterate();
        while (try it.next(io)) |e| {
            const path = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, e.name });
            const st = try d.statFile(io, e.name, .{ .follow_symlinks = false });
            const mode = st.permissions.toMode() & 0o7777;
            switch (st.kind) {
                .directory => {
                    try lines.append(a, try std.fmt.allocPrint(a, "{s}/ {o}", .{ path, mode }));
                    const c = try d.openDir(io, e.name, .{ .iterate = true, .follow_symlinks = false });
                    defer c.close(io);
                    try walk(a, c, try std.fmt.allocPrint(a, "{s}/", .{path}), lines);
                },
                .sym_link => {
                    const b = try a.alloc(u8, 4096);
                    const n = try d.readLink(io, e.name, b);
                    try lines.append(a, try std.fmt.allocPrint(a, "{s} -> {s}", .{ path, b[0..n] }));
                },
                else => {
                    const data = try d.readFileAlloc(io, e.name, a, .limited(1 << 20));
                    try lines.append(a, try std.fmt.allocPrint(a, "{s} {o} {d} {s}", .{ path, mode, st.nlink, data }));
                },
            }
        }
    }
};

const E = tar.Entry;
const Pair = struct { E, []const u8 };

fn archiveOf(a: std.mem.Allocator, entries: []const Pair) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    var w: tar.Writer = .init(a, &out.writer, .{});
    for (entries) |e| try w.add(e[0], e[1]);
    try w.finish();
    return out.written();
}

fn run(s: *Scratch, bytes: []const u8, options: extract.Options) !void {
    var in: Io.Reader = .fixed(bytes);
    var r: tar.Reader = .init(t.allocator, &in, .{});
    defer r.deinit();
    var x: Extractor = .init(t.allocator, io, s.in, options);
    defer x.deinit();
    try x.addTar(&r);
    try x.finish();
}

fn attempt(entries: []const Pair, options: extract.Options, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    try run(&s, try archiveOf(a, entries), options);
    try t.expectEqualStrings(want, try s.tree(a));
    try s.untouched();
}

test "a tree from tar" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    try run(&s, try archiveOf(a, &.{
        .{ .{ .name = "./", .kind = .dir, .mode = 0o700 }, "" },
        // Not writable, and still with something in it.
        .{ .{ .name = "d/", .kind = .dir, .mode = 0o555, .mtime = .{ .sec = 1000000000 } }, "" },
        .{ .{ .name = "d/link", .kind = .symlink, .link = "../e/f" }, "" },
        .{ .{ .name = "d/run", .mode = 0o6755, .mtime = .{ .sec = 1234567890, .nsec = 123456789 } }, "x" },
        // Linux takes setuid away by itself when something is written.
        .{ .{ .name = "d/set", .mode = 0o7755 }, "" },
        .{ .{ .name = "e/f", .mode = 0o600 }, "hello" },
        .{ .{ .name = "e/g", .kind = .hard_link, .link = "./e/f" }, "" },
        .{ .{ .name = "e/", .kind = .dir, .mode = 0o700 }, "" },
    }), .{});
    try t.expectEqualStrings(
        \\d/ 555
        \\d/link -> ../e/f
        \\d/run 755 1 x
    ++ "\nd/set 755 1 \n" ++
        \\e/ 700
        \\e/f 600 2 hello
        \\e/g 600 2 hello
    , try s.tree(a));
    const st = try s.in.statFile(io, "d/run", .{});
    try t.expectEqual(1234567890, @divFloor(st.mtime.nanoseconds, std.time.ns_per_s));
    try t.expectEqual(1000000000 * std.time.ns_per_s, (try s.in.statFile(io, "d", .{})).mtime.nanoseconds);
    // Or it could not be taken away.
    const d = try s.in.openDir(io, "d", .{ .iterate = true });
    defer d.close(io);
    try d.setPermissions(io, .fromMode(0o700));
}

fn refusedWith(want: anyerror, entries: []const Pair, options: extract.Options) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    try t.expectError(want, run(&s, try archiveOf(arena.allocator(), entries), options));
    try s.untouched();
}

test "entries that lead elsewhere" {
    try refusedWith(error.Climbs, &.{.{ .{ .name = "../x" }, "" }}, .{});
    try refusedWith(error.Climbs, &.{.{ .{ .name = "a/../../x" }, "" }}, .{});
    try refusedWith(error.Absolute, &.{.{ .{ .name = "/tmp/x" }, "" }}, .{});
    try refusedWith(error.LinkLeaves, &.{.{ .{ .name = "l", .kind = .symlink, .link = "../outside" }, "" }}, .{});
    try refusedWith(error.LinkLeaves, &.{.{ .{ .name = "l", .kind = .symlink, .link = "/etc" }, "" }}, .{});
    try refusedWith(error.Climbs, &.{.{ .{ .name = "h", .kind = .hard_link, .link = "../outside" }, "" }}, .{});
    try refusedWith(error.Absolute, &.{.{ .{ .name = "h", .kind = .hard_link, .link = "/etc/passwd" }, "" }}, .{});
    // Through a link of the archive's own, in both orders, and even if any link is allowed.
    const link: E = .{ .name = "l", .kind = .symlink, .link = ".." };
    for ([_]extract.Options{ .{ .links = .any }, .{ .links = .any, .existing = .replace } }) |o| {
        try refusedWith(error.AlreadyExists, &.{ .{ .{ .name = "l/outside" }, "bad" }, .{ link, "" } }, o);
        try refusedWith(error.NotDirectory, &.{ .{ link, "" }, .{ .{ .name = "l/m", .kind = .symlink, .link = "x" }, "" } }, o);
    }
    try refusedWith(error.AlreadyExists, &.{ .{ link, "" }, .{ .{ .name = "l/outside" }, "bad" } }, .{ .links = .any });
    try refusedWith(error.FileNotFound, &.{ .{ link, "" }, .{ .{ .name = "h", .kind = .hard_link, .link = "l/outside" }, "" } }, .{ .links = .any });
    try attempt(&.{ .{ link, "" }, .{ .{ .name = "l/outside" }, "kept in" } }, .{ .links = .any, .existing = .replace }, "l/ 755\nl/outside 644 1 kept in");
    // Of the same kind as `link`, but harmless as nothing goes through it.
    try attempt(&.{.{ link, "" }}, .{ .links = .any }, "l -> ..");
}

test "a directory with links in it already" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, E, extract.Options, ?anyerror }{
        .{ "..", .{ .name = "l/outside" }, .{}, error.NotDirectory },
        .{ "..", .{ .name = "l/outside" }, .{ .existing = .replace }, error.NotDirectory },
        .{ "..", .{ .name = "l/new/", .kind = .dir }, .{ .existing = .replace }, error.NotDirectory },
        .{ "..", .{ .name = "l/", .kind = .dir, .mode = 0o777 }, .{ .existing = .replace }, error.NotDirectory },
        .{ "..", .{ .name = "h", .kind = .hard_link, .link = "l/outside" }, .{ .existing = .replace }, error.NotDirectory },
        .{ "../outside", .{ .name = "l" }, .{}, error.AlreadyExists },
        .{ "../outside", .{ .name = "l" }, .{ .existing = .replace }, null },
        .{ "../outside", .{ .name = "h", .kind = .hard_link, .link = "l" }, .{}, error.BadLink },
        .{ "../outside", .{ .name = "l", .kind = .symlink, .link = "x" }, .{}, error.AlreadyExists },
        .{ "../outside", .{ .name = "l", .kind = .symlink, .link = "x" }, .{ .existing = .replace }, null },
    }, 0..) |x, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var s: Scratch = .{};
        try s.make();
        defer s.drop();
        try s.in.symLink(io, x[0], "l", .{});
        const b = try archiveOf(a, &.{.{ x[1], if (x[1].kind == .file) "bad" else "" }});
        if (x[3]) |e| try t.expectError(e, run(&s, b, x[2])) else try run(&s, b, x[2]);
        try s.untouched();
    }
}

test "names that are there twice" {
    const f: E = .{ .name = "a" };
    try refusedWith(error.AlreadyExists, &.{ .{ f, "1" }, .{ f, "2" } }, .{});
    try attempt(&.{ .{ f, "1" }, .{ f, "2" } }, .{ .existing = .replace }, "a 644 1 2");
    const l: E = .{ .name = "a", .kind = .symlink, .link = "b" };
    try refusedWith(error.AlreadyExists, &.{ .{ f, "1" }, .{ l, "" } }, .{});
    try refusedWith(error.AlreadyExists, &.{ .{ l, "" }, .{ f, "1" } }, .{});
    try refusedWith(error.AlreadyExists, &.{ .{ l, "" }, .{ l, "" } }, .{});
    try attempt(&.{ .{ f, "1" }, .{ l, "" } }, .{ .existing = .replace }, "a -> b");
    try attempt(&.{ .{ l, "" }, .{ f, "1" } }, .{ .existing = .replace }, "a 644 1 1");
    // A file whose other name stays.
    const h: E = .{ .name = "h", .kind = .hard_link, .link = "a" };
    try attempt(&.{ .{ f, "1" }, .{ h, "" }, .{ f, "2" } }, .{ .existing = .replace }, "a 644 1 2\nh 644 1 1");
    try attempt(&.{ .{ f, "1" }, .{ .{ .name = "h" }, "2" }, .{ h, "" } }, .{ .existing = .replace }, "a 644 2 1\nh 644 2 1");
    // Directories are shared, and not given up for something else.
    const d: E = .{ .name = "d", .kind = .dir, .mode = 0o755 };
    try attempt(&.{ .{ d, "" }, .{ d, "" }, .{ .{ .name = "d/a" }, "1" } }, .{}, "d/ 755\nd/a 644 1 1");
    try refusedWith(error.AlreadyExists, &.{ .{ d, "" }, .{ .{ .name = "d" }, "1" } }, .{ .existing = .replace });
    try refusedWith(error.NotDirectory, &.{ .{ f, "1" }, .{ .{ .name = "a/b" }, "1" } }, .{ .existing = .replace });
}

test "links" {
    const f: E = .{ .name = "a" };
    const link = struct {
        fn make(kind: tar.Kind, to: []const u8) E {
            return .{ .name = "l", .kind = kind, .link = to };
        }
    }.make;
    try refusedWith(error.FileNotFound, &.{.{ link(.hard_link, "a"), "" }}, .{});
    try refusedWith(error.FileNotFound, &.{.{ link(.hard_link, "x/a"), "" }}, .{});
    try refusedWith(error.BadLink, &.{.{ link(.hard_link, "l"), "" }}, .{});
    try refusedWith(error.BadLink, &.{.{ link(.hard_link, "."), "" }}, .{});
    try refusedWith(error.BadLink, &.{ .{ .{ .name = "d", .kind = .dir, .mode = 0o755 }, "" }, .{ link(.hard_link, "d"), "" } }, .{});
    // Another name for a link is another such link, as it is judged from its own place.
    const m: E = .{ .name = "d/m", .kind = .symlink, .link = "../a" };
    try attempt(&.{ .{ f, "1" }, .{ m, "" }, .{ .{ .name = "e/l", .kind = .hard_link, .link = "d/m" }, "" } }, .{}, "a 644 1 1\nd/ 755\nd/m -> ../a\ne/ 755\ne/l -> ../a");
    try refusedWith(error.LinkLeaves, &.{ .{ m, "" }, .{ link(.hard_link, "d/m"), "" } }, .{});
}

test "special files and limits" {
    const p: E = .{ .name = "p", .kind = .fifo };
    try refusedWith(error.SpecialFile, &.{.{ p, "" }}, .{});
    try attempt(&.{ .{ p, "" }, .{ .{ .name = "n", .kind = .char_device, .major = 1, .minor = 3 }, "" } }, .{ .special = .skip }, "");
    const a: E = .{ .name = "a" };
    const b: E = .{ .name = "b" };
    try refusedWith(error.LimitExceeded, &.{ .{ a, "1" }, .{ b, "2" } }, .{ .max_entries = 1 });
    try refusedWith(error.LimitExceeded, &.{.{ a, "123" }}, .{ .max_file = 2 });
    try attempt(&.{ .{ a, "123" }, .{ b, "4" } }, .{ .max_file = 3, .max_total = 4, .max_entries = 2 }, "a 644 1 123\nb 644 1 4");
    try refusedWith(error.LimitExceeded, &.{ .{ a, "123" }, .{ b, "4" } }, .{ .max_total = 3 });
    try refusedWith(error.LimitExceeded, &.{.{ .{ .name = "dddd/a" }, "" }}, .{ .max_names = 67 });
    try attempt(&.{.{ .{ .name = "dddd/a" }, "" }}, .{ .max_names = 68 }, "dddd/ 755\ndddd/a 644 1 ");
    try refusedWith(error.LimitExceeded, &.{.{ .{ .name = "x/y/./z/a" }, "" }}, .{ .max_depth = 2 });
    try attempt(&.{.{ .{ .name = "x/y/z/a" }, "" }}, .{ .max_depth = 3 }, "x/ 755\nx/y/ 755\nx/y/z/ 755\nx/y/z/a 644 1 ");
    const read: u64 = 10;
    const data: [101]u8 = @splat('x');
    try refusedWith(error.LimitExceeded, &.{.{ a, data[0..101] }}, .{ .max_ratio = 5, .ratio_from = 50, .consumed = &read });
    try attempt(&.{.{ a, data[0..50] }}, .{ .max_ratio = 1, .ratio_from = 50, .consumed = &read }, "a 644 1 " ++ data[0..50]);
}

test "a file that breaks off is not left behind" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    const data: [3000]u8 = @splat('x');
    const b = try archiveOf(a, &.{ .{ .{ .name = "a" }, "1" }, .{ .{ .name = "b" }, &data } });
    try t.expectError(error.Truncated, run(&s, b[0..3500], .{}));
    try t.expectEqualStrings("a 644 1 1", try s.tree(a));
}

test "holes" {
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    for (vectors.go) |v| if (std.mem.eql(u8, v[0], "pax-nil-sparse-hole.tar") or std.mem.eql(u8, v[0], "gnu-nil-sparse-hole.tar")) {
        var in: Io.Reader = .fixed(v[1]);
        var r: tar.Reader = .init(t.allocator, &in, .{ .allow_missing_end = true });
        defer r.deinit();
        // Holes take no space.
        var x: Extractor = .init(t.allocator, io, s.in, .{ .existing = .replace, .max_total = 0 });
        defer x.deinit();
        try x.addTar(&r);
        try x.finish();
        const st = try s.in.statFile(io, "sparse.db", .{});
        try t.expectEqual(1000, st.size);
    };
}

test "every part between holes counts as a block" {
    for (vectors.made) |v| if (std.mem.eql(u8, v[0], "gnu-sparse-1.0.tar")) {
        var data: u64 = 0;
        var holes: u64 = 0;
        var in: Io.Reader = .fixed(v[1]);
        var r: tar.Reader = .init(t.allocator, &in, .{});
        while (try r.next()) |e| if (e.kind == .file) {
            var buf: [512]u8 = undefined;
            while (true) {
                holes += @intFromBool(r.skipHole() > 0);
                const n = try r.read(&buf);
                if (n == 0) break;
                data += n;
            }
        };
        r.deinit();
        try t.expect(holes > 0);
        for ([_]u64{ data, data + 4096 * holes }, [_]bool{ false, true }) |max, fits| {
            var s: Scratch = .{};
            try s.make();
            defer s.drop();
            in = .fixed(v[1]);
            r = .init(t.allocator, &in, .{});
            defer r.deinit();
            var x: Extractor = .init(t.allocator, io, s.in, .{ .max_total = max });
            defer x.deinit();
            if (fits) try x.addTar(&r) else try t.expectError(error.LimitExceeded, x.addTar(&r));
        }
    };
}

test "a tree from cpio" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Io.Writer.Allocating = .init(a);
    for (0..2) |i| {
        var w: cpio.Writer = .init(&out.writer, .{ .record = 4 });
        const Put = struct {
            fn f(to: *cpio.Writer, e: cpio.Entry, data: []const u8) !void {
                var x = e;
                x.size = @intCast(data.len);
                try to.begin(x);
                try to.write(data);
            }
        };
        // The numbers mean other files in the second archive.
        if (i == 0) {
            try Put.f(&w, .{ .name = "d/a", .ino = 1, .nlink = 3 }, "");
            try Put.f(&w, .{ .name = "e1", .ino = 2, .nlink = 2 }, "");
            try Put.f(&w, .{ .name = "b", .ino = 1, .nlink = 3 }, "data");
            try Put.f(&w, .{ .name = "c", .ino = 1, .nlink = 3 }, "");
            try Put.f(&w, .{ .name = "e2", .ino = 2, .nlink = 2 }, "");
            try Put.f(&w, .{ .name = "l", .mode = 0o120777 }, "d/a");
            try Put.f(&w, .{ .name = "d", .mode = 0o040700 }, "");
        } else {
            try Put.f(&w, .{ .name = "other", .ino = 1, .nlink = 2, .mode = 0o100600 }, "");
            try Put.f(&w, .{ .name = "other2", .ino = 1, .nlink = 2, .mode = 0o100600 }, "2");
        }
        try w.finish();
    }
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    var in: Io.Reader = .fixed(out.written());
    var r: cpio.Reader = .init(t.allocator, &in, .{ .trailing = .join });
    defer r.deinit();
    var x: Extractor = .init(t.allocator, io, s.in, .{});
    defer x.deinit();
    try x.addCpio(&r);
    try x.finish();
    try t.expectEqualStrings(
        \\b 644 3 data
        \\c 644 3 data
        \\d/ 700
        \\d/a 644 3 data
    ++ "\ne1 644 2 \ne2 644 2 \n" ++
        \\l -> d/a
        \\other 600 2 2
        \\other2 600 2 2
    , try s.tree(a));
    try s.untouched();
}

test "names that lead deep" {
    for ([_]u16{ 3, 2 }) |depth| for ([_]Pair{ .{ .{ .name = "./a//b/./c/f" }, "" }, .{ .{ .name = "a/b/c/d/", .kind = .dir }, "" }, .{ .{ .name = "a/b/c/l", .kind = .symlink, .link = "f" }, "" } }) |p| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var s: Scratch = .{};
        try s.make();
        defer s.drop();
        const r = run(&s, try archiveOf(arena.allocator(), &.{p}), .{ .max_depth = depth });
        if (depth == 3) try r else {
            try t.expectError(error.LimitExceeded, r);
            try t.expectEqualStrings("", try s.tree(arena.allocator()));
        }
    };
}

test "a tree from ZIP" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zeros: [20000]u8 = @splat(0);
    var out: Io.Writer.Allocating = .init(a);
    var w: zip.Writer = .init(a, &out.writer);
    try w.add(.{ .name = "d/", .kind = .dir, .mode = 0o700, .mtime = 1000000000 }, "");
    try w.add(.{ .name = "d/f", .mode = 0o640, .mtime = 1234567890 }, "hello");
    try w.add(.{ .name = "l", .kind = .symlink }, "d/f");
    const at = out.written().len;
    try w.finish("");
    const b: []const u8 = out.written();
    var s: Scratch = .{};
    try s.make();
    defer s.drop();
    {
        var z: zip.Reader = try .init(t.allocator, .fixed(&b), .{});
        defer z.deinit();
        var x: Extractor = .init(t.allocator, io, s.in, .{});
        defer x.deinit();
        try x.addZip(&z);
        try x.finish();
        try t.expectEqual(extract.Counts{ .files = 1, .dirs = 1, .links = 1, .bytes = 5 }, x.counts);
        // Everything is there already.
        var y: Extractor = .init(t.allocator, io, s.in, .{});
        defer y.deinit();
        try t.expectError(error.AlreadyExists, y.addZip(&z));
        try t.expectEqualStrings("d/f", y.path);
    }
    try t.expectEqualStrings("d/ 700\nd/f 640 1 hello\nl -> d/f", try s.tree(a));
    try t.expectEqual(1234567890 * std.time.ns_per_s, (try s.in.statFile(io, "d/f", .{})).mtime.nanoseconds);
    try t.expectEqual(1000000000 * std.time.ns_per_s, (try s.in.statFile(io, "d", .{})).mtime.nanoseconds);

    // The system would cut the target off at the NUL.
    var o2: Io.Writer.Allocating = .init(a);
    var w2: zip.Writer = .init(a, &o2.writer);
    try w2.add(.{ .name = "m", .kind = .symlink }, "a\x00b");
    try w2.finish("");
    const nul: []const u8 = o2.written();
    var z2: zip.Reader = try .init(t.allocator, .fixed(&nul), .{});
    defer z2.deinit();
    var x2: Extractor = .init(t.allocator, io, s.in, .{ .links = .any });
    defer x2.deinit();
    try t.expectError(error.BadLink, x2.addZip(&z2));

    // The ratio is known without the caller's help.
    out.shrinkRetainingCapacity(at);
    w.at = at;
    try w.add(.{ .name = "zeros" }, &zeros);
    try w.finish("");
    const c: []const u8 = out.written();
    var z: zip.Reader = try .init(t.allocator, .fixed(&c), .{});
    defer z.deinit();
    for ([_]?anyerror{ error.LimitExceeded, null }) |want| {
        var x: Extractor = .init(t.allocator, io, s.in, .{ .existing = .replace, .ratio_from = 10000, .max_ratio = if (want == null) 1000 else 100 });
        defer x.deinit();
        if (want) |e| try t.expectError(e, x.addZip(&z)) else try x.addZip(&z);
    }
}
