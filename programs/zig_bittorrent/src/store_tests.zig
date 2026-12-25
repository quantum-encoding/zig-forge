const std = @import("std");
const bt = @import("zig_bittorrent");
const scan = @import("scan.zig");
const Store = @import("store.zig").Store;
const testing = std.testing;
const Io = std.Io;
const Dir = Io.Dir;

/// A directory outside the source tree.
const Scratch = struct {
    dir: Dir,
    base: Dir,
    name: [24]u8,

    fn init() !Scratch {
        const io = testing.io;
        const temp = if (testing.environ.getPosix("TMPDIR")) |t| t else "/tmp";
        var s: Scratch = .{ .dir = undefined, .base = try Dir.cwd().openDir(io, temp, .{}), .name = undefined };
        var random: [10]u8 = undefined;
        io.random(&random);
        _ = std.fmt.bufPrint(&s.name, "zbt-{x}", .{&random}) catch return error.NoSpaceLeft;
        try s.base.createDir(io, &s.name, .default_dir);
        s.dir = try s.base.openDir(io, &s.name, .{ .iterate = true });
        return s;
    }
    fn deinit(s: *Scratch) void {
        s.dir.close(testing.io);
        s.base.deleteTree(testing.io, &s.name) catch {};
        s.base.close(testing.io);
    }
};

fn make(a: std.mem.Allocator, s: *Scratch, name: []const u8, format: bt.create.Format) !bt.Metainfo {
    var path: [4096]u8 = undefined;
    const n = try s.dir.realPathFile(testing.io, name, &path);
    var w: Io.Writer.Allocating = .init(a);
    var problem: scan.Problem = .{};
    try scan.create(testing.allocator, a, testing.io, path[0..n], .{ .name = name, .format = format, .piece_length = 16384 }, &w.writer, &problem);
    return bt.metainfo.parse(a, w.written());
}

fn put(s: *Scratch, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try s.dir.createDirPath(testing.io, d);
    try s.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "pieces copied from one store to another make the same files" {
    var s: Scratch = try .init();
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 50_000);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 >> 3);
    try put(&s, "src/t/x/big", big);
    try put(&s, "src/t/empty", "");
    try put(&s, "src/t/small", "hello");
    var src = try s.dir.openDir(testing.io, "src", .{});
    defer src.close(testing.io);
    for ([_]bt.create.Format{ .v1, .v2, .hybrid }) |format| {
        const m = blk: {
            var in: Scratch = s;
            in.dir = src;
            break :blk try make(a, &in, "t", format);
        };
        var from: Store = .init(testing.io, src, &m, m.top(), false);
        defer from.deinit();
        try s.dir.createDirPath(testing.io, "dst");
        defer s.dir.deleteTree(testing.io, "dst") catch {};
        var dst = try s.dir.openDir(testing.io, "dst", .{});
        defer dst.close(testing.io);
        var to: Store = .init(testing.io, dst, &m, "t.part", true);
        defer to.deinit();
        const buffer = try a.alloc(u8, m.piece_length);
        try testing.expectEqual(.bad, try to.check(0, buffer));
        try testing.expect(!try to.lengthsRight());
        _ = try to.prepare();
        for (0..m.piece_count) |i| {
            const piece: u32 = @intCast(i);
            try testing.expectEqual(.good, try from.check(piece, buffer));
            try to.write(piece, buffer[0..m.pieceLength(piece)]);
            try testing.expectEqual(.good, try to.check(piece, buffer));
        }
        try to.sync();
        _ = try to.prepare(); // keeps what is there
        try testing.expectEqual(.good, try to.check(0, buffer));
        try testing.expect(try to.lengthsRight());
        try testing.expectEqualSlices(u8, big, try dst.readFileAlloc(testing.io, "t.part/x/big", a, .unlimited));
        try testing.expectEqualStrings("hello", try dst.readFileAlloc(testing.io, "t.part/small", a, .unlimited));
        try testing.expectEqualStrings("", try dst.readFileAlloc(testing.io, "t.part/empty", a, .unlimited));
        // Every piece is still right when a file goes on behind its end.
        try testing.expect(try to.lengthsRight());
        const longer = try dst.openFile(testing.io, "t.part/small", .{ .mode = .read_write });
        try longer.setLength(testing.io, 6);
        longer.close(testing.io);
        try testing.expect(!try to.lengthsRight());
        _ = try to.prepare();
        try testing.expect(try to.lengthsRight());
        // Padding is not a file.
        try testing.expectError(error.FileNotFound, dst.statFile(testing.io, "t.part/.pad", .{}));
    }
}

