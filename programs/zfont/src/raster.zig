//! Glyph rasterizer: exact signed-area coverage accumulation (the font-rs method) over the
//! outline's lines and flattened quadratic curves. Grayscale, unhinted, with a fractional x
//! offset for quarter-pixel positioning. A pixel's value is the area of it the outline covers,
//! so an edge on a pixel boundary is crisp and an edge through a pixel's middle gives 128.
//! For curves that holds up to the chords that stand for them: see `Cut`.

const std = @import("std");
const tt = @import("truetype.zig");
const Point = tt.Point;
const Outline = tt.Outline;

pub const Error = error{ OutOfMemory, TooLarge, BadScale };

/// Largest bitmap side, in pixels.
pub const max_size = 1024;

/// How far the chords that stand for a curve may be from it. Straight edges are exact in both.
pub const Cut = enum {
    /// Up to 0.144 pixel. A pixel of a curved edge can be 50 of 255 off, mostly too light.
    coarse,
    /// Up to 1/64 pixel: 4 of 255, where contours do not overlap.
    fine,
};

/// An A8 coverage bitmap. `left` and `top` place its corner relative to the pen: `left`
/// pixels right of the pen's whole-pixel x, `top` pixels below the baseline (negative: above).
pub const Bitmap = struct {
    data: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    left: i32 = 0,
    top: i32 = 0,

    pub fn deinit(self: *Bitmap, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
        self.* = .{};
    }

    pub fn at(self: Bitmap, x: u32, y: u32) u8 {
        return self.data[@as(usize, y) * self.width + x];
    }
};

/// Rasterize `outline` (font units, y up) at `scale` pixels per unit, shifted right by
/// `x_offset` pixels (0 ≤ x_offset < 1).
pub fn rasterize(allocator: std.mem.Allocator, outline: *const Outline, scale: f32, x_offset: f32) Error!Bitmap {
    return rasterizeCut(allocator, outline, scale, x_offset, .coarse);
}

pub fn rasterizeCut(allocator: std.mem.Allocator, outline: *const Outline, scale: f32, x_offset: f32, cut: Cut) Error!Bitmap {
    if (!std.math.isFinite(scale) or scale <= 0 or !(x_offset >= 0 and x_offset < 1)) return error.BadScale;
    const pts = outline.pointSlice();
    if (pts.len == 0) return .{};

    // Device space: x scaled and offset, y scaled and flipped (y down).
    var min_x: f32 = std.math.inf(f32);
    var min_y: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    var max_y: f32 = -std.math.inf(f32);
    for (pts) |p| {
        const x = p.x * scale + x_offset;
        const y = -p.y * scale;
        min_x = @min(min_x, x);
        max_x = @max(max_x, x);
        min_y = @min(min_y, y);
        max_y = @max(max_y, y);
    }
    // Placement offsets must fit the atlas's i16 `left` and `top`.
    const lim: f32 = 1 << 14;
    if (!(max_x - min_x < max_size and max_y - min_y < max_size and @abs(min_x) < lim and @abs(min_y) < lim)) return error.TooLarge;
    const left = @floor(min_x);
    const top = @floor(min_y);
    const w: usize = @max(1, @as(usize, @intFromFloat(@ceil(max_x) - left)));
    const h: usize = @max(1, @as(usize, @intFromFloat(@ceil(max_y) - top)));
    if (w > max_size or h > max_size) return error.TooLarge;

    const stride = w + 2;
    const acc = try allocator.alloc(f32, stride * h);
    defer allocator.free(acc);
    @memset(acc, 0);
    var a = Accumulator{ .acc = acc, .stride = stride, .w = @floatFromInt(w), .h = @floatFromInt(h), .cut = cut };

    const xf = struct {
        fn dev(p: Point, s: f32, xo: f32, l: f32, t: f32) Pt {
            return .{ .x = p.x * s + xo - l, .y = -p.y * s - t };
        }
    };
    var start: usize = 0;
    for (outline.contourEnds()) |end_idx| {
        const end = @as(usize, end_idx) + 1;
        if (end <= start or end > pts.len) break;
        const c = pts[start..end];
        start = end;
        if (c.len < 2) continue;
        // Start at an on-curve point, or at the midpoint of the first two off-curve points.
        var first: usize = 0;
        while (first < c.len and !c[first].on) first += 1;
        const p0 = if (first < c.len) xf.dev(c[first], scale, x_offset, left, top) else mid(xf.dev(c[0], scale, x_offset, left, top), xf.dev(c[1], scale, x_offset, left, top));
        const begin = if (first < c.len) first else 0;
        var cur = p0;
        var ctrl: ?Pt = null;
        var k: usize = 1;
        while (k <= c.len) : (k += 1) {
            const q = c[(begin + k) % c.len];
            const qp = xf.dev(q, scale, x_offset, left, top);
            if (q.on) {
                if (ctrl) |cp| a.quad(cur, cp, qp) else a.line(cur, qp);
                cur = qp;
                ctrl = null;
            } else if (ctrl) |cp| {
                const m = mid(cp, qp);
                a.quad(cur, cp, m);
                cur = m;
                ctrl = qp;
            } else {
                ctrl = qp;
            }
        }
        // Close the contour back to its starting point.
        if (ctrl) |cp| a.quad(cur, cp, p0) else a.line(cur, p0);
    }

    const data = try allocator.alloc(u8, w * h);
    for (0..h) |y| {
        var sum: f32 = 0;
        for (0..w) |x| {
            sum += acc[y * stride + x];
            data[y * w + x] = @intFromFloat(@min(1, @abs(sum)) * 255 + 0.5);
        }
    }
    return .{ .data = data, .width = @intCast(w), .height = @intCast(h), .left = @intFromFloat(left), .top = @intFromFloat(top) };
}

