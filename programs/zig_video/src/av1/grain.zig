//! Film grain synthesis (AV1 spec section 7.18.3). Works on a copy of the decoded picture: grain
//! is never part of what later frames predict from.

const std = @import("std");
const Allocator = std.mem.Allocator;
const t = @import("tables.zig");
const header = @import("header.zig");
const frame = @import("frame.zig");

const Random = struct {
    r: u16,

    fn next(self: *Random, bits: u4) u16 {
        const r = self.r;
        const bit = (r ^ (r >> 1) ^ (r >> 3) ^ (r >> 12)) & 1;
        self.r = (r >> 1) | (bit << 15);
        return (self.r >> @intCast(@as(u5, 16) - bits)) & ((@as(u16, 1) << bits) - 1);
    }
};

const grain_w = 82;
const grain_h = 73;
const Grain = [grain_h][grain_w]i32;

inline fn round2(v: i32, bits: u5) i32 {
    return if (bits == 0) v else (v + (@as(i32, 1) << (bits - 1))) >> bits;
}

const Synth = struct {
    g: *const header.FilmGrain,
    color: header.ColorConfig,
    min: i32,
    max: i32,
    luma: Grain = undefined,
    chroma: [2]Grain = undefined,
    lut: [3][257]i32 = undefined,

    fn whiteNoise(self: *const Synth, out: *Grain, seed: u16, w: usize, h: usize, on: bool) void {
        const shift = 12 - @as(u5, self.color.bit_depth) + self.g.grain_scale_shift;
        var rnd: Random = .{ .r = seed };
        for (out[0..h]) |*row| for (row[0..w]) |*v| {
            v.* = if (on) round2(t.gaussian_sequence[rnd.next(11)], shift) else 0;
        };
    }

    fn generate(self: *Synth) void {
        const g = self.g;
        const c = self.color;
        self.whiteNoise(&self.luma, g.grain_seed, grain_w, grain_h, g.num_y_points > 0);
        const lag: usize = g.ar_coeff_lag;
        const shift = @as(u5, g.ar_coeff_shift_minus_6) + 6;
        if (g.num_y_points > 0) for (3..grain_h) |y| for (3..grain_w - 3) |x| {
            const s = autoRegress(&self.luma, x, y, lag, &g.ar_coeffs_y);
            self.luma[y][x] = std.math.clamp(self.luma[y][x] + round2(s, shift), self.min, self.max);
        };
        if (c.mono_chrome) return;
        const cw: usize = if (c.subsampling_x == 1) 44 else 82;
        const ch: usize = if (c.subsampling_y == 1) 38 else 73;
        const on = [2]bool{ g.num_cb_points > 0 or g.chroma_scaling_from_luma, g.num_cr_points > 0 or g.chroma_scaling_from_luma };
        const coefs = [2]*const [25]i16{ &g.ar_coeffs_cb, &g.ar_coeffs_cr };
        for (&self.chroma, [2]u16{ 0xb524, 0x49d8 }, on, coefs) |*grain, mask, enabled, ar| {
            self.whiteNoise(grain, g.grain_seed ^ mask, cw, ch, enabled);
            if (!enabled) continue;
            const luma_coef: i32 = ar[2 * lag * (lag + 1)];
            for (3..ch) |y| for (3..cw - 3) |x| {
                var s = autoRegress(grain, x, y, lag, ar);
                if (g.num_y_points > 0) {
                    const lx = ((x - 3) << c.subsampling_x) + 3;
                    const ly = ((y - 3) << c.subsampling_y) + 3;
                    var luma: i32 = 0;
                    for (0..@as(usize, c.subsampling_y) + 1) |i| for (0..@as(usize, c.subsampling_x) + 1) |j| {
                        luma += self.luma[ly + i][lx + j];
                    };
                    s += round2(luma, @as(u5, c.subsampling_x) + c.subsampling_y) * luma_coef;
                }
                grain[y][x] = std.math.clamp(grain[y][x] + round2(s, shift), self.min, self.max);
            };
        }
    }

    /// The weighted sum of the samples before (x, y) in raster order.
    fn autoRegress(grain: *const Grain, x: usize, y: usize, lag: usize, coefs: []const i16) i32 {
        var s: i32 = 0;
        var pos: usize = 0;
        for (0..lag + 1) |dr| {
            const width = if (dr == lag) lag else 2 * lag + 1;
            for (0..width) |dc| {
                s += grain[y + dr - lag][x + dc - lag] * coefs[pos];
                pos += 1;
            }
        }
        return s;
    }

    fn scaling(out: *[257]i32, points: []const header.GrainPoint) void {
        if (points.len == 0) {
            @memset(out, 0);
            return;
        }
        @memset(out[0..points[0].value], points[0].scaling);
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            const dx = @as(i32, b.value) - a.value;
            const delta = (@as(i32, b.scaling) - a.scaling) * @divTrunc(65536 + (dx >> 1), dx);
            for (0..@intCast(dx)) |x| out[a.value + x] = a.scaling + ((@as(i32, @intCast(x)) * delta + 32768) >> 16);
        }
        const last = points[points.len - 1];
        @memset(out[last.value..], last.scaling);
    }

    inline fn scaleLut(lut: *const [257]i32, index: u32, shift: u4) i32 {
        const x = index >> shift;
        const rem: i32 = @intCast(index - (x << shift));
        // Entry 256 repeats entry 255.
        return lut[x] + round2((lut[x + 1] - lut[x]) * rem, shift);
    }
};

