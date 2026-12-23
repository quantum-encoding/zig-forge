//! ztty - print the name of the terminal, as GNU tty does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: ztty [OPTION]...
    \\Print the file name of the terminal connected to standard input.
    \\
    \\  -s, --silent, --quiet   print nothing, only return an exit status
    \\      --help              display this help and exit
    \\      --version           output version information and exit
    \\
    \\Exit status: 0 if standard input is a terminal, 1 if it is not, 2 for a usage
    \\error, 3 for a write error, 4 if the terminal has no name.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztty", help, run);
}

const O = enum { silent, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .silent, .s = 's', .l = "silent" },
    .{ .id = .silent, .l = "quiet" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

fn run(args: []const []const u8) u8 {
    var silent = false;
    core.write_error_status = 3;
    var p: P = .init(args, &options);
    p.usage_status = 2;
    while (p.next()) |o| switch (o.id) {
        .silent => silent = true,
        .help => core.help(),
        .version => core.version(),
    };
    if (p.operands.items.len > 0) core.usageErr(2, "extra operand {f}", .{core.q(p.operands.items[0])});
    const terminal = core.sys.isatty(0);
    if (silent) return if (terminal) 0 else 1;
    var buf: [4096]u8 = undefined;
    const name = if (terminal) core.digest.host.ttyPath(0, &buf) orelse core.die(4, "ttyname error", .{}) else "not a tty";
    core.out.print("{s}\n", .{name});
    // A failed write outweighs the answer.
    core.out.flush();
    return if (terminal or core.out.failed()) 0 else 1;
}
