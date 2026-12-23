//! zlink - make one hard link with the link call and nothing more, as GNU link does.

const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zlink FILE1 FILE2
    \\  or:  zlink OPTION
    \\Call the link function to create a link named FILE2 to an existing FILE1.
    \\
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zlink", help, run);
}

fn run(args: []const []const u8) u8 {
    const f = core.fs.onlyOperands(args);
    if (f.len == 0) core.usageErr(1, "missing operand", .{});
    if (f.len == 1) core.usageErr(1, "missing operand after {f}", .{core.q(f[0])});
    if (f.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(f[2])});
    // What the call itself does with a symbolic link differs between systems.
    sys.linkAt(sys.cwd, f[0], sys.cwd, f[1], if (sys.is_linux) .nofollow else .follow) catch |e|
        core.dieErr(1, e, "cannot create link {f} to {f}", .{ core.qa(f[1]), core.qa(f[0]) });
    return 0;
}
