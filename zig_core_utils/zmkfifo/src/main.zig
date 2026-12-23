//! zmkfifo - make named pipes, as GNU mkfifo does.

const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zmkfifo [OPTION]... NAME...
    \\Create named pipes (FIFOs) with the given NAMEs.
    \\
    \\  -m, --mode=MODE   set file permission bits to MODE, not a=rw - umask
    \\  -Z                accepted; there are no security contexts to set
    \\      --context[=CTX]  likewise
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmkfifo", help, run);
}

fn run(args: []const []const u8) u8 {
    const O = enum { mode, context, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .context, .s = 'Z' },
        .{ .id = .context, .l = "context", .arg = .optional },
        .{ .id = .mode, .s = 'm', .l = "mode", .arg = .required },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var text: ?[]const u8 = null;
    while (p.next()) |x| switch (x.id) {
        .mode => text = x.value,
        .context => core.fs.context(x.value),
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len == 0) core.usageErr(1, "missing operand", .{});
    const mode = core.fs.nodeMode(text);
    var ok = true;
    for (p.operands.items) |f| {
        sys.mknodAt(sys.cwd, f, sys.S.IFIFO | (mode orelse 0o666), 0, 0) catch |e| {
            core.fail(e, "cannot create fifo {f}", .{core.qa(f)});
            ok = false;
            continue;
        };
        if (mode) |m| sys.chmodNoFollowAt(sys.cwd, f, m) catch |e| {
            core.fail(e, "cannot set permissions of {f}", .{core.qa(f)});
            ok = false;
        };
    }
    return if (ok) 0 else 1;
}
