const std = @import("std");
const builtin = @import("builtin");
const zsh = @import("zigix-shell");

/// A signal the shell sends itself must end it as it would any program.
pub const std_options: std.Options = .{ .enable_segfault_handler = false };

pub fn main(init: std.process.Init.Minimal) void {
    const gpa = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    const sys = &zsh.posix.sys;
    const vector = init.args.vector;
    const argv = gpa.alloc([]const u8, vector.len) catch sys.exit(2);
    for (vector, argv) |z, *a| a.* = std.mem.span(z);
    const sh = gpa.create(zsh.Shell) catch sys.exit(2);
    // The rest is for what a check does not see: leaf calls and the signal handler.
    sh.* = .init(gpa, sys, .init(zsh.posix.stackSize() / 4 * 3));
    zsh.startup.main(sh, argv, init.environ.block.slice);
}
