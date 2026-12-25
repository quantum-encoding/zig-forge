//! Points, boxes and affine transforms in f64. Nothing here fails: results that are not finite
//! are caught where they are used.

const std = @import("std");

pub const Point = struct {
    x: f64,
    y: f64,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn mul(a: Point, k: f64) Point {
        return .{ .x = a.x * k, .y = a.y * k };
    }
    pub fn dot(a: Point, b: Point) f64 {
        return a.x * b.x + a.y * b.y;
    }
    pub fn cross(a: Point, b: Point) f64 {
        return a.x * b.y - a.y * b.x;
    }
    pub fn length(a: Point) f64 {
        return std.math.hypot(a.x, a.y);
    }
    pub fn lerp(a: Point, b: Point, t: f64) Point {
        return .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
    }
    pub fn eql(a: Point, b: Point) bool {
        return a.x == b.x and a.y == b.y;
    }
    pub fn finite(a: Point) bool {
        return std.math.isFinite(a.x) and std.math.isFinite(a.y);
    }
};

/// A rectangle by its edges. The empty box has its edges the wrong way round.
pub const Box = struct {
    x0: f64 = std.math.inf(f64),
    y0: f64 = std.math.inf(f64),
    x1: f64 = -std.math.inf(f64),
    y1: f64 = -std.math.inf(f64),

    pub fn xywh(x: f64, y: f64, w: f64, h: f64) Box {
        return .{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h };
    }
    pub fn width(b: Box) f64 {
        return b.x1 - b.x0;
    }
    pub fn height(b: Box) f64 {
        return b.y1 - b.y0;
    }
    /// Whether it holds at least one point; a line or a point is not empty.
    pub fn isEmpty(b: Box) bool {
        return !(b.x0 <= b.x1 and b.y0 <= b.y1);
    }
    /// Whether it has an area.
    pub fn solid(b: Box) bool {
        return b.x0 < b.x1 and b.y0 < b.y1 and std.math.isFinite(b.width()) and std.math.isFinite(b.height());
    }
    pub fn addPoint(b: *Box, p: Point) void {
        b.x0 = @min(b.x0, p.x);
        b.y0 = @min(b.y0, p.y);
        b.x1 = @max(b.x1, p.x);
        b.y1 = @max(b.y1, p.y);
    }
    pub fn join(a: Box, b: Box) Box {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
    pub fn intersect(a: Box, b: Box) Box {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
    pub fn grow(b: Box, d: f64) Box {
        return .{ .x0 = b.x0 - d, .y0 = b.y0 - d, .x1 = b.x1 + d, .y1 = b.y1 + d };
    }
    pub fn corners(b: Box) [4]Point {
        return .{ .{ .x = b.x0, .y = b.y0 }, .{ .x = b.x1, .y = b.y0 }, .{ .x = b.x1, .y = b.y1 }, .{ .x = b.x0, .y = b.y1 } };
    }
};

/// x' = a·x + c·y + e, y' = b·x + d·y + f.
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity: Matrix = .{};

    pub fn translate(x: f64, y: f64) Matrix {
        return .{ .e = x, .f = y };
    }
    pub fn scale(x: f64, y: f64) Matrix {
        return .{ .a = x, .d = y };
    }
    pub fn rotate(degrees: f64) Matrix {
        const r = degrees * (std.math.pi / 180.0);
        return .{ .a = @cos(r), .b = @sin(r), .c = -@sin(r), .d = @cos(r) };
    }
    /// The unit square onto the box.
    pub fn onto(b: Box) Matrix {
        return .{ .a = b.width(), .d = b.height(), .e = b.x0, .f = b.y0 };
    }
    /// `m` after `n`: a point goes through `n` first.
    pub fn mul(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.c * n.b,
            .b = m.b * n.a + m.d * n.b,
            .c = m.a * n.c + m.c * n.d,
            .d = m.b * n.c + m.d * n.d,
            .e = m.a * n.e + m.c * n.f + m.e,
            .f = m.b * n.e + m.d * n.f + m.f,
        };
    }
    pub fn apply(m: Matrix, p: Point) Point {
        return .{ .x = m.a * p.x + m.c * p.y + m.e, .y = m.b * p.x + m.d * p.y + m.f };
    }
    pub fn det(m: Matrix) f64 {
        return m.a * m.d - m.b * m.c;
    }
    pub fn finite(m: Matrix) bool {
        return std.math.isFinite(m.a + m.b) and std.math.isFinite(m.c + m.d) and std.math.isFinite(m.e + m.f);
    }
    pub fn invert(m: Matrix) ?Matrix {
        const k = m.det();
        if (!m.finite() or !std.math.isNormal(k)) return null;
        const r: Matrix = .{
            .a = m.d / k,
            .b = -m.b / k,
            .c = -m.c / k,
            .d = m.a / k,
            .e = (m.c * m.f - m.d * m.e) / k,
            .f = (m.b * m.e - m.a * m.f) / k,
        };
        return if (r.finite()) r else null;
    }
    /// How long the unit vectors become.
    pub fn scales(m: Matrix) [2]f64 {
        return .{ std.math.hypot(m.a, m.b), std.math.hypot(m.c, m.d) };
    }
    /// No vector grows by more than this.
    pub fn growth(m: Matrix) f64 {
        const s = m.a * m.a + m.b * m.b + m.c * m.c + m.d * m.d;
        const k = m.det();
        return @sqrt((s + @sqrt(@max(0, s * s - 4 * k * k))) / 2);
    }
    pub fn box(m: Matrix, b: Box) Box {
        var r: Box = .{};
        if (b.isEmpty()) return r;
        for (b.corners()) |p| r.addPoint(m.apply(p));
        return r;
    }
    pub fn axisAligned(m: Matrix) bool {
        return m.b == 0 and m.c == 0;
    }
};
