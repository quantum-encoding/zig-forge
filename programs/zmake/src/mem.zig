//! Memory: a limit on what is held at once, and the guard on native stack depth that turns
//! runaway recursion into an error.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Passes to another allocator until `limit` bytes are held.
pub const Limited = struct {
    child: Allocator,
    limit: usize,
    held: usize = 0,

    pub fn allocator(l: *Limited) Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn fits(l: *Limited, more: usize) bool {
        return more <= l.limit - l.held;
    }

    fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (!l.fits(len)) return null;
        const p = l.child.rawAlloc(len, a, ra) orelse return null;
        l.held += len;
        return p;
    }

    fn resize(ctx: *anyopaque, m: []u8, a: Alignment, new: usize, ra: usize) bool {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (new > m.len and !l.fits(new - m.len)) return false;
        if (!l.child.rawResize(m, a, new, ra)) return false;
        l.held = l.held - m.len + new;
        return true;
    }

    fn remap(ctx: *anyopaque, m: []u8, a: Alignment, new: usize, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (new > m.len and !l.fits(new - m.len)) return null;
        const p = l.child.rawRemap(m, a, new, ra) orelse return null;
        l.held = l.held - m.len + new;
        return p;
    }

    fn free(ctx: *anyopaque, m: []u8, a: Alignment, ra: usize) void {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        l.child.rawFree(m, a, ra);
        l.held -= m.len;
    }
};

/// Recursion follows the input (nested references, chains of prerequisites, included
/// makefiles), so its depth is held to a share of the native stack.
pub const Guard = struct {
    base: usize = 0,
    budget: usize = 0,

    pub fn init(budget: usize) Guard {
        return .{ .base = @frameAddress(), .budget = budget };
    }

    pub inline fn check(g: Guard) error{TooDeep}!void {
        const here = @frameAddress();
        const used = if (here > g.base) here - g.base else g.base - here;
        if (used > g.budget) return error.TooDeep;
    }
};

test "the limit is a failed allocation, and freeing gives room again" {
    var l: Limited = .{ .child = std.testing.allocator, .limit = 1000 };
    const a = l.allocator();
    const x = try a.alloc(u8, 600);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 401));
    a.free(x);
    const y = try a.alloc(u8, 1000);
    a.free(y);
    try std.testing.expectEqual(0, l.held);
}
