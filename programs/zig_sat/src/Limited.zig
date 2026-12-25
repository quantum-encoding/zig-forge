//! The caller's allocator with an upper limit on what is held at one time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Limited = @This();

child: Allocator,
max: usize,
used: usize = 0,
peak: usize = 0,

/// Good until `self` moves.
pub fn allocator(self: *Limited) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn fits(self: *const Limited, old: usize, new: usize) bool {
    return new <= old or new - old <= self.max -| self.used;
}

fn changed(self: *Limited, old: usize, new: usize) void {
    self.used = self.used - old + new;
    self.peak = @max(self.peak, self.used);
}

fn alloc(p: *anyopaque, n: usize, a: Alignment, ra: usize) ?[*]u8 {
    const self: *Limited = @ptrCast(@alignCast(p));
    if (!self.fits(0, n)) return null;
    const b = self.child.rawAlloc(n, a, ra) orelse return null;
    self.changed(0, n);
    return b;
}

fn resize(p: *anyopaque, b: []u8, a: Alignment, n: usize, ra: usize) bool {
    const self: *Limited = @ptrCast(@alignCast(p));
    if (!self.fits(b.len, n) or !self.child.rawResize(b, a, n, ra)) return false;
    self.changed(b.len, n);
    return true;
}

fn remap(p: *anyopaque, b: []u8, a: Alignment, n: usize, ra: usize) ?[*]u8 {
    const self: *Limited = @ptrCast(@alignCast(p));
    if (!self.fits(b.len, n)) return null;
    const new = self.child.rawRemap(b, a, n, ra) orelse return null;
    self.changed(b.len, n);
    return new;
}

fn free(p: *anyopaque, b: []u8, a: Alignment, ra: usize) void {
    const self: *Limited = @ptrCast(@alignCast(p));
    self.child.rawFree(b, a, ra);
    self.changed(b.len, 0);
}

test "never more than the limit" {
    var l: Limited = .{ .child = std.testing.allocator, .max = 100 };
    const a = l.allocator();
    const x = try a.alloc(u8, 60);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 41));
    const y = try a.alloc(u8, 40);
    try std.testing.expectEqual(100, l.used);
    a.free(x);
    a.free(y);
    try std.testing.expectEqual(0, l.used);
    try std.testing.expectEqual(100, l.peak);
}
