//! Work on whole layers: blurring, recolouring, cutting to an outline, and laying one layer on
//! another straight or through a transform. Pixels are premultiplied throughout.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const effects = @import("../css/effects.zig");
const Rect = zr.Rect;
const Surface = zr.Surface;
const color = zr.color;

/// How a layer meets what is under it.
pub const Meet = enum {
    /// Painted on top.
    over,
    /// What is below stays only where the layer is painted, or only where it is not.
    keep,
    drop,
};

const Sum = @Vector(4, u32);

fn split(p: zr.Pixel) Sum {
    return .{ p >> 24, (p >> 16) & 255, (p >> 8) & 255, p & 255 };
}

fn join(v: Sum) zr.Pixel {
    return v[0] << 24 | v[1] << 16 | v[2] << 8 | v[3];
}

/// Width of the three box blurs that together come close to a Gaussian (Filter Effects 1).
fn boxWidth(sigma: f32) u32 {
    return @intFromFloat(@floor(std.math.clamp(sigma, 0, 500) * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
}

/// How far a blur spreads, in pixels.
pub fn reach(sigma: f32) i32 {
    return @intCast(boxWidth(sigma) * 3 / 2 + 1);
}

pub fn blur(gpa: Allocator, s: Surface, sigma: f32) Allocator.Error!void {
    return blurInto(gpa, s, sigma, false);
}

/// Blur as if the pixels at each edge went on for ever, so that edges stay solid.
pub fn blurWithin(gpa: Allocator, s: Surface, sigma: f32) Allocator.Error!void {
    return blurInto(gpa, s, sigma, true);
}

fn blurInto(gpa: Allocator, s: Surface, sigma: f32, solid: bool) Allocator.Error!void {
    const d = boxWidth(sigma);
    if (d < 2) return;
    const long = @max(s.width, s.height);
    const line = try gpa.alloc(zr.Pixel, long);
    defer gpa.free(line);
    // An even box is off centre by half a pixel, once each way, and then widened by one.
    const passes: [3][2]u32 = if (d % 2 == 1) .{ .{ d, d / 2 }, .{ d, d / 2 }, .{ d, d / 2 } } else .{ .{ d, d / 2 }, .{ d, d / 2 - 1 }, .{ d + 1, d / 2 } };
    for (passes) |q| {
        for (0..s.height) |y| {
            const row = s.row(@intCast(y))[0..s.width];
            @memcpy(line[0..s.width], row);
            boxLine(line[0..s.width], row, q[0], q[1], solid);
        }
    }
    // Columns are taken several at a time, to go through memory in order.
    const wide = 16;
    const sums = try gpa.alloc(zr.Pixel, @as(usize, s.height) * wide);
    defer gpa.free(sums);
    var x: usize = 0;
    while (x < s.width) : (x += wide) {
        const n = @min(wide, s.width - x);
        for (passes) |q| {
            for (0..s.height) |y| @memcpy(sums[y * wide ..][0..n], s.row(@intCast(y))[x..][0..n]);
            boxColumns(sums, s, x, n, wide, q[0], q[1], solid);
        }
    }
}

/// Which of `n` pixels stands at `i`; null for one past the end that counts as clear.
fn within(i: i64, n: usize, solid: bool) ?usize {
    if (i >= 0 and i < n) return @intCast(i);
    return if (!solid) null else if (i < 0) 0 else n - 1;
}

fn boxLine(from: []const zr.Pixel, to: []zr.Pixel, width: u32, before: u32, solid: bool) void {
    const n = from.len;
    const scale = reciprocal(width);
    const after: i64 = width - before;
    var sum: Sum = @splat(0);
    var k: i64 = -@as(i64, before);
    while (k < after) : (k += 1) if (within(k, n, solid)) |j| {
        sum += split(from[j]);
    };
    for (to, 0..) |*o, i| {
        o.* = join(divide(sum, scale));
        const at: i64 = @intCast(i);
        if (within(at + after, n, solid)) |j| sum += split(from[j]);
        if (within(at - before, n, solid)) |j| sum -= split(from[j]);
    }
}

fn boxColumns(from: []const zr.Pixel, s: Surface, x: usize, n: usize, stride: usize, width: u32, before: u32, solid: bool) void {
    var sum: [16]Sum = @splat(@splat(0));
    const scale = reciprocal(width);
    const after: i64 = width - before;
    const h: usize = s.height;
    var k: i64 = -@as(i64, before);
    while (k < after) : (k += 1) if (within(k, h, solid)) |j| for (sum[0..n], from[j * stride ..][0..n]) |*o, p| {
        o.* += split(p);
    };
    for (0..h) |y| {
        for (s.row(@intCast(y))[x..][0..n], sum[0..n]) |*o, v| o.* = join(divide(v, scale));
        const at: i64 = @intCast(y);
        if (within(at + after, h, solid)) |j| for (sum[0..n], from[j * stride ..][0..n]) |*o, p| {
            o.* += split(p);
        };
        if (within(at - before, h, solid)) |j| for (sum[0..n], from[j * stride ..][0..n]) |*o, p| {
            o.* -= split(p);
        };
    }
}

fn reciprocal(n: u32) u32 {
    return @intCast(((@as(u64, 1) << 24) + n - 1) / n);
}

fn divide(v: Sum, scale: u32) Sum {
    const w: @Vector(4, u64) = v;
    const q = (w * @as(@Vector(4, u64), @splat(scale)) + @as(@Vector(4, u64), @splat(1 << 23))) >> @splat(24);
    return @min(@as(Sum, @intCast(q)), @as(Sum, @splat(255)));
}

/// Apply a colour matrix to every pixel.
pub fn recolor(s: Surface, m: [12]f32) void {
    for (0..s.height) |y| {
        var last: zr.Pixel = 0;
        var last_out: zr.Pixel = 0;
        for (s.row(@intCast(y))[0..s.width]) |*p| {
            if (p.* == 0) continue;
            if (p.* == last) {
                p.* = last_out;
                continue;
            }
            last = p.*;
            const a = color.alpha(last);
            const k = 1 / @as(f32, @floatFromInt(a));
            const r = @as(f32, @floatFromInt(color.red(last))) * k;
            const g = @as(f32, @floatFromInt(color.green(last))) * k;
            const b = @as(f32, @floatFromInt(color.blue(last))) * k;
            var out: [3]u8 = undefined;
            for (&out, 0..) |*o, i| {
                const v = m[i * 4] * r + m[i * 4 + 1] * g + m[i * 4 + 2] * b + m[i * 4 + 3];
                o.* = @intFromFloat(if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1) * 255 + 0.5);
            }
            last_out = color.premultiply(out[0], out[1], out[2], a);
            p.* = last_out;
        }
    }
}

pub fn fade(s: Surface, opacity: f32) void {
    const k: u8 = @intFromFloat(std.math.clamp(opacity, 0, 1) * 255 + 0.5);
    if (k == 255) return;
    for (0..s.height) |y| for (s.row(@intCast(y))[0..s.width]) |*p| {
        p.* = color.scale(p.*, k);
    };
}

/// Keep only what `mask`, placed at `rect`, covers.
pub fn cut(s: Surface, rect: Rect, mask: ?zr.Mask) void {
    for (0..s.height) |yy| {
        const y: i32 = @intCast(yy);
        const row = s.row(@intCast(yy))[0..s.width];
        const m = mask orelse {
            @memset(row, 0);
            continue;
        };
        if (y < rect.y or y >= rect.bottom()) {
            @memset(row, 0);
            continue;
        }
        const cover = m.row(@intCast(y - rect.y));
        const x0: usize = @intCast(std.math.clamp(rect.x, 0, @as(i32, @intCast(s.width))));
        const x1: usize = @intCast(std.math.clamp(rect.right(), 0, @as(i32, @intCast(s.width))));
        @memset(row[0..x0], 0);
        @memset(row[@max(x0, x1)..], 0);
        if (x1 <= x0) continue;
        const skip: usize = @intCast(@as(i32, @intCast(x0)) - rect.x);
        for (row[x0..x1], cover[skip..][0 .. x1 - x0]) |*p, c| {
            if (c != 255) p.* = color.scale(p.*, c);
        }
    }
}

/// Take away what `mask`, placed at `rect` inside the layer, covers.
pub fn cutOut(s: Surface, rect: Rect, mask: zr.Mask) void {
    for (0..@intCast(rect.h)) |j| {
        const row = s.row(@intCast(rect.y + @as(i32, @intCast(j))))[@intCast(rect.x)..][0..@intCast(rect.w)];
        for (row, mask.row(@intCast(j))[0..row.len]) |*p, c| if (c != 0) {
            p.* = color.scale(p.*, 255 - c);
        };
    }
}

fn meetPixel(to: zr.Pixel, from: zr.Pixel, meet: Meet) zr.Pixel {
    return switch (meet) {
        .over => color.over(from, to),
        .keep => color.scale(to, color.alpha(from)),
        .drop => color.scale(to, 255 - color.alpha(from)),
    };
}

/// Lay `src` on `dst` with its corner at `x`, `y`.
pub fn lay(dst: Surface, clip: Rect, x: i32, y: i32, src: Surface, meet: Meet) void {
    const all = clip.intersect(dst.bounds());
    const r = if (meet == .keep) all else all.intersect(Rect.init(x, y, @intCast(src.width), @intCast(src.height)));
    if (r.isEmpty()) return;
    const inner = r.intersect(Rect.init(x, y, @intCast(src.width), @intCast(src.height)));
    for (0..@intCast(r.h)) |j| {
        const yy = r.y + @as(i32, @intCast(j));
        const row = dst.row(@intCast(yy))[@intCast(r.x)..][0..@intCast(r.w)];
        if (inner.isEmpty() or yy < inner.y or yy >= inner.bottom()) {
            @memset(row, 0);
            continue;
        }
        const a: usize = @intCast(inner.x - r.x);
        const n: usize = @intCast(inner.w);
        if (meet == .keep) {
            @memset(row[0..a], 0);
            @memset(row[a + n ..], 0);
        }
        const from = src.row(@intCast(yy - y))[@intCast(inner.x - x)..][0..n];
        for (row[a..][0..n], from) |*t, f| t.* = meetPixel(t.*, f, meet);
    }
}

/// Lay `src` on `dst`, mixing the colours where both have paint.
pub fn layBlended(dst: Surface, clip: Rect, x: i32, y: i32, src: Surface, how: effects.Blend) void {
    if (how == .normal) return lay(dst, clip, x, y, src, .over);
    const r = clip.intersect(dst.bounds()).intersect(Rect.init(x, y, @intCast(src.width), @intCast(src.height)));
    if (r.isEmpty()) return;
    for (0..@intCast(r.h)) |j| {
        const yy = r.y + @as(i32, @intCast(j));
        const row = dst.row(@intCast(yy))[@intCast(r.x)..][0..@intCast(r.w)];
        const from = src.row(@intCast(yy - y))[@intCast(r.x - x)..][0..row.len];
        for (row, from) |*t, f| if (f != 0) {
            t.* = blended(t.*, f, how);
        };
    }
}

const V3 = @Vector(3, f32);

fn blended(back: zr.Pixel, front: zr.Pixel, how: effects.Blend) zr.Pixel {
    const as = @as(f32, @floatFromInt(color.alpha(front))) / 255;
    const ab = @as(f32, @floatFromInt(color.alpha(back))) / 255;
    if (ab == 0) return front;
    const open = struct {
        fn f(p: zr.Pixel, a: f32) V3 {
            const v: V3 = .{ @floatFromInt(color.red(p)), @floatFromInt(color.green(p)), @floatFromInt(color.blue(p)) };
            return @min(v / @as(V3, @splat(255 * a)), @as(V3, @splat(1)));
        }
    }.f;
    const s = open(front, as);
    const b = open(back, ab);
    var m: V3 = undefined;
    switch (how) {
        .hue => m = setLum(setSat(s, satOf(b)), lumOf(b)),
        .saturation => m = setLum(setSat(b, satOf(s)), lumOf(b)),
        .color => m = setLum(s, lumOf(b)),
        .luminosity => m = setLum(b, lumOf(s)),
        else => {
            const sv: [3]f32 = s;
            const bv: [3]f32 = b;
            var out: [3]f32 = undefined;
            for (&out, sv, bv) |*o, p, q| o.* = mixOne(q, p, how);
            m = out;
        },
    }
    const one = struct {
        fn f(v: f32) V3 {
            return @splat(v);
        }
    }.f;
    const add = how == .@"plus-lighter";
    const a = if (add) @min(1, as + ab) else as + ab - as * ab;
    const c = if (add) @min(s * one(as) + b * one(ab), one(1)) else s * one(as * (1 - ab)) + b * one(ab * (1 - as)) + m * one(as * ab);
    const q: @Vector(3, u32) = @intFromFloat(@min(@max(c, one(0)), one(a)) * one(255) + one(0.5));
    return color.pack(@intFromFloat(a * 255 + 0.5), @intCast(q[0]), @intCast(q[1]), @intCast(q[2]));
}

/// One channel, `b` below and `s` on top (Compositing 1, section 9.1).
fn mixOne(b: f32, s: f32, how: effects.Blend) f32 {
    return switch (how) {
        .multiply => b * s,
        .screen => b + s - b * s,
        .overlay => mixOne(s, b, .@"hard-light"),
        .darken => @min(b, s),
        .lighten => @max(b, s),
        .@"color-dodge" => if (b == 0) 0 else if (s >= 1) 1 else @min(1, b / (1 - s)),
        .@"color-burn" => if (b >= 1) 1 else if (s <= 0) 0 else 1 - @min(1, (1 - b) / s),
        .@"hard-light" => if (s <= 0.5) b * 2 * s else b + (2 * s - 1) - b * (2 * s - 1),
        .@"soft-light" => if (s <= 0.5) b - (1 - 2 * s) * b * (1 - b) else b + (2 * s - 1) * ((if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b)) - b),
        .difference => @abs(b - s),
        .exclusion => b + s - 2 * b * s,
        else => s,
    };
}

