//! The file layer against a real directory, outside the source tree ($TMPDIR or /tmp).
const std = @import("std");
const zlog = @import("zlog");
const std_storage = @import("std_storage.zig");
const support = @import("test_support.zig");
const testing = std.testing;
const Io = std.Io;

const Scratch = struct {
    path_buf: [256]u8 = undefined,
    path: []const u8 = "",
    dir: Io.Dir = undefined,

    fn init(s: *Scratch) !void {
        const base = testing.environ.getPosix("TMPDIR") orelse "/tmp";
        var r: [8]u8 = undefined;
        testing.io.random(&r);
        s.path = try std.fmt.bufPrint(&s.path_buf, "{s}/zlogd-test-{x}", .{ base, r });
        try Io.Dir.createDirAbsolute(testing.io, s.path, .fromMode(0o700));
        s.dir = try Io.Dir.openDirAbsolute(testing.io, s.path, .{ .iterate = true });
    }
    fn deinit(s: *Scratch) void {
        s.dir.close(testing.io);
        Io.Dir.cwd().deleteTree(testing.io, s.path) catch {};
    }
};

test "names: only the exact spelling is a segment" {
    try testing.expectEqualStrings("00000000000000ff.zlog", &std_storage.segmentName(255));
    try testing.expectEqual(255, std_storage.parseName("00000000000000ff.zlog"));
    for ([_][]const u8{ "", "ff.zlog", "00000000000000FF.zlog", "+0000000000000ff.zlog", "00000000000000ff.zlogx", "0000000000000_ff.zlog", "00000000000000ff.log " }) |n|
        try testing.expectEqual(null, std_storage.parseName(n));
}

test "a log in a real directory: append, reopen, rotate, verify, mode 0640" {
    var s: Scratch = .{};
    try s.init();
    defer s.deinit();
    // Files that are not segments are left alone and not counted.
    try s.dir.writeFile(testing.io, .{ .sub_path = "lock", .data = "" });
    const l = try testing.allocator.create(zlog.Log);
    defer testing.allocator.destroy(l);
    var d: std_storage.DirStorage = .{ .io = testing.io, .dir = s.dir, .writable = true };
    defer d.close();
    var buf: [zlog.entry.max_len]u8 = undefined;
    var n: u64 = 1;
    for (0..4) |_| {
        try l.open(d.storage(), .{ .segment_max = 2 * zlog.format.block_len, .total_max = 1 << 30 }, support.boot, 1);
        try testing.expectEqual(n - 1, l.seq);
        for (0..25) |_| {
            try testing.expectEqual(n, try l.append(support.makeEntry(&buf, n, 3000), 1));
            n += 1;
        }
        try l.sync();
        d.close();
    }
    var ids: [64]u64 = undefined;
    const list = try d.storage().list(&ids);
    try testing.expectEqual(3, list.len);
    var c: support.Counts = .{};
    var block: [zlog.format.block_len]u8 = undefined;
    const rep = try zlog.verify.verify(d.storage(), list, &block, null, &c, support.count);
    try testing.expectEqual(support.Counts{}, c);
    try testing.expectEqual(100, rep.entries);
    const st = try s.dir.statFile(testing.io, &std_storage.segmentName(1), .{});
    try testing.expectEqual(0o640, st.permissions.toMode() & 0o777);
    _ = try s.dir.statFile(testing.io, "lock", .{});
}

test "a new segment never replaces a file, and only a regular file is one" {
    var s: Scratch = .{};
    try s.init();
    defer s.deinit();
    try s.dir.writeFile(testing.io, .{ .sub_path = &std_storage.segmentName(1), .data = "precious" });
    try s.dir.createDir(testing.io, &std_storage.segmentName(2), .fromMode(0o700));
    var d: std_storage.DirStorage = .{ .io = testing.io, .dir = s.dir, .writable = false };
    defer d.close();
    try testing.expectError(error.Failed, d.storage().create(1));
    var b: [16]u8 = undefined;
    try testing.expectEqualStrings("precious", b[0..try d.storage().read(1, 0, &b)]);
    // Opened for reading only.
    try testing.expectError(error.Failed, d.storage().write(1, 0, "x"));
    try testing.expectError(error.Failed, d.storage().size(2));
}

test "a symbolic link in a segment's place is not followed" {
    var s: Scratch = .{};
    try s.init();
    defer s.deinit();
    try s.dir.writeFile(testing.io, .{ .sub_path = "target", .data = "secret" });
    try s.dir.symLink(testing.io, "target", &std_storage.segmentName(1), .{});
    var d: std_storage.DirStorage = .{ .io = testing.io, .dir = s.dir, .writable = true };
    defer d.close();
    var b: [8]u8 = undefined;
    try testing.expectError(error.Failed, d.storage().read(1, 0, &b));
}
