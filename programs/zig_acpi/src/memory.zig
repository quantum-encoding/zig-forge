//! The embedder's allocator, with a limit on what may be out at one time.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Memory = struct {
    child: Allocator,
    limit: usize,
    used: usize = 0,

    pub fn allocator(m: *Memory) Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn of(ctx: *anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx));
    }
    fn fits(m: *const Memory, old: usize, new: usize) bool {
        return new <= old or new - old <= m.limit - m.used;
    }
    fn alloc(ctx: *anyopaque, n: usize, a: Alignment, ret: usize) ?[*]u8 {
        const m = of(ctx);
        if (!m.fits(0, n)) return null;
        const p = m.child.rawAlloc(n, a, ret) orelse return null;
        m.used += n;
        return p;
    }
    fn resize(ctx: *anyopaque, old: []u8, a: Alignment, n: usize, ret: usize) bool {
        const m = of(ctx);
        if (!m.fits(old.len, n) or !m.child.rawResize(old, a, n, ret)) return false;
        m.used = m.used - old.len + n;
        return true;
    }
    fn remap(ctx: *anyopaque, old: []u8, a: Alignment, n: usize, ret: usize) ?[*]u8 {
        const m = of(ctx);
        if (!m.fits(old.len, n)) return null;
        const p = m.child.rawRemap(old, a, n, ret) orelse return null;
        m.used = m.used - old.len + n;
        return p;
    }
    fn free(ctx: *anyopaque, old: []u8, a: Alignment, ret: usize) void {
        const m = of(ctx);
        m.child.rawFree(old, a, ret);
        m.used -= old.len;
    }
};
