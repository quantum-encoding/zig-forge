//! Image scaling: nearest and bilinear, in 16.16 fixed point, sampling pixel centres.
//! Bilinear weights are 8-bit and the result rounds once, so a constant image stays exact.

const std = @import("std");
const color = @import("color.zig");
const ops = @import("ops.zig");
const Pixel = color.Pixel;
const Rect = @import("geom.zig").Rect;
const Surface = @import("surface.zig").Surface;
const Impl = ops.Impl;

pub const Filter = enum { nearest, bilinear };

/// Scale `src_rect` of `src` to fill `dst_rect` of `dst`, then copy or composite (`op`).
/// Clipping never moves the image: samples are placed relative to `dst_rect`.
pub fn scaleImage(comptime impl: Impl, dst: Surface, dst_rect: Rect, src: Surface, src_rect: Rect, clip: Rect, filter: Filter, op: ops.Op) void {
    const sr = src_rect.intersect(src.bounds());
    if (sr.isEmpty() or dst_rect.isEmpty()) return;
    const r = dst_rect.intersect(clip).intersect(dst.bounds());
    if (r.isEmpty()) return;
    const map = Map{
        .sx = @intCast(sr.x),
        .sy = @intCast(sr.y),
        .sw = @intCast(sr.w),
        .sh = @intCast(sr.h),
        .dw = @intCast(dst_rect.w),
        .dh = @intCast(dst_rect.h),
    };
    var buf: [256]Pixel = undefined;
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        const j: u64 = @intCast(@as(i64, y) - dst_rect.y);
        var x = r.x;
        while (x < r.right()) {
            const n: usize = @intCast(@min(@as(i64, buf.len), r.right() - x));
            const first: u64 = @intCast(@as(i64, x) - dst_rect.x);
            switch (filter) {
                .nearest => nearestRow(impl, buf[0..n], src, map, first, j),
                .bilinear => bilinearRow(impl, buf[0..n], src, map, first, j),
            }
            ops.blitRow(impl, dst.row(@intCast(y))[@intCast(x)..][0..n], buf[0..n], op);
            x += @intCast(n);
        }
    }
}

const Map = struct { sx: u32, sy: u32, sw: u64, sh: u64, dw: u64, dh: u64 };

/// Nearest source index for destination index `i`: the pixel under its centre.
inline fn nearestIndex(i: u64, s: u64, d: u64) u32 {
    return @intCast(((2 * i + 1) * s) / (2 * d));
}

/// Bilinear tap for destination index `i`: left index, right index, 8-bit weight of the right.
inline fn tap(i: u64, s: u64, d: u64) struct { a: u32, b: u32, f: u32 } {
    const pos: i64 = @as(i64, @intCast(((2 * i + 1) * s << 16) / (2 * d))) - 32768;
    if (pos < 0) return .{ .a = 0, .b = 0, .f = 0 };
    const a: u64 = @as(u64, @intCast(pos)) >> 16;
    if (a + 1 >= s) return .{ .a = @intCast(s - 1), .b = @intCast(s - 1), .f = 0 };
    return .{ .a = @intCast(a), .b = @intCast(a + 1), .f = @intCast((@as(u64, @intCast(pos)) >> 8) & 0xff) };
}

fn nearestRow(comptime impl: Impl, out: []Pixel, src: Surface, m: Map, first: u64, j: u64) void {
    _ = impl;
    const row = src.row(m.sy + nearestIndex(j, m.sh, m.dh));
    for (out, 0..) |*o, k| o.* = row[m.sx + nearestIndex(first + k, m.sw, m.dw)];
}

fn lerp4(c00: u32, c01: u32, c10: u32, c11: u32, fx: u32, fy: u32) u32 {
    const top = c00 * (256 - fx) + c01 * fx;
    const bot = c10 * (256 - fx) + c11 * fx;
    return (top * (256 - fy) + bot * fy + 32768) >> 16;
}

