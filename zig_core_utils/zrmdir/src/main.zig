//! zrmdir - remove empty directories, as GNU rmdir does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zrmdir [OPTION]... DIRECTORY...
    \\Remove the DIRECTORY(ies), if they are empty.
    \\
    \\      --ignore-fail-on-non-empty
    \\                    ignore each failure to remove a non-empty directory
    \\  -p, --parents     remove DIRECTORY and its ancestors;
    \\                    e.g., 'zrmdir -p a/b' is similar to 'zrmdir a/b a'
    \\  -v, --verbose     output a diagnostic for every directory processed
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zrmdir", help, run);
}

var lenient = false;
var verbose = false;

/// The failure is one --ignore-fail-on-non-empty forgives.
fn forgiven(e: sys.Error, dir: []const u8) bool {
    if (!lenient) return false;
    return switch (e) {
        error.ENOTEMPTY, error.EEXIST => true,
        // These come first when the directory cannot go anyway: look inside.
        error.EACCES, error.EPERM, error.EROFS, error.EBUSY => {
            var d = sys.Dir.open(sys.cwd, dir, .follow) catch return false;
            defer d.deinit();
            return (d.nextChild() catch return false) != null;
        },
        else => false,
    };
}

fn say(dir: []const u8) void {
    if (verbose) core.out.print("{s}: removing directory, {f}\n", .{ core.name, core.qa(dir) });
}

fn run(args: []const []const u8) u8 {
    const O = enum { lenient, parents, verbose, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .lenient, .l = "ignore-fail-on-non-empty" },
        .{ .id = .parents, .l = "path" },
        .{ .id = .parents, .s = 'p', .l = "parents" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var parents = false;
    while (p.next()) |x| switch (x.id) {
        .lenient => lenient = true,
        .parents => parents = true,
        .verbose => verbose = true,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    var ok = true;
    for (p.operands.items) |f| {
        say(f);
        sys.rmdirAt(sys.cwd, f) catch |e| {
            if (forgiven(e, f)) continue;
            ok = false;
            // "link/" names the directory, but rmdir never goes through a link.
            if (e == error.ENOTDIR and std.mem.endsWith(u8, f, "/")) {
                const link = if (sys.lstat(std.mem.trimEnd(u8, f, "/"))) |s| s.isLink() else |_| false;
                const dir = if (sys.stat(f)) |s| s.isDir() else |_| false;
                if (link and dir) {
                    core.warn("failed to remove {f}: Symbolic link not followed", .{core.qa(f)});
                    continue;
                }
            }
            core.fail(e, "failed to remove {f}", .{core.qa(f)});
            continue;
        };
        if (parents and !above(f)) ok = false;
    }
    return if (ok) 0 else 1;
}

/// Remove the directories `path` was in, up to the first that must stay.
fn above(path: []const u8) bool {
    var d = std.mem.trimEnd(u8, path, "/");
    while (std.mem.lastIndexOfScalar(u8, d, '/')) |k| {
        d = std.mem.trimEnd(u8, d[0..k], "/");
        if (d.len == 0) break;
        say(d);
        sys.rmdirAt(sys.cwd, d) catch |e| {
            if (forgiven(e, d)) return true;
            core.fail(e, "failed to remove directory {f}", .{core.qa(d)});
            return false;
        };
    }
    return true;
}
