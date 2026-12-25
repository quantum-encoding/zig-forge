//! zfsls: list the tree in an ext2/3/4 image, or copy one file out of it.

const std = @import("std");
const zfsck = @import("zfsck");
const FileDevice = @import("file_device.zig").FileDevice;

const usage =
    \\usage: zfsls [-c] [-x] IMAGE          list every file (-c with SHA-256, -x with attributes)
    \\       zfsls IMAGE PATH               write the file at PATH to standard output
    \\
;

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |e| {
        std.debug.print("zfsls: {s}\n", .{@errorName(e)});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var opt: zfsck.list.Options = .{};
    var names: [2]?[]const u8 = .{ null, null };
    var n: usize = 0;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "-c")) opt.digest = true else if (std.mem.eql(u8, a, "-x")) opt.xattrs = true else if (n < 2 and (a.len == 0 or a[0] != '-')) {
            names[n] = a;
            n += 1;
        } else n = 3;
    }
    if (n == 0 or n > 2) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    const file = try std.Io.Dir.cwd().openFile(io, names[0].?, .{ .allow_directory = false });
    defer file.close(io);
    var fd: FileDevice = .{ .io = io, .file = file, .size = try file.length(io), .writable = false };
    var fs: zfsck.Fs = try .open(gpa, fd.device(), .{});
    defer fs.deinit();
    var buf: [65536]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &out_file.interface;
    defer out.flush() catch {};
    const path = names[1] orelse {
        try zfsck.list.tree(gpa, &fs, opt, out);
        return 0;
    };
    const ibuf = try gpa.alloc(u8, fs.geo.inode_size);
    defer gpa.free(ibuf);
    const node = try fs.readInode(try fs.resolve(path), ibuf);
    if (node.isDir()) return error.IsDir;
    const chunk = try gpa.alloc(u8, 65536);
    defer gpa.free(chunk);
    var off: u64 = 0;
    while (true) {
        const got = try fs.read(node, off, chunk);
        if (got == 0) break;
        try out.writeAll(chunk[0..got]);
        off += got;
    }
    return 0;
}
