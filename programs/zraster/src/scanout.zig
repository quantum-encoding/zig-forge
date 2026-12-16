//! The memory scanout backend: two buffers flipped on present, each with its age. It is the
//! harness's stand-in for virtio-gpu, and the reference for how a real backend ages buffers.

const std = @import("std");
const Surface = @import("surface.zig").Surface;
const Region = @import("region.zig").Region;

pub const MemoryScanout = struct {
    allocator: std.mem.Allocator,
    buffers: [2]Surface,
    ages: [2]u8 = .{ 0, 0 },
    back: u1 = 0,
    /// Rectangles of the last present: what a `GPU_PRESENT` would transfer and flush.
    presented: Region = .{},
    presents: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !MemoryScanout {
        var a = try Surface.init(allocator, width, height);
        errdefer a.deinit(allocator);
        const b = try Surface.init(allocator, width, height);
        return .{ .allocator = allocator, .buffers = .{ a, b } };
    }

    pub fn deinit(self: *MemoryScanout) void {
        for (&self.buffers) |*b| b.deinit(self.allocator);
    }

    /// The buffer to render the next frame into, and its age.
    pub fn acquire(self: *MemoryScanout) struct { surface: Surface, age: u8 } {
        return .{ .surface = self.buffers[self.back], .age = self.ages[self.back] };
    }

    /// Show the back buffer. It becomes age 1; every other buffer with known contents ages by
    /// one frame.
    pub fn present(self: *MemoryScanout, rects: *const Region) void {
        const shown = self.back;
        const other = shown ^ 1;
        if (self.ages[other] != 0) self.ages[other] +|= 1;
        self.ages[shown] = 1;
        self.back = other;
        self.presented = rects.*;
        self.presents += 1;
    }

    /// What is on screen.
    pub fn front(self: *const MemoryScanout) Surface {
        return self.buffers[self.back ^ 1];
    }

    /// New buffers at the new size, zeroed; every age is 0.
    pub fn resize(self: *MemoryScanout, width: u32, height: u32) !void {
        var a = try Surface.init(self.allocator, width, height);
        errdefer a.deinit(self.allocator);
        const b = try Surface.init(self.allocator, width, height);
        self.deinit();
        self.buffers = .{ a, b };
        self.ages = .{ 0, 0 };
        self.presented = .{};
    }
};

const testing = std.testing;

test "fresh buffers are age 0; a two-buffer flip settles at age 2" {
    var s = try MemoryScanout.init(testing.allocator, 4, 4);
    defer s.deinit();
    const none: Region = .{};
    try testing.expectEqual(@as(u8, 0), s.acquire().age);
    s.present(&none);
    try testing.expectEqual(@as(u8, 0), s.acquire().age);
    s.present(&none);
    try testing.expectEqual(@as(u8, 2), s.acquire().age);
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        s.present(&none);
        try testing.expectEqual(@as(u8, 2), s.acquire().age);
    }
    try testing.expectEqual(@as(u64, 7), s.presents);
}

test "present flips: what was rendered is in front, the other buffer is next" {
    var s = try MemoryScanout.init(testing.allocator, 2, 1);
    defer s.deinit();
    const b = s.acquire().surface;
    b.set(0, 0, 0xff112233);
    s.present(&Region.fromRect(.{ .w = 1, .h = 1 }));
    try testing.expectEqual(@as(u32, 0xff112233), s.front().get(0, 0));
    try testing.expect(s.acquire().surface.pixels.ptr != s.front().pixels.ptr);
    try testing.expectEqual(@as(usize, 1), s.presented.len);
}

test "resize gives fresh buffers at age 0" {
    var s = try MemoryScanout.init(testing.allocator, 4, 4);
    defer s.deinit();
    const none: Region = .{};
    s.present(&none);
    s.present(&none);
    try s.resize(7, 3);
    try testing.expectEqual(@as(u8, 0), s.acquire().age);
    try testing.expectEqual(@as(u32, 7), s.acquire().surface.width);
    s.present(&none);
    try testing.expectEqual(@as(u8, 0), s.acquire().age);
    try testing.expectEqual(@as(u32, 3), s.front().height);
}
