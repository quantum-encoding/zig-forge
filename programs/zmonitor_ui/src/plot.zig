//! A curve of the last two minutes, anti-aliased, with a wash below it. Between two samples it
//! never goes above the higher or below the lower one: no peak is drawn that was not measured.
//! Drawn in tiles from the stack: nothing is allocated, and only what is inside the clip is worked out.

const std = @import("std");
const zr = @import("zraster");
const Rect = zr.Rect;

pub const Track = @import("track.zig").Track;

pub const Look = struct {
    line: zr.Pixel,
    /// Below the line; 0: nothing.
    wash: zr.Pixel = 0,
    /// Half of the line's thickness, in device pixels.
    half: f32 = 0.9,
    /// Where it is lower than this, there is no line: for one upon another, which it would cover.
    least: f32 = -std.math.inf(f32),
};

const tile = 32;
/// Columns to the left and right that a pixel of the line may belong to.
const near = 4;

/// `r` in device pixels; `lo` is at its bottom and `hi` at its top.
pub fn draw(c: zr.Canvas, r: Rect, t: *const Track, lo: f32, hi: f32, look: Look) void {
    if (r.w < 2 or r.h < 2 or !(hi > lo)) return;
    const area = r.intersect(c.clip);
    if (area.isEmpty()) return;
    const step = @as(f32, @floatFromInt(Track.size - 1)) / @as(f32, @floatFromInt(r.w));
    const low = @as(f32, @floatFromInt(r.y + r.h)) - look.half;
    const tall = @as(f32, @floatFromInt(r.h)) - 2 * look.half;
    var x0 = area.x;
    while (x0 < area.right()) : (x0 += tile) {
        // The height at each column's left edge.
        var ys: [tile + 2 * near + 1]f32 = undefined;
        var above: f32 = std.math.inf(f32);
        var below: f32 = -std.math.inf(f32);
        var whole = true;
        var known = false;
        for (&ys, 0..) |*y, k| {
            const x = x0 - near + @as(i32, @intCast(k)) - r.x;
            const v = t.between(@as(f32, @floatFromInt(x)) * step);
            y.* = low - tall * std.math.clamp((v - lo) / (hi - lo), 0, 1);
            if (std.math.isNan(v) or v < look.least) {
                y.* = Track.unknown;
                whole = false;
            } else {
                known = true;
                below = @max(below, y.*);
                above = @min(above, y.*);
            }
        }
        if (!known) continue;
        const w: u32 = @intCast(@min(tile, area.right() - x0));
        var y0 = @max(area.y, @as(i32, @intFromFloat(above - look.half - 1)));
        while (y0 < area.bottom()) : (y0 += tile) {
            // Below the line everywhere: one plain fill.
            if (whole and @as(f32, @floatFromInt(y0)) > below + look.half + 1) {
                if (look.wash != 0) c.fill(Rect.fromEdges(x0, y0, x0 + @as(i32, @intCast(w)), area.bottom()), look.wash);
                break;
            }
            const h: u32 = @intCast(@min(tile, area.bottom() - y0));
            var line: [tile * tile]u8 = @splat(0);
            var wash: [tile * tile]u8 = @splat(0);
            for (0..w) |i| column(&ys, i, y0, h, look.half, &line, &wash);
            if (look.wash != 0) c.mask(x0, y0, .{ .data = &wash, .width = w, .height = h, .stride = tile }, look.wash);
            c.mask(x0, y0, .{ .data = &line, .width = w, .height = h, .stride = tile }, look.line);
        }
    }
}

