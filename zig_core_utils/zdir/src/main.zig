//! zdir - list directory contents, as GNU dir does. The listing is in lib/core/ls.zig.

const std = @import("std");
const core = @import("core");

pub const std_options = core.std_options;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zdir", core.ls.help, run);
}

fn run(args: []const []const u8) u8 {
    return core.ls.run(.dir, args);
}