test "links in the way are not followed" {
    var s: Scratch = try .init();
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(&s, "t/d/file", "new contents");
    try put(&s, "t/e", "x");
    const m = try make(a, &s, "t", .v2);
    const piece: u32 = 0; // t/d/file
    try testing.expectEqualStrings("t/d/file", m.files[0].path);
    try put(&s, "outside/file", "precious....");

    const Case = struct { below: []const u8, link: []const u8, target: []const u8 };
    for ([_]Case{
        .{ .below = "one", .link = "one/t", .target = "../outside" },
        .{ .below = "two", .link = "two/t/d", .target = "../../outside" },
        .{ .below = "three", .link = "three/t/d/file", .target = "../../../outside/file" },
        .{ .below = "four", .link = "four/t/d/file", .target = "nowhere" },
    }) |c| {
        errdefer std.debug.print("case {s}\n", .{c.below});
        if (std.fs.path.dirname(c.link)) |d| try s.dir.createDirPath(testing.io, d);
        try s.dir.symLink(testing.io, c.target, c.link, .{});
        var below = try s.dir.openDir(testing.io, c.below, .{});
        defer below.close(testing.io);
        var st: Store = .init(testing.io, below, &m, "t", true);
        defer st.deinit();
        try testing.expectError(error.WrongFile, st.prepare());
        try testing.expectError(error.WrongFile, st.write(piece, "new contents"));
        var out: [12]u8 = undefined;
        try testing.expectError(error.WrongFile, st.read(piece, 0, &out));
        try testing.expect(!try st.lengthsRight());
    }
    try testing.expectEqualStrings("precious....", try s.dir.readFileAlloc(testing.io, "outside/file", a, .unlimited));
    try testing.expectError(error.FileNotFound, s.dir.statFile(testing.io, "four/t/d/nowhere", .{}));
}

test "a FIFO in the way is not waited for" {
    var s: Scratch = try .init();
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try put(&s, "t/a", "x");
    try put(&s, "t/b", "y");
    const m = try make(arena.allocator(), &s, "t", .v2);
    try s.dir.deleteFile(testing.io, "t/a");
    var path: [4096]u8 = undefined;
    const n = try s.dir.realPathFile(testing.io, "t", &path);
    const made = try std.process.run(arena.allocator(), testing.io, .{ .argv = &.{ "mkfifo", try std.mem.concat(arena.allocator(), u8, &.{ path[0..n], "/a" }) } });
    try testing.expectEqualStrings("", made.stderr);
    var st: Store = .init(testing.io, s.dir, &m, "t", false);
    defer st.deinit();
    var out: [1]u8 = undefined;
    try testing.expectError(error.WrongFile, st.read(0, 0, &out));
    try testing.expectError(error.WrongFile, st.prepare());
}

test "links and devices do not go into a torrent" {
    var s: Scratch = try .init();
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try put(&s, "t/a", "x");
    try s.dir.symLink(testing.io, "a", "t/b", .{});
    try testing.expectError(error.SymlinksUnsupported, make(arena.allocator(), &s, "t", .v2));
}

test "the executable bit travels" {
    var s: Scratch = try .init();
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try put(&s, "t/a", "x");
    try put(&s, "t/b", "y");
    try s.dir.setFilePermissions(testing.io, "t/b", .fromMode(0o755), .{});
    for ([_]bt.create.Format{ .v1, .v2, .hybrid }) |format| {
        const m = try make(arena.allocator(), &s, "t", format);
        var st: Store = .init(testing.io, s.dir, &m, "copy", true);
        defer st.deinit();
        _ = try st.prepare();
        defer s.dir.deleteTree(testing.io, "copy") catch {};
        const x = try s.dir.statFile(testing.io, "copy/a", .{});
        const y = try s.dir.statFile(testing.io, "copy/b", .{});
        try testing.expectEqual(0, x.permissions.toMode() & 0o111);
        try testing.expect(y.permissions.toMode() & 0o100 != 0);
    }
}
