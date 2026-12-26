//! Anti-aliased rounded rectangles and borders by analytic coverage, and box shadows from
//! cached blurred masks.
//!
//! Coverage at a pixel is `clamp(0.5 - d, 0, 1)`, `d` the signed distance from the pixel's
//! centre to the rounded box: exact for axis-aligned edges, so a rectangle on whole pixels
//! with radius 0 is crisp (every pixel 0 or 255), which keeps 1-px rules sharp at scale 2.
//! Both paths run the same IEEE operations in the same order, so `.simd` and `.scalar` agree
//! bit for bit.

const std = @import("std");
const color = @import("color.zig");
const ops = @import("ops.zig");
const Pixel = color.Pixel;
const Rect = @import("geom.zig").Rect;
const Surface = @import("surface.zig").Surface;
const Impl = ops.Impl;
const Mask = ops.Mask;

pub const RectF = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn fromRect(r: Rect) RectF {
        return .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) };
    }

    fn finite(r: RectF) bool {
        return std.math.isFinite(r.x) and std.math.isFinite(r.y) and std.math.isFinite(r.w) and std.math.isFinite(r.h);
    }

    /// The whole pixels the rectangle touches, saturated to the i32 range.
    fn pixelBounds(r: RectF) Rect {
        const lim: f32 = 1 << 30;
        const x0 = @floor(std.math.clamp(r.x, -lim, lim));
        const y0 = @floor(std.math.clamp(r.y, -lim, lim));
        const x1 = @ceil(std.math.clamp(r.x + r.w, -lim, lim));
        const y1 = @ceil(std.math.clamp(r.y + r.h, -lim, lim));
        return Rect.fromEdges(@intFromFloat(x0), @intFromFloat(y0), @intFromFloat(x1), @intFromFloat(y1));
    }
};

/// A rounded box as centre, half extents and corner radius.
const Box = struct {
    cx: f32,
    cy: f32,
    hx: f32,
    hy: f32,
    r: f32,

    fn init(rect: RectF, radius: f32) Box {
        const hx = rect.w * 0.5;
        const hy = rect.h * 0.5;
        // Negative extents (an inset past the middle) give an invalid box; keep clamp's bounds ordered.
        const r_max = @max(0, @min(hx, hy));
        return .{ .cx = rect.x + hx, .cy = rect.y + hy, .hx = hx, .hy = hy, .r = std.math.clamp(radius, 0, r_max) };
    }

    fn valid(b: Box) bool {
        return b.hx > 0 and b.hy > 0;
    }
};

const lanes = ops.lanes;
const F = @Vector(lanes, f32);

fn coverageScalar(b: Box, px: f32, py: f32) f32 {
    const qx = @abs(px - b.cx) - (b.hx - b.r);
    const qy = @abs(py - b.cy) - (b.hy - b.r);
    const mx = @max(qx, 0);
    const my = @max(qy, 0);
    const d = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), 0) - b.r;
    return @min(@max(0.5 - d, 0), 1);
}

fn coverageVector(b: Box, px: F, py: f32) F {
    const zero: F = @splat(0);
    const qx = @abs(px - @as(F, @splat(b.cx))) - @as(F, @splat(b.hx - b.r));
    const qy: F = @splat(@abs(py - b.cy) - (b.hy - b.r));
    const mx = @max(qx, zero);
    const my = @max(qy, zero);
    const d = @sqrt(mx * mx + my * my) + @min(@max(qx, qy), zero) - @as(F, @splat(b.r));
    return @min(@max(@as(F, @splat(0.5)) - d, zero), @as(F, @splat(1)));
}

const iota: @Vector(lanes, i32) = .{ 0, 1, 2, 3, 4, 5, 6, 7 };

inline fn toByte(c: f32) u8 {
    return @intFromFloat(c * 255 + 0.5);
}

