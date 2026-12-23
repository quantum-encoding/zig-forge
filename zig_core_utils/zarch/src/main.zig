//! zarch - print the machine architecture, as GNU arch does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zarch [OPTION]...
    \\Print machine architecture.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zarch", help, run);
}

const O = enum { help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{ .{ .id = .help, .l = "help" }, .{ .id = .version, .l = "version" } };

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) core.usageErr(1, "extra operand {f}", .{core.q(p.operands.items[0])});
    const u = core.sys.uname() catch |e| core.dieErr(1, e, "cannot get system name", .{});
    core.out.print("{s}\n", .{u.machine()});
    return 0;
}