fn bilinearRow(comptime impl: Impl, out: []Pixel, src: Surface, m: Map, first: u64, j: u64) void {
    const ty = tap(j, m.sh, m.dh);
    const r0 = src.row(m.sy + ty.a);
    const r1 = src.row(m.sy + ty.b);
    var k: usize = 0;
    if (impl == .simd) {
        const V = @Vector(ops.lanes, u32);
        const fy: V = @splat(ty.f);
        while (k + ops.lanes <= out.len) : (k += ops.lanes) {
            var p00: [ops.lanes]u32 = undefined;
            var p01: [ops.lanes]u32 = undefined;
            var p10: [ops.lanes]u32 = undefined;
            var p11: [ops.lanes]u32 = undefined;
            var fxa: [ops.lanes]u32 = undefined;
            for (0..ops.lanes) |l| {
                const tx = tap(first + k + l, m.sw, m.dw);
                p00[l] = r0[m.sx + tx.a];
                p01[l] = r0[m.sx + tx.b];
                p10[l] = r1[m.sx + tx.a];
                p11[l] = r1[m.sx + tx.b];
                fxa[l] = tx.f;
            }
            const fx: V = fxa;
            const ff: V = @splat(0xff);
            const c256: V = @splat(256);
            var res: V = @splat(0);
            inline for (.{ 24, 16, 8, 0 }) |sh| {
                const shv: @Vector(ops.lanes, u5) = @splat(sh);
                const c00 = (@as(V, p00) >> shv) & ff;
                const c01 = (@as(V, p01) >> shv) & ff;
                const c10 = (@as(V, p10) >> shv) & ff;
                const c11 = (@as(V, p11) >> shv) & ff;
                const top = c00 * (c256 - fx) + c01 * fx;
                const bot = c10 * (c256 - fx) + c11 * fx;
                const v = (top * (c256 - fy) + bot * fy + @as(V, @splat(32768))) >> @as(@Vector(ops.lanes, u5), @splat(16));
                res |= v << shv;
            }
            out[k..][0..ops.lanes].* = res;
        }
    }
    while (k < out.len) : (k += 1) {
        const tx = tap(first + k, m.sw, m.dw);
        const a = r0[m.sx + tx.a];
        const b = r0[m.sx + tx.b];
        const c = r1[m.sx + tx.a];
        const d = r1[m.sx + tx.b];
        var res: u32 = 0;
        inline for (.{ 24, 16, 8, 0 }) |sh| {
            res |= lerp4((a >> sh) & 0xff, (b >> sh) & 0xff, (c >> sh) & 0xff, (d >> sh) & 0xff, tx.f, ty.f) << sh;
        }
        out[k] = res;
    }
}

const testing = std.testing;
const big = Rect.init(-1000, -1000, 4000, 4000);

fn gray(v: u8) Pixel {
    return color.pack(255, v, v, v);
}

test "nearest 2x upscale replicates each pixel into a 2x2 block" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var src = try Surface.init(testing.allocator, 2, 2);
        defer src.deinit(testing.allocator);
        src.set(0, 0, gray(10));
        src.set(1, 0, gray(20));
        src.set(0, 1, gray(30));
        src.set(1, 1, gray(40));
        var dst = try Surface.init(testing.allocator, 4, 4);
        defer dst.deinit(testing.allocator);
        scaleImage(impl, dst, dst.bounds(), src, src.bounds(), big, .nearest, .src);
        const want = [4][4]u8{ .{ 10, 10, 20, 20 }, .{ 10, 10, 20, 20 }, .{ 30, 30, 40, 40 }, .{ 30, 30, 40, 40 } };
        for (0..4) |y| for (0..4) |x| try testing.expectEqual(gray(want[y][x]), dst.get(@intCast(x), @intCast(y)));
    }
}

