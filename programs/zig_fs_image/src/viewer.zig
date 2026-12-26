//! The commands of zfsimg for filesystems that have owners, modes and links, and are only read.

const std = @import("std");
const fsimg = @import("zig_fs_image");
const show = fsimg.show;

pub const Command = enum { info, ls, cat, get, check };

pub const Options = struct {
    sums: bool = false,
    long: bool = false,
    /// The most that `get` writes.
    max: u64 = 64 << 30,
};

pub fn Viewer(comptime Fs: type) type {
    return struct {
        const Volume = Fs.Volume;
        const Node = Fs.Node;
        const Listing = fsimg.Listing(Fs);

        /// `words`: the image, and what the command has besides.
        pub fn run(v: *Volume, words: []const []const u8, io: std.Io, out: *std.Io.Writer, c: Command, o: Options) !u8 {
            switch (c) {
                .info => try v.info(out),
                .ls => try Listing.all(v, if (words.len > 1) words[1] else "", .{ .sums = o.sums, .long = o.long }, out),
                .cat => {
                    var n = try v.lookup(words[1]);
                    try Listing.copy(v, &n, out);
                },
                .get => return get(v, words[1], io, words[2], o.max),
                .check => return check(v, words[0], out),
            }
            return 0;
        }

        const Mode = struct { path: []const u8, mode: u16 };

        fn get(v: *Volume, path: []const u8, io: std.Io, host: []const u8, max: u64) !u8 {
            const cwd = std.Io.Dir.cwd();
            var left: fsimg.Budget = .{ .left = max };
            if (std.mem.trim(u8, path, "/").len != 0) {
                var n = try v.lookup(path);
                if (!n.isDir()) return @intFromBool(!try one(v, &n, io, cwd, host, host, &left));
            }
            const dir = try v.openDir(path);
            // New and ours. Everything below is new too, so that no link in the image is followed:
            // a directory is only gone into if it could be made.
            try cwd.createDir(io, host, .default_dir);
            var top = try cwd.openDir(io, host, .{});
            defer top.close(io);
            var arena: std.heap.ArenaAllocator = .init(v.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var modes: std.ArrayList(Mode) = .empty;
            var w: fsimg.Walker(Fs) = try .init(v, dir);
            defer w.deinit();
            var all = true;
            while (try w.next()) |found| {
                var n = found;
                if (n.isDir()) {
                    try top.createDir(io, w.path.items, .default_dir);
                    try modes.append(a, .{ .path = try a.dupe(u8, w.path.items), .mode = n.mode });
                } else if (!try one(v, &n, io, top, w.path.items, w.path.items, &left)) all = false;
            }
            // The innermost first, as nothing can be reached below one without permissions.
            while (modes.pop()) |m| try top.setFilePermissions(io, m.path, permissions(m.mode), .{});
            return @intFromBool(!all);
        }

        /// Without set-user-ID and the like: the file belongs to whoever runs this.
        fn permissions(mode: u16) std.Io.File.Permissions {
            return if (@hasDecl(std.Io.File.Permissions, "fromMode")) .fromMode(mode & 0o777) else .default_file;
        }

        /// False if it is a kind that is left out.
        fn one(v: *Volume, n: *Node, io: std.Io, dir: std.Io.Dir, path: []const u8, name: []const u8, left: *fsimg.Budget) !bool {
            switch (n.kind) {
                .file => {
                    try left.take(n.size);
                    const file = try dir.createFile(io, path, .{ .exclusive = true });
                    defer file.close(io);
                    const buf = try v.gpa.alloc(u8, 1 << 18);
                    defer v.gpa.free(buf);
                    var at: u64 = 0;
                    while (true) {
                        const got = try v.read(n, at, buf);
                        if (got == 0) break;
                        if (!std.mem.allEqual(u8, buf[0..got], 0)) try file.writePositionalAll(io, buf[0..got], at);
                        at += got;
                    }
                    try file.setLength(io, n.size);
                    try file.setPermissions(io, permissions(n.mode));
                },
                .symlink => {
                    const to = try Listing.target(v, n);
                    defer v.gpa.free(to);
                    if (std.mem.indexOfScalar(u8, to, 0) != null) return error.Corrupt;
                    try dir.symLink(io, to, path, .{});
                },
                else => {
                    var buf: [256]u8 = undefined;
                    var w = std.Io.File.stderr().writerStreaming(io, &buf);
                    try w.interface.writeAll("zfsimg: left out, not a file, directory or symbolic link: ");
                    try show(&w.interface, name);
                    try w.interface.writeByte('\n');
                    try w.interface.flush();
                    return false;
                },
            }
            return true;
        }

        fn check(v: *Volume, name: []const u8, out: *std.Io.Writer) !u8 {
            var r = try Fs.check(v);
            defer r.deinit();
            for (r.problems.items) |p| {
                try out.print("damage: {s}", .{@tagName(p.kind)});
                if (p.start != 0) try out.print(", inode {d}", .{p.start});
                try out.writeByte('\n');
            }
            if (r.damage > r.problems.items.len) try out.print("and {d} more\n", .{r.damage - r.problems.items.len});
            try out.print("{s}: {s}, {d} files, {d} directories\n", .{ name, if (r.damage == 0) "clean" else "damaged", r.files, r.dirs });
            return if (r.damage == 0) 0 else 4;
        }
    };
}
