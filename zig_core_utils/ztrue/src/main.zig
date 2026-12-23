//! ztrue - do nothing, successfully, as GNU true does.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: ztrue [ignored command line arguments]
    \\  or:  ztrue OPTION
    \\Exit with a status code indicating success.
    \\
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
    \\Your shell may have its own version of true, which usually supersedes
    \\the version described here.  Please refer to your shell's documentation
    \\for details about the options it supports.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "ztrue", help, run);
}

/// An option counts only when it is the one argument.
fn run(args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) core.help();
        if (std.mem.eql(u8, args[0], "--version")) core.version();
    }
    return 0;
}
