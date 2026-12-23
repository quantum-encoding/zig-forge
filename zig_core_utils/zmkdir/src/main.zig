//! zmkdir - make directories, as GNU mkdir does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zmkdir [OPTION]... DIRECTORY...
    \\Create the DIRECTORY(ies), if they do not already exist.
    \\
    \\  -m, --mode=MODE   set file mode (as in chmod), not a=rwx - umask
    \\  -p, --parents     no error if existing, make parent directories as needed,
    \\                    with their file modes unaffected by any -m option
    \\  -v, --verbose     print a message for each created directory
    \\  -Z                accepted; there are no security contexts to set
    \\      --context[=CTX]  likewise
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmkdir", help, run);
}

fn say(path: []const u8) void {
    core.out.print("{s}: created directory {f}\n", .{ core.name, core.qa(path) });
}

fn run(args: []const []const u8) u8 {
    const O = enum { mode, parents, verbose, context, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .context, .s = 'Z' },
        .{ .id = .context, .l = "context", .arg = .optional },
        .{ .id = .mode, .s = 'm', .l = "mode", .arg = .required },
        .{ .id = .parents, .s = 'p', .l = "parents" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var text: ?[]const u8 = null;
    var parents = false;
    var verbose = false;
    while (p.next()) |x| switch (x.id) {
        .mode => text = x.value,
        .parents => parents = true,
        .verbose => verbose = true,
        .context => core.fs.context(x.value),
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    const umask = sys.getUmask();
    const mode: ?core.mode.Mode = if (text) |t|
        core.mode.Mode.parse(t) orelse core.die(1, "invalid mode {f}", .{core.q(t)})
    else
        null;
    var ok = true;
    for (p.operands.items) |f| {
        var bad: []const u8 = f;
        one(f, mode, umask, parents, verbose, &bad) catch |e| {
            core.fail(e, "cannot create directory {f}", .{core.qa(bad)});
            ok = false;
        };
    }
    return if (ok) 0 else 1;
}

fn one(path: []const u8, mode: ?core.mode.Mode, umask: u32, parents: bool, verbose: bool, bad: *[]const u8) sys.Error!void {
    const at: core.fs.Place = if (parents and path.len > 0) p: {
        // Whoever makes a directory to put another in must be able to use it.
        _ = sys.umask(umask & ~@as(u32, 0o300));
        defer _ = sys.umask(umask);
        break :p try core.fs.enter(path, 0o777, if (verbose) say else null, bad);
    } else .{ .dir = sys.cwd, .name = path };
    defer at.close();
    const want = if (mode) |m| m.apply(0o777, true, umask) else 0o777;
    // Nothing wider than asked for exists even for a moment.
    sys.mkdirAt(at.dir, at.name, want & 0o777) catch |e| {
        // Whatever the reason, a directory that is there is all -p asks for.
        if (parents) if (sys.statAt(at.dir, at.name, .follow)) |st| {
            if (st.isDir()) return;
        } else |_| {};
        return e;
    };
    if (verbose) say(path);
    if (mode) |m| {
        const st = try sys.statAt(at.dir, at.name, .nofollow);
        const keep = if (m.explicit) 0 else st.mode & sys.S.ISGID;
        const new = want | keep;
        if (st.perm() != new) sys.chmodNoFollowAt(at.dir, at.name, new) catch |e| {
            core.fail(e, "cannot set permissions of {f}", .{core.qa(path)});
            return core.exit(1);
        };
    }
}