/// Coverage of `x0 .. x0 + out.len` on row `y` by `outer` minus `inner` (null: no hole).
fn coverageRow(comptime impl: Impl, out: []u8, x0: i32, y: i32, outer: Box, inner: ?Box) void {
    const py = @as(f32, @floatFromInt(y)) + 0.5;
    var i: usize = 0;
    if (impl == .simd) {
        while (i + lanes <= out.len) : (i += lanes) {
            const xi = @as(@Vector(lanes, i32), @splat(x0 + @as(i32, @intCast(i)))) + iota;
            const px = @as(F, @floatFromInt(xi)) + @as(F, @splat(0.5));
            var c = coverageVector(outer, px, py);
            if (inner) |b| c = @max(c - coverageVector(b, px, py), @as(F, @splat(0)));
            const bytes: @Vector(lanes, u8) = @intFromFloat(c * @as(F, @splat(255)) + @as(F, @splat(0.5)));
            out[i..][0..lanes].* = bytes;
        }
    }
    while (i < out.len) : (i += 1) {
        const px = @as(f32, @floatFromInt(x0 + @as(i32, @intCast(i)))) + 0.5;
        var c = coverageScalar(outer, px, py);
        if (inner) |b| c = @max(c - coverageScalar(b, px, py), 0);
        out[i] = toByte(c);
    }
}

fn shapeFill(comptime impl: Impl, dst: Surface, outer: Box, inner: ?Box, area: Rect, clip: Rect, c: Pixel) void {
    const r = area.intersect(clip).intersect(dst.bounds());
    if (r.isEmpty()) return;
    var buf: [256]u8 = undefined;
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        var x = r.x;
        while (x < r.right()) {
            const n: usize = @intCast(@min(@as(i64, buf.len), r.right() - x));
            coverageRow(impl, buf[0..n], x, y, outer, inner);
            const row = dst.row(@intCast(y))[@intCast(x)..][0..n];
            ops.maskRow(impl, row, buf[0..n], c);
            x += @intCast(n);
        }
    }
}

/// A filled rounded rectangle. Non-finite geometry draws nothing; the radius is clamped to
/// half the shorter side.
pub fn roundedRect(comptime impl: Impl, dst: Surface, rect: RectF, radius: f32, clip: Rect, c: Pixel) void {
    if (!rect.finite() or !std.math.isFinite(radius)) return;
    const b = Box.init(rect, radius);
    if (!b.valid()) return;
    shapeFill(impl, dst, b, null, rect.pixelBounds(), clip, c);
}

/// A rounded border `width` wide, inside `rect`. The inner corner radius is `radius - width`.
pub fn roundedBorder(comptime impl: Impl, dst: Surface, rect: RectF, radius: f32, width: f32, clip: Rect, c: Pixel) void {
    if (!rect.finite() or !std.math.isFinite(radius) or !std.math.isFinite(width) or width <= 0) return;
    const outer = Box.init(rect, radius);
    if (!outer.valid()) return;
    const in_rect = RectF{ .x = rect.x + width, .y = rect.y + width, .w = rect.w - 2 * width, .h = rect.h - 2 * width };
    const inner = Box.init(in_rect, radius - width);
    shapeFill(impl, dst, outer, if (inner.valid()) inner else null, rect.pixelBounds(), clip, c);
}

// ---- shadows --------------------------------------------------------------------------

pub const ShadowKey = struct {
    w: u16,
    h: u16,
    radius: u16,
    sigma: u16,

    fn eql(a: ShadowKey, b: ShadowKey) bool {
        return a.w == b.w and a.h == b.h and a.radius == b.radius and a.sigma == b.sigma;
    }

    /// Blur reach on each side: 3σ.
    pub fn pad(k: ShadowKey) u32 {
        return 3 * @as(u32, k.sigma);
    }
};

/// Gaussian weights for offsets -3σ ..= 3σ in 16.16 fixed point, summing to exactly 65536.
pub fn gaussKernel(sigma: u16, out: []u32) []u32 {
    const p: usize = 3 * @as(usize, sigma);
    const n = 2 * p + 1;
    if (n > out.len) return out[0..0];
    if (sigma == 0) {
        out[0] = 65536;
        return out[0..1];
    }
    const s: f64 = @floatFromInt(sigma);
    var total: f64 = 0;
    for (0..n) |i| {
        const d: f64 = @as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(p));
        total += @exp(-(d * d) / (2 * s * s));
    }
    var sum: u32 = 0;
    for (0..n) |i| {
        if (i == p) continue;
        const d: f64 = @as(f64, @floatFromInt(i)) - @as(f64, @floatFromInt(p));
        out[i] = @intFromFloat(@round(@exp(-(d * d) / (2 * s * s)) / total * 65536));
        sum += out[i];
    }
    // The centre takes the rounding residue, so the weights sum to exactly 1.0.
    out[p] = 65536 - sum;
    return out[0..n];
}

