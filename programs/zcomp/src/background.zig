//! The background: a light that falls off around a point. It is drawn once into memory and copied from there.

const std = @import("std");
const zr = @import("zraster");
const Background = @import("zui").Theme.Background;

/// Between two colours there are fewer steps than pixels, and the eye sees the edges of them: each pixel is rounded
/// at a height of its own, by this pattern.
const pattern = blk: {
    var m: [4][4]u16 = undefined;
    for (&m, 0..) |*row, y| for (row, 0..) |*v, x| {
        var n: u16 = 0;
        for (0..2) |bit| {
            const a = (x ^ y) >> bit & 1;
            const b = y >> bit & 1;
            n |= @intCast((a << 1 | b) << (2 * (1 - bit)));
        }
        v.* = n * 16 + 8;
    };
    break :blk m;
};

/// Steps from the point to the farthest corner.
const steps = 4096;
const Table = [steps + 1][3]u16;

/// Without grain the colours are those of the middle of each of so many pieces, as the boot screen has them.
const pieces = 2048;

/// Each channel times 256.
fn tabulate(b: Background, t: *Table) void {
    for (t, 0..) |*out, i| {
        const at = if (b.grain != 0) @as(f32, @floatFromInt(i)) / steps else (@as(f32, @floatFromInt(@min(i / (steps / pieces), pieces - 1))) + 0.5) / pieces;
        var k: usize = 0;
        while (k + 1 < b.n and at >= b.stops[k + 1]) k += 1;
        const from = b.colors[k];
        const to = b.colors[@min(k + 1, b.n - 1)];
        const long = b.stops[@min(k + 1, b.n - 1)] - b.stops[k];
        const share = if (long > 0) std.math.clamp((at - b.stops[k]) / long, 0, 1) else 0;
        for (out, [3]u5{ 16, 8, 0 }) |*c, shift| {
            const x: f32 = @floatFromInt(from >> shift & 0xff);
            const y: f32 = @floatFromInt(to >> shift & 0xff);
            const v = x + (y - x) * share;
            // Rounded once: twice is another colour now and then.
            c.* = @intFromFloat(if (b.grain != 0) @round(v * 256) else @floor(v + 0.5) * 256);
        }
    }
}

pub fn draw(s: zr.Surface, b: Background) void {
    var table: Table = undefined;
    tabulate(b, &table);
    const w: f32 = @floatFromInt(s.width);
    const h: f32 = @floatFromInt(s.height);
    const cx = b.center_x * w;
    const cy = b.center_y * h;
    const far_x = @max(cx, w - cx);
    const far_y = @max(cy, h - cy);
    const unit = steps / @sqrt(far_x * far_x + far_y * far_y);
    const lanes = 8;
    const F = @Vector(lanes, f32);
    const ahead: F = .{ 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5 };
    for (0..s.height) |y| {
        const row = s.row(@intCast(y));
        const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
        const round = if (b.grain != 0) &pattern[y % 4] else &[4]u16{ 0, 0, 0, 0 };
        var x: usize = 0;
        while (x < row.len) : (x += lanes) {
            const dx = ahead + @as(F, @splat(@as(f32, @floatFromInt(x)) - cx));
            const d = @sqrt(dx * dx + @as(F, @splat(dy * dy))) * @as(F, @splat(unit));
            const at: [lanes]u32 = @as(@Vector(lanes, u32), @intFromFloat(@min(d, @as(F, @splat(steps)))));
            for (row[x..@min(row.len, x + lanes)], 0..) |*px, i| {
                const c = &table[at[i]];
                // No channel is over 255 * 256, and no step of the pattern over 255.
                const r = round[i % 4];
                px.* = zr.color.pack(255, @intCast((c[0] + r) >> 8), @intCast((c[1] + r) >> 8), @intCast((c[2] + r) >> 8));
            }
        }
    }
}

const testing = std.testing;

fn sample() Background {
    const rgb = zr.color.rgb;
    return .{ .center_x = 0.5, .center_y = 1, .grain = 1, .colors = .{ rgb(0x1f3f70), rgb(0x16294a), rgb(0x0e182b), rgb(0xffffff) }, .stops = .{ 0, 0.25, 0.5, 1 }, .n = 4 };
}

test "light: the colours are where the theme puts them, and all of it is opaque" {
    var s = try zr.Surface.init(testing.allocator, 801, 500);
    defer s.deinit(testing.allocator);
    const b = sample();
    draw(s, b);
    for (s.pixels) |p| try testing.expectEqual(@as(u8, 255), zr.color.alpha(p));
    const near = struct {
        fn f(want: zr.Pixel, got: zr.Pixel) !void {
            inline for (.{ zr.color.red, zr.color.green, zr.color.blue }) |ch| try testing.expect(@abs(@as(i32, ch(want)) - ch(got)) <= 2);
        }
    }.f;
    try near(b.colors[0], s.get(400, 499));
    try near(b.colors[3], s.get(0, 0));
    try near(b.colors[3], s.get(800, 0));
    // A quarter of the way to the corner, straight up.
    const far: f32 = @sqrt(400.5 * 400.5 + 500.0 * 500.0);
    try near(b.colors[1], s.get(400, @intFromFloat(500 - far / 4)));
    try near(b.colors[2], s.get(400, @intFromFloat(500 - far / 2)));
    // The same at the left and at the right, but for the rounding.
    for (0..500) |y| try near(s.get(10, @intCast(y)), s.get(790, @intCast(y)));
}

test "light: one colour is that colour, and steps are not seen as edges" {
    var s = try zr.Surface.init(testing.allocator, 64, 64);
    defer s.deinit(testing.allocator);
    var b = sample();
    b.n = 1;
    draw(s, b);
    for (s.pixels) |p| try testing.expectEqual(b.colors[0], p);
    // Half way between two neighbouring greys half of the pixels are the one and half the other.
    const grey = zr.color.rgb;
    b = .{ .center_x = 0.5, .center_y = 0.5, .grain = 1, .colors = .{ grey(0x101010), grey(0x111111), 0, 0 }, .stops = .{ 0, 1, 0, 0 }, .n = 2 };
    var table: Table = undefined;
    tabulate(b, &table);
    try testing.expectEqual(@as(u16, 0x1080), table[steps / 2][0]);
    var ups: usize = 0;
    for (pattern) |row| for (row) |r| {
        ups += (0x1080 + r) >> 8 & 1;
    };
    try testing.expectEqual(@as(usize, 8), ups);
}
