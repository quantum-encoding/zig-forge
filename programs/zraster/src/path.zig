//! Small drawings: filled polygons and lines of a width, by coverage. For icons, not for large areas: a
//! polygon is at most `max_width` pixels wide, and a line looks at each pixel around it.

const std = @import("std");
const color = @import("color.zig");
const ops = @import("ops.zig");
const Pixel = color.Pixel;
const Rect = @import("geom.zig").Rect;
const Surface = @import("surface.zig").Surface;

pub const Point = [2]f32;

pub const max_width = 1024;

/// Where a drawing lies: each of its points times `scale`, from (`x`, `y`).
pub const Place = struct {
    x: f32,
    y: f32,
    scale: f32,

    fn of(p: Place, at: Point) Point {
        return .{ p.x + at[0] * p.scale, p.y + at[1] * p.scale };
    }
};

fn bounds(contours: []const []const Point, place: Place) ?[4]f32 {
    var b = [4]f32{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    for (contours) |c| for (c) |raw| {
        const p = place.of(raw);
        // Also of no number at all.
        if (!(@abs(p[0]) < 1 << 20 and @abs(p[1]) < 1 << 20)) return null;
        b = .{ @min(b[0], p[0]), @min(b[1], p[1]), @max(b[2], p[0]), @max(b[3], p[1]) };
    };
    return if (b[0] <= b[2]) b else null;
}

/// The contours filled with `c`. Each is closed; one that goes round the other way inside another is a hole. What
/// covers a part of a pixel counts by its exact area.
pub fn fill(dst: Surface, clip: Rect, contours: []const []const Point, place: Place, c: Pixel) void {
    const b = bounds(contours, place) orelse return;
    const left: i32 = @intFromFloat(@floor(b[0]));
    const width: i32 = @as(i32, @intFromFloat(@ceil(b[2]))) - left;
    const top: i32 = @intFromFloat(@floor(b[1]));
    const bottom: i32 = @intFromFloat(@ceil(b[3]));
    if (width > max_width) return;
    const r = clip.intersect(dst.bounds()).intersect(Rect.fromEdges(left, top, left + width, bottom));
    if (r.isEmpty()) return;
    var turns: [max_width + 2]f32 = undefined;
    var cov: [max_width]u8 = undefined;
    const n: usize = @intCast(width);
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        @memset(turns[0 .. n + 2], 0);
        for (contours) |pts| for (pts, 0..) |raw, i| {
            var p = place.of(raw);
            var q = place.of(pts[(i + 1) % pts.len]);
            for ([_]*Point{ &p, &q }) |x| x[0] -= @floatFromInt(left);
            edge(turns[0 .. n + 2], @floatFromInt(y), p, q);
        };
        var sum: f32 = 0;
        for (cov[0..n], turns[0..n]) |*to, t| {
            sum += t;
            to.* = @intFromFloat(@min(@abs(sum), 1) * 255 + 0.5);
        }
        const from: usize = @intCast(r.x - left);
        const w: usize = @intCast(r.w);
        ops.maskRow(.simd, dst.row(@intCast(y))[@intCast(r.x)..][0..w], cov[from..][0..w], c);
    }
}

