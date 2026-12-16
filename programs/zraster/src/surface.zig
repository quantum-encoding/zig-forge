//! A pixel buffer: premultiplied ARGB8888 rows, `stride` pixels apart.

const std = @import("std");
const Pixel = @import("color.zig").Pixel;
const Rect = @import("geom.zig").Rect;

pub const Surface = struct {
    pixels: []Pixel,
    width: u32,
    height: u32,
    /// Pixels from the start of one row to the start of the next.
    stride: u32,

    pub const max_dim: u32 = 16384;

    /// A zeroed (transparent) surface.
    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Surface {
        if (width == 0 or height == 0 or width > max_dim or height > max_dim) return error.InvalidSize;
        const pixels = try allocator.alloc(Pixel, @as(usize, width) * height);
        @memset(pixels, 0);
        return .{ .pixels = pixels, .width = width, .height = height, .stride = width };
    }

    pub fn deinit(self: *Surface, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Wrap memory someone else owns (a client buffer, a scanout). Checks every size with
    /// overflow-checked arithmetic: the rows must fit inside `pixels`.
    pub fn fromSlice(pixels: []Pixel, width: u32, height: u32, stride: u32) !Surface {
        if (width == 0 or height == 0 or width > max_dim or height > max_dim) return error.InvalidSize;
        if (stride < width) return error.InvalidSize;
        const rows = std.math.mul(u64, height - 1, stride) catch return error.InvalidSize;
        const need = std.math.add(u64, rows, width) catch return error.InvalidSize;
        if (need > pixels.len) return error.InvalidSize;
        return .{ .pixels = pixels, .width = width, .height = height, .stride = stride };
    }

    pub fn bounds(self: Surface) Rect {
        return Rect.init(0, 0, @intCast(self.width), @intCast(self.height));
    }

    pub fn row(self: Surface, y: u32) []Pixel {
        const start = @as(usize, y) * self.stride;
        return self.pixels[start .. start + self.width];
    }

    pub fn get(self: Surface, x: u32, y: u32) Pixel {
        return self.pixels[@as(usize, y) * self.stride + x];
    }

    pub fn set(self: Surface, x: u32, y: u32, p: Pixel) void {
        self.pixels[@as(usize, y) * self.stride + x] = p;
    }

    /// Pixel-for-pixel equality of the visible area (stride padding ignored).
    pub fn eql(a: Surface, b: Surface) bool {
        if (a.width != b.width or a.height != b.height) return false;
        var y: u32 = 0;
        while (y < a.height) : (y += 1) {
            if (!std.mem.eql(Pixel, a.row(y), b.row(y))) return false;
        }
        return true;
    }
};

test "init is zeroed and sized" {
    var s = try Surface.init(std.testing.allocator, 3, 2);
    defer s.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 6), s.pixels.len);
    try std.testing.expectEqual(@as(u32, 3), s.stride);
    for (s.pixels) |p| try std.testing.expectEqual(@as(Pixel, 0), p);
}

test "init rejects zero and oversized dimensions" {
    try std.testing.expectError(error.InvalidSize, Surface.init(std.testing.allocator, 0, 4));
    try std.testing.expectError(error.InvalidSize, Surface.init(std.testing.allocator, Surface.max_dim + 1, 1));
}

test "fromSlice checks stride and length without overflowing" {
    var buf: [20]Pixel = undefined;
    const s = try Surface.fromSlice(&buf, 4, 4, 5);
    try std.testing.expectEqual(@as(u32, 5), s.stride);
    // The last row needs only `width` pixels, not a full stride.
    _ = try Surface.fromSlice(buf[0..19], 4, 4, 5);
    try std.testing.expectError(error.InvalidSize, Surface.fromSlice(buf[0..18], 4, 4, 5));
    try std.testing.expectError(error.InvalidSize, Surface.fromSlice(&buf, 4, 4, 3));
    try std.testing.expectError(error.InvalidSize, Surface.fromSlice(&buf, 0, 4, 4));
    try std.testing.expectError(error.InvalidSize, Surface.fromSlice(&buf, 4, 0xffff_ffff, 0xffff_ffff));
    // Valid dimensions, a stride whose row offsets overflow 32 bits.
    try std.testing.expectError(error.InvalidSize, Surface.fromSlice(&buf, 4, 3, 0xffff_ffff));
}