/// Blur `src` (`w`×`h`, A8) into `dst` along rows then columns with `kernel`.
fn blur(comptime impl: Impl, allocator: std.mem.Allocator, data: []u8, w: u32, h: u32, kernel: []const u32) !void {
    const p = kernel.len / 2;
    const tmp = try allocator.alloc(u8, data.len);
    defer allocator.free(tmp);
    const padded = try allocator.alloc(u8, w + 2 * p);
    defer allocator.free(padded);
    const acc = try allocator.alloc(u32, w);
    defer allocator.free(acc);
    @memset(padded, 0);

    // Rows: data -> tmp.
    var y: usize = 0;
    while (y < h) : (y += 1) {
        @memcpy(padded[p..][0..w], data[y * w ..][0..w]);
        const out = tmp[y * w ..][0..w];
        var x: usize = 0;
        if (impl == .simd) {
            while (x + lanes <= w) : (x += lanes) {
                var a: V = @splat(0);
                for (kernel, 0..) |k, t| {
                    const px: @Vector(lanes, u8) = padded[x + t ..][0..lanes].*;
                    a += @as(V, @splat(k)) * @as(V, px);
                }
                out[x..][0..lanes].* = @as(@Vector(lanes, u8), @intCast((a + @as(V, @splat(32768))) >> @splat(16)));
            }
        }
        while (x < w) : (x += 1) {
            var a: u32 = 0;
            for (kernel, 0..) |k, t| a += k * padded[x + t];
            out[x] = @intCast((a + 32768) >> 16);
        }
    }

    // Columns: tmp -> data, accumulating whole rows so the vector path runs along x.
    y = 0;
    while (y < h) : (y += 1) {
        @memset(acc, 0);
        for (kernel, 0..) |k, t| {
            const sy = @as(i64, @intCast(y + t)) - @as(i64, @intCast(p));
            if (sy < 0 or sy >= h) continue;
            const src = tmp[@as(usize, @intCast(sy)) * w ..][0..w];
            var x: usize = 0;
            if (impl == .simd) {
                while (x + lanes <= w) : (x += lanes) {
                    const px: @Vector(lanes, u8) = src[x..][0..lanes].*;
                    const a: V = acc[x..][0..lanes].*;
                    acc[x..][0..lanes].* = a + @as(V, @splat(k)) * @as(V, px);
                }
            }
            while (x < w) : (x += 1) acc[x] += k * src[x];
        }
        const out = data[y * w ..][0..w];
        for (out, acc) |*o, a| o.* = @intCast((a + 32768) >> 16);
    }
}

const V = @Vector(lanes, u32);

/// The blurred coverage of a `w`×`h` rounded box, padded by 3σ on each side.
///
/// Between the corners all rows, or columns, are the same: a smaller box is blurred, and its
/// middle repeated. This gives the same bytes as blurring all of it.
pub fn shadowMask(comptime impl: Impl, allocator: std.mem.Allocator, key: ShadowKey) !Mask {
    if (key.w == 0 or key.h == 0 or key.sigma > max_sigma) return error.InvalidSize;
    const full_w = @as(u32, key.w) + 2 * key.pad();
    const full_h = @as(u32, key.h) + 2 * key.pad();
    if (full_w > Surface.max_dim or full_h > Surface.max_dim) return error.InvalidSize;
    // A corner reaches as far as its radius, and the blur of it 3σ more.
    const corner = @min(key.radius, (@min(key.w, key.h) + 1) / 2) + key.pad() + 1;
    var small = key;
    small.w = @intCast(@min(key.w, 2 * corner + 1));
    small.h = @intCast(@min(key.h, 2 * corner + 1));
    const m = try blurredBox(impl, allocator, small);
    if (small.eql(key)) return m;
    defer allocator.free(m.data);
    const data = try allocator.alloc(u8, @as(usize, full_w) * full_h);
    const half_w = m.width / 2;
    const half_h = m.height / 2;
    var y: u32 = 0;
    while (y < full_h) : (y += 1) {
        const from = m.row(if (y <= half_h) y else if (full_h - y <= half_h) m.height - (full_h - y) else half_h);
        const to = data[@as(usize, y) * full_w ..][0..full_w];
        @memcpy(to[0..half_w], from[0..half_w]);
        @memset(to[half_w .. full_w - half_w], from[half_w]);
        @memcpy(to[full_w - half_w ..], from[m.width - half_w ..]);
    }
    return .{ .data = data, .width = full_w, .height = full_h, .stride = full_w };
}

