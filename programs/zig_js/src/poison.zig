//! A test allocator that makes a use after free visible: freed memory is filled with 0xaa and
//! held back from reuse until `max_held` bytes wait, oldest first. A stale tag, length or
//! pointer is then an invalid value that a safe build traps on, not old data that still looks right.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Poison = struct {
    child: Allocator,
    max_held: usize = 64 << 20,
    held: std.ArrayList(Held) = .empty,
    first: usize = 0,
    bytes: usize = 0,

    const Held = struct { mem: []u8, a: Alignment };

    pub fn allocator(p: *Poison) Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    pub fn deinit(p: *Poison) void {
        for (p.held.items[p.first..]) |h| p.release(h);
        p.held.deinit(p.child);
    }

    fn release(p: *Poison, h: Held) void {
        for (h.mem) |b| if (b != 0xaa) @panic("write after free");
        p.child.rawFree(h.mem, h.a, @returnAddress());
    }

    fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const p: *Poison = @ptrCast(@alignCast(ctx));
        return p.child.rawAlloc(len, a, ra);
    }

    // Growing always moves, so a pointer kept across an append is stale at once.
    fn resize(_: *anyopaque, mem: []u8, _: Alignment, new: usize, _: usize) bool {
        return new == mem.len;
    }

    fn remap(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, mem: []u8, a: Alignment, ra: usize) void {
        const p: *Poison = @ptrCast(@alignCast(ctx));
        @memset(mem, 0xaa);
        p.held.append(p.child, .{ .mem = mem, .a = a }) catch return p.child.rawFree(mem, a, ra);
        p.bytes += mem.len;
        while (p.bytes > p.max_held) {
            const h = p.held.items[p.first];
            p.first += 1;
            p.bytes -= h.mem.len;
            p.release(h);
        }
        if (p.first > 4096 and p.first * 2 > p.held.items.len) {
            const n = p.held.items.len - p.first;
            std.mem.copyForwards(Held, p.held.items[0..n], p.held.items[p.first..]);
            p.held.shrinkRetainingCapacity(n);
            p.first = 0;
        }
    }
};
