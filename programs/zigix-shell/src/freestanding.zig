//! Compiled for a target without an operating system: a system call in the core would fail.
const std = @import("std");
const Shell = @import("shell.zig").Shell;
const sysm = @import("sys.zig");
const startup = @import("startup.zig");

export fn zigix_shell_run(gpa: *const std.mem.Allocator, sys: *const sysm.Sys, sh: *Shell, stack: usize) noreturn {
    sh.* = .init(gpa.*, sys, .init(stack));
    startup.main(sh, &.{"sh"}, &.{});
}

pub const panic = std.debug.no_panic;
