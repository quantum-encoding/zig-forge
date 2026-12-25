//! Little-endian integers in byte buffers. The caller has checked the offset, which lies in a
//! sector or a directory entry.

const std = @import("std");

pub inline fn rd(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .little);
}

pub inline fn wr(comptime T: type, b: []u8, off: usize, v: T) void {
    std.mem.writeInt(T, b[off..][0..@sizeOf(T)], v, .little);
}

/// Rounded up.
pub fn ceilDiv(comptime T: type, a: T, b: T) T {
    return a / b + @intFromBool(a % b != 0);
}
