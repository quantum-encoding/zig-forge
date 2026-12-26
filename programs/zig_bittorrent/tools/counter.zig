const std = @import("std");
const Allocator = std.mem.Allocator;

/// Counts what is held, and the most that was.
pub const Counter = struct {
    under: Allocator,
    held: usize = 0,
    most: usize = 0,

    pub fn allocator(c: *Counter) Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn add(c: *Counter, old: usize, new: usize) void {
        c.held = c.held - old + new;
        c.most = @max(c.most, c.held);
    }
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const p = c.under.rawAlloc(n, alignment, ra) orelse return null;
        c.add(0, n);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        if (!c.under.rawResize(m, alignment, n, ra)) return false;
        c.add(m.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const p = c.under.rawRemap(m, alignment, n, ra) orelse return null;
        c.add(m.len, n);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.under.rawFree(m, alignment, ra);
        c.add(m.len, 0);
    }
};
