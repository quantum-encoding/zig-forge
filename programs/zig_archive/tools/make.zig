//! Writes an archive again in another format, for other programs to read.
//! usage: make ustar|pax|gnu|newc IN OUT       IN is tar or cpio

const std = @import("std");
const archive = @import("archive");
const tar = archive.tar;
const cpio = archive.cpio;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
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