fn blurredBox(comptime impl: Impl, allocator: std.mem.Allocator, key: ShadowKey) !Mask {
    const p = key.pad();
    const w = @as(u32, key.w) + 2 * p;
    const h = @as(u32, key.h) + 2 * p;
    const data = try allocator.alloc(u8, @as(usize, w) * h);
    errdefer allocator.free(data);
    const fp: f32 = @floatFromInt(p);
    const box = Box.init(.{ .x = fp, .y = fp, .w = @floatFromInt(key.w), .h = @floatFromInt(key.h) }, @floatFromInt(key.radius));
    var y: u32 = 0;
    while (y < h) : (y += 1) coverageRow(impl, data[@as(usize, y) * w ..][0..w], 0, @intCast(y), box, null);
    if (key.sigma > 0) {
        var kbuf: [6 * max_sigma + 1]u32 = undefined;
        try blur(impl, allocator, data, w, h, gaussKernel(key.sigma, &kbuf));
    }
    return .{ .data = data, .width = w, .height = h, .stride = w };
}

pub const max_sigma = 64;

/// Shadow masks by size, radius and sigma; least recently used out first, when there are
/// `capacity` or more than `max_bytes` of them. The newest is always kept.
pub const ShadowCache = struct {
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    tick: u64 = 0,
    /// Masks rendered: a miss count, for tests.
    rendered: u64 = 0,

    pub const capacity = 16;
    pub const max_bytes = 256 << 20;

    const Entry = struct { key: ShadowKey, mask: Mask, used: u64 };

    pub fn get(self: *ShadowCache, allocator: std.mem.Allocator, key: ShadowKey) !Mask {
        self.tick += 1;
        for (self.entries[0..self.len]) |*e| {
            if (e.key.eql(key)) {
                e.used = self.tick;
                return e.mask;
            }
        }
        const m = try shadowMask(.simd, allocator, key);
        self.rendered += 1;
        var bytes = m.data.len;
        for (self.entries[0..self.len]) |e| bytes += e.mask.data.len;
        while (self.len == capacity or (self.len > 0 and bytes > max_bytes)) {
            var lru: usize = 0;
            for (self.entries[0..self.len], 0..) |e, i| {
                if (e.used < self.entries[lru].used) lru = i;
            }
            bytes -= self.entries[lru].mask.data.len;
            allocator.free(self.entries[lru].mask.data);
            self.len -= 1;
            self.entries[lru] = self.entries[self.len];
        }
        self.entries[self.len] = .{ .key = key, .mask = m, .used = self.tick };
        self.len += 1;
        return m;
    }

    pub fn deinit(self: *ShadowCache, allocator: std.mem.Allocator) void {
        for (self.entries[0..self.len]) |e| allocator.free(e.mask.data);
        self.* = .{};
    }
};

