//! zreadlink - print where symbolic links lead, as GNU readlink does.

const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zreadlink [OPTION]... FILE...
    \\Print value of a symbolic link or canonical file name
    \\
    \\  -f, --canonicalize            canonicalize by following every symlink in
    \\                                every component of the given name recursively;
    \\                                all but the last component must exist
    \\  -e, --canonicalize-existing   likewise; all components must exist
    \\  -m, --canonicalize-missing    likewise, without requirements on components
    \\                                existence
    \\  -n, --no-newline              do not output the trailing delimiter
    \\  -q, --quiet
    \\  -s, --silent                  suppress most error messages (on by default if
    \\                                POSIXLY_CORRECT is not set)
    \\  -v, --verbose                 report error messages
    \\  -z, --zero                    end each output line with NUL, not newline
    \\      --help                    display this help and exit
    \\      --version                 output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zreadlink", help, run);
}

fn run(args: []const []const u8) u8 {
    const O = enum { f, e, m, no_newline, quiet, verbose, zero, help, version };
    var p: core.opts.Parser(O) = .init(args, &.{
        .{ .id = .f, .s = 'f', .l = "canonicalize" },
        .{ .id = .e, .s = 'e', .l = "canonicalize-existing" },
        .{ .id = .m, .s = 'm', .l = "canonicalize-missing" },
        .{ .id = .no_newline, .s = 'n', .l = "no-newline" },
        .{ .id = .quiet, .s = 'q', .l = "quiet" },
        .{ .id = .quiet, .s = 's', .l = "silent" },
        .{ .id = .verbose, .s = 'v', .l = "verbose" },
        .{ .id = .zero, .s = 'z', .l = "zero" },
        .{ .id = .help, .l = "help" },
        .{ .id = .version, .l = "version" },
    });
    var need: ?core.fs.Exist = null;
    var newline = true;
    var verbose = core.getenv("POSIXLY_CORRECT") != null;
    var end: u8 = '\n';
    while (p.next()) |x| switch (x.id) {
        .f => need = .all_but_last,
        .e => need = .all,
        .m => need = .none,
        .no_newline => newline = false,
        .quiet => verbose = false,
        .verbose => verbose = true,
        .zero => end = 0,
        .help => core.help(),
        .version => core.version(),
    };
    const files = p.operands.items;
    if (files.len == 0) core.usageErr(1, "missing operand", .{});
    if (files.len > 1 and !newline) {
        core.warn("ignoring --no-newline with multiple arguments", .{});
        newline = true;
    }
    var ok = true;
    for (files) |f| {
        var b: [65536]u8 = undefined;
        const r = if (need) |n| core.fs.canonical(f, n, false) else sys.readlinkAt(sys.cwd, f, &b);
        if (r) |t| {
            core.out.write(t);
            if (newline) core.out.byte(end);
        } else |e| {
            ok = false;
            if (verbose) core.fail(e, "{f}", .{core.qf(f)});
        }
    }
    return if (ok) 0 else 1;
}
