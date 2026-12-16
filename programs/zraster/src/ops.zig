//! Pixel operations. Each has a scalar reference path and a `@Vector` path, chosen at
//! comptime by `Impl`; the two are bit-identical (property-tested in `tests.zig`). Callers
//! use `.simd`; `.scalar` exists to check it.
//!
//! Every operation clips to `clip` and to the destination surface, so any rectangle (a
//! client's damage, an offscreen window) is safe to pass.

const std = @import("std");
const color = @import("color.zig");
const Pixel = color.Pixel;
const Rect = @import("geom.zig").Rect;
const Surface = @import("surface.zig").Surface;

pub const Impl = enum { scalar, simd };

/// `src` replaces the destination; `over` composites onto it.
pub const Op = enum { src, over };

pub const lanes = 8;
const V = @Vector(lanes, u32);
const V8 = @Vector(lanes, u8);

/// An A8 coverage mask: glyphs, shape coverage, blurred shadows.
pub const Mask = struct {
    data: []const u8,
    width: u32,
    height: u32,
    stride: u32,

    pub fn bounds(m: Mask) Rect {
        return Rect.init(0, 0, @intCast(m.width), @intCast(m.height));
    }

    pub fn row(m: Mask, y: u32) []const u8 {
        const start = @as(usize, y) * m.stride;
        return m.data[start .. start + m.width];
    }
};

// ---- row kernels ----------------------------------------------------------------------

inline fn shr(x: V, comptime n: u5) V {
    return x >> @as(@Vector(lanes, u5), @splat(n));
}

inline fn shl(x: V, comptime n: u5) V {
    return x << @as(@Vector(lanes, u5), @splat(n));
}

inline fn div255V(x: V) V {
    const t = x + @as(V, @splat(128));
    return shr(t + shr(t, 8), 8);
}

/// The vector twin of `color.over`.
fn overV(src: V, dst: V) V {
    const ff: V = @splat(0xff);
    const inv = ff - shr(src, 24);
    var out: V = @splat(0);
    inline for (.{ 24, 16, 8, 0 }) |sh| {
        const s = shr(src, sh) & ff;
        const d = shr(dst, sh) & ff;
        out |= shl(@min(ff, s + div255V(d * inv)), sh);
    }
    return out;
}

/// The vector twin of `color.scale`.
fn scaleV(p: V, cov: V) V {
    const ff: V = @splat(0xff);
    var out: V = @splat(0);
    inline for (.{ 24, 16, 8, 0 }) |sh| {
        out |= shl(div255V((shr(p, sh) & ff) * cov), sh);
    }
    return out;
}

pub fn fillRow(comptime impl: Impl, row: []Pixel, c: Pixel, op: Op) void {
    if (op == .src) {
        @memset(row, c);
        return;
    }
    var i: usize = 0;
    if (impl == .simd) {
        const cv: V = @splat(c);
        while (i + lanes <= row.len) : (i += lanes) {
            const d: V = row[i..][0..lanes].*;
            row[i..][0..lanes].* = overV(cv, d);
        }
    }
    while (i < row.len) : (i += 1) row[i] = color.over(c, row[i]);
}

pub fn blitRow(comptime impl: Impl, dst: []Pixel, src: []const Pixel, op: Op) void {
    std.debug.assert(dst.len == src.len);
    if (op == .src) {
        @memcpy(dst, src);
        return;
    }
    var i: usize = 0;
    if (impl == .simd) {
        while (i + lanes <= dst.len) : (i += lanes) {
            const sv: V = src[i..][0..lanes].*;
            const d: V = dst[i..][0..lanes].*;
            dst[i..][0..lanes].* = overV(sv, d);
        }
    }
    while (i < dst.len) : (i += 1) dst[i] = color.over(src[i], dst[i]);
}

/// `c` at coverage `cov[i]` over `dst[i]`.
pub fn maskRow(comptime impl: Impl, dst: []Pixel, cov: []const u8, c: Pixel) void {
    std.debug.assert(dst.len == cov.len);
    var i: usize = 0;
    if (impl == .simd) {
        const cv: V = @splat(c);
        while (i + lanes <= dst.len) : (i += lanes) {
            const k8: V8 = cov[i..][0..lanes].*;
            const k: V = k8;
            const d: V = dst[i..][0..lanes].*;
            dst[i..][0..lanes].* = overV(scaleV(cv, k), d);
        }
    }
    while (i < dst.len) : (i += 1) dst[i] = color.over(color.scale(c, cov[i]), dst[i]);
}

// ---- rectangle operations -------------------------------------------------------------

