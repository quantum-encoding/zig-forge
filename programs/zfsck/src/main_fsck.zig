//! zfsck: check or repair an ext2/3/4 image.

const std = @import("std");
const zfsck = @import("zfsck");
const FileDevice = @import("file_device.zig").FileDevice;
const guard = @import("guard.zig");

const usage =
    \\usage: zfsck -n [options] IMAGE             check; the image is opened read-only
    \\       zfsck -y [-z UNDO] [options] IMAGE   repair
    \\       zfsck --undo UNDO [-F] IMAGE         take a repair back
    \\
    \\Check or repair an ext2, ext3 or ext4 filesystem image.
    \\
    \\  -n              check only
    \\  -y              replay the journal and repair everything. The old contents of what
    \\                  changes go to an undo file first
    \\  -z FILE         the undo file (IMAGE.undo); it must not exist
    \\  -f              accepted for compatibility: every check is a full check
    \\  -b BLOCK        use the backup superblock at BLOCK
    \\  -B SIZE         block size to go with -b
    \\  --replay        with -n: judge the filesystem as it would be after journal recovery
    \\  -F              with --undo: even if the image has changed since
    \\  -q              print only the summary
    \\  -V              print the version
    \\
    \\Exit status, as e2fsck: 0 no errors, 1 errors corrected, 4 errors left uncorrected,
    \\8 operational error, 16 usage error.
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
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var opt: zfsck.fsck.Options = .{};
    var read_only = false;
    var fix = false;
    var force = false;
    var undo_path: ?[]const u8 = null;
    var undoing = false;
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
        } else if (std.mem.eql(u8, a, "-z") or std.mem.eql(u8, a, "--undo")) {
            i += 1;
            if (i >= args.len or undo_path != null) return misuse();
            undo_path = args[i];
            undoing = a[1] == '-';
        } else if (std.mem.eql(u8, a, "--replay")) {
            opt.replay = true;
        } else if (std.mem.eql(u8, a, "--help")) {
            try out.writeAll(usage);
            return 0;
        } else if (a.len > 1 and a[0] == '-') {
            for (a[1..]) |ch| switch (ch) {
                'n' => read_only = true,
                'y' => fix = true,
                'F' => force = true,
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
    if (@as(u8, @intFromBool(read_only)) + @intFromBool(fix) + @intFromBool(undoing) != 1) return misuse();
    if (read_only and undo_path != null) return misuse();

    opt.now = std.math.cast(u32, std.Io.Clock.real.now(io).toSeconds()) orelse 0;
    if (!read_only) if (try guard.refusal(init.arena.allocator(), io, name)) |why| {
        std.debug.print("zfsck: {s}: {s}\n", .{ name, why });
        return 8;
    };
    const file = std.Io.Dir.cwd().openFile(io, name, .{
        .allow_directory = false,
        .mode = if (read_only) .read_only else .read_write,
        // Two repairs at once would each undo the other's sense of what was there.
        .lock = if (read_only) .none else .exclusive,
        .lock_nonblocking = !read_only,
    }) catch |e| {
        std.debug.print("zfsck: {s}: {s}\n", .{ name, if (e == error.WouldBlock) "in use by another program" else @errorName(e) });
        return 8;
    };
    defer file.close(io);
    var fd: FileDevice = .{ .io = io, .file = file, .size = try file.length(io), .writable = false };
    if (undoing) {
        fd.writable = true;
        return takeBack(io, out, name, &fd, undo_path.?, force);
    }
    if (fix) {
        opt.replay = true;
        opt.until_clean = true;
        opt.want_lost_found = true;
    }
    const watched = if (fix) try zfsck.mmp.state(fd.device()) else .free;
    if (!try unused(io, out, name, quiet, fd.device(), null, watched)) return 8;
    if (fix) {
        fd.writable = true;
        const back = zfsck.boot.takeBack(fd.device(), true) catch |e| {
            std.debug.print("zfsck: {s}: a repair at boot was cut short and cannot be taken back: {s}\n", .{ name, @errorName(e) });
            return 8;
        };
        fd.writable = false;
        if (back orelse false) try out.print("{s}: a repair at boot was cut short; taken back\n", .{name});
    } else if (try zfsck.boot.halfRepaired(fd.device())) try out.print("{s}: a repair at boot was cut short; -y takes it back first\n", .{name});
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
    if (res.replayed) |r| {
        try out.print("{s}: journal: {d} transactions, {d} blocks", .{ name, r.transactions, r.blocks });
        if (r.fast_commits != 0) try out.print(", {d} fast commits", .{r.fast_commits});
        try out.print(" replayed{s}\n", .{if (fix) "" else " in memory"});
    }
    var status: u8 = if (log.damage == 0) 0 else 4;
    var verdict: []const u8 = if (log.damage == 0) "clean" else "errors found";
    if (fix) {
        if (!res.clean) {
            try out.print("{s}: some errors cannot be repaired; the image was not changed\n", .{name});
        } else {
            const pieces: []const u64 = try zfsck.repair.plan(gpa, &overlay);
            defer gpa.free(pieces);
            if (pieces.len != 0 and watched == .free) {
                var sb: zfsck.format.Super = undefined;
                try overlay.device().read(zfsck.format.super_offset, &sb.raw);
                if (!try unused(io, out, name, quiet, fd.device(), &sb, try zfsck.mmp.stateBy(&sb, fd.device()))) return 8;
            }
            if (pieces.len != 0) {
                const undo_name = undo_path orelse try std.mem.concat(init.arena.allocator(), u8, &.{ name, ".undo" });
                const undo_file = std.Io.Dir.cwd().createFile(io, undo_name, .{ .read = true, .exclusive = true }) catch |e| {
                    try out.flush();
                    std.debug.print("zfsck: undo file {s}: {s}; the image was not changed\n", .{ undo_name, if (e == error.PathAlreadyExists) "exists: an earlier repair can still be taken back with --undo, or name another with -z" else @errorName(e) });
                    return 8;
                };
                defer undo_file.close(io);
                // The undo file must still have its name after a power cut.
                syncParent(io, undo_name) catch |e| {
                    try out.flush();
                    std.debug.print("zfsck: directory of {s}: {s}; the image was not changed\n", .{ undo_name, @errorName(e) });
                    return 8;
                };
                const room = zfsck.repair.storeSize(pieces.len);
                try undo_file.setLength(io, room);
                var store: FileDevice = .{ .io = io, .file = undo_file, .size = room, .writable = true };
                fd.writable = true;
                zfsck.repair.apply(&overlay, pieces, store.device()) catch |e| {
                    try out.flush();
                    std.debug.print("zfsck: {s}: writing failed ({s}); 'zfsck --undo {s} {s}' restores the image\n", .{ name, @errorName(e), undo_name, name });
                    return 8;
                };
                try out.print("{s}: {d} KiB written; undo file: {s}\n", .{ name, pieces.len, undo_name });
            }
            // As in e2fsck, recovering the journal is routine; anything else written is a
            // correction, even if it was only worth a note.
            if (log.damage != 0 or (pieces.len != 0 and res.replayed == null)) {
                status = 1;
                verdict = "repaired";
            }
        }
    }
    try out.print("{s}: {s}, {d}/{d} files, {d}/{d} blocks", .{ name, verdict, res.inodes_used, res.inodes, res.blocks_used, res.blocks });
    if (log.damage != 0) try out.print(", {d} problems", .{log.damage});
    try out.writeByte('\n');
    return status;
}

fn syncParent(io: std.Io, path: []const u8) !void {
    // Opened for reading: a handle for lookups only cannot be synced.
    var dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{ .iterate = true });
    defer dir.close(io);
    const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

fn takeBack(io: std.Io, out: *std.Io.Writer, name: []const u8, fd: *FileDevice, undo_name: []const u8, force: bool) !u8 {
    const file = std.Io.Dir.cwd().openFile(io, undo_name, .{ .allow_directory = false }) catch |e| {
        std.debug.print("zfsck: {s}: {s}\n", .{ undo_name, @errorName(e) });
        return 8;
    };
    defer file.close(io);
    var store: FileDevice = .{ .io = io, .file = file, .size = try file.length(io), .writable = false };
    const r = zfsck.repair.undo(fd.device(), store.device(), force) catch |e| {
        std.debug.print("zfsck: {s}: {s}\n", .{ undo_name, switch (e) {
            error.NoUndo => "not a finished undo file; if it is from an interrupted repair, the image was not changed yet",
            error.CorruptUndo => "damaged",
            error.WrongDevice => "made for an image of another size",
            error.DeviceChanged => "the image has changed since that repair; -F restores the old contents anyway",
            else => @errorName(e),
        } });
        return 8;
    };
    try out.print("{s}: restored {d} KiB\n", .{ name, r.records });
    return 0;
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

/// Whether nobody else uses the filesystem, as far as its protection block tells. Waits if it
/// must; says so if somebody does.
fn unused(io: std.Io, out: *std.Io.Writer, name: []const u8, quiet: bool, d: zfsck.Device, sb: ?*const zfsck.format.Super, state: zfsck.mmp.State) !bool {
    switch (state) {
        .free => return true,
        .held => {
            try out.flush();
            std.debug.print("zfsck: {s}: marked as being checked by another machine; if it is not, 'tune2fs -f -E clear_mmp' removes the mark\n", .{name});
            return false;
        },
        .counting => |x| {
            if (!quiet) try out.print("{s}: waiting {d} seconds to see whether it is mounted elsewhere\n", .{ name, x.wait });
            try out.flush();
            try std.Io.sleep(io, .fromSeconds(x.wait), .awake);
            const then = if (sb) |s| try zfsck.mmp.stateBy(s, d) else try zfsck.mmp.state(d);
            if (then == .counting and then.counting.seq == x.seq) return true;
            std.debug.print("zfsck: {s}: mounted on another machine\n", .{name});
            return false;
        },
    }
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.BadMagic => "not an ext2/3/4 filesystem, and no backup superblock was found",
        error.Truncated => "the image is shorter than the filesystem it holds",
        error.UnsupportedFeature => "the filesystem uses a feature zfsck does not know",
        error.Unsupported => "the journal needs recovery that zfsck cannot do",
        error.ExternalJournal => "its journal is on another device; check it with e2fsck and that device",
        error.JournalDevice => "this is an external journal, not a filesystem",
        error.InputOutput => "read error",
        else => @errorName(e),
    };
}