/// Writes `src` with grain into `dst`; both have the picture's visible size.
pub fn apply(gpa: Allocator, src: *const frame.Planes, dst: *frame.Planes, g: *const header.FilmGrain, color: header.ColorConfig) Allocator.Error!void {
    const center = @as(i32, 128) << (color.bit_depth - 8);
    const s = try gpa.create(Synth);
    defer gpa.destroy(s);
    s.* = .{ .g = g, .color = color, .min = -center, .max = (@as(i32, 256) << (color.bit_depth - 8)) - 1 - center };
    s.generate();
    const y_points = g.y_points[0..g.num_y_points];
    Synth.scaling(&s.lut[0], y_points);
    Synth.scaling(&s.lut[1], if (g.chroma_scaling_from_luma) y_points else g.cb_points[0..g.num_cb_points]);
    Synth.scaling(&s.lut[2], if (g.chroma_scaling_from_luma) y_points else g.cr_points[0..g.num_cr_points]);

    const w = src[0].width;
    const h = src[0].height;
    const num_planes = color.numPlanes();
    // Noise for the current and the previous 32-row stripe, 34 rows each.
    const stripe_w = w + 34;
    const noise = try gpa.alloc(i32, 2 * 3 * 34 * stripe_w);
    defer gpa.free(noise);

    var num: usize = 0;
    while (num * 32 < h) : (num += 1) {
        const cur = noise[(num & 1) * 3 * 34 * stripe_w ..][0 .. 3 * 34 * stripe_w];
        const prev = noise[(1 - (num & 1)) * 3 * 34 * stripe_w ..][0 .. 3 * 34 * stripe_w];
        noiseStripe(s, cur, stripe_w, num, w, num_planes);
        // Chroma first: it reads the luma samples before they get grain.
        var plane = num_planes;
        while (plane > 0) {
            plane -= 1;
            const sy: u1 = if (plane > 0) color.subsampling_y else 0;
            const rows = @as(usize, 32) >> sy;
            const y0 = num * rows;
            for (y0..@min(y0 + rows, src[plane].height)) |y| {
                const i = y - y0;
                const row = cur[(plane * 34 + i) * stripe_w ..][0..src[plane].width];
                if (g.overlap_flag and num > 0 and i < @as(usize, 2) >> sy) {
                    const old = prev[(plane * 34 + i + rows) * stripe_w ..][0..row.len];
                    const k: [2]i32 = if (sy == 1) .{ 23, 22 } else if (i == 0) .{ 27, 17 } else .{ 17, 27 };
                    for (row, old) |*v, o| v.* = std.math.clamp(round2(o * k[0] + v.* * k[1], 5), s.min, s.max);
                }
                blendRow(s, src, dst, plane, y, row);
            }
        }
    }
}