/// What the edge from `p` to `q` adds in the row at `y`: the running sum of `turns` is then how much of each pixel
/// lies to the right of it.
fn edge(turns: []f32, y: f32, p: Point, q: Point) void {
    if (p[1] == q[1]) return;
    const down = p[1] < q[1];
    const a = if (down) p else q;
    const b = if (down) q else p;
    const y0 = @max(a[1], y);
    const y1 = @min(b[1], y + 1);
    if (y0 >= y1) return;
    const slope = (b[0] - a[0]) / (b[1] - a[1]);
    const xa = std.math.clamp(a[0] + (y0 - a[1]) * slope, @min(a[0], b[0]), @max(a[0], b[0]));
    const xb = std.math.clamp(a[0] + (y1 - a[1]) * slope, @min(a[0], b[0]), @max(a[0], b[0]));
    const d = if (down) y1 - y0 else y0 - y1;
    const lo = @min(xa, xb);
    const hi = @max(xa, xb);
    var i: usize = @intFromFloat(@floor(lo));
    const last: usize = @intFromFloat(@floor(hi));
    if (i == last) {
        const in = (lo + hi) / 2 - @as(f32, @floatFromInt(i));
        turns[i] += d * (1 - in);
        turns[i + 1] += d * in;
        return;
    }
    // Pixel by pixel, each with its share of the height.
    const each = d / (hi - lo);
    var x = lo;
    while (i <= last) : (i += 1) {
        const next = @min(hi, @as(f32, @floatFromInt(i + 1)));
        const part = (next - x) * each;
        const in = (x + next) / 2 - @as(f32, @floatFromInt(i));
        turns[i] += part * (1 - in);
        if (i + 1 < turns.len) turns[i + 1] += part * in;
        x = next;
    }
}

/// A line of `width` drawing units through the points, round at its ends and where it turns.
pub fn stroke(dst: Surface, clip: Rect, points: []const Point, place: Place, width: f32, c: Pixel) void {
    const b = bounds(&.{points}, place) orelse return;
    const half = width * place.scale / 2;
    if (!(half > 0 and half < 1 << 10)) return;
    const reach = half + 1;
    const r = clip.intersect(dst.bounds()).intersect(Rect.fromEdges(
        @intFromFloat(@floor(b[0] - reach)),
        @intFromFloat(@floor(b[1] - reach)),
        @intFromFloat(@ceil(b[2] + reach)),
        @intFromFloat(@ceil(b[3] + reach)),
    ));
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        const row = dst.row(@intCast(y));
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        var x = r.x;
        while (x < r.right()) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            var near = std.math.inf(f32);
            for (points, 0..) |raw, i| {
                const p = place.of(raw);
                const q = place.of(points[@min(i + 1, points.len - 1)]);
                near = @min(near, squared(px, py, p, q));
            }
            const cov = std.math.clamp(half - @sqrt(near) + 0.5, 0, 1);
            if (cov <= 0) continue;
            const to = &row[@intCast(x)];
            to.* = color.over(color.scale(c, @intFromFloat(cov * 255 + 0.5)), to.*);
        }
    }
}

/// From a point to the nearest one between `p` and `q`.
fn squared(x: f32, y: f32, p: Point, q: Point) f32 {
    const dx = q[0] - p[0];
    const dy = q[1] - p[1];
    const long = dx * dx + dy * dy;
    const t = if (long > 0) std.math.clamp(((x - p[0]) * dx + (y - p[1]) * dy) / long, 0, 1) else 0;
    const ex = x - p[0] - t * dx;
    const ey = y - p[1] - t * dy;
    return ex * ex + ey * ey;
}

const testing = std.testing;
const white = color.rgb(0xffffff);

fn blank(w: u32, h: u32) !Surface {
    const s = try Surface.init(testing.allocator, w, h);
    @memset(s.pixels, color.rgb(0));
    return s;
}

/// How much is white, in pixels.
fn total(s: Surface) f64 {
    var sum: f64 = 0;
    for (s.pixels) |p| sum += @floatFromInt(color.green(p));
    return sum / 255;
}

test "fill: whole pixels are whole, halves are half, and a hole is empty" {
    var s = try blank(20, 20);
    defer s.deinit(testing.allocator);
    const box = [_]Point{ .{ 0, 0 }, .{ 10, 0 }, .{ 10, 10 }, .{ 0, 10 } };
    const hole = [_]Point{ .{ 3, 3 }, .{ 3, 6 }, .{ 6, 6 }, .{ 6, 3 } };
    fill(s, s.bounds(), &.{ &box, &hole }, .{ .x = 2.5, .y = 4, .scale = 1 }, white);
    try testing.expectEqual(@as(u8, 128), color.green(s.get(2, 4)));
    try testing.expectEqual(white, s.get(3, 4));
    try testing.expectEqual(@as(u8, 128), color.green(s.get(12, 13)));
    try testing.expectEqual(color.rgb(0), s.get(7, 8));
    try testing.expectEqual(color.rgb(0), s.get(13, 4));
    try testing.expectEqual(color.rgb(0), s.get(5, 14));
    try testing.expectApproxEqAbs(@as(f64, 91), total(s), 0.2);
}

