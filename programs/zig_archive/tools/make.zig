//! Writes an archive again in another format, for other programs to read.
//! usage: make ustar|pax|gnu|newc IN OUT       IN is tar or cpio
//!        make stored|deflate|zstd IN OUT       ZIP, IN is tar
//!        make large - OUT                      ZIP with all that needs ZIP64, 4.3 GB

const std = @import("std");
const archive = @import("archive");
const tar = archive.tar;
const cpio = archive.cpio;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    if (std.mem.eql(u8, args[1], "large")) return large(init.gpa, io, args[3]);
    const bytes = try cwd.readFileAlloc(io, args[2], init.arena.allocator(), .limited(1 << 30));
    const f = try cwd.createFile(io, args[3], .{});
    defer f.close(io);
    var buf: [65536]u8 = undefined;
    var out = f.writer(io, &buf);
    const w = &out.interface;
    var in: std.Io.Reader = .fixed(bytes);
    const gpa = init.gpa;
    if (std.mem.eql(u8, args[1], "newc")) {
        var to: cpio.Writer = .init(w, .{});
        if (std.mem.startsWith(u8, bytes, "07070")) {
            var from: cpio.Reader = .init(gpa, &in, .{});
            defer from.deinit();
            while (try from.next()) |e| {
                try to.begin(e);
                try copy(&from, &to);
            }
        } else {
            var from: tar.Reader = .init(gpa, &in, .{});
            defer from.deinit();
            var ino: u32 = 0;
            while (try from.next()) |e| {
                ino += 1;
                const kind: u32 = switch (e.kind) {
                    .file => 0o100000,
                    .symlink => 0o120000,
                    .dir => 0o040000,
                    .char_device => 0o020000,
                    .block_device => 0o060000,
                    .fifo => 0o010000,
                    .hard_link, .other => continue,
                };
                try to.begin(.{
                    .name = std.mem.trimEnd(u8, e.name, "/"),
                    .mode = kind | e.mode,
                    .ino = ino,
                    .uid = std.math.lossyCast(u32, e.uid),
                    .gid = std.math.lossyCast(u32, e.gid),
                    .mtime = std.math.lossyCast(u32, e.mtime.sec),
                    .size = @intCast(if (e.kind == .symlink) e.link.len else e.size),
                    .major = e.major,
                    .minor = e.minor,
                });
                if (e.kind == .symlink) try to.write(e.link) else try copy(&from, &to);
            }
        }
        try to.finish();
    } else if (std.meta.stringToEnum(@FieldType(archive.zip.New, "method"), args[1])) |method| {
        var to: archive.zip.Writer = .init(gpa, w);
        defer to.deinit();
        var from: tar.Reader = .init(gpa, &in, .{});
        defer from.deinit();
        while (try from.next()) |e| {
            const n: archive.zip.New = .{
                .name = e.name,
                .kind = switch (e.kind) {
                    .file => .file,
                    .dir => .dir,
                    .symlink => .symlink,
                    else => continue,
                },
                .mode = @truncate(e.mode),
                .mtime = e.mtime.sec,
                .method = method,
                .level = @intCast(1 + to.count % 9),
            };
            if (e.kind != .file) {
                try to.add(n, e.link);
            } else if (to.count % 3 == 0) {
                var all: std.Io.Writer.Allocating = .init(gpa);
                defer all.deinit();
                try from.stream(&all.writer);
                try to.add(n, all.written());
            } else {
                try to.begin(n, if (to.count % 3 == 1) e.size else null);
                try copy(&from, &to);
                try to.end();
            }
        }
        try to.finish("a comment");
    } else {
        const format = std.meta.stringToEnum(tar.Format, args[1]) orelse return error.Usage;
        var to: tar.Writer = .init(gpa, w, .{ .format = format });
        defer to.deinit();
        var from: tar.Reader = .init(gpa, &in, .{});
        defer from.deinit();
        while (try from.next()) |e| {
            var x = e;
            x.records = &.{};
            try to.begin(x);
            try copy(&from, &to);
        }
        try to.finish();
    }
    try w.flush();
}

fn copy(from: anytype, to: anytype) !void {
    var buf: [10000]u8 = undefined;
    while (true) {
        const n = try from.read(&buf);
        if (n == 0) return;
        try to.write(buf[0..n]);
    }
}

fn large(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var buf: [65536]u8 = undefined;
    var out = f.writer(io, &buf);
    var z: archive.zip.Writer = .init(gpa, &out.interface);
    defer z.deinit();
    const zeros: [65536]u8 = @splat(0);
    const size = (1 << 32) + 65536;
    for ([_]?u64{ null, size }, [_]archive.zip.New{ .{ .name = "deflate", .level = 1 }, .{ .name = "stored", .method = .stored } }) |n, e| {
        try z.begin(e, n);
        for (0..size / zeros.len) |_| try z.write(&zeros);
        try z.end();
    }
    for (0..70000) |i| {
        var name: [16]u8 = undefined;
        try z.add(.{ .name = try std.fmt.bufPrint(&name, "f{d}", .{i}) }, "x");
    }
    try z.finish("");
    try out.interface.flush();
}
