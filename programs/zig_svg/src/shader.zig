//! The colour of each pixel: gradients and pictures, one row at a time, in premultiplied ARGB.

const std = @import("std");
const zr = @import("zraster");
const geom = @import("geom.zig");
const Color = @import("values.zig").Color;
const Matrix = geom.Matrix;
const Pixel = zr.Pixel;

pub const Spread = enum { pad, reflect, repeat };

pub const Stop = struct {
    at: f32,
    /// Red, green, blue, alpha from 0 to 1, alpha not multiplied in.
    c: [4]f32,
};

pub const Shader = union(enum) {
    solid: Pixel,
    linear: Linear,
    radial: Radial,
    bitmap: Bitmap,

    /// Colours of the pixels from (x, y) on, by their centres.
    pub fn row(s: *const Shader, x: i32, y: i32, out: []Pixel) void {
        switch (s.*) {
            .solid => |p| @memset(out, p),
            inline else => |*g| {
                const from: geom.Point = .{ .x = @as(f64, @floatFromInt(x)) + 0.5, .y = @as(f64, @floatFromInt(y)) + 0.5 };
                const p = g.back.apply(from);
                for (out, 0..) |*o, i| {
                    const k: f64 = @floatFromInt(i);
                    o.* = g.at(p.x + g.back.a * k, p.y + g.back.b * k);
                }
            },
        }
    }
};

pub fn solid(c: Color, alpha: f64) Pixel {
    const a = @round(std.math.clamp(c.a * alpha, 0, 1) * 255);
    return zr.color.premultiply(c.r, c.g, c.b, @intFromFloat(a));
}

pub const Ramp = struct {
    stops: []const Stop,
    spread: Spread,

    fn at(r: Ramp, t_in: f64) Pixel {
        var t: f32 = @floatCast(std.math.clamp(t_in, -1e9, 1e9));
        switch (r.spread) {
            .pad => t = std.math.clamp(t, 0, 1),
            .repeat => t -= @floor(t),
            .reflect => {
                const u = t - 2 * @floor(t / 2);
                t = if (u > 1) 2 - u else u;
            },
        }
        const s = r.stops;
        if (t <= s[0].at) return pack(s[0].c);
        // The last stop at or before t.
        var lo: usize = 0;
        var hi: usize = s.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (s[mid].at <= t) lo = mid else hi = mid;
        }
        if (hi == s.len) return pack(s[lo].c);
        const k = (t - s[lo].at) / (s[hi].at - s[lo].at);
        var c: [4]f32 = undefined;
        for (&c, s[lo].c, s[hi].c) |*o, a, b| o.* = a + (b - a) * k;
        return pack(c);
    }
};

fn pack(c: [4]f32) Pixel {
    const a = std.math.clamp(c[3], 0, 1);
    return zr.color.pack(unit(a), unit(c[0] * a), unit(c[1] * a), unit(c[2] * a));
}

fn unit(v: f32) u8 {
    // Also right for a value that is not a number.
    return @intFromFloat(@max(0, @min(1, v)) * 255 + 0.5);
}

/// From (0, 0) to (1, 0) in its own space.
pub const Linear = struct {
    back: Matrix,
    ramp: Ramp,

    fn at(g: *const Linear, x: f64, _: f64) Pixel {
        return g.ramp.at(x);
    }
};

/// Circles growing from (fx, fy, fr) to (cx, cy, r).
pub const Radial = struct {
    back: Matrix,
    ramp: Ramp,
    fx: f64,
    fy: f64,
    fr: f64,
    dx: f64,
    dy: f64,
    dr: f64,

    /// The largest t whose circle goes through the point and has a radius that is not negative.
    fn at(g: *const Radial, x: f64, y: f64) Pixel {
        const px = x - g.fx;
        const py = y - g.fy;
        const a = g.dx * g.dx + g.dy * g.dy - g.dr * g.dr;
        const b = px * g.dx + py * g.dy + g.fr * g.dr;
        const c = px * px + py * py - g.fr * g.fr;
        var roots: [2]f64 = undefined;
        if (@abs(a) < 1e-9 * (g.dr * g.dr)) {
            if (b == 0) return 0;
            roots = @splat(c / (2 * b));
        } else {
            const disc = b * b - a * c;
            if (disc < 0) return 0;
            const q = @sqrt(disc);
            roots = .{ (b + q) / a, (b - q) / a };
            if (roots[0] < roots[1]) std.mem.swap(f64, &roots[0], &roots[1]);
        }
        for (roots) |t| if (g.fr + t * g.dr >= 0) return g.ramp.at(t);
        return 0;
    }
};