test "fill: what is covered is the area, at any place and size" {
    var prng = std.Random.DefaultPrng.init(3);
    const r = prng.random();
    for (0..200) |_| {
        var s = try blank(80, 80);
        defer s.deinit(testing.allocator);
        var t: [3]Point = undefined;
        for (&t) |*p| p.* = .{ r.float(f32) * 30, r.float(f32) * 30 };
        const place: Place = .{ .x = 5 + r.float(f32), .y = 5 + r.float(f32), .scale = 0.5 + r.float(f32) * 1.5 };
        fill(s, s.bounds(), &.{&t}, place, white);
        const twice = (t[1][0] - t[0][0]) * (t[2][1] - t[0][1]) - (t[2][0] - t[0][0]) * (t[1][1] - t[0][1]);
        try testing.expectApproxEqAbs(@abs(twice) / 2 * place.scale * place.scale, total(s), 1.0);
    }
}

test "drawn in parts it is the same as at once, and nothing is drawn outside of the clip" {
    const zig = [_]Point{ .{ 1, 2 }, .{ 17, 5 }, .{ 4, 11 }, .{ 15, 16 } };
    var whole = try blank(64, 64);
    defer whole.deinit(testing.allocator);
    var parts = try blank(64, 64);
    defer parts.deinit(testing.allocator);
    const place: Place = .{ .x = 3.3, .y = 2.7, .scale = 3.1 };
    fill(whole, whole.bounds(), &.{&zig}, place, white);
    stroke(whole, whole.bounds(), &zig, place, 1.5, color.rgb(0x40a0ff));
    for ([_]Rect{ Rect.init(0, 0, 23, 64), Rect.init(23, 0, 41, 19), Rect.init(23, 19, 41, 45) }) |c| {
        fill(parts, c, &.{&zig}, place, white);
        stroke(parts, c, &zig, place, 1.5, color.rgb(0x40a0ff));
    }
    try testing.expect(whole.eql(parts));
}

test "stroke: as wide as it says, with round ends" {
    var s = try blank(40, 20);
    defer s.deinit(testing.allocator);
    stroke(s, s.bounds(), &.{ .{ 5, 5 }, .{ 15, 5 } }, .{ .x = 0, .y = 0, .scale = 2 }, 2, white);
    try testing.expectApproxEqAbs(@as(f64, 20 * 4 + std.math.pi * 4), total(s), 1.0);
    try testing.expectEqual(white, s.get(20, 9));
    try testing.expectEqual(color.rgb(0), s.get(20, 12));
}

test "what is no number, far away or too wide draws nothing" {
    var s = try blank(8, 8);
    defer s.deinit(testing.allocator);
    const nan = std.math.nan(f32);
    for ([_]Point{ .{ nan, 1 }, .{ 1, std.math.inf(f32) }, .{ 1e9, 1 }, .{ -5000, 5 } }) |bad| {
        fill(s, s.bounds(), &.{&.{ .{ 0, 0 }, .{ 9000, 0 }, bad }}, .{ .x = 0, .y = 0, .scale = 1 }, white);
        stroke(s, s.bounds(), &.{ bad, .{ nan, 0 } }, .{ .x = 0, .y = 0, .scale = 1 }, 1, white);
    }
    fill(s, s.bounds(), &.{}, .{ .x = 0, .y = 0, .scale = 1 }, white);
    fill(s, s.bounds(), &.{&.{}}, .{ .x = 0, .y = 0, .scale = 1 }, white);
    stroke(s, s.bounds(), &.{}, .{ .x = 0, .y = 0, .scale = 1 }, 1, white);
    try testing.expectEqual(@as(f64, 0), total(s));
}
