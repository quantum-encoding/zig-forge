//! Integer rectangles in device pixels. Rectangles can come from clients (damage), so every
//! operation is defined for any i32 values: edges are computed in i64 and results saturate,
//! never overflow.

const std = @import("std");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub const empty: Rect = .{};

    pub fn init(x: i32, y: i32, w: i32, h: i32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    /// Width or height ≤ 0.
    pub fn isEmpty(r: Rect) bool {
        return r.w <= 0 or r.h <= 0;
    }

    pub fn right(r: Rect) i64 {
        return @as(i64, r.x) + r.w;
    }

    pub fn bottom(r: Rect) i64 {
        return @as(i64, r.y) + r.h;
    }

    pub fn area(r: Rect) u64 {
        if (r.isEmpty()) return 0;
        return @as(u64, @intCast(r.w)) * @as(u64, @intCast(r.h));
    }

    /// From edges, saturating to the i32 range; inverted edges give an empty rectangle. Where even
    /// the width or height does not fit, what is more than 2^30 left of or above the origin goes:
    /// surfaces are at the origin.
    pub fn fromEdges(x0: i64, y0: i64, x1: i64, y1: i64) Rect {
        const cx0 = near(x0, x1);
        const cy0 = near(y0, y1);
        if (x1 <= x0 or y1 <= y0) return .{ .x = cx0, .y = cy0 };
        return .{ .x = cx0, .y = cy0, .w = sat(x1 - @as(i64, cx0)), .h = sat(y1 - @as(i64, cy0)) };
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        if (a.isEmpty() or b.isEmpty()) return .{};
        return fromEdges(@max(a.x, b.x), @max(a.y, b.y), @min(a.right(), b.right()), @min(a.bottom(), b.bottom()));
    }

    /// The bounding box of both; an empty operand is ignored.
    pub fn unionBounds(a: Rect, b: Rect) Rect {
        if (a.isEmpty()) return if (b.isEmpty()) .{} else b;
        if (b.isEmpty()) return a;
        return fromEdges(@min(a.x, b.x), @min(a.y, b.y), @max(a.right(), b.right()), @max(a.bottom(), b.bottom()));
    }

    pub fn contains(r: Rect, px: i32, py: i32) bool {
        return px >= r.x and py >= r.y and px < r.right() and py < r.bottom();
    }

    /// `b` lies inside `a` (an empty `b` lies inside anything).
    pub fn containsRect(a: Rect, b: Rect) bool {
        if (b.isEmpty()) return true;
        return b.x >= a.x and b.y >= a.y and b.right() <= a.right() and b.bottom() <= a.bottom();
    }

    pub fn translate(r: Rect, dx: i32, dy: i32) Rect {
        if (r.isEmpty()) return .{ .x = sat(@as(i64, r.x) + dx), .y = sat(@as(i64, r.y) + dy), .w = r.w, .h = r.h };
        return fromEdges(@as(i64, r.x) + dx, @as(i64, r.y) + dy, r.right() + dx, r.bottom() + dy);
    }

    /// Logical to device pixels: every edge times `s`.
    pub fn scaled(r: Rect, s: u16) Rect {
        if (r.isEmpty()) return .{ .x = sat(@as(i64, r.x) * s), .y = sat(@as(i64, r.y) * s) };
        return fromEdges(@as(i64, r.x) * s, @as(i64, r.y) * s, r.right() * s, r.bottom() * s);
    }

    /// Shrink every side by `d` (grow when negative).
    pub fn inset(r: Rect, d: i32) Rect {
        return fromEdges(@as(i64, r.x) + d, @as(i64, r.y) + d, r.right() - d, r.bottom() - d);
    }

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }
};

/// The start of what is kept of [a, b).
fn near(a: i64, b: i64) i32 {
    const start = sat(a);
    return if (b - start > max) @max(start, -(1 << 30)) else start;
}

