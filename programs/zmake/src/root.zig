//! zmake: make for Zigix. `Make` with a `Sys` table and an allocator is a run of make
//! that touches the outside only through that table.
pub const Sys = @import("sys.zig").Sys;
pub const sys = @import("sys.zig");
pub const posix = @import("posix.zig");
pub const mem = @import("mem.zig");
pub const text = @import("text.zig");
pub const make = @import("make.zig");
pub const Make = make.Make;
pub const run = @import("run.zig");
pub const vars = @import("vars.zig");
pub const files = @import("files.zig");
pub const read = @import("read.zig");
pub const expand = @import("expand.zig");
pub const functions = @import("functions.zig");
pub const options = @import("options.zig");
pub const rules = @import("rules.zig");
pub const implicit = @import("implicit.zig");
pub const update = @import("update.zig");
pub const job = @import("job.zig");
pub const dirs = @import("dirs.zig");
pub const archive = @import("archive.zig");
pub const shell = @import("shell.zig");
pub const automatic = @import("automatic.zig");
pub const builtin = @import("builtin.zig");
pub const print = @import("print.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