pub const Filter = enum { nearest, bilinear, bicubic };

pub const Bitmap = struct {
    back: Matrix,
    pixels: []const Pixel,
    w: u32,
    h: u32,
    repeat: bool,
    filter: Filter,
    alpha: f32 = 1,

    fn index(b: *const Bitmap, v: f64, size: u32) u32 {
        const s: f64 = @floatFromInt(size);
        // Also right for a value that is not a number.
        if (!(v >= 0 and v < s)) {
            if (!b.repeat) return if (v >= s) size - 1 else 0;
            const m = v - @floor(v / s) * s;
            return if (m >= 0 and m < s) @intFromFloat(m) else 0;
        }
        return @intFromFloat(v);
    }

    fn get(b: *const Bitmap, x: f64, y: f64) @Vector(4, f32) {
        const p = b.pixels[@as(usize, b.index(y, b.h)) * b.w + b.index(x, b.w)];
        const bytes: @Vector(4, u8) = @bitCast(p);
        return @floatFromInt(bytes);
    }

    fn at(b: *const Bitmap, x: f64, y: f64) Pixel {
        var sum: @Vector(4, f32) = @splat(0);
        switch (b.filter) {
            .nearest => sum = b.get(x, y),
            .bilinear => {
                const fx: f32 = @floatCast(x + 0.5 - @floor(x + 0.5));
                const fy: f32 = @floatCast(y + 0.5 - @floor(y + 0.5));
                const wx = [2]f32{ 1 - fx, fx };
                const wy = [2]f32{ 1 - fy, fy };
                for (wy, 0..) |ky, j| for (wx, 0..) |kx, i| {
                    const o: f64 = -0.5;
                    sum += b.get(x + o + @as(f64, @floatFromInt(i)), y + o + @as(f64, @floatFromInt(j))) * @as(@Vector(4, f32), @splat(kx * ky));
                };
            },
            .bicubic => {
                const wx = weights(@floatCast(x + 0.5 - @floor(x + 0.5)));
                const wy = weights(@floatCast(y + 0.5 - @floor(y + 0.5)));
                for (wy, 0..) |ky, j| for (wx, 0..) |kx, i| {
                    const o: f64 = -1.5;
                    sum += b.get(x + o + @as(f64, @floatFromInt(i)), y + o + @as(f64, @floatFromInt(j))) * @as(@Vector(4, f32), @splat(kx * ky));
                };
            },
        }
        // Blue, green, red, alpha; no colour may pass alpha.
        const zero: @Vector(4, f32) = @splat(0);
        const full: @Vector(4, f32) = @splat(255);
        const v = @min(full, @max(zero, sum)) * @as(@Vector(4, f32), @splat(b.alpha)) + @as(@Vector(4, f32), @splat(0.5));
        const whole: @Vector(4, u8) = @intFromFloat(v);
        return @bitCast(@min(whole, @as(@Vector(4, u8), @splat(whole[3]))));
    }

    /// Mitchell and Netravali's filter with B = C = 1/3.
    fn weights(t: f32) [4]f32 {
        const u = 1 - t;
        return .{ far(u), near(t), near(u), far(t) };
    }
    fn near(t: f32) f32 {
        // 1 - t away from the sample.
        const d = t;
        return (21 * d * d * d - 36 * d * d + 16) / 18;
    }
    fn far(t: f32) f32 {
        return t * t * (7 * t - 6) / 18;
    }
};

// ---- blending -----------------------------------------------------------------------------------

pub const Blend = enum { normal, multiply, screen, overlay, darken, lighten, @"color-dodge", @"color-burn", @"hard-light", @"soft-light", difference, exclusion, hue, saturation, color, luminosity, @"plus-lighter" };

/// `src` over `dst`, both premultiplied, by the formulas of Compositing and Blending Level 1.
pub fn blend(mode: Blend, src: Pixel, dst: Pixel) Pixel {
    if (mode == .normal) return zr.color.over(src, dst);
    const s = split(src);
    const d = split(dst);
    const sa = s[3];
    const da = d[3];
    var out: [4]f32 = undefined;
    out[3] = sa + da - sa * da;
    switch (mode) {
        .hue, .saturation, .color, .luminosity => {
            const cs = straight(s);
            const cb = straight(d);
            const b = switch (mode) {
                .hue => setLum(setSat(cs, sat(cb)), lum(cb)),
                .saturation => setLum(setSat(cb, sat(cs)), lum(cb)),
                .color => setLum(cs, lum(cb)),
                else => setLum(cb, lum(cs)),
            };
            for (0..3) |i| out[i] = s[i] * (1 - da) + d[i] * (1 - sa) + sa * da * b[i];
        },
        .@"plus-lighter" => for (&out, s, d) |*o, x, y| {
            o.* = @min(1, x + y);
        },
        else => {
            const cs = straight(s);
            const cb = straight(d);
            for (0..3) |i| out[i] = s[i] * (1 - da) + d[i] * (1 - sa) + sa * da * separable(mode, cs[i], cb[i]);
        },
    }
    return join(out);
}