/// A box shadow under `rect`: colour `c` through the cached blurred mask, offset by
/// (`dx`, `dy`).
pub fn boxShadow(comptime impl: Impl, dst: Surface, cache: *ShadowCache, allocator: std.mem.Allocator, rect: Rect, radius: u16, sigma: u16, dx: i32, dy: i32, clip: Rect, c: Pixel) !void {
    if (rect.isEmpty() or rect.w > std.math.maxInt(u16) or rect.h > std.math.maxInt(u16)) return;
    const key = ShadowKey{ .w = @intCast(rect.w), .h = @intCast(rect.h), .radius = radius, .sigma = sigma };
    const m = try cache.get(allocator, key);
    const p: i64 = key.pad();
    const x = std.math.clamp(@as(i64, rect.x) - p + dx, std.math.minInt(i32), std.math.maxInt(i32));
    const y = std.math.clamp(@as(i64, rect.y) - p + dy, std.math.minInt(i32), std.math.maxInt(i32));
    ops.maskBlend(impl, dst, @intCast(x), @intCast(y), m, clip, c);
}

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;
const big = Rect.init(-1000, -1000, 4000, 4000);
const white = color.rgb(0xffffff);

fn coverageOf(s: Surface, x: u32, y: u32) u8 {
    return color.red(s.get(x, y));
}

test "radius 0 on whole pixels is crisp: equal to a fill" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var a = try Surface.init(testing.allocator, 24, 10);
        defer a.deinit(testing.allocator);
        var b = try Surface.init(testing.allocator, 24, 10);
        defer b.deinit(testing.allocator);
        roundedRect(impl, a, .{ .x = 2, .y = 1, .w = 19, .h = 7 }, 0, big, white);
        ops.fill(impl, b, Rect.init(2, 1, 19, 7), big, white, .src);
        try testing.expect(a.eql(b));
    }
}

test "a half-pixel edge gives half coverage" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 12, 3);
        defer s.deinit(testing.allocator);
        roundedRect(impl, s, .{ .x = 0.5, .y = 0, .w = 10, .h = 3 }, 0, big, white);
        try testing.expectEqual(@as(u8, 128), coverageOf(s, 0, 1));
        try testing.expectEqual(@as(u8, 255), coverageOf(s, 1, 1));
        try testing.expectEqual(@as(u8, 128), coverageOf(s, 10, 1));
        try testing.expectEqual(@as(u8, 0), coverageOf(s, 11, 1));
    }
}

test "rounded corners: outside the arc clear, inside full, on it partial; symmetric" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 20, 20);
        defer s.deinit(testing.allocator);
        roundedRect(impl, s, .{ .x = 0, .y = 0, .w = 20, .h = 20 }, 8, big, white);
        try testing.expectEqual(@as(u8, 0), coverageOf(s, 0, 0));
        try testing.expectEqual(@as(u8, 255), coverageOf(s, 10, 10));
        try testing.expectEqual(@as(u8, 255), coverageOf(s, 10, 0));
        const mid = coverageOf(s, 2, 2);
        try testing.expect(mid > 0 and mid < 255);
        var y: u32 = 0;
        while (y < 20) : (y += 1) {
            var x: u32 = 0;
            while (x < 20) : (x += 1) {
                try testing.expectEqual(s.get(x, y), s.get(19 - x, y));
                try testing.expectEqual(s.get(x, y), s.get(x, 19 - y));
                try testing.expectEqual(s.get(x, y), s.get(y, x));
            }
        }
    }
}

test "border: a 1-px ring on whole pixels, hole untouched" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 12, 8);
        defer s.deinit(testing.allocator);
        roundedBorder(impl, s, .{ .x = 1, .y = 1, .w = 10, .h = 6 }, 0, 1, big, white);
        var y: u32 = 0;
        while (y < 8) : (y += 1) {
            var x: u32 = 0;
            while (x < 12) : (x += 1) {
                const in_outer = x >= 1 and x <= 10 and y >= 1 and y <= 6;
                const in_inner = x >= 2 and x <= 9 and y >= 2 and y <= 5;
                const want: Pixel = if (in_outer and !in_inner) white else 0;
                try testing.expectEqual(want, s.get(x, y));
            }
        }
    }
}

