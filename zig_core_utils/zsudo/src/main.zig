//! zsudo: run a command as another user. See text.zig for what it does and linux.zig for how.

const std = @import("std");
const builtin = @import("builtin");
const is_linux = builtin.os.tag == .linux;
const linux = @import("linux.zig");

comptime {
    if (is_linux and builtin.link_libc) @compileError("zsudo must not link libc");
}

pub const std_options: std.Options = .{ .signal_stack_size = null, .enable_segfault_handler = false };

/// Put the terminal back and wipe before giving up; no trace, which would name memory.
pub const panic = std.debug.FullPanic(struct {
    fn f(_: []const u8, _: ?usize) noreturn {
        if (!is_linux) std.c._exit(1);
        const m = "zsudo: internal error\n";
        _ = std.os.linux.write(2, m, m.len);
        linux.leave(1);
    }
}.f);

pub fn main(init: std.process.Init.Minimal) u8 {
    if (is_linux) linux.main(init);
    const m = "zsudo: this program works on Linux only\n";
    _ = std.c.write(2, m, m.len);
    return 1;
}
