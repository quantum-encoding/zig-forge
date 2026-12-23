//! zlogname - print the login name, as GNU logname does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zlogname [OPTION]
    \\Print the user's login name.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zlogname", help, run);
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
    const name = core.digest.host.loginName() orelse core.die(1, "no login name", .{});
    core.out.print("{s}\n", .{name});
    return 0;
}