fn column(ys: *const [tile + 2 * near + 1]f32, i: usize, y0: i32, h: u32, half: f32, line: *[tile * tile]u8, wash: *[tile * tile]u8) void {
    const k = i + near;
    const mid = (ys[k] + ys[k + 1]) / 2;
    if (std.math.isNan(mid)) return;
    const from = k - (near - 1);
    const to = k + near;
    var top = ys[k];
    var bottom = ys[k];
    for (ys[from .. to + 1]) |y| if (!std.math.isNan(y)) {
        top = @min(top, y);
        bottom = @max(bottom, y);
    };
    for (0..h) |j| {
        const y = @as(f32, @floatFromInt(y0 + @as(i32, @intCast(j)))) + 0.5;
        wash[j * tile + i] = byte(y + 0.5 - mid);
        if (y < top - half - 1 or y > bottom + half + 1) continue;
        var d2 = std.math.inf(f32);
        for (from..to) |s| {
            const a = ys[s];
            const b = ys[s + 1];
            if (std.math.isNan(a) or std.math.isNan(b)) continue;
            // From the middle of this pixel to the piece of the line between two columns' edges.
            const px = @as(f32, @floatFromInt(k)) + 0.5 - @as(f32, @floatFromInt(s));
            const py = y - a;
            const g = b - a;
            const u = std.math.clamp((px + py * g) / (1 + g * g), 0, 1);
            const dx = px - u;
            const dy = py - u * g;
            d2 = @min(d2, dx * dx + dy * dy);
        }
        line[j * tile + i] = byte(half + 0.5 - @sqrt(d2));
    }
}

fn byte(cover: f32) u8 {
    return @intFromFloat(std.math.clamp(cover, 0, 1) * 255 + 0.5);
}

/// The next of 1, 2 and 5 times a power of ten that is not below `v`: a scale that stays the same
/// while the numbers move a little.
pub fn round(v: f32) f32 {
    if (!(v > 1)) return 1;
    if (v > 1e30) return v;
    var p: f32 = 1;
    while (p * 10 < v) p *= 10;
    for ([_]f32{ 1, 2, 5 }) |m| if (p * m >= v) return p * m;
    return p * 10;
}

const testing = std.testing;

test "what is lower than the least has no line" {
    const a = testing.allocator;
    var s = try zr.Surface.init(a, 40, 20);
    defer s.deinit(a);
    const c = zr.Canvas.init(s);
    c.fillSrc(s.bounds(), 0);
    var t: Track = .{};
    for (0..Track.size) |i| t.push(if (i < Track.size / 2) 1 else 50);
    draw(c, s.bounds(), &t, 0, 100, .{ .line = 0xffffffff, .least = 10 });
    var left: usize = 0;
    var right: usize = 0;
    for (0..20) |y| for (s.row(@intCast(y)), 0..) |v, x| if (v != 0) {
        if (x < 18) left += 1 else right += 1;
    };
    try testing.expect(left == 0 and right > 20);
}

test "no peak that was not measured" {
    var t: Track = .{};
    var x = std.Random.DefaultPrng.init(3);
    for (0..Track.size) |_| t.push(x.random().float(f32));
    for (0..Track.size - 1) |i| {
        const a = t.at(i);
        const b = t.at(i + 1);
        for (0..11) |k| {
            const v = t.between(@as(f32, @floatFromInt(i)) + @as(f32, @floatFromInt(k)) / 10);
            try testing.expect(v >= @min(a, b) - 1e-5 and v <= @max(a, b) + 1e-5);
        }
    }
}

test "what is not known is not drawn, and nothing outside" {
    const a = testing.allocator;
    var s = try zr.Surface.init(a, 200, 60);
    defer s.deinit(a);
    const c = zr.Canvas.init(s);
    c.fillSrc(s.bounds(), 0);
    var t: Track = .{};
    const ink = zr.color.rgb(0xffffff);
    draw(c, Rect.init(10, 10, 180, 40), &t, 0, 1, .{ .line = ink, .wash = ink });
    for (s.pixels) |p| try testing.expectEqual(0, p);
    for (0..60) |i| t.push(if (i % 2 == 0) 0 else 1);
    draw(c, Rect.init(10, 10, 180, 40), &t, 0, 1, .{ .line = ink, .wash = ink });
    var some = false;
    for (0..60) |y| for (0..200) |x| {
        const p = s.get(@intCast(x), @intCast(y));
        if (p != 0) some = true;
        if (y < 10 or y >= 50 or x < 98 or x >= 190) try testing.expectEqual(0, p);
    };
    try testing.expect(some);
}

test "scales" {
    for ([_][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1.5, 2 }, .{ 3, 5 }, .{ 7, 10 }, .{ 10, 10 }, .{ 212, 500 }, .{ 1001, 2000 } }) |x|
        try testing.expectEqual(x[1], round(x[0]));
    try testing.expectEqual(1, round(Track.unknown));
}