fn lumOf(c: V3) f32 {
    return @reduce(.Add, c * V3{ 0.3, 0.59, 0.11 });
}

fn satOf(c: V3) f32 {
    return @reduce(.Max, c) - @reduce(.Min, c);
}

fn setSat(c: V3, s: f32) V3 {
    const lo = @reduce(.Min, c);
    const span = @reduce(.Max, c) - lo;
    return if (span <= 0) @splat(0) else (c - @as(V3, @splat(lo))) * @as(V3, @splat(s / span));
}

fn setLum(c_in: V3, l: f32) V3 {
    var c = c_in + @as(V3, @splat(l - lumOf(c_in)));
    const at: V3 = @splat(lumOf(c));
    const lo = @reduce(.Min, c);
    const hi = @reduce(.Max, c);
    if (lo < 0) c = at + (c - at) * at / @as(V3, @splat(@max(1e-6, at[0] - lo)));
    if (hi > 1) c = at + (c - at) * (@as(V3, @splat(1)) - at) / @as(V3, @splat(@max(1e-6, hi - at[0])));
    return c;
}

/// Lay `src` on `dst` through `m`, which takes a place on `src` to one on `dst`.
pub fn layThrough(dst: Surface, clip: Rect, m: effects.Matrix, src: Surface, meet: Meet) void {
    const back = effects.invert(m) orelse return;
    const w: f32 = @floatFromInt(src.width);
    const h: f32 = @floatFromInt(src.height);
    var lo: [2]f32 = @splat(std.math.inf(f32));
    var hi: [2]f32 = @splat(-std.math.inf(f32));
    for ([4][2]f32{ .{ 0, 0 }, .{ w, 0 }, .{ 0, h }, .{ w, h } }) |c| {
        const p = effects.point(m, c[0], c[1]);
        for (0..2) |i| {
            lo[i] = @min(lo[i], p[i]);
            hi[i] = @max(hi[i], p[i]);
        }
    }
    for (lo, hi) |a, b| if (!std.math.isFinite(a) or !std.math.isFinite(b)) return;
    const far = 1e8;
    var r = clip.intersect(dst.bounds());
    if (meet != .keep) r = r.intersect(Rect.fromEdges(@intFromFloat(std.math.clamp(@floor(lo[0]) - 1, -far, far)), @intFromFloat(std.math.clamp(@floor(lo[1]) - 1, -far, far)), @intFromFloat(std.math.clamp(@ceil(hi[0]) + 1, -far, far)), @intFromFloat(std.math.clamp(@ceil(hi[1]) + 1, -far, far))));
    if (r.isEmpty()) return;
    for (0..@intCast(r.h)) |j| {
        const y = r.y + @as(i32, @intCast(j));
        const row = dst.row(@intCast(y))[@intCast(r.x)..][0..@intCast(r.w)];
        for (row, 0..) |*t, i| {
            const x = r.x + @as(i32, @intCast(i));
            const q = effects.point(back, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
            t.* = meetPixel(t.*, sample(src, q[0] - 0.5, q[1] - 0.5), meet);
        }
    }
}

/// Between four pixels, those outside counting as clear, which softens slanted edges.
fn sample(s: Surface, x: f32, y: f32) zr.Pixel {
    if (!(x > -1) or !(y > -1) or !(x < @as(f32, @floatFromInt(s.width))) or !(y < @as(f32, @floatFromInt(s.height)))) return 0;
    const x0: i32 = @intFromFloat(@floor(x));
    const y0: i32 = @intFromFloat(@floor(y));
    const fx: u32 = @intFromFloat((x - @floor(x)) * 256);
    const fy: u32 = @intFromFloat((y - @floor(y)) * 256);
    const at = struct {
        fn f(q: Surface, i: i32, j: i32) Sum {
            if (i < 0 or j < 0 or i >= q.width or j >= q.height) return @splat(0);
            return split(q.row(@intCast(j))[@intCast(i)]);
        }
    }.f;
    const top = at(s, x0, y0) * @as(Sum, @splat(256 - fx)) + at(s, x0 + 1, y0) * @as(Sum, @splat(fx));
    const low = at(s, x0, y0 + 1) * @as(Sum, @splat(256 - fx)) + at(s, x0 + 1, y0 + 1) * @as(Sum, @splat(fx));
    return join((top * @as(Sum, @splat(256 - fy)) + low * @as(Sum, @splat(fy)) + @as(Sum, @splat(1 << 15))) >> @splat(16));
}

const testing = std.testing;

test "a blur keeps the paint and spreads it as a Gaussian does" {
    const a = testing.allocator;
    var s = try Surface.init(a, 201, 201);
    defer s.deinit(a);
    @memset(s.pixels, 0);
    // One bright column: after blurring, a normal curve with the asked deviation.
    for (0..201) |y| s.row(@intCast(y))[100] = 0xffffffff;
    for (0..201) |y| s.row(@intCast(y))[101] = 0xffffffff;
    for (0..201) |y| s.row(@intCast(y))[99] = 0xffffffff;
    try blur(a, s, 6);
    const row = s.row(100);
    var total: f64 = 0;
    var spread: f64 = 0;
    for (row[0..201], 0..) |p, x| {
        const v: f64 = @floatFromInt(color.alpha(p));
        const d = @as(f64, @floatFromInt(x)) - 100;
        total += v;
        spread += v * d * d;
    }
    try testing.expectApproxEqRel(3 * 255.0, total, 0.06);
    // The three boxes the standard allows are a little narrower than a true Gaussian: for this
    // deviation, 11 pixels each, so (11² - 1) / 4 in variance, and 2/3 for the column itself.
    try testing.expectApproxEqRel(@sqrt(30.0 + 2.0 / 3.0), @sqrt(spread / total), 0.01);
    try testing.expectEqual(row[90], row[110]);
    // With solid edges, one even colour stays exactly that.
    @memset(s.pixels, 0xff336699);
    try blurWithin(a, s, 6);
    for (s.pixels) |p| try testing.expectEqual(@as(u32, 0xff336699), p);
}

test "laying through a quarter turn puts each corner where it belongs" {
    const a = testing.allocator;
    var src = try Surface.init(a, 4, 2);
    defer src.deinit(a);
    @memset(src.pixels, 0xff0000ff);
    src.row(0)[0] = 0xffff0000;
    var dst = try Surface.init(a, 10, 10);
    defer dst.deinit(a);
    @memset(dst.pixels, 0);
    // x' = 6 - y, y' = 3 + x.
    layThrough(dst, dst.bounds(), .{ 0, 1, -1, 0, 6, 3 }, src, .over);
    try testing.expectEqual(@as(u32, 0xffff0000), dst.row(3)[5]);
    try testing.expectEqual(@as(u32, 0xff0000ff), dst.row(6)[4]);
    try testing.expectEqual(@as(u32, 0), dst.row(2)[5]);
    try testing.expectEqual(@as(u32, 0), dst.row(3)[6]);
}