const Pt = struct { x: f32, y: f32 };

fn mid(a: Pt, b: Pt) Pt {
    return .{ .x = (a.x + b.x) * 0.5, .y = (a.y + b.y) * 0.5 };
}

const Accumulator = struct {
    acc: []f32,
    stride: usize,
    w: f32,
    h: f32,
    cut: Cut,

    fn clamp(a: *const Accumulator, p: Pt) Pt {
        // Curve points are convex combinations of in-bounds points; rounding may stray by an ulp.
        return .{ .x = std.math.clamp(p.x, 0, a.w), .y = std.math.clamp(p.y, 0, a.h) };
    }

    fn quad(a: *Accumulator, p0: Pt, c: Pt, p1: Pt) void {
        const dx = p0.x - 2 * c.x + p1.x;
        const dy = p0.y - 2 * c.y + p1.y;
        const dd = dx * dx + dy * dy;
        // n chords are at most sqrt(dd) / (4 n^2) from the curve.
        const flat: f32, const k: f32, const most: usize = switch (a.cut) {
            .coarse => .{ 0.333, 3, 64 },
            .fine => .{ 1.0 / 256.0, 256, 256 },
        };
        if (dd < flat) {
            a.line(p0, p1);
            return;
        }
        const n: usize = @min(most, 1 + @as(usize, @intFromFloat(@floor(@sqrt(@sqrt(k * dd))))));
        var prev = p0;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const u = 1 - t;
            const p = Pt{ .x = u * u * p0.x + 2 * u * t * c.x + t * t * p1.x, .y = u * u * p0.y + 2 * u * t * c.y + t * t * p1.y };
            a.line(prev, p);
            prev = p;
        }
    }

    /// Add the signed area the segment contributes to each pixel it crosses.
    fn line(a: *Accumulator, q0: Pt, q1: Pt) void {
        const p0 = a.clamp(q0);
        const p1 = a.clamp(q1);
        if (p0.y == p1.y) return;
        const dir: f32 = if (p0.y < p1.y) 1 else -1;
        const s0 = if (p0.y < p1.y) p0 else p1;
        const s1 = if (p0.y < p1.y) p1 else p0;
        const dxdy = (s1.x - s0.x) / (s1.y - s0.y);
        if (!std.math.isFinite(dxdy)) return;
        var x = s0.x;
        const y_end: usize = @intFromFloat(@min(a.h, @ceil(s1.y)));
        var y: usize = @intFromFloat(@floor(s0.y));
        while (y < y_end) : (y += 1) {
            const row = y * a.stride;
            const fy: f32 = @floatFromInt(y);
            const dy = @min(fy + 1, s1.y) - @max(fy, s0.y);
            // Stepping x row by row can drift past the bitmap by rounding; the true line cannot.
            const xnext = std.math.clamp(x + dxdy * dy, 0, a.w);
            const d = dy * dir;
            const x0 = @min(x, xnext);
            const x1 = @max(x, xnext);
            const x0floor = @floor(x0);
            const x0i: usize = @intFromFloat(x0floor);
            const x1ceil = @ceil(x1);
            const x1i: usize = @intFromFloat(x1ceil);
            if (x1i <= x0i + 1) {
                const xmf = 0.5 * (x + xnext) - x0floor;
                a.acc[row + x0i] += d - d * xmf;
                a.acc[row + x0i + 1] += d * xmf;
            } else {
                const s = 1 / (x1 - x0);
                const x0f = x0 - x0floor;
                const a0 = 0.5 * s * (1 - x0f) * (1 - x0f);
                const x1f = x1 - x1ceil + 1;
                const am = 0.5 * s * x1f * x1f;
                a.acc[row + x0i] += d * a0;
                if (x1i == x0i + 2) {
                    a.acc[row + x0i + 1] += d * (1 - a0 - am);
                } else {
                    const a1 = s * (1.5 - x0f);
                    a.acc[row + x0i + 1] += d * (a1 - a0);
                    var xi = x0i + 2;
                    while (xi + 1 < x1i) : (xi += 1) a.acc[row + xi] += d * s;
                    const a2 = a1 + @as(f32, @floatFromInt(x1i - x0i - 3)) * s;
                    a.acc[row + x1i - 1] += d * (1 - a2 - am);
                }
                a.acc[row + x1i] += d * am;
            }
            x = xnext;
        }
    }
};

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;

