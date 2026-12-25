const std = @import("std");
const builtin = @import("builtin");
const posix = @import("posix.zig");
const mem = @import("mem.zig");
const run = @import("run.zig");
const make = @import("make.zig");

pub const std_options: std.Options = .{
    // Its handler would take the stack of a program that is out of it.
    .enable_segfault_handler = false,
    .signal_stack_size = null,
};

const Init = std.process.Init.Minimal;

pub fn main(init: Init) void {
    posix.openStandard();
    const gpa = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    var limited: mem.Limited = .{ .child = gpa, .limit = 2 << 30 };
    const code = run.main(&posix.sys, limited.allocator(), .init(posix.stackSize() / 4 * 3), init) catch 2;
    posix.sys.exit(code);
}
