//! Compiled for a target without an operating system: a system call in the core would fail.
const std = @import("std");
const sysm = @import("sys.zig");
const make = @import("make.zig");
const run = @import("run.zig");

export fn zmake_run(gpa: *const std.mem.Allocator, sys: *const sysm.Sys, m: *make.Make, stack: usize) u8 {
    m.* = .{ .sys = sys, .gpa = gpa.*, .arena_state = .init(gpa.*), .guard = .init(stack), .argv = &.{"make"} };
    return run.runMake(m);
}

pub const panic = std.debug.no_panic;
