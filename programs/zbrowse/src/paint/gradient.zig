//! The colour of each pixel of a gradient, for CSS backgrounds and for SVG paint.

const std = @import("std");
const zr = @import("zraster");
const values = @import("../css/values.zig");
const effects = @import("../css/effects.zig");
const Gradient = effects.Gradient;
const Color = values.Color;
const Length = values.Length;

/// Colours along a line, mixed with their alpha already multiplied in.
pub const Ramp = struct {
    /// Oklab stretches are cut into short sRGB ones.
    pub const max = 512;
    const cuts = 12;

    at: [max]f32 = undefined,
    color: [max]@Vector(4, f32) = undefined,
    n: usize = 0,
    repeating: bool = false,
    oklab: bool = false,
    /// Colours are mixed apart from their alpha, as SVG has it, and joined after.
    apart: bool = false,
    last: Color = .{},

    /// Add the next stop; places never run backwards.
    pub fn add(r: *Ramp, at_in: f32, c: Color) void {
        const at = if (std.math.isNan(at_in)) 0 else std.math.clamp(at_in, -1e6, 1e6);
        const from = if (r.n > 0) r.at[r.n - 1] else at;
        const to = @max(at, from);
        if (r.oklab and r.n > 0 and to > from and !r.last.eql(c)) {
            for (1..cuts) |i| {
                const t = @as(f32, @floatFromInt(i)) / cuts;
                r.put(from + (to - from) * t, mix(r.last, c, t));
            }
        }
        r.put(to, straight(c));
        r.last = c;
    }

    fn put(r: *Ramp, at: f32, c: [4]f32) void {
        if (r.n == max) return;
        r.at[r.n] = at;
        const k = if (r.apart) 1 else c[3];
        r.color[r.n] = .{ c[3] * 255, c[0] * k * 255, c[1] * k * 255, c[2] * k * 255 };
        r.n += 1;
    }

    fn straight(c: Color) [4]f32 {
        return .{ share(c.r), share(c.g), share(c.b), share(c.a) };
    }

    fn share(v: u8) f32 {
        return @as(f32, @floatFromInt(v)) / 255;
    }

    fn mix(a: Color, b: Color, t: f64) [4]f32 {
        const x = values.rgbToOklab(a);
        const y = values.rgbToOklab(b);
        const p: f64 = share(a.a) * (1 - t);
        const q: f64 = share(b.a) * t;
        const alpha = p + q;
        if (alpha <= 0) return .{ 0, 0, 0, 0 };
        var lab: [3]f64 = undefined;
        for (&lab, x, y) |*o, u, v| o.* = (u * p + v * q) / alpha;
        const rgb = values.oklabToRgb(lab[0], lab[1], lab[2]);
        var out: [4]f32 = undefined;
        for (rgb, 0..) |v, i| out[i] = @floatCast(std.math.clamp(v, 0, 1));
        out[3] = @floatCast(alpha);
        return out;
    }

    /// `hint` is where the last look ended; neighbours are usually in the same stretch.
    pub fn look(r: *const Ramp, t_in: f32, hint: *usize) zr.Pixel {
        if (r.n == 0) return 0;
        var t = t_in;
        if (r.repeating) {
            const span = r.at[r.n - 1] - r.at[0];
            if (span > 1e-6) t = r.at[0] + @mod(t - r.at[0], span);
        }
        var k = @min(hint.*, r.n - 1);
        while (k + 1 < r.n and t >= r.at[k + 1]) k += 1;
        while (k > 0 and t < r.at[k]) k -= 1;
        hint.* = k;
        var c = r.color[k];
        if (k + 1 < r.n and t > r.at[k]) {
            const f = (t - r.at[k]) / @max(1e-9, r.at[k + 1] - r.at[k]);
            c += (r.color[k + 1] - c) * @as(@Vector(4, f32), @splat(@min(f, 1)));
        }
        if (r.apart) {
            const alpha = c[0] / 255;
            c *= .{ 1, alpha, alpha, alpha };
        }
        const i: @Vector(4, u32) = @intFromFloat(@min(c + @as(@Vector(4, f32), @splat(0.5)), @as(@Vector(4, f32), @splat(255))));
        return zr.color.pack(@intCast(i[0]), @intCast(i[1]), @intCast(i[2]), @intCast(i[3]));
    }
};

