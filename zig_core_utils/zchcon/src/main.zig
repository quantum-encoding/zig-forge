//! zchcon - change the SELinux security context of files, as GNU chcon does. The
//! context is the extended attribute "security.selinux".

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const fs = core.fs;

pub const std_options = core.std_options;

const help =
    \\Usage: zchcon [OPTION]... CONTEXT FILE...
    \\  or:  zchcon [OPTION]... [-u USER] [-r ROLE] [-l RANGE] [-t TYPE] FILE...
    \\  or:  zchcon [OPTION]... --reference=RFILE FILE...
    \\Change the SELinux security context of each FILE to CONTEXT.
    \\With --reference, change the security context of each FILE to that of RFILE.
    \\
    \\      --dereference      affect the referent of each symbolic link (this is
    \\                         the default), rather than the symbolic link itself
    \\  -h, --no-dereference   affect symbolic links instead of any referenced file
    \\  -u, --user=USER        set user USER in the target security context
    \\  -r, --role=ROLE        set role ROLE in the target security context
    \\  -t, --type=TYPE        set type TYPE in the target security context
    \\  -l, --range=RANGE      set range RANGE in the target security context
    \\      --no-preserve-root  do not treat '/' specially (the default)
    \\      --preserve-root    fail to operate recursively on '/'
    \\      --reference=RFILE  use RFILE's security context rather than specifying
    \\                         a CONTEXT value
    \\  -R, --recursive        operate on files and directories recursively
    \\  -v, --verbose          output a diagnostic for every file processed
    \\
    \\These say how -R goes through a hierarchy; the last one given takes effect:
    \\  -H                     if a command line argument is a symbolic link to a
    \\                         directory, traverse it
    \\  -L                     traverse every symbolic link to a directory encountered
    \\  -P                     do not traverse any symbolic links (default)
    \\
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zchcon", help, run);
}

const attribute = "security.selinux";

/// The parts of "user:role:type[:range]"; the range may hold more colons.
const Parts = struct { user: ?[]const u8 = null, role: ?[]const u8 = null, type: ?[]const u8 = null, range: ?[]const u8 = null };

var full: ?[]const u8 = null;
var parts: Parts = .{};
var verbose = false;
var referent = true;

/// A name that the calls without a directory handle can use and that still goes
/// through the handle.
fn through(dir: sys.fd_t, name: []const u8, buf: []u8) []const u8 {
    if (dir == sys.cwd or !sys.is_linux) return name;
    return std.fmt.bufPrint(buf, "/proc/self/fd/{d}/{s}", .{ dir, name }) catch name;
}

fn contextOf(path: []const u8, buf: []u8, f: sys.Follow) sys.Error![]const u8 {
    return std.mem.trimEnd(u8, try sys.getAttr(path, attribute, buf, f), "\x00");
}

fn change(e: fs.Walk.Entry) bool {
    if (verbose) core.out.print("changing security context of {f}\n", .{core.qa(e.path)});
    var name: [4096]u8 = undefined;
    var old: [4096]u8 = undefined;
    const path = if (sys.is_linux) through(e.dir, e.name, &name) else e.path;
    const f: sys.Follow = if (referent) .follow else .nofollow;
    const new = full orelse new: {
        const c = contextOf(path, &old, f) catch |err| {
            if (err != error.ENODATA)
                core.fail(err, "failed to get security context of {f}", .{core.qa(e.path)})
            else
                core.warn("can't apply partial context to unlabeled file {f}", .{core.qa(e.path)});
            return false;
        };
        var it = std.mem.splitScalar(u8, c, ':');
        const user = it.next().?;
        const role = it.next();
        const kind = it.next();
        if (role == null or kind == null) {
            core.warn("failed to create security context: {f}", .{core.qa(c)});
            return false;
        }
        const range = parts.range orelse if (it.index != null) it.rest() else null;
        break :new std.fmt.allocPrint(core.arena, "{s}:{s}:{s}{s}{s}", .{
            parts.user orelse user,   parts.role orelse role.?, parts.type orelse kind.?,
            if (range == null) "" else ":", range orelse "",
        }) catch core.oom();
    };
    // Stored with its terminator, as SELinux's own library does.
    sys.setAttr(path, attribute, core.dupeZ(new)[0 .. new.len + 1], f) catch |err| {
        core.fail(err, "failed to change context of {f} to {f}", .{ core.qa(e.path), core.q(new) });
        return false;
    };
    return true;
}