test "non-finite geometry draws nothing; radius clamps to half the short side" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 8, 8);
        defer s.deinit(testing.allocator);
        const inf = std.math.inf(f32);
        roundedRect(impl, s, .{ .x = 0, .y = 0, .w = inf, .h = 4 }, 0, big, white);
        roundedRect(impl, s, .{ .x = std.math.nan(f32), .y = 0, .w = 4, .h = 4 }, 0, big, white);
        roundedRect(impl, s, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, inf, big, white);
        roundedBorder(impl, s, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, 0, -1, big, white);
        for (s.pixels) |p| try testing.expectEqual(@as(Pixel, 0), p);
        var t = try Surface.init(testing.allocator, 8, 8);
        defer t.deinit(testing.allocator);
        roundedRect(impl, s, .{ .x = 0, .y = 0, .w = 8, .h = 8 }, 1000, big, white);
        roundedRect(impl, t, .{ .x = 0, .y = 0, .w = 8, .h = 8 }, 4, big, white);
        try testing.expect(s.eql(t));
    }
}

test "negative sizes and borders wider than half the rectangle are safe" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        var s = try Surface.init(testing.allocator, 8, 8);
        defer s.deinit(testing.allocator);
        roundedRect(impl, s, .{ .x = 4, .y = 4, .w = -3, .h = 2 }, 2, big, white);
        roundedBorder(impl, s, .{ .x = 4, .y = 4, .w = -3, .h = -2 }, 2, 1, big, white);
        for (s.pixels) |p| try testing.expectEqual(@as(Pixel, 0), p);
        // A border wider than half the rectangle fills it.
        roundedBorder(impl, s, .{ .x = 0, .y = 0, .w = 6, .h = 4 }, 3, 5, big, white);
        try testing.expectEqual(white, s.get(2, 2));
    }
}

test "gaussian kernel: sums to 65536, symmetric, peaked at the centre" {
    var buf: [64]u32 = undefined;
    for ([_]u16{ 1, 2, 3, 7, 10 }) |sigma| {
        const k = gaussKernel(sigma, &buf);
        try testing.expectEqual(@as(usize, 6 * @as(usize, sigma) + 1), k.len);
        var sum: u64 = 0;
        for (k) |w| sum += w;
        try testing.expectEqual(@as(u64, 65536), sum);
        for (0..k.len) |i| try testing.expectEqual(k[i], k[k.len - 1 - i]);
        for (0..k.len / 2) |i| try testing.expect(k[i] <= k[i + 1]);
    }
    try testing.expectEqual(@as(usize, 0), gaussKernel(11, &buf).len);
}

test "shadow mask: sigma 0 is the shape; blur keeps it symmetric, soft and centred" {
    inline for (.{ Impl.scalar, Impl.simd }) |impl| {
        const sharp = try shadowMask(impl, testing.allocator, .{ .w = 10, .h = 6, .radius = 0, .sigma = 0 });
        defer testing.allocator.free(sharp.data);
        try testing.expectEqual(@as(u32, 10), sharp.width);
        for (sharp.data) |c| try testing.expectEqual(@as(u8, 255), c);

        const m = try shadowMask(impl, testing.allocator, .{ .w = 20, .h = 12, .radius = 4, .sigma = 3 });
        defer testing.allocator.free(m.data);
        try testing.expectEqual(@as(u32, 20 + 18), m.width);
        try testing.expectEqual(@as(u32, 12 + 18), m.height);
        try testing.expectEqual(@as(u8, 0), m.row(0)[0]);
        try testing.expect(m.row(m.height / 2)[m.width / 2] > 240);
        const edge = m.row(m.height / 2)[9];
        try testing.expect(edge > 64 and edge < 192);
        var y: u32 = 0;
        while (y < m.height) : (y += 1) {
            var x: u32 = 0;
            while (x < m.width) : (x += 1) {
                try testing.expectEqual(m.row(y)[x], m.row(y)[m.width - 1 - x]);
                try testing.expectEqual(m.row(y)[x], m.row(m.height - 1 - y)[x]);
            }
        }
    }
}