/// A CSS gradient fitted to a box of `w` by `h` CSS pixels.
pub const Fitted = struct {
    ramp: Ramp,
    kind: Gradient.Kind,
    /// Centre, and for a linear gradient its direction over its length.
    cx: f32,
    cy: f32,
    dx: f32 = 0,
    dy: f32 = 0,
    rx: f32 = 1,
    ry: f32 = 1,
    turn: f32 = 0,

    pub fn init(out: *Fitted, g: *const Gradient, w: f32, h: f32, ctx: anytype, colorOf: fn (@TypeOf(ctx), values.ColorValue) Color) void {
        out.* = .{ .ramp = .{ .repeating = g.repeating, .oklab = g.oklab }, .kind = g.kind, .cx = w / 2, .cy = h / 2 };
        // What a length along the line is measured against.
        var full: f32 = 1;
        switch (g.kind) {
            .linear => {
                var x: f32 = undefined;
                var y: f32 = undefined;
                if (g.corner) |c| {
                    // The even mix runs through the two other corners.
                    const l = @max(1e-6, @sqrt(w * w + h * h));
                    x = c[0] * h / l;
                    y = c[1] * w / l;
                } else {
                    const a = @mod(g.angle, 360) * std.math.pi / 180;
                    x = @sin(a);
                    y = -@cos(a);
                }
                full = @max(1e-3, @abs(w * x) + @abs(h * y));
                out.dx = x / full;
                out.dy = y / full;
            },
            .radial => {
                out.cx = g.pos[0].resolve(w);
                out.cy = g.pos[1].resolve(h);
                const near_x = @min(@abs(out.cx), @abs(w - out.cx));
                const far_x = @max(@abs(out.cx), @abs(w - out.cx));
                const near_y = @min(@abs(out.cy), @abs(h - out.cy));
                const far_y = @max(@abs(out.cy), @abs(h - out.cy));
                const closest = g.extent == .closest_side or g.extent == .closest_corner;
                const x = if (closest) near_x else far_x;
                const y = if (closest) near_y else far_y;
                const sides = g.extent == .closest_side or g.extent == .farthest_side;
                if (g.size) |s| {
                    out.rx = s[0].resolve(w);
                    out.ry = if (g.circle) out.rx else s[1].resolve(h);
                } else if (g.circle) {
                    out.rx = if (!sides) @sqrt(x * x + y * y) else if (closest) @min(x, y) else @max(x, y);
                    out.ry = out.rx;
                } else {
                    // An ellipse through the corner keeps the shape it has at the sides.
                    const k: f32 = if (sides) 1 else @sqrt(2.0);
                    out.rx = x * k;
                    out.ry = y * k;
                }
                out.rx = @max(out.rx, 1e-3);
                out.ry = @max(out.ry, 1e-3);
                full = out.rx;
            },
            .conic => {
                out.cx = g.pos[0].resolve(w);
                out.cy = g.pos[1].resolve(h);
                out.turn = @mod(g.angle, 360) / 360;
            },
        }
        // Stops without a place spread evenly between their neighbours.
        const n = g.stops.len;
        var at: [effects.limits.max_stops]f32 = undefined;
        const missing = std.math.inf(f32);
        for (g.stops, 0..) |s, i| {
            at[i] = if (s.at) |l| l.resolve(full) / full else if (i == 0) 0 else if (i + 1 == n) 1 else missing;
        }
        var i: usize = 1;
        while (i < n) : (i += 1) {
            if (at[i] != missing) {
                at[i] = @max(at[i], at[i - 1]);
                continue;
            }
            var j = i;
            while (at[j] == missing) j += 1;
            at[i] = at[i - 1] + (@max(at[j], at[i - 1]) - at[i - 1]) / @as(f32, @floatFromInt(j - i + 1));
        }
        for (g.stops, at[0..n]) |s, a| out.ramp.add(a, colorOf(ctx, s.color));
    }

    pub fn along(f: *const Fitted, x: f32, y: f32) f32 {
        const dx = x - f.cx;
        const dy = y - f.cy;
        return switch (f.kind) {
            .linear => dx * f.dx + dy * f.dy + 0.5,
            .radial => @sqrt((dx / f.rx) * (dx / f.rx) + (dy / f.ry) * (dy / f.ry)),
            .conic => @mod(std.math.atan2(dx, -dy) / (2 * std.math.pi) - f.turn, 1),
        };
    }
};

