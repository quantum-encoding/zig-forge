//! An allocator that gives out no more than so many bytes at a time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Limited = struct {
    inner: Allocator,
    left: usize,
    /// The limit was the reason that an allocation failed.
    hit: bool = false,

    pub fn allocator(l: *Limited) Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(l: *Limited, old: usize, new: usize) bool {
        if (new > old and new - old > l.left) {
            l.hit = true;
            return false;
        }
        return true;
    }

    fn account(l: *Limited, old: usize, new: usize) void {
        if (new > old) l.left -= new - old else l.left += old - new;
    }

    fn alloc(ctx: *anyopaque, n: usize, a: Alignment, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (!l.take(0, n)) return null;
        const p = l.inner.rawAlloc(n, a, ra) orelse return null;
        l.account(0, n);
        return p;
    }

    fn resize(ctx: *anyopaque, b: []u8, a: Alignment, n: usize, ra: usize) bool {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (!l.take(b.len, n) or !l.inner.rawResize(b, a, n, ra)) return false;
        l.account(b.len, n);
        return true;
    }

    fn remap(ctx: *anyopaque, b: []u8, a: Alignment, n: usize, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (!l.take(b.len, n)) return null;
        const p = l.inner.rawRemap(b, a, n, ra) orelse return null;
        l.account(b.len, n);
        return p;
    }

    fn free(ctx: *anyopaque, b: []u8, a: Alignment, ra: usize) void {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        l.inner.rawFree(b, a, ra);
        l.account(b.len, 0);
    }
};
