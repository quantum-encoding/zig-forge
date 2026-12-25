//! Horizontal super-resolution (AV1 spec section 7.16) and loop restoration (7.17).

const std = @import("std");
const t = @import("tables.zig");
const header = @import("header.zig");
const frame = @import("frame.zig");
const Frame = frame.Frame;

/// upscaling process for one plane; `src_w` is its coded width, `dst_w` the upscaled one, and
/// `decoded_w` the width in whole 4x4 units, whose samples the filter may still read.
pub fn upscalePlane(src: *const frame.Plane, dst: *frame.Plane, src_w: usize, decoded_w: usize, dst_w: usize, height: usize, bit_depth: u4) void {
    const down: i32 = @intCast(src_w);
    const up: i32 = @intCast(dst_w);
    const step = @divTrunc((down << 14) + @divTrunc(up, 2), up);
    const err = up * step - (down << 14);
    const initial = (@divTrunc(-((up - down) << 13) + @divTrunc(up, 2), up) + 128 - @divTrunc(err, 2)) & 0x3fff;
    const max_x: i32 = @intCast(decoded_w - 1);
    const max = (@as(i32, 1) << bit_depth) - 1;
    for (0..height) |y| {
        const in = src.data[y * src.stride ..][0..decoded_w];
        var pos: i32 = -(1 << 14) + initial;
        for (dst.data[y * dst.stride ..][0..dst_w]) |*o| {
            const px = pos >> 14;
            const taps = &t.upscale_filter[@intCast((pos & 0x3fff) >> 8)];
            var sum: i32 = 64;
            for (taps, 0..) |tap, k| sum += tap * @as(i32, in[@intCast(std.math.clamp(px + @as(i32, @intCast(k)) - 3, 0, max_x))]);
            o.* = @intCast(std.math.clamp(sum >> 7, 0, max));
            pos += step;
        }
    }
}

/// count_units_in_frame( ).
pub fn countUnits(unit: u32, size: u32) u32 {
    return @max((size + (unit >> 1)) / unit, 1);
}

const max_unit_w = 64;
const stripe_h = 64;
/// Filter support on each side: three samples for the Wiener filter, and for the box filter's
/// radius of two plus one.
const border = 3;
const win_stride = max_unit_w + 2 * border + 10;
const Window = [(stripe_h + 2 * border) * win_stride]u16;

/// Restores the stripe that starts at luma row `64 * stripe - 8`. `cdef` holds the filtered
/// samples, `deblocked` the ones before CDEF, used above and below the stripe.
pub fn restoreStripe(f: *const Frame, stripe: usize, deblocked: *const frame.Planes, cdef: *const frame.Planes, dst: *frame.Planes) void {
    const size = f.hdr.size;
    for (0..f.num_planes) |plane| {
        const kind = f.hdr.lr.type[plane];
        if (kind == .none) continue;
        const sx: u1 = if (plane > 0) f.ss_x else 0;
        const sy: u1 = if (plane > 0) f.ss_y else 0;
        const plane_w = (@as(usize, size.upscaled_width) + sx) >> sx;
        const plane_h = (@as(usize, size.frame_height) + sy) >> sy;
        const start = (@as(isize, @intCast(stripe)) * 64 - 8) >> sy;
        const end = start + (@as(isize, 64) >> sy);
        const y0: usize = @intCast(@max(start, 0));
        const y1: usize = @min(@as(usize, @intCast(end)), plane_h);
        if (y0 >= y1) continue;
        const log2 = f.hdr.lr.size_log2[plane];
        const unit_row = @min(f.lr_rows[plane] - 1, ((stripe * 64) >> sy) >> log2);
        var x: usize = 0;
        while (x < plane_w) {
            const unit_col = @min(f.lr_cols[plane] - 1, x >> log2);
            const unit_end = if (unit_col == f.lr_cols[plane] - 1) plane_w else (unit_col + 1) << log2;
            const w = @min(max_unit_w, unit_end - x);
            const unit = &f.lr_units[plane][unit_row * f.lr_cols[plane] + unit_col];
            if (unit.type != .none) {
                var win: Window = undefined;
                gather(&win, &deblocked[plane], &cdef[plane], x, y0, w, y1 - y0, plane_w, plane_h, start, end);
                const p = &dst[plane];
                const out = p.data[y0 * p.stride + x ..];
                if (unit.type == .wiener) {
                    wiener(out, p.stride, &win, w, y1 - y0, unit, f.bit_depth);
                } else {
                    selfGuided(out, p.stride, &win, w, y1 - y0, unit, f.bit_depth);
                }
            }
            x += w;
        }
    }
}