/// An outline from contours given in device pixels (y down), as font units at scale 1.
fn shape(o: *Outline, contours: []const []const [3]f32) void {
    o.clear();
    for (contours) |c| {
        for (c) |p| {
            o.points[o.np] = .{ .x = p[0], .y = -p[1], .on = p[2] != 0 };
            o.np += 1;
        }
        o.ends[o.nc] = @intCast(o.np - 1);
        o.nc += 1;
    }
}

fn expectGrid(b: Bitmap, rows: []const []const u8) !void {
    try testing.expectEqual(@as(u32, @intCast(rows.len)), b.height);
    for (rows, 0..) |row, y| {
        try testing.expectEqual(@as(u32, @intCast(row.len)), b.width);
        for (row, 0..) |v, x| {
            if (b.at(@intCast(x), @intCast(y)) != v) {
                std.debug.print("({d},{d}) = {d}, want {d}\n", .{ x, y, b.at(@intCast(x), @intCast(y)), v });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "a square on whole pixels is crisp and placed by its corner" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    shape(&o, &.{&.{ .{ 1, 1, 1 }, .{ 3, 1, 1 }, .{ 3, 3, 1 }, .{ 1, 3, 1 } }});
    var b = try rasterize(testing.allocator, &o, 1, 0);
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 1), b.left);
    try testing.expectEqual(@as(i32, 1), b.top);
    try expectGrid(b, &.{ &.{ 255, 255 }, &.{ 255, 255 } });
}

test "an edge through the middle of a pixel covers half of it" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    shape(&o, &.{&.{ .{ 1.5, 0, 1 }, .{ 3, 0, 1 }, .{ 3, 1, 1 }, .{ 1.5, 1, 1 } }});
    var b = try rasterize(testing.allocator, &o, 1, 0);
    defer b.deinit(testing.allocator);
    try expectGrid(b, &.{&.{ 128, 255 }});
}