pub fn fill(comptime impl: Impl, dst: Surface, rect: Rect, clip: Rect, c: Pixel, op: Op) void {
    const r = rect.intersect(clip).intersect(dst.bounds());
    if (r.isEmpty()) return;
    const x0: usize = @intCast(r.x);
    const x1: usize = x0 + @as(usize, @intCast(r.w));
    var y: u32 = @intCast(r.y);
    while (y < r.bottom()) : (y += 1) fillRow(impl, dst.row(y)[x0..x1], c, op);
}

/// Copy or composite `src_rect` of `src` so its corner lands at (`dx`, `dy`). `src` and `dst`
/// must not overlap in memory.
pub fn blit(comptime impl: Impl, dst: Surface, dx: i32, dy: i32, src: Surface, src_rect: Rect, clip: Rect, op: Op) void {
    const sr = src_rect.intersect(src.bounds());
    if (sr.isEmpty()) return;
    // Moving the source rectangle's corner to (dx, dy) also moves its clipped-off part.
    const ox = @as(i64, dx) + (sr.x - src_rect.x);
    const oy = @as(i64, dy) + (sr.y - src_rect.y);
    if (ox < std.math.minInt(i32) or ox > std.math.maxInt(i32) or oy < std.math.minInt(i32) or oy > std.math.maxInt(i32)) return;
    const p = placement(@intCast(ox), @intCast(oy), sr.w, sr.h, clip, dst.bounds()) orelse return;
    const w: usize = @intCast(p.r.w);
    const dx0: usize = @intCast(p.r.x);
    const sx0: usize = @as(usize, @intCast(sr.x)) + p.sx;
    var row: u32 = 0;
    while (row < p.r.h) : (row += 1) {
        const d = dst.row(@as(u32, @intCast(p.r.y)) + row)[dx0..][0..w];
        const s = src.row(@as(u32, @intCast(sr.y)) + p.sy + row)[sx0..][0..w];
        blitRow(impl, d, s, op);
    }
}

/// Composite colour `c` through `mask`, the mask's corner at (`dx`, `dy`).
pub fn maskBlend(comptime impl: Impl, dst: Surface, dx: i32, dy: i32, mask: Mask, clip: Rect, c: Pixel) void {
    if (mask.width == 0 or mask.height == 0) return;
    const p = placement(dx, dy, @intCast(mask.width), @intCast(mask.height), clip, dst.bounds()) orelse return;
    const w: usize = @intCast(p.r.w);
    const dx0: usize = @intCast(p.r.x);
    var row: u32 = 0;
    while (row < p.r.h) : (row += 1) {
        const d = dst.row(@as(u32, @intCast(p.r.y)) + row)[dx0..][0..w];
        const k = mask.row(p.sy + row)[p.sx..][0..w];
        maskRow(impl, d, k, c);
    }
}

/// Where a `w`×`h` source placed at (`dx`, `dy`) lands after clipping, as the destination
/// rectangle and the source offset of its corner.
pub fn placement(dx: i32, dy: i32, w: i32, h: i32, clip: Rect, dst: Rect) ?struct { r: Rect, sx: u32, sy: u32 } {
    const target = Rect.fromEdges(dx, dy, @as(i64, dx) + w, @as(i64, dy) + h);
    const r = target.intersect(clip).intersect(dst);
    if (r.isEmpty()) return null;
    return .{ .r = r, .sx = @intCast(@as(i64, r.x) - dx), .sy = @intCast(@as(i64, r.y) - dy) };
}

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;
const big = Rect.init(-1000, -1000, 4000, 4000);

fn expectOnly(s: Surface, inside: Rect, in_px: Pixel, out_px: Pixel) !void {
    var y: u32 = 0;
    while (y < s.height) : (y += 1) {
        var x: u32 = 0;
        while (x < s.width) : (x += 1) {
            const want = if (inside.contains(@intCast(x), @intCast(y))) in_px else out_px;
            if (s.get(x, y) != want) {
                std.debug.print("pixel ({d},{d}) = {x}, want {x}\n", .{ x, y, s.get(x, y), want });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "fill src writes exactly rect ∩ clip ∩ surface" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 20, 6);
        defer s.deinit(testing.allocator);
        fill(impl, s, Rect.init(-5, 2, 40, 3), Rect.init(1, 0, 17, 100), color.rgb(0x112233), .src);
        try expectOnly(s, Rect.init(1, 2, 17, 3), color.rgb(0x112233), 0);
    }
}

test "fill over composites" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 19, 3);
        defer s.deinit(testing.allocator);
        fill(impl, s, s.bounds(), big, color.rgb(0x0000ff), .src);
        fill(impl, s, s.bounds(), big, color.pack(128, 128, 0, 0), .over);
        try expectOnly(s, s.bounds(), color.pack(255, 128, 0, 127), 0);
    }
}