const testing = std.testing;

fn plain(_: void, c: values.ColorValue) Color {
    return c.rgba;
}

fn seen(g: *const Gradient, w: f32, h: f32, x: f32, y: f32) [4]u8 {
    var f: Fitted = undefined;
    f.init(g, w, h, {}, plain);
    var hint: usize = 0;
    const p = f.ramp.look(f.along(x, y), &hint);
    return .{ zr.color.red(p), zr.color.green(p), zr.color.blue(p), zr.color.alpha(p) };
}

test "gradients at places worked out by hand" {
    const red: values.ColorValue = .{ .rgba = .{ .r = 255 } };
    const blue: values.ColorValue = .{ .rgba = .{ .b = 255 } };
    const clear: values.ColorValue = .{ .rgba = Color.transparent };
    const two = [_]Gradient.Stop{ .{ .color = red }, .{ .color = blue } };
    // Half way, sRGB mixing gives 50 % of each.
    try testing.expectEqual([4]u8{ 128, 0, 128, 255 }, seen(&.{ .angle = 90, .stops = &two }, 100, 40, 50, 7));
    // `to top right` on a wide box: the top left and bottom right corners are the even mix.
    const corner: Gradient = .{ .corner = .{ 1, -1 }, .stops = &two };
    try testing.expectEqual([4]u8{ 128, 0, 128, 255 }, seen(&corner, 300, 40, 0, 0));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, seen(&corner, 300, 40, 300, 0));
    // Fading to transparent keeps the hue: premultiplied half red.
    const fade = [_]Gradient.Stop{ .{ .color = red }, .{ .color = clear } };
    try testing.expectEqual([4]u8{ 128, 0, 0, 128 }, seen(&.{ .stops = &fade }, 10, 100, 5, 50));
    // SVG mixes colour and alpha apart: half way from clear white to solid black is grey at half.
    var apart: Ramp = .{ .apart = true };
    apart.add(0, .{ .r = 255, .g = 255, .b = 255, .a = 0 });
    apart.add(1, Color.black);
    var h: usize = 0;
    try testing.expectEqual(@as(u32, 0x80404040), apart.look(0.5, &h));
    // Red to blue in Oklab: the middle by CSS Color 4 is about rgb(140 83 162).
    const mid = seen(&.{ .oklab = true, .stops = &two }, 10, 100, 5, 50);
    for ([3]u8{ 140, 83, 162 }, mid[0..3]) |want, got| try testing.expect(@abs(@as(i32, want) - got) <= 2);
    // A circle to the farthest corner, and a quarter of a cone.
    const circle: Gradient = .{ .kind = .radial, .circle = true, .stops = &two };
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, seen(&circle, 60, 80, 0, 0));
    try testing.expectEqual([4]u8{ 128, 0, 128, 255 }, seen(&circle, 60, 80, 55, 40));
    try testing.expectEqual([4]u8{ 191, 0, 64, 255 }, seen(&.{ .kind = .conic, .angle = 0, .stops = &two }, 100, 100, 90, 50));
    // Hard stripes of ten pixels, repeated.
    const stripes = [_]Gradient.Stop{ .{ .color = red, .at = .{ .px = 0 } }, .{ .color = red, .at = .{ .px = 10 } }, .{ .color = blue, .at = .{ .px = 10 } }, .{ .color = blue, .at = .{ .px = 20 } } };
    const s: Gradient = .{ .angle = 90, .repeating = true, .stops = &stripes };
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, seen(&s, 100, 10, 45, 5));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, seen(&s, 100, 10, 55, 5));
}