fn run(args: []const []const u8) u8 {
    const O = enum { deref, no_deref, user, role, type, range, root, no_root, reference, recurse, verbose, H, L, P, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .recurse, .s = 'R', .l = "recursive" },
        .{ .id = .deref, .l = "dereference" },
        .{ .id = .no_deref, .s = 'h', .l = "no-dereference" },
        .{ .id = .no_root, .l = "no-preserve-root" },
        .{ .id = .root, .l = "preserve-root" },
        .{ .id = .reference, .l = "reference", .arg = .required },
        .{ .id = .user, .s = 'u', .l = "user", .arg = .required },
        .{ .id = .role, .s = 'r', .l = "role", .arg = .required },
        .{ .id = .type, .s = 't', .l = "type", .arg = .required },
        .{ .id = .range, .s = 'l', .l = "range", .arg = .required },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .H, .s = 'H' },
        .{ .id = .L, .s = 'L' },
        .{ .id = .P, .s = 'P' },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var deref: ?bool = null;
    var follow: fs.Follow = .never;
    var recurse = false;
    var keep_root = false;
    var reference: ?[]const u8 = null;
    var some = false;
    while (p.next()) |x| {
        switch (x.id) {
            .deref => deref = true,
            .no_deref => deref = false,
            .user => parts.user = x.value,
            .role => parts.role = x.value,
            .type => parts.type = x.value,
            .range => parts.range = x.value,
            .root => keep_root = true,
            .no_root => keep_root = false,
            .reference => reference = x.value,
            .recurse => recurse = true,
            .verbose => verbose = true,
            .H => follow = .operands,
            .L => follow = .always,
            .P => follow = .never,
            .help => core.help(),
            .version => core.version(),
        }
        switch (x.id) {
            .user, .role, .type, .range => some = true,
            else => {},
        }
    }
    if (recurse) {
        if (follow == .never) {
            if (deref == true) core.die(1, "-R --dereference requires either -H or -L", .{});
            deref = false;
        } else {
            if (deref == false) core.die(1, "-R -h requires -P", .{});
            deref = true;
        }
    } else follow = .never;
    referent = deref orelse true;
    var files: []const []const u8 = p.operands.items;
    if (files.len < @as(usize, if (some or reference != null) 1 else 2)) {
        if (files.len == 0) core.usageErr(1, "missing operand", .{});
        core.usageErr(1, "missing operand after {f}", .{core.q(files[files.len - 1])});
    }
    if (reference) |r| {
        const buf = core.alloc(u8, 4096);
        full = contextOf(r, buf, .follow) catch |e| core.dieErr(1, e, "failed to get security context of {f}", .{core.qa(r)});
        if (some) core.usageErr(1, "conflicting security context specifiers given", .{});
    } else if (!some) {
        full = files[0];
        files = files[1..];
    }
    const root: ?sys.Stat = if (recurse and keep_root) sys.lstat("/") catch |e|
        core.dieErr(1, e, "failed to get attributes of '/'", .{}) else null;

    var ok = true;
    var w: fs.Walk = .{ .operands = files, .recurse = recurse, .follow = follow };
    while (w.next()) |e| {
        const good = switch (e.kind) {
            .no_stat => no: {
                core.fail(e.err, "cannot access {f}", .{core.qa(e.path)});
                break :no false;
            },
            .unreadable => no: {
                core.fail(e.err, "cannot read directory {f}", .{core.qa(e.path)});
                break :no false;
            },
            .cycle => if (follow != .always) no: {
                fs.warnCycle(e.path);
                break :no false;
            } else change(e),
            .pre => pre: {
                if (root) |r| if (r.same(e.st)) {
                    fs.warnRoot(e.path);
                    w.skip();
                    break :pre false;
                };
                break :pre if (recurse) true else change(e);
            },
            .node, .post => change(e),
        };
        if (!good) ok = false;
    }
    return if (ok) 0 else 1;
}