fn noiseStripe(s: *const Synth, out: []i32, stripe_w: usize, num: usize, w: usize, num_planes: usize) void {
    const g = s.g;
    var rnd: Random = .{ .r = g.grain_seed };
    rnd.r ^= @as(u16, @intCast((num * 37 + 178) & 255)) << 8;
    rnd.r ^= @intCast((num * 173 + 105) & 255);
    var x: usize = 0;
    while (x < (w + 1) / 2) : (x += 16) {
        const r = rnd.next(8);
        const off_x: usize = r >> 4;
        const off_y: usize = r & 15;
        for (0..num_planes) |plane| {
            const sx: u1 = if (plane > 0) s.color.subsampling_x else 0;
            const sy: u1 = if (plane > 0) s.color.subsampling_y else 0;
            const grain = if (plane == 0) &s.luma else &s.chroma[plane - 1];
            const gx = if (sx == 1) 6 + off_x else 9 + off_x * 2;
            const gy = if (sy == 1) 6 + off_y else 9 + off_y * 2;
            const at = if (sx == 1) x else x * 2;
            for (0..@as(usize, 34) >> sy) |i| {
                const row = out[(plane * 34 + i) * stripe_w ..][0..stripe_w];
                const n = @min(@as(usize, 34) >> sx, stripe_w - at);
                for (row[at..][0..n], grain[gy + i][gx..][0..n], 0..) |*o, v, j| {
                    if (g.overlap_flag and x > 0 and j < @as(usize, 2) >> sx) {
                        const k: [2]i32 = if (sx == 1) .{ 23, 22 } else if (j == 0) .{ 27, 17 } else .{ 17, 27 };
                        o.* = std.math.clamp(round2(o.* * k[0] + v * k[1], 5), s.min, s.max);
                    } else o.* = v;
                }
            }
        }
    }
}

fn blendRow(s: *const Synth, src: *const frame.Planes, dst: *frame.Planes, plane: usize, y: usize, noise: []const i32) void {
    const g = s.g;
    const c = s.color;
    const in = src[plane].row(y);
    const out = dst[plane].row(y);
    const points = switch (plane) {
        0 => g.num_y_points,
        1 => g.num_cb_points,
        else => g.num_cr_points,
    };
    if (points == 0 and !(plane > 0 and g.chroma_scaling_from_luma)) {
        @memcpy(out, in);
        return;
    }
    const bs: u4 = c.bit_depth - 8;
    const full = (@as(i32, 256) << bs) - 1;
    const restricted = g.clip_to_restricted_range;
    const lo: i32 = if (restricted) @as(i32, 16) << bs else 0;
    const top: i32 = if (plane == 0 or c.matrix_coefficients == 0) 235 else 240;
    const hi: i32 = if (restricted) top << bs else full;
    const shift = @as(u5, g.grain_scaling_minus_8) + 8;
    const lut = &s.lut[plane];
    if (plane == 0) {
        for (out, in, noise) |*o, v, n| o.* = @intCast(std.math.clamp(v + round2(Synth.scaleLut(lut, v, bs) * n, shift), lo, hi));
        return;
    }
    const luma = src[0].row(y << c.subsampling_y);
    const mult: i32 = @as(i32, if (plane == 1) g.cb_mult else g.cr_mult) - 128;
    const luma_mult: i32 = @as(i32, if (plane == 1) g.cb_luma_mult else g.cr_luma_mult) - 128;
    const offset: i32 = (@as(i32, if (plane == 1) g.cb_offset else g.cr_offset) - 256) << bs;
    for (out, in, noise, 0..) |*o, v, n, x| {
        const lx = x << c.subsampling_x;
        const avg: i32 = if (c.subsampling_x == 1)
            (@as(i32, luma[lx]) + luma[@min(lx + 1, luma.len - 1)] + 1) >> 1
        else
            luma[lx];
        const merged: u32 = @intCast(if (g.chroma_scaling_from_luma)
            avg
        else
            std.math.clamp(((avg * luma_mult + v * mult) >> 6) + offset, 0, full));
        o.* = @intCast(std.math.clamp(v + round2(Synth.scaleLut(lut, merged, bs) * n, shift), lo, hi));
    }
}