fn split(p: Pixel) [4]f32 {
    const k = 1.0 / 255.0;
    return .{ @as(f32, @floatFromInt(zr.color.red(p))) * k, @as(f32, @floatFromInt(zr.color.green(p))) * k, @as(f32, @floatFromInt(zr.color.blue(p))) * k, @as(f32, @floatFromInt(zr.color.alpha(p))) * k };
}

fn straight(c: [4]f32) [3]f32 {
    if (c[3] <= 0) return .{ 0, 0, 0 };
    return .{ @min(1, c[0] / c[3]), @min(1, c[1] / c[3]), @min(1, c[2] / c[3]) };
}

fn join(c: [4]f32) Pixel {
    const a = unit(c[3]);
    return zr.color.pack(a, @min(a, unit(c[0])), @min(a, unit(c[1])), @min(a, unit(c[2])));
}

fn separable(mode: Blend, s: f32, b: f32) f32 {
    return switch (mode) {
        .multiply => s * b,
        .screen => s + b - s * b,
        .overlay => separable(.@"hard-light", b, s),
        .darken => @min(s, b),
        .lighten => @max(s, b),
        .@"color-dodge" => if (b == 0) 0 else if (s >= 1) 1 else @min(1, b / (1 - s)),
        .@"color-burn" => if (b >= 1) 1 else if (s <= 0) 0 else 1 - @min(1, (1 - b) / s),
        .@"hard-light" => if (s <= 0.5) b * 2 * s else b + (2 * s - 1) - b * (2 * s - 1),
        .@"soft-light" => if (s <= 0.5) b - (1 - 2 * s) * b * (1 - b) else b + (2 * s - 1) * ((if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b)) - b),
        .difference => @abs(s - b),
        .exclusion => s + b - 2 * s * b,
        else => unreachable,
    };
}

fn lum(c: [3]f32) f32 {
    return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
}

fn sat(c: [3]f32) f32 {
    return @max(c[0], c[1], c[2]) - @min(c[0], c[1], c[2]);
}

fn setLum(c: [3]f32, l: f32) [3]f32 {
    const d = l - lum(c);
    var out: [3]f32 = .{ c[0] + d, c[1] + d, c[2] + d };
    const y = lum(out);
    const lo = @min(out[0], out[1], out[2]);
    const hi = @max(out[0], out[1], out[2]);
    if (lo < 0) for (&out) |*v| {
        v.* = y + (v.* - y) * y / (y - lo);
    };
    if (hi > 1) for (&out) |*v| {
        v.* = y + (v.* - y) * (1 - y) / (hi - y);
    };
    return out;
}

fn setSat(c: [3]f32, s: f32) [3]f32 {
    const lo = @min(c[0], c[1], c[2]);
    const hi = @max(c[0], c[1], c[2]);
    if (hi <= lo) return .{ 0, 0, 0 };
    return .{ (c[0] - lo) * s / (hi - lo), (c[1] - lo) * s / (hi - lo), (c[2] - lo) * s / (hi - lo) };
}

test "blend: the formulas of Compositing and Blending Level 1, 9.1, worked out by hand" {
    const cases = [_]struct { Blend, f32, f32, f32 }{
        .{ .@"soft-light", 0.25, 0.5, 0.375 }, .{ .@"soft-light", 0.75, 0.5, 0.6036 }, .{ .@"soft-light", 0.75, 0.2, 0.324 },
        .{ .@"color-dodge", 0.5, 0.25, 0.5 },  .{ .@"color-dodge", 1, 0, 0 },          .{ .@"color-burn", 0.5, 0.75, 0.5 },
        .{ .@"color-burn", 0, 1, 1 },          .{ .@"hard-light", 0.25, 0.5, 0.25 },   .{ .@"hard-light", 0.75, 0.5, 0.75 },
        .{ .overlay, 0.5, 0.25, 0.25 },        .{ .exclusion, 0.25, 0.5, 0.5 },        .{ .screen, 0.5, 0.5, 0.75 },
    };
    for (cases) |c| try std.testing.expectApproxEqAbs(c[3], separable(c[0], c[1], c[2]), 1e-4);
}
