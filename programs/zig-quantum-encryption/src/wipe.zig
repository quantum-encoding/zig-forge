//! Wiping the stack that an operation used. Zeroing its named variables leaves the copies that
//! the compiler makes of them, the states of the hash functions and the frames of everything
//! that was called.

const std = @import("std");
const builtin = @import("builtin");

/// Calls `f` in a frame of its own and overwrites `depth` bytes from there on, which must be
/// what `f` can use (`wipe_tests.zig` measures it). The result is the caller's to wipe.
pub inline fn call(comptime depth: usize, comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    defer burn(depth);
    return @call(.never_inline, f, args);
}

noinline fn burn(comptime depth: usize) void {
    @setRuntimeSafety(false);
    var stack: [depth]u8 = undefined;
    std.crypto.secureZero(u8, &stack);
}

/// Frames without optimization are larger.
pub fn deep(comptime release: usize, comptime debug: usize) usize {
    return if (builtin.mode == std.builtin.OptimizeMode.Debug) debug else release;
}
