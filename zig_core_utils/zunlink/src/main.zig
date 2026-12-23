//! zunlink - remove one name with the unlink call, as GNU unlink does.

const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zunlink FILE
    \\  or:  zunlink OPTION
    \\Call the unlink function to remove the specified FILE.
    \\
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zunlink", help, run);
}

fn run(args: []const []const u8) u8 {
    const f = core.fs.onlyOperands(args);
    if (f.len == 0) core.usageErr(1, "missing operand", .{});
    if (f.len > 1) core.usageErr(1, "extra operand {f}", .{core.q(f[1])});
    sys.unlinkAt(sys.cwd, f[0]) catch |e| core.dieErr(1, e, "cannot unlink {f}", .{core.qa(f[0])});
    return 0;
}