/// get source sample process, for a whole block and its border.
fn gather(win: *Window, deblocked: *const frame.Plane, cdef: *const frame.Plane, x: usize, y: usize, w: usize, h: usize, plane_w: usize, plane_h: usize, start: isize, end: isize) void {
    const left = @min(x, border);
    const right = @min(plane_w - x - w, border);
    for (0..h + 2 * border) |i| {
        var sy = std.math.clamp(@as(isize, @intCast(y + i)) - border, 0, @as(isize, @intCast(plane_h)) - 1);
        var from = cdef;
        if (sy < start) {
            sy = @max(start - 2, sy);
            from = deblocked;
        } else if (sy >= end) {
            sy = @min(end + 1, sy);
            from = deblocked;
        }
        const row = from.data[@as(usize, @intCast(sy)) * from.stride + x - left ..][0 .. left + w + right];
        const out = win[i * win_stride ..][0 .. w + 2 * border];
        @memset(out[0 .. border - left], row[0]);
        @memcpy(out[border - left ..][0..row.len], row);
        @memset(out[border + w + right ..], row[row.len - 1]);
    }
}

fn wiener(dst: []u16, stride: usize, win: *const Window, w: usize, h: usize, unit: *const frame.LrUnit, bit_depth: u4) void {
    var filters: [2][7]i32 = undefined;
    for (&filters, unit.wiener) |*fl, coef| {
        fl[3] = 128;
        for (coef, 0..) |c, i| {
            fl[i] = c;
            fl[6 - i] = c;
            fl[3] -= 2 * @as(i32, c);
        }
    }
    const vf = &filters[0];
    const hf = &filters[1];
    const offset = @as(i32, 1) << (bit_depth + 3);
    const limit = (@as(i32, 1) << (@as(u5, bit_depth) + 5)) - 1;
    var tmp: [(stripe_h + 6) * max_unit_w]i32 = undefined;
    for (0..h + 6) |i| {
        const src = win[i * win_stride ..][0 .. w + 6];
        for (tmp[i * max_unit_w ..][0..w], 0..) |*o, j| {
            var s: i32 = 4;
            for (hf, src[j..][0..7]) |c, v| s += c * v;
            o.* = std.math.clamp(s >> 3, -offset, limit - offset);
        }
    }
    const max = (@as(i32, 1) << bit_depth) - 1;
    for (0..h) |i| {
        for (dst[i * stride ..][0..w], 0..) |*o, j| {
            var s: i32 = 1 << 10;
            for (vf, 0..) |c, k| s += c * tmp[(i + k) * max_unit_w + j];
            o.* = @intCast(std.math.clamp(s >> 11, 0, max));
        }
    }
}

const box_stride = max_unit_w + 2;
const Box = [(stripe_h + 2) * box_stride]i32;