test "fill with hostile rectangles does not overflow or write outside" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 9, 9);
        defer s.deinit(testing.allocator);
        const mx = std.math.maxInt(i32);
        const mn = std.math.minInt(i32);
        fill(impl, s, Rect.init(mx - 2, mx - 2, mx, mx), big, 0xffffffff, .src);
        fill(impl, s, Rect.init(mn, mn, 5, 5), big, 0xffffffff, .src);
        fill(impl, s, Rect.init(3, 3, -4, 7), big, 0xffffffff, .src);
        try expectOnly(s, Rect.empty, 0, 0);
        fill(impl, s, Rect.init(mn, mn, mx, mx), Rect.init(mn, mn, mx, mx), 0xffffffff, .src);
        try expectOnly(s, Rect.empty, 0, 0);
        // Ends at -1: covers nothing.
        fill(impl, s, Rect.init(mn, mn, mx, mx), Rect.init(-1, -1, mx, mx), 0xffffffff, .src);
        try expectOnly(s, Rect.empty, 0, 0);
        fill(impl, s, Rect.init(-5, -5, mx, mx), Rect.init(-1, -1, mx, mx), 0xffffffff, .src);
        try expectOnly(s, s.bounds(), 0xffffffff, 0);
    }
}

test "blit clips at negative offsets and at the source edge" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var src = try Surface.init(testing.allocator, 12, 4);
        defer src.deinit(testing.allocator);
        var y: u32 = 0;
        while (y < 4) : (y += 1) {
            var x: u32 = 0;
            while (x < 12) : (x += 1) src.set(x, y, color.rgb(@intCast(y * 16 + x)));
        }
        var dst = try Surface.init(testing.allocator, 10, 5);
        defer dst.deinit(testing.allocator);
        // Source rectangle reaches past the source's right edge; destination starts left of 0.
        blit(impl, dst, -2, 1, src, Rect.init(1, 1, 20, 2), big, .src);
        try testing.expectEqual(color.rgb(1 * 16 + 3), dst.get(0, 1));
        try testing.expectEqual(color.rgb(1 * 16 + 11), dst.get(8, 1));
        try testing.expectEqual(@as(Pixel, 0), dst.get(9, 1));
        try testing.expectEqual(color.rgb(2 * 16 + 4), dst.get(1, 2));
        try testing.expectEqual(@as(Pixel, 0), dst.get(0, 0));
        try testing.expectEqual(@as(Pixel, 0), dst.get(0, 3));
    }
}

test "blit over composites translucent pixels and keeps opaque ones" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var src = try Surface.init(testing.allocator, 17, 1);
        defer src.deinit(testing.allocator);
        for (src.pixels, 0..) |*p, i| p.* = if (i % 2 == 0) color.pack(128, 128, 0, 0) else 0;
        var dst = try Surface.init(testing.allocator, 17, 1);
        defer dst.deinit(testing.allocator);
        fill(impl, dst, dst.bounds(), big, color.rgb(0x0000ff), .src);
        blit(impl, dst, 0, 0, src, src.bounds(), big, .over);
        for (dst.pixels, 0..) |p, i| {
            try testing.expectEqual(if (i % 2 == 0) color.pack(255, 128, 0, 127) else color.rgb(0x0000ff), p);
        }
    }
}

test "maskBlend: zero coverage keeps, full coverage composites, partial scales" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var dst = try Surface.init(testing.allocator, 11, 2);
        defer dst.deinit(testing.allocator);
        fill(impl, dst, dst.bounds(), big, color.rgb(0x000000), .src);
        var cov: [22]u8 = undefined;
        for (&cov, 0..) |*c, i| c.* = switch (i % 3) {
            0 => 0,
            1 => 255,
            else => 128,
        };
        const m = Mask{ .data = &cov, .width = 11, .height = 2, .stride = 11 };
        maskBlend(impl, dst, 0, 0, m, big, color.rgb(0xffffff));
        for (0..22) |i| {
            const want: Pixel = switch (i % 3) {
                0 => color.rgb(0),
                1 => color.rgb(0xffffff),
                else => color.rgb(0x808080),
            };
            try testing.expectEqual(want, dst.get(@intCast(i % 11), @intCast(i / 11)));
        }
    }
}

test "maskBlend clips the mask to the surface and clip" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var dst = try Surface.init(testing.allocator, 6, 6);
        defer dst.deinit(testing.allocator);
        const cov: [16]u8 = @splat(255);
        const m = Mask{ .data = &cov, .width = 4, .height = 4, .stride = 4 };
        maskBlend(impl, dst, 4, -2, m, Rect.init(0, 0, 5, 6), color.rgb(0xffffff));
        try expectOnly(dst, Rect.init(4, 0, 1, 2), color.rgb(0xffffff), 0);
    }
}