test "a diagonal edge: exact triangle areas" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    shape(&o, &.{&.{ .{ 0, 0, 1 }, .{ 2, 0, 1 }, .{ 0, 2, 1 } }});
    var b = try rasterize(testing.allocator, &o, 1, 0);
    defer b.deinit(testing.allocator);
    try expectGrid(b, &.{ &.{ 255, 128 }, &.{ 128, 0 } });
}

test "winding: overlapping contours saturate, a reversed inner contour cuts a hole" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    shape(&o, &.{
        &.{ .{ 0, 0, 1 }, .{ 2, 0, 1 }, .{ 2, 1, 1 }, .{ 0, 1, 1 } },
        &.{ .{ 1, 0, 1 }, .{ 3, 0, 1 }, .{ 3, 1, 1 }, .{ 1, 1, 1 } },
    });
    var b = try rasterize(testing.allocator, &o, 1, 0);
    defer b.deinit(testing.allocator);
    try expectGrid(b, &.{&.{ 255, 255, 255 }});
    shape(&o, &.{
        &.{ .{ 0, 0, 1 }, .{ 4, 0, 1 }, .{ 4, 4, 1 }, .{ 0, 4, 1 } },
        &.{ .{ 1, 1, 1 }, .{ 1, 3, 1 }, .{ 3, 3, 1 }, .{ 3, 1, 1 } },
    });
    var h = try rasterize(testing.allocator, &o, 1, 0);
    defer h.deinit(testing.allocator);
    try expectGrid(h, &.{ &.{ 255, 255, 255, 255 }, &.{ 255, 0, 0, 255 }, &.{ 255, 0, 0, 255 }, &.{ 255, 255, 255, 255 } });
}

test "quadratic curves: an all-off-curve circle has the area of a circle" {
    // Eight off-curve points on a regular octagon around (20, 20): TrueType implies the
    // on-curve midpoints, giving a close approximation of a circle of radius r.
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    const R: f32 = 16;
    var pts: [8][3]f32 = undefined;
    for (&pts, 0..) |*p, i| {
        const a = @as(f32, @floatFromInt(i)) * std.math.pi / 4;
        // The octagon's vertices sit at R / cos(pi/8) so the curve's midpoints are at R.
        const rv = R / @cos(std.math.pi / 8.0);
        p.* = .{ 20 + rv * @cos(a), 20 + rv * @sin(a), 0 };
    }
    shape(&o, &.{&pts});
    var b = try rasterize(testing.allocator, &o, 1, 0);
    defer b.deinit(testing.allocator);
    var sum: f64 = 0;
    for (b.data) |v| sum += @as(f64, @floatFromInt(v)) / 255;
    // The quadratic octagon encloses slightly more than the circle: within 1%.
    try testing.expectApproxEqRel(std.math.pi * R * R, sum, 0.01);
    // Symmetric about the centre.
    for (0..b.height) |y| for (0..b.width) |x| {
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(b.at(@intCast(x), @intCast(y)))), @as(f32, @floatFromInt(b.at(@intCast(b.width - 1 - x), @intCast(y)))), 1);
    };
}

test "a quarter-pixel offset moves edges by a quarter of a pixel" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    shape(&o, &.{&.{ .{ 1, 0, 1 }, .{ 3, 0, 1 }, .{ 3, 1, 1 }, .{ 1, 1, 1 } }});
    var half = try rasterize(testing.allocator, &o, 1, 0.5);
    defer half.deinit(testing.allocator);
    try testing.expectEqual(@as(i32, 1), half.left);
    try expectGrid(half, &.{&.{ 128, 255, 128 }});
    var quarter = try rasterize(testing.allocator, &o, 1, 0.25);
    defer quarter.deinit(testing.allocator);
    try expectGrid(quarter, &.{&.{ 191, 255, 64 }});
}

