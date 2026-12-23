//! zwhoami - print the effective user name, as GNU whoami does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zwhoami [OPTION]...
    \\Print the user name associated with the current effective user ID.
    \\Same as id -un.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zwhoami", help, run);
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
    const uid = core.sys.geteuid();
    const user = core.users.byUid(uid) orelse core.die(1, "cannot find name for user ID {d}", .{uid});
    core.out.print("{s}\n", .{user.name});
    return 0;
}
