//! zfalse - do nothing, unsuccessfully, as GNU false does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zfalse [ignored command line arguments]
    \\  or:  zfalse OPTION
    \\Exit with a status code indicating failure.
    \\
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Your shell may have its own version of false, which usually supersedes
    \\the version described here.  Please refer to your shell's documentation
    \\for details about the options it supports.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zfalse", help, run);
}

/// An option counts only when it is the one argument, and even then the status
/// says failure.
fn run(args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) core.out.write(help);
        if (std.mem.eql(u8, args[0], "--version")) core.out.print("{s} (zig-forge core utilities)\n", .{core.name});
    }
    return 1;
}
