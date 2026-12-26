//! Lists what is in a filesystem with owners, modes and links, one line for each.

const std = @import("std");
const Walker = @import("walk.zig").Walker;
const show = @import("show.zig").show;

pub const Options = struct { sums: bool = false, long: bool = false };

pub fn Listing(comptime Fs: type) type {
    return struct {
        const Volume = Fs.Volume;
        const Node = Fs.Node;

        pub fn all(v: *Volume, path: []const u8, o: Options, out: *std.Io.Writer) !void {
            const trimmed = std.mem.trim(u8, path, "/");
            if (trimmed.len != 0) {
                var n = try v.lookup(path);
                if (!n.isDir()) return line(v, &n, trimmed, o, out);
            }
            var w: Walker(Fs) = try .init(v, try v.openDir(path));
            defer w.deinit();
            while (try w.next()) |found| {
                var n = found;
                try line(v, &n, w.path.items, o, out);
            }
        }

        /// Kind, size, time, sum, path; `long` puts mode, owner, group and links before the size,
        /// the target of a link behind the path, and extended attributes on lines of their own.
        fn line(v: *Volume, n: *Node, path: []const u8, o: Options, out: *std.Io.Writer) !void {
            try out.print("{c} ", .{@as(u8, switch (n.kind) {
                .file => '-',
                .directory => 'd',
                .symlink => 'l',
                .block_device => 'b',
                .char_device => 'c',
                .fifo => 'p',
                .socket => 's',
            })});
            if (o.long) try out.print("{o:0>4} {d} {d} {d} ", .{ n.mode, n.uid, n.gid, if (n.isDir()) 1 else n.links });
            switch (n.kind) {
                .block_device, .char_device => try out.print("{d},{d} ", .{ n.rdev >> 8 & 0xfff, (n.rdev & 0xff) | (n.rdev >> 12 & 0xfff00) }),
                else => try out.print("{d} ", .{n.size}),
            }
            try out.print("{d} ", .{n.modified().toUnix() orelse 0});
            if (o.sums) {
                if (n.kind != .file) {
                    try out.writeAll("- ");
                } else {
                    var buf: [4096]u8 = undefined;
                    var h: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&buf);
                    try copy(v, n, &h.writer);
                    try h.writer.flush();
                    try out.print("{x} ", .{&h.hasher.finalResult()});
                }
            }
            try show(out, path);
            if (o.long) {
                if (n.kind == .symlink) {
                    const to = try target(v, n);
                    defer v.gpa.free(to);
                    try out.writeAll(" -> ");
                    try show(out, to);
                }
                var arena: std.heap.ArenaAllocator = .init(v.gpa);
                defer arena.deinit();
                var it = try v.xattrs(n);
                while (try it.next(arena.allocator())) |x| {
                    try out.writeAll("\n  ");
                    try show(out, x.name);
                    try out.writeByte('=');
                    try show(out, x.value);
                    _ = arena.reset(.retain_capacity);
                }
            }
            try out.writeByte('\n');
        }

        pub fn target(v: *Volume, n: *const Node) ![]u8 {
            const buf = try v.gpa.alloc(u8, @intCast(n.size));
            errdefer v.gpa.free(buf);
            _ = try v.target(n, buf);
            return buf;
        }

        pub fn copy(v: *Volume, n: *Node, out: *std.Io.Writer) !void {
            const buf = try v.gpa.alloc(u8, 1 << 18);
            defer v.gpa.free(buf);
            var at: u64 = 0;
            while (true) {
                const got = try v.read(n, at, buf);
                if (got == 0) return;
                try out.writeAll(buf[0..got]);
                at += got;
            }
        }
    };
}
