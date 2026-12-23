//! zrealpath - print absolute names without links, as GNU realpath does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const fs = core.fs;

pub const std_options = core.std_options;

const help =
    \\Usage: zrealpath [OPTION]... FILE...
    \\Print the resolved absolute file name;
    \\all but the last component must exist
    \\
    \\  -E, --canonicalize           all but the last component must exist (default)
    \\  -e, --canonicalize-existing  all components of the path must exist
    \\  -m, --canonicalize-missing   no path components need exist or be a directory
    \\  -L, --logical                resolve '..' components before symlinks
    \\  -P, --physical               resolve symlinks as encountered (default)
    \\  -q, --quiet                  suppress most error messages
    \\      --relative-to=DIR        print the resolved path relative to DIR
    \\      --relative-base=DIR      print absolute paths unless paths below DIR
    \\  -s, --strip, --no-symlinks   don't expand symlinks
    \\  -z, --zero                   end each output line with NUL, not newline
    \\      --help                   display this help and exit
    \\      --version                output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zrealpath", help, run);
}

var need: fs.Exist = .all_but_last;
var keep_links = false;
var logical = false;

fn resolve(path: []const u8) sys.Error![]const u8 {
    const r = try fs.canonical(path, need, keep_links);
    return if (logical) fs.canonical(r, need, false) else r;
}

/// The name of a directory option, or report and exit.
fn directory(path: []const u8) []const u8 {
    const r = resolve(path) catch |e| core.dieErr(1, e, "{f}", .{core.qf(path)});
    if (need == .all) {
        const st = sys.stat(r) catch |e| core.dieErr(1, e, "{f}", .{core.qf(path)});
        if (!st.isDir()) core.dieErr(1, error.ENOTDIR, "{f}", .{core.qf(path)});
    }
    return r;
}

/// Whether `path` is `dir` or below it.
fn within(dir: []const u8, path: []const u8) bool {
    if (dir.len == 1) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

fn run(args: []const []const u8) u8 {
    const O = enum { E, e, m, logical, physical, quiet, to, base, strip, zero, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .E, .s = 'E', .l = "canonicalize" },
        .{ .id = .e, .s = 'e', .l = "canonicalize-existing" },
        .{ .id = .m, .s = 'm', .l = "canonicalize-missing" },
        .{ .id = .to, .l = "relative-to", .arg = .required },
        .{ .id = .base, .l = "relative-base", .arg = .required },
        .{ .id = .quiet, .s = 'q', .l = "quiet" },
        .{ .id = .strip, .s = 's', .l = "strip" },
        .{ .id = .strip, .l = "no-symlinks" },
        .{ .id = .zero, .s = 'z', .l = "zero" },
        .{ .id = .logical, .s = 'L', .l = "logical" },
        .{ .id = .physical, .s = 'P', .l = "physical" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var to: ?[]const u8 = null;
    var base: ?[]const u8 = null;
    var quiet = false;
    var end: u8 = '\n';
    while (p.next()) |x| switch (x.id) {
        .E => need = .all_but_last,
        .e => need = .all,
        .m => need = .none,
        .logical => {
            keep_links = true;
            logical = true;
        },
        .physical => {
            keep_links = false;
            logical = false;
        },
        .strip => {
            keep_links = true;
            logical = false;
        },
        .quiet => quiet = true,
        .to => to = x.value,
        .base => base = x.value,
        .zero => end = 0,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    var from: ?[]const u8 = if (to orelse base) |d| directory(d) else null;
    var under: ?[]const u8 = null;
    if (base) |b| {
        if (to == null) under = from else {
            const d = directory(b);
            // A place outside the base serves for nothing but itself.
            if (within(d, from.?)) under = d else from = null;
        }
    }
    var ok = true;
    for (p.operands.items) |f| {
        const r = resolve(f) catch |e| {
            ok = false;
            if (!quiet) core.fail(e, "{f}", .{core.qf(f)});
            continue;
        };
        const plain = from == null or (under != null and !within(under.?, r));
        core.out.write(if (plain) r else fs.relative(from.?, r));
        core.out.byte(end);
    }
    return if (ok) 0 else 1;
}