test "scale, empty outlines, and outlines too large" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    shape(&o, &.{&.{ .{ 0, 0, 1 }, .{ 10, 0, 1 }, .{ 10, 10, 1 }, .{ 0, 10, 1 } }});
    var b = try rasterize(testing.allocator, &o, 0.5, 0);
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 5), b.width);
    try testing.expectError(error.TooLarge, rasterize(testing.allocator, &o, 200, 0));
    try testing.expectError(error.BadScale, rasterize(testing.allocator, &o, 0, 0));
    try testing.expectError(error.BadScale, rasterize(testing.allocator, &o, std.math.nan(f32), 0));
    try testing.expectError(error.BadScale, rasterize(testing.allocator, &o, 1, 1.5));
    // Small, but far from the origin: its placement would not fit the atlas's i16 offsets.
    shape(&o, &.{&.{ .{ 20000, 0, 1 }, .{ 20001, 0, 1 }, .{ 20001, 1, 1 } }});
    try testing.expectError(error.TooLarge, rasterize(testing.allocator, &o, 1, 0));
    shape(&o, &.{&.{ .{ 0, -20000, 1 }, .{ 1, -20000, 1 }, .{ 1, -20001, 1 } }});
    try testing.expectError(error.TooLarge, rasterize(testing.allocator, &o, 1, 0));
    o.clear();
    var e = try rasterize(testing.allocator, &o, 1, 0);
    defer e.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), e.width);
}

test "the fine cut: a circle within 4 of 255 of 64 samples a pixel each way" {
    var o = try Outline.init(testing.allocator);
    defer o.deinit(testing.allocator);
    const c: f32 = 12;
    const r: f32 = 9.3;
    var pts: [8][3]f32 = undefined;
    for (&pts, 0..) |*p, i| {
        const a = @as(f32, @floatFromInt(i)) * std.math.pi / 4;
        p.* = .{ c + r / @cos(std.math.pi / 8.0) * @cos(a), c + r / @cos(std.math.pi / 8.0) * @sin(a), 0 };
    }
    shape(&o, &.{&pts});
    var worst = [_]f32{ 0, 0 };
    for (&worst, [_]Cut{ .coarse, .fine }) |*w, cut| {
        var b = try rasterizeCut(testing.allocator, &o, 1, 0, cut);
        defer b.deinit(testing.allocator);
        for (0..b.height) |y| for (0..b.width) |x| {
            var in: f32 = 0;
            for (0..64) |j| for (0..64) |i| {
                const px = @as(f32, @floatFromInt(b.left)) + @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(i)) + 0.5) / 64 - c;
                const py = @as(f32, @floatFromInt(b.top)) + @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(j)) + 0.5) / 64 - c;
                in += @floatFromInt(@intFromBool(insideArcs(px, py, r)));
            };
            w.* = @max(w.*, @abs(in * 255 / 4096 - @as(f32, @floatFromInt(b.at(@intCast(x), @intCast(y))))));
        };
    }
    try testing.expect(worst[0] > 8);
    try testing.expect(worst[1] <= 4);
}

/// Whether a point is inside the eight parabolas between the middles of an octagon's sides. `v` is
/// along the axis of the nearest one, `u` across it.
fn insideArcs(x: f32, y: f32, r: f32) bool {
    const step: f32 = std.math.pi / 4.0;
    const corner = @round(std.math.atan2(y, x) / step) * step;
    const v = x * @cos(corner) + y * @sin(corner);
    const u = -x * @sin(corner) + y * @cos(corner);
    // Ends at 22.5 degrees and distance r, control point at r / cos 22.5 on the axis.
    const end_u = r * @sin(step / 2);
    const end_v = r * @cos(step / 2);
    const t = u / end_u; // -1 .. 1, linear along the curve
    const top = (r / @cos(step / 2) + end_v) / 2;
    return v <= top - (top - end_v) * t * t;
}
