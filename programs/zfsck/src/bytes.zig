//! Fixed-width integer access into byte buffers. ext2/3/4 metadata is little-endian; the
//! jbd2 journal is big-endian. Offsets are always checked by the caller against the buffer,
//! which is a whole block, inode or superblock.

const std = @import("std");

pub inline fn rd(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .little);
}

pub inline fn wr(comptime T: type, b: []u8, off: usize, v: T) void {
    std.mem.writeInt(T, b[off..][0..@sizeOf(T)], v, .little);
}

pub inline fn rdBe(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .big);
}

pub inline fn wrBe(comptime T: type, b: []u8, off: usize, v: T) void {
    std.mem.writeInt(T, b[off..][0..@sizeOf(T)], v, .big);
}

pub fn isZero(b: []const u8) bool {
    return std.mem.allEqual(u8, b, 0);
}
