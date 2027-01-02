//! The outlines of the three pieces, as solids: half their depth, and the width of the bevel. Units of the drawing.

pub const deep: f32 = 42;
pub const bevel: f32 = 9;
pub const Point = [2]f32;

/// Each outline goes round clockwise on the screen, in the drawing's 800 by 742, down being down.
pub const hooks = [2][8]Point{
    .{ .{ 0, 0 }, .{ 453, 0 }, .{ 413, 61 }, .{ 111, 61 }, .{ 171, 158 }, .{ 338, 158 }, .{ 299, 221 }, .{ 137, 221 } },
    .{ .{ 800, 742 }, .{ 348, 742 }, .{ 388, 681 }, .{ 693, 681 }, .{ 634, 584 }, .{ 462, 584 }, .{ 502, 521 }, .{ 666, 521 } },
};
pub const bar_out = [4]Point{ .{ 528, 0 }, .{ 800, 0 }, .{ 272, 742 }, .{ 0, 742 } };
pub const bar_in = [4]Point{ .{ 561, 61 }, .{ 685, 61 }, .{ 240, 681 }, .{ 115, 681 } };

/// The corner `i` of an outline moved in by `by` from both of its edges; from the drawing's middle, and up is up.
pub fn corner(pts: []const Point, i: usize, by: f32) Point {
    const a = pts[(i + pts.len - 1) % pts.len];
    const b = pts[i];
    const c = pts[(i + 1) % pts.len];
    const n1 = inward(a, b);
    const n2 = inward(b, c);
    const k = by / (1 + n1[0] * n2[0] + n1[1] * n2[1]);
    return .{ b[0] + (n1[0] + n2[0]) * k - 400, 371 - b[1] - (n1[1] + n2[1]) * k };
}
fn inward(a: Point, b: Point) Point {
    const d = Point{ b[0] - a[0], b[1] - a[1] };
    const l = @sqrt(d[0] * d[0] + d[1] * d[1]);
    return .{ -d[1] / l, d[0] / l };
}
