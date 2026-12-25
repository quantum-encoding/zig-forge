//! zfsck: check an ext2/3/4 image.

const std = @import("std");
const zfsck = @import("zfsck");
const FileDevice = @import("file_device.zig").FileDevice;

const usage =
    \\usage: zfsck -n [options] IMAGE
    \\
    \\Check an ext2, ext3 or ext4 filesystem image. The image is opened read-only.
    \\
    \\  -n              check only
    \\  -f              accepted for compatibility: every check is a full check
    \\  -b BLOCK        use the backup superblock at BLOCK
    \\  -B SIZE         block size to go with -b
    \\  --replay        judge the filesystem as it would be after journal recovery
    \\  -q              print only the summary
    \\  -V              print the version
    \\
    \\Exit status, as e2fsck: 0 no errors, 4 errors left uncorrected, 8 operational error,
    \\16 usage error.
    \\
;

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |e| {
        std.debug.print("zfsck: {s}\n", .{@errorName(e)});
        return 8;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var opt: zfsck.fsck.Options = .{};
    var read_only = false;
    var quiet = false;
    var path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-b") or std.mem.eql(u8, a, "-B")) {
            i += 1;
            if (i >= args.len) return misuse();
            const v = std.fmt.parseInt(u32, args[i], 10) catch return misuse();
            if (a[1] == 'b') opt.super_block = v else opt.block_size = v;
        } else if (std.mem.eql(u8, a, "--replay")) {
            opt.replay = true;
        } else if (std.mem.eql(u8, a, "--help")) {
            try out.writeAll(usage);
            return 0;
        } else if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'n' => read_only = true,
                'f' => {},
                'q' => quiet = true,
                'V' => {
                    try out.writeAll("zfsck 0.1.0\n");
                    return 0;
                },
                else => return misuse(),
            };
        } else if (path == null) path = a else return misuse();
    }
    const name = path orelse return misuse();
    if (!read_only) return misuse();

    const now = std.Io.Clock.real.now(io).toSeconds();
    opt.now = std.math.cast(u32, now) orelse 0;
    const file = std.Io.Dir.cwd().openFile(io, name, .{ .allow_directory = false }) catch |e| {
        std.debug.print("zfsck: {s}: {s}\n", .{ name, @errorName(e) });
        return 8;
    };
    defer file.close(io);
    var fd: FileDevice = .{ .io = io, .file = file, .size = try file.length(io), .writable = false };
    var overlay: zfsck.Overlay = .init(gpa, fd.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = zfsck.fsck.run(gpa, &overlay, opt, &log) catch |e| {
        if (!quiet) try printLog(out, &log);
        try out.flush();
        std.debug.print("zfsck: {s}: {s}\n", .{ name, explain(e) });
        return 8;
    };
    if (!quiet) try printLog(out, &log);
    if (res.replayed) |r| try out.print("{s}: journal: {d} transactions, {d} blocks replayed in memory\n", .{ name, r.transactions, r.blocks });
    try out.print("{s}: {s}, {d}/{d} files, {d}/{d} blocks", .{
        name, if (log.damage == 0) "clean" else "errors found", res.inodes_used, res.inodes, res.blocks_used, res.blocks,
    });
    if (log.damage != 0) try out.print(", {d} problems", .{log.damage});
    try out.writeByte('\n');
    return if (log.damage == 0) 0 else 4;
}

fn printLog(out: *std.Io.Writer, log: *const zfsck.problem.Log) !void {
    for (log.items.items) |p| try out.print("{f}\n", .{p});
    const shown = log.items.items.len;
    if (log.damage + log.notes > shown) try out.print("... and {d} more\n", .{log.damage + log.notes - shown});
}

fn misuse() u8 {
    std.debug.print("{s}", .{usage});
    return 16;
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.BadMagic => "not an ext2/3/4 filesystem, and no backup superblock was found",
        error.Truncated => "the image is shorter than the filesystem it holds",
        error.UnsupportedFeature => "the filesystem uses a feature zfsck does not know",
        error.Unsupported => "the journal needs recovery that zfsck cannot do",
        error.JournalDevice => "this is an external journal, not a filesystem",
        error.InputOutput => "read error",
        else => @errorName(e),
    };
}