fn sat(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

const max = std.math.maxInt(i32);
const min = std.math.minInt(i32);

test "isEmpty" {
    try std.testing.expect(Rect.init(0, 0, 0, 5).isEmpty());
    try std.testing.expect(Rect.init(0, 0, 5, -1).isEmpty());
    try std.testing.expect(!Rect.init(-3, -3, 1, 1).isEmpty());
}

test "intersect: overlap, disjoint, touching" {
    const a = Rect.init(0, 0, 10, 10);
    try std.testing.expect(Rect.init(5, 5, 5, 5).eql(a.intersect(Rect.init(5, 5, 10, 10))));
    try std.testing.expect(a.intersect(Rect.init(20, 0, 5, 5)).isEmpty());
    try std.testing.expect(a.intersect(Rect.init(10, 0, 5, 5)).isEmpty());
    try std.testing.expect(Rect.init(2, 3, 4, 5).eql(a.intersect(Rect.init(2, 3, 4, 5))));
}

test "intersect never overflows on hostile rectangles" {
    const screen = Rect.init(0, 0, 100, 100);
    try std.testing.expect(screen.intersect(Rect.init(max - 1, 0, max, max)).isEmpty());
    try std.testing.expect(Rect.init(0, 0, 100, 100).eql(screen.intersect(Rect.init(min, min, max, max))) == false);
    try std.testing.expect(screen.eql(screen.intersect(Rect.init(-50, -50, max, max))));
    const huge = Rect.init(min, min, max, max).intersect(Rect.init(-10, -10, max, max));
    try std.testing.expect(!huge.isEmpty());
    try std.testing.expect(huge.right() <= max and huge.bottom() <= max);
}

test "unionBounds ignores empty operands and saturates" {
    const a = Rect.init(0, 0, 10, 10);
    try std.testing.expect(Rect.init(0, 0, 30, 25).eql(a.unionBounds(Rect.init(20, 20, 10, 5))));
    try std.testing.expect(a.eql(a.unionBounds(Rect.init(50, 50, 0, 0))));
    try std.testing.expect(a.eql(Rect.empty.unionBounds(a)));
    const s = Rect.init(min, min, 1, 1).unionBounds(Rect.init(max - 1, max - 1, max, max));
    try std.testing.expectEqual(@as(i32, -(1 << 30)), s.x);
    try std.testing.expectEqual(@as(i32, max), s.w);
}

test "contains and containsRect" {
    const a = Rect.init(1, 1, 2, 2);
    try std.testing.expect(a.contains(1, 1) and a.contains(2, 2));
    try std.testing.expect(!a.contains(3, 1) and !a.contains(0, 1));
    try std.testing.expect(a.containsRect(Rect.init(1, 1, 1, 2)));
    try std.testing.expect(!a.containsRect(Rect.init(1, 1, 3, 1)));
    try std.testing.expect(a.containsRect(Rect.empty));
}

test "translate, scaled and inset saturate" {
    try std.testing.expect(Rect.init(5, -5, 2, 2).eql(Rect.init(0, 0, 2, 2).translate(5, -5)));
    try std.testing.expectEqual(@as(i32, max), Rect.init(max - 1, 0, 1, 1).translate(10, 0).x);
    try std.testing.expect(Rect.init(2, 4, 6, 8).eql(Rect.init(1, 2, 3, 4).scaled(2)));
    try std.testing.expectEqual(@as(i32, max), Rect.init(0, 0, max / 2 + 1, 1).scaled(2).w);
    try std.testing.expect(Rect.init(1, 1, 8, 8).eql(Rect.init(0, 0, 10, 10).inset(1)));
    try std.testing.expect(Rect.init(-1, -1, 12, 12).eql(Rect.init(0, 0, 10, 10).inset(-1)));
    try std.testing.expect(Rect.init(0, 0, 3, 3).inset(2).isEmpty());
}

test "a union that is too wide keeps what is near the origin" {
    const far = Rect.init(min, 0, max, 10);
    const screen = Rect.init(-1, 0, 100, 10);
    try std.testing.expect(far.unionBounds(screen).containsRect(screen));
    try std.testing.expect(far.unionBounds(Rect.init(5000, 0, 11384, 10)).containsRect(Rect.init(5000, 0, 11384, 10)));
    try std.testing.expect(Rect.init(-(1 << 30), 0, (1 << 30) + 100, 10).scaled(4).containsRect(Rect.init(0, 0, 400, 40)));
    try std.testing.expect(Rect.init(min, min, max, max).inset(-100).containsRect(Rect.init(0, 0, 99, 99)));
    // Moved left of all there is, only the rest stays.
    try std.testing.expectEqual(@as(i64, 95), Rect.init(min, 0, max, 1).translate(-5, 0).translate(100, 0).right() + 1);
}

test "fromEdges" {
    try std.testing.expect(Rect.init(1, 2, 3, 4).eql(Rect.fromEdges(1, 2, 4, 6)));
    try std.testing.expect(Rect.fromEdges(4, 0, 1, 5).isEmpty());
    const r = Rect.fromEdges(-1 << 40, 0, 1 << 40, 1);
    try std.testing.expectEqual(@as(i32, -(1 << 30)), r.x);
    try std.testing.expectEqual(@as(i32, max), r.w);
}
