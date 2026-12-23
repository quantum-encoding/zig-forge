//! zsync - write cached data to storage, as GNU sync does.

const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zsync [OPTION] [FILE]...
    \\Synchronize cached writes to persistent storage
    \\
    \\If one or more files are specified, sync only them,
    \\or their containing file systems.
    \\
    \\  -d, --data         sync only file data, no unneeded metadata
    \\  -f, --file-system  sync the file systems that contain the files
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsync", help, run);
}

fn run(args: []const []const u8) u8 {
    const O = enum { data, fs, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .data, .s = 'd', .l = "data" },
        .{ .id = .fs, .s = 'f', .l = "file-system" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var data = false;
    var fs = false;
    while (p.next()) |x| switch (x.id) {
        .data => data = true,
        .fs => fs = true,
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;
    if (data and fs) core.die(1, "cannot specify both --data and --file-system", .{});
    if (files.len == 0) {
        if (data) core.die(1, "--data needs at least one argument", .{});
        sys.syncAll();
        return 0;
    }
    var ok = true;
    for (files) |f| if (!one(f, data, fs)) {
        ok = false;
    };
    return if (ok) 0 else 1;
}

fn one(f: []const u8, data: bool, fs: bool) bool {
    // Without blocking, so that a FIFO without a reader cannot hang the program.
    const fd = sys.open(f, .{ .nonblock = true }) catch |why| fd: {
        break :fd sys.open(f, .{ .mode = .w, .nonblock = true }) catch {
            core.fail(why, "error opening {f}", .{core.qa(f)});
            return false;
        };
    };
    var ok = true;
    sys.setFlags(fd, .{ .nonblock = true }, false) catch |e| {
        core.fail(e, "couldn't reset non-blocking mode {f}", .{core.qa(f)});
        ok = false;
    };
    if (ok) (if (fs) sys.syncfs(fd) else if (data) sys.fdatasync(fd) else sys.fsync(fd)) catch |e| {
        core.fail(e, "error syncing {f}", .{core.qa(f)});
        ok = false;
    };
    sys.closeChecked(fd) catch |e| {
        core.fail(e, "failed to close {f}", .{core.qa(f)});
        ok = false;
    };
    return ok;
}
