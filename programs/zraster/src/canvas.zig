//! A surface with a clip rectangle: the drawing API the compositor and toolkit use. Every
//! call takes the `@Vector` path and clips to `clip` and to the surface.

const std = @import("std");
const color = @import("color.zig");
const ops = @import("ops.zig");
const shape = @import("shape.zig");
const scale_mod = @import("scale.zig");
const boxdraw = @import("boxdraw.zig");
const path = @import("path.zig");
const Pixel = color.Pixel;
const Rect = @import("geom.zig").Rect;
const Surface = @import("surface.zig").Surface;

pub const Canvas = struct {
    surface: Surface,
    clip: Rect,

    pub fn init(s: Surface) Canvas {
        return .{ .surface = s, .clip = s.bounds() };
    }

    /// The same canvas, clipped further to `r`.
    pub fn clipped(c: Canvas, r: Rect) Canvas {
        return .{ .surface = c.surface, .clip = c.clip.intersect(r) };
    }

    /// Source-over fill.
    pub fn fill(c: Canvas, r: Rect, p: Pixel) void {
        ops.fill(.simd, c.surface, r, c.clip, p, .over);
    }

    /// Replace pixels, alpha included.
    pub fn fillSrc(c: Canvas, r: Rect, p: Pixel) void {
        ops.fill(.simd, c.surface, r, c.clip, p, .src);
    }

    pub fn roundedRect(c: Canvas, r: shape.RectF, radius: f32, p: Pixel) void {
        shape.roundedRect(.simd, c.surface, r, radius, c.clip, p);
    }

    pub fn border(c: Canvas, r: shape.RectF, radius: f32, width: f32, p: Pixel) void {
        shape.roundedBorder(.simd, c.surface, r, radius, width, c.clip, p);
    }

    /// Composite `src_rect` of `src` with its corner at (`x`, `y`).
    pub fn blit(c: Canvas, x: i32, y: i32, src: Surface, src_rect: Rect) void {
        ops.blit(.simd, c.surface, x, y, src, src_rect, c.clip, .over);
    }

    pub fn mask(c: Canvas, x: i32, y: i32, m: ops.Mask, p: Pixel) void {
        ops.maskBlend(.simd, c.surface, x, y, m, c.clip, p);
    }

    pub fn image(c: Canvas, dst: Rect, src: Surface, src_rect: Rect, filter: scale_mod.Filter) void {
        scale_mod.scaleImage(.simd, c.surface, dst, src, src_rect, c.clip, filter, .over);
    }

    pub fn shadow(c: Canvas, cache: *shape.ShadowCache, allocator: std.mem.Allocator, r: Rect, radius: u16, sigma: u16, dx: i32, dy: i32, p: Pixel) !void {
        try shape.boxShadow(.simd, c.surface, cache, allocator, r, radius, sigma, dx, dy, c.clip, p);
    }

    /// Filled contours (`path.fill`).
    pub fn polygons(c: Canvas, contours: []const []const path.Point, place: path.Place, p: Pixel) void {
        path.fill(c.surface, c.clip, contours, place, p);
    }

    /// A line through the points (`path.stroke`).
    pub fn stroke(c: Canvas, points: []const path.Point, place: path.Place, width: f32, p: Pixel) void {
        path.stroke(c.surface, c.clip, points, place, width, p);
    }

    /// A box-drawing or block character in the cell at (`x`, `y`); false when `cp` is not one.
    pub fn boxChar(c: Canvas, x: i32, y: i32, cp: u21, w: u32, h: u32, scale: u16, p: Pixel, scratch: []u8) bool {
        return boxdraw.draw(.simd, c.surface, x, y, cp, w, h, scale, p, c.clip, scratch);
    }
};

const testing = std.testing;

test "clipped narrows and never widens the clip" {
    var s = try Surface.init(testing.allocator, 10, 10);
    defer s.deinit(testing.allocator);
    const c = Canvas.init(s).clipped(Rect.init(2, 2, 4, 4)).clipped(Rect.init(-10, -10, 15, 15));
    try testing.expect(c.clip.eql(Rect.init(2, 2, 3, 3)));
    c.fillSrc(s.bounds(), color.rgb(0xffffff));
    var n: usize = 0;
    for (s.pixels) |p| n += @intFromBool(p != 0);
    try testing.expectEqual(@as(usize, 9), n);
}

test "fill composites, fillSrc replaces" {
    var s = try Surface.init(testing.allocator, 4, 1);
    defer s.deinit(testing.allocator);
    const c = Canvas.init(s);
    c.fillSrc(s.bounds(), color.rgb(0x0000ff));
    c.fill(Rect.init(0, 0, 2, 1), color.pack(128, 128, 0, 0));
    c.fillSrc(Rect.init(3, 0, 1, 1), color.pack(128, 128, 0, 0));
    try testing.expectEqual(color.pack(255, 128, 0, 127), s.get(0, 0));
    try testing.expectEqual(color.rgb(0x0000ff), s.get(2, 0));
    try testing.expectEqual(color.pack(128, 128, 0, 0), s.get(3, 0));
}
