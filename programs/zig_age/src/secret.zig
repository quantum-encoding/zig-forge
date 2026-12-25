//! Erasing key material.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub inline fn wipe(ptr: anytype) void {
    std.crypto.secureZero(u8, std.mem.asBytes(ptr));
}

/// How far below its caller `burnStack` erases.
pub const burn_depth = 48 << 10;

/// std.crypto and the ML-KEM code leave intermediate values in their stack frames. Called from
/// the function that called them, this overwrites where those frames were.
pub noinline fn burnStack() void {
    var frame: [burn_depth]u8 = undefined;
    std.crypto.secureZero(u8, &frame);
}

/// Calls a function and erases the stack it used, with its own frame, into which the compiler
/// may have put others.
pub fn burning(comptime function: anytype, arguments: anytype) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    defer burnStack();
    return @call(.never_inline, function, arguments);
}

/// Zeroes memory before giving it back, for std functions that allocate secrets.
pub const WipingAllocator = struct {
    child: Allocator,

    pub fn allocator(w: *WipingAllocator) Allocator {
        return .{ .ptr = w, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *WipingAllocator = @ptrCast(@alignCast(p));
        return w.child.rawAlloc(len, alignment, ra);
    }

    fn free(p: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const w: *WipingAllocator = @ptrCast(@alignCast(p));
        std.crypto.secureZero(u8, memory);
        w.child.rawFree(memory, alignment, ra);
    }
};
