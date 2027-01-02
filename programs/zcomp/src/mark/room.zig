//! Where the moving Z goes on a screen that has a login box in its middle, and how large it is.

const std = @import("std");
const mo = @import("motion.zig");
const shape = @import("shape.zig");

/// A square of pixels. The pieces stay inside of it in any position, and so does their light.
pub const Square = struct {
    x: i32,
    y: i32,
    side: u32,

    /// Pixels for one unit of the drawing.
    pub fn unit(s: Square) f32 {
        return unitOf(s.side);
    }
};
pub fn unitOf(side: u32) f32 {
    return @as(f32, @floatFromInt(side)) * (0.35 / 460.0);
}

/// One sigma of the near light, in pixels.
pub fn glowReach(side: u32) f32 {
    return 43 * unitOf(side);
}
/// The light is gone before the square ends: how much of it is left in row or column `x`.
pub fn fade(side: u32, x: usize) f32 {
    return mo.smooth(0, 80 * unitOf(side), @floatFromInt(@min(x, side - 1 - x)));
}

/// Between the square and the box, and the square and the screen's edge.
const gap = 16;
const largest = 460;
/// Where a square as large as this fits beside the box, it goes there, whatever there is above.
const enough = 260;
/// The Z would be less than a hundred pixels wide.
const smallest = 160;

/// Left of the box; above it if that has more room and the left has little; null if neither has enough.
/// `w` and `h` are the screen's, and the box of `bw` by `bh` is in the middle.
pub fn place(w: u32, h: u32, bw: u32, bh: u32) ?Square {
    const left = (w -| bw) / 2;
    const top = (h -| bh) / 2;
    const beside = @min(left, h) -| 2 * gap;
    const above = @min(top, w) -| 2 * gap;
    const is_beside = beside >= enough or beside >= above;
    const side = @min(if (is_beside) beside else above, largest) & ~@as(u32, 3);
    if (side < smallest) return null;
    // On a wide screen it stays near the box.
    const off = @min((if (is_beside) left else top) / 2, side / 2 + 4 * gap);
    const half: i32 = @intCast(side / 2);
    return if (is_beside)
        .{ .x = @as(i32, @intCast(left - off)) - half, .y = @as(i32, @intCast(h / 2)) - half, .side = side }
    else
        .{ .x = @as(i32, @intCast(w / 2)) - half, .y = @as(i32, @intCast(top - off)) - half, .side = side };
}

test "on any screen the pieces keep clear of the box and of the edges" {
    const t = std.testing;
    // How far any corner gets from the middle, in units, as the viewer sees it.
    var far: f32 = 0;
    for ([_]mo.Idea{ .orbit, .layers, .clockwork }) |idea| for (0..2000) |i| {
        const p = mo.pose(idea, @as(f32, @floatFromInt(i)) / 1000, 1);
        for (p.piece, 0..) |at, k| {
            const pts: []const shape.Point = if (k == 1) &shape.bar_out else &shape.hooks[k / 2];
            for (0..pts.len) |j| for ([_]f32{ -shape.deep, shape.deep }) |z| {
                const c = shape.corner(pts, j, 0);
                const v = at.point(.{ c[0], c[1], z });
                far = @max(far, @max(@abs(v[0]), @abs(v[1])) * mo.eye / (mo.eye - v[2]));
            };
        }
    };
    var w: u32 = 320;
    while (w <= 3840) : (w += 64) {
        var h: u32 = 240;
        while (h <= 2160) : (h += 56) for ([_]u32{ 270, 320, 366 }) |bh| {
            const s = place(w, h, 360, bh) orelse continue;
            const reach = far * s.unit();
            const mx = @as(f32, @floatFromInt(s.x)) + @as(f32, @floatFromInt(s.side)) / 2;
            const my = @as(f32, @floatFromInt(s.y)) + @as(f32, @floatFromInt(s.side)) / 2;
            try t.expect(mx - reach >= 20 and my - reach >= 20 and my + reach <= @as(f32, @floatFromInt(h)) - 20);
            const beside = mx + reach <= @as(f32, @floatFromInt(w -| 360)) / 2 - 20;
            const above = my + reach <= @as(f32, @floatFromInt(h -| bh)) / 2 - 20;
            try t.expect(beside or above);
        };
    }
    try t.expect(place(1024, 768, 360, 366) != null and place(1280, 800, 360, 366) != null);
    try t.expect(place(640, 480, 360, 320) == null);
}