test "nearest downscale samples pixel centres" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var src = try Surface.init(testing.allocator, 4, 1);
        defer src.deinit(testing.allocator);
        for (0..4) |i| src.set(@intCast(i), 0, gray(@intCast(i * 50)));
        var dst = try Surface.init(testing.allocator, 2, 1);
        defer dst.deinit(testing.allocator);
        scaleImage(impl, dst, dst.bounds(), src, src.bounds(), big, .nearest, .src);
        try testing.expectEqual(gray(50), dst.get(0, 0));
        try testing.expectEqual(gray(150), dst.get(1, 0));
    }
}

test "bilinear keeps a constant image exact and ramps a two-pixel edge" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var flat = try Surface.init(testing.allocator, 3, 3);
        defer flat.deinit(testing.allocator);
        ops.fill(impl, flat, flat.bounds(), big, color.rgba(0x93b4f5, 200), .src);
        var dst = try Surface.init(testing.allocator, 17, 11);
        defer dst.deinit(testing.allocator);
        scaleImage(impl, dst, dst.bounds(), flat, flat.bounds(), big, .bilinear, .src);
        for (dst.pixels) |p| try testing.expectEqual(color.rgba(0x93b4f5, 200), p);

        var edge = try Surface.init(testing.allocator, 2, 1);
        defer edge.deinit(testing.allocator);
        edge.set(0, 0, gray(0));
        edge.set(1, 0, gray(255));
        var out = try Surface.init(testing.allocator, 4, 1);
        defer out.deinit(testing.allocator);
        // Samples at -0.25 (clamped to 0), 0.25, 0.75, 1.25 (clamped to 1).
        scaleImage(impl, out, out.bounds(), edge, edge.bounds(), big, .bilinear, .src);
        try testing.expectEqual(gray(0), out.get(0, 0));
        try testing.expectEqual(gray(64), out.get(1, 0));
        try testing.expectEqual(gray(191), out.get(2, 0));
        try testing.expectEqual(gray(255), out.get(3, 0));
    }
}

test "clipping does not move the image" {
    inline for (.{ Filter.nearest, Filter.bilinear }) |filter| {
        var src = try Surface.init(testing.allocator, 5, 3);
        defer src.deinit(testing.allocator);
        for (src.pixels, 0..) |*p, i| p.* = gray(@intCast(i * 17));
        var full = try Surface.init(testing.allocator, 13, 7);
        defer full.deinit(testing.allocator);
        var part = try Surface.init(testing.allocator, 13, 7);
        defer part.deinit(testing.allocator);
        scaleImage(.simd, full, Rect.init(1, 1, 11, 5), src, src.bounds(), big, filter, .src);
        const clip = Rect.init(6, 2, 7, 3);
        scaleImage(.simd, part, Rect.init(1, 1, 11, 5), src, src.bounds(), clip, filter, .src);
        var y: u32 = 0;
        while (y < 7) : (y += 1) {
            var x: u32 = 0;
            while (x < 13) : (x += 1) {
                const want = if (clip.contains(@intCast(x), @intCast(y))) full.get(x, y) else 0;
                try testing.expectEqual(want, part.get(x, y));
            }
        }
    }
}

test "hostile rectangles are safe" {
    var src = try Surface.init(testing.allocator, 4, 4);
    defer src.deinit(testing.allocator);
    var dst = try Surface.init(testing.allocator, 8, 8);
    defer dst.deinit(testing.allocator);
    const mx = std.math.maxInt(i32);
    const mn = std.math.minInt(i32);
    scaleImage(.simd, dst, Rect.init(mn, mn, mx, mx), src, src.bounds(), big, .bilinear, .src);
    scaleImage(.simd, dst, Rect.init(-5, -5, mx, mx), src, Rect.init(2, 2, mx, mx), big, .bilinear, .src);
    scaleImage(.simd, dst, dst.bounds(), src, Rect.init(10, 10, 4, 4), big, .nearest, .src);
    scaleImage(.simd, dst, Rect.init(0, 0, 1, 1), src, src.bounds(), big, .bilinear, .over);
}