/// box filter process: fills `out` with F, `max_unit_w` samples per row.
fn boxFilter(out: *[stripe_h * max_unit_w]i32, win: *const Window, w: usize, h: usize, set: usize, comptime pass: u1, bit_depth: u4) void {
    const r: usize = if (pass == 0) 2 else 1;
    const eps: u32 = t.sgr_params[set][@as(usize, pass) * 2 + 1];
    const n: u32 = (2 * r + 1) * (2 * r + 1);
    const n2e = n * n * eps;
    const s: u64 = ((1 << 20) + n2e / 2) / n2e;
    const one_over_n: u32 = ((1 << 12) + n / 2) / n;
    const shift: u5 = @as(u5, bit_depth) - 8;
    const rnd = (@as(u32, 1) << shift) >> 1;
    const rnd2 = (@as(u32, 1) << (2 * shift)) >> 1;
    var a: Box = undefined;
    var b: Box = undefined;
    // Row and column i, j of A and B stand for the specification's i - 1, j - 1. The first pass
    // uses only its odd rows, which are the even ones here.
    var i: usize = 0;
    while (i < h + 2) : (i += if (pass == 0) 2 else 1) {
        var col_sq: [max_unit_w + 2 * border]u32 = @splat(0);
        var col: [max_unit_w + 2 * border]u32 = @splat(0);
        for (0..2 * r + 1) |dy| {
            const src = win[(i + border - 1 - r + dy) * win_stride ..][0 .. w + 2 * border];
            for (col_sq[0..src.len], col[0..src.len], src) |*q, *c, v| {
                q.* += @as(u32, v) * v;
                c.* += v;
            }
        }
        for (0..w + 2) |j| {
            var sq: u32 = 0;
            var sum: u32 = 0;
            for (0..2 * r + 1) |dx| {
                sq += col_sq[j + border - 1 - r + dx];
                sum += col[j + border - 1 - r + dx];
            }
            const aa = (sq + rnd2) >> (2 * shift);
            const d = (sum + rnd) >> shift;
            const p: u64 = (aa * n) -| (d * d);
            const z = (p * s + (1 << 19)) >> 20;
            const a2: u32 = if (z >= 255) 256 else if (z == 0) 1 else @intCast(((z << 8) + z / 2) / (z + 1));
            a[i * box_stride + j] = @intCast(a2);
            b[i * box_stride + j] = @intCast(((256 - a2) * sum * one_over_n + (1 << 11)) >> 12);
        }
    }
    for (0..h) |y| {
        const src = win[(y + border) * win_stride + border ..][0..w];
        const row = out[y * max_unit_w ..][0..w];
        const at = (y + 1) * box_stride;
        for (row, src, 1..) |*o, px, x| {
            var sa: i32 = 0;
            var sb: i32 = 0;
            var bits: u5 = 5;
            if (pass == 0) {
                if (y & 1 == 1) {
                    bits = 4;
                    sa = 6 * a[at + x] + 5 * (a[at + x - 1] + a[at + x + 1]);
                    sb = 6 * b[at + x] + 5 * (b[at + x - 1] + b[at + x + 1]);
                } else {
                    for ([_]usize{ at - box_stride, at + box_stride }) |q| {
                        sa += 6 * a[q + x] + 5 * (a[q + x - 1] + a[q + x + 1]);
                        sb += 6 * b[q + x] + 5 * (b[q + x - 1] + b[q + x + 1]);
                    }
                }
            } else {
                const u = at - box_stride;
                const d = at + box_stride;
                sa = 4 * (a[at + x] + a[at + x - 1] + a[at + x + 1] + a[u + x] + a[d + x]) +
                    3 * (a[u + x - 1] + a[u + x + 1] + a[d + x - 1] + a[d + x + 1]);
                sb = 4 * (b[at + x] + b[at + x - 1] + b[at + x + 1] + b[u + x] + b[d + x]) +
                    3 * (b[u + x - 1] + b[u + x + 1] + b[d + x - 1] + b[d + x + 1]);
            }
            const v = sa * px + sb;
            const sh = 8 + bits - 4;
            o.* = (v + (@as(i32, 1) << (sh - 1))) >> sh;
        }
    }
}

fn selfGuided(dst: []u16, stride: usize, win: *const Window, w: usize, h: usize, unit: *const frame.LrUnit, bit_depth: u4) void {
    var flt: [2][stripe_h * max_unit_w]i32 = undefined;
    const set: usize = unit.sgr_set;
    const has0 = t.sgr_params[set][0] != 0;
    const has1 = t.sgr_params[set][2] != 0;
    if (has0) boxFilter(&flt[0], win, w, h, set, 0, bit_depth);
    if (has1) boxFilter(&flt[1], win, w, h, set, 1, bit_depth);
    const w0: i32 = unit.sgr_xqd[0];
    const w1: i32 = unit.sgr_xqd[1];
    const w2 = 128 - w0 - w1;
    const max = (@as(i32, 1) << bit_depth) - 1;
    for (0..h) |i| {
        const src = win[(i + border) * win_stride + border ..][0..w];
        for (dst[i * stride ..][0..w], src, 0..) |*o, px, j| {
            const u = @as(i32, px) << 4;
            var v = w1 * u;
            v += w0 * (if (has0) flt[0][i * max_unit_w + j] else u);
            v += w2 * (if (has1) flt[1][i * max_unit_w + j] else u);
            o.* = @intCast(std.math.clamp((v + (1 << 10)) >> 11, 0, max));
        }
    }
}