test "shadow cache: hits reuse the mask, the least recently used is evicted first" {
    var cache: ShadowCache = .{};
    defer cache.deinit(testing.allocator);
    const a = try cache.get(testing.allocator, .{ .w = 4, .h = 4, .radius = 0, .sigma = 1 });
    const a2 = try cache.get(testing.allocator, .{ .w = 4, .h = 4, .radius = 0, .sigma = 1 });
    try testing.expectEqual(a.data.ptr, a2.data.ptr);
    try testing.expectEqual(@as(u64, 1), cache.rendered);
    var i: u16 = 0;
    while (i < ShadowCache.capacity - 1) : (i += 1) {
        _ = try cache.get(testing.allocator, .{ .w = 5 + i, .h = 4, .radius = 0, .sigma = 1 });
    }
    try testing.expectEqual(@as(u64, ShadowCache.capacity), cache.rendered);
    // Touch the first; the next insert must evict w = 5, not w = 4.
    _ = try cache.get(testing.allocator, .{ .w = 4, .h = 4, .radius = 0, .sigma = 1 });
    _ = try cache.get(testing.allocator, .{ .w = 100, .h = 4, .radius = 0, .sigma = 1 });
    try testing.expectEqual(@as(u64, ShadowCache.capacity + 1), cache.rendered);
    _ = try cache.get(testing.allocator, .{ .w = 4, .h = 4, .radius = 0, .sigma = 1 });
    try testing.expectEqual(@as(u64, ShadowCache.capacity + 1), cache.rendered);
    _ = try cache.get(testing.allocator, .{ .w = 5, .h = 4, .radius = 0, .sigma = 1 });
    try testing.expectEqual(@as(u64, ShadowCache.capacity + 2), cache.rendered);
}

test "box shadow lands around the rectangle with its offset" {
    var s = try Surface.init(testing.allocator, 40, 40);
    defer s.deinit(testing.allocator);
    var cache: ShadowCache = .{};
    defer cache.deinit(testing.allocator);
    try boxShadow(.simd, s, &cache, testing.allocator, Rect.init(10, 10, 10, 10), 2, 2, 3, 4, big, color.rgb(0xffffff));
    // Centre of a 10x10 box blurred with sigma 2: erf(5 / (2 sqrt 2))^2 = 0.975 -> 248.
    try testing.expectEqual(@as(u8, 248), coverageOf(s, 18, 19));
    try testing.expectEqual(@as(u8, 0), coverageOf(s, 2, 2));
    try testing.expect(coverageOf(s, 13, 14) > coverageOf(s, 6, 14));
}

test "a shadow has the same bytes as one that is blurred whole" {
    var prng = std.Random.DefaultPrng.init(0x5ad0);
    const r = prng.random();
    for (0..400) |i| {
        const sigma = r.uintLessThan(u16, 9);
        const key = ShadowKey{ .w = r.intRangeAtMost(u16, 1, 150), .h = r.intRangeAtMost(u16, 1, 150), .radius = if (i % 8 == 0) 999 else r.uintLessThan(u16, 30), .sigma = sigma };
        const got = try shadowMask(.simd, testing.allocator, key);
        defer testing.allocator.free(got.data);
        const want = try blurredBox(.simd, testing.allocator, key);
        defer testing.allocator.free(want.data);
        try testing.expectEqual([2]u32{ want.width, want.height }, [2]u32{ got.width, got.height });
        try testing.expectEqualSlices(u8, want.data, got.data);
    }
}

test "the shadow cache keeps a bounded number of bytes, and always the newest" {
    var cache: ShadowCache = .{};
    defer cache.deinit(testing.allocator);
    for (0..8) |i| {
        const m = try cache.get(testing.allocator, .{ .w = 10000, .h = @intCast(10000 + i), .radius = 4, .sigma = 0 });
        try testing.expectEqual(@as(u8, 255), m.row(5000)[5000]);
        var bytes: usize = 0;
        for (cache.entries[0..cache.len]) |e| bytes += e.mask.data.len;
        try testing.expect(bytes <= ShadowCache.max_bytes);
    }
    try testing.expectEqual(@as(usize, 2), cache.len);
    try testing.expectEqual(@as(u64, 8), cache.rendered);
    _ = try cache.get(testing.allocator, .{ .w = 10000, .h = 10006, .radius = 4, .sigma = 0 });
    try testing.expectEqual(@as(u64, 8), cache.rendered);
}
