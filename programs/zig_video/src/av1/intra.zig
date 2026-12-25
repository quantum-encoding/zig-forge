//! Intra prediction (AV1 spec section 7.11.2), palette (7.11.4) and chroma from luma (7.11.5).

const std = @import("std");
const t = @import("tables.zig");

pub const dc_pred = 0;
pub const v_pred = 1;
pub const h_pred = 2;
pub const d45_pred = 3;
pub const d67_pred = 8;
pub const smooth_pred = 9;
pub const smooth_v_pred = 10;
pub const smooth_h_pred = 11;
pub const paeth_pred = 12;
pub const uv_cfl_pred = 13;

pub fn isDirectional(mode: u8) bool {
    return mode >= v_pred and mode <= d67_pred;
}

pub fn isSmooth(mode: u8) bool {
    return mode >= smooth_pred and mode <= smooth_h_pred;
}

/// Room before index 0 for the corner and for upsampling, and for vector loads.
const pad = 16;
const Edge = [pad + 2 * 128 + 32]u16;

pub const Params = struct {
    /// Sample position of the block in the plane, and the last valid position (maxX, maxY).
    x: usize,
    y: usize,
    max_x: usize,
    max_y: usize,
    log2w: u3,
    log2h: u3,
    have_left: bool,
    have_above: bool,
    have_above_right: bool,
    have_below_left: bool,
    mode: u8,
    /// filter_intra_mode, when recursive filtering is on.
    filter_mode: ?u8 = null,
    angle_delta: i32 = 0,
    enable_edge_filter: bool = false,
    /// Output of the intra filter type process: a neighbour is smooth.
    smooth_neighbour: bool = false,
    bit_depth: u4,
};

/// Predicts one block in place. `plane` is the whole plane with `stride` samples per row.
pub fn predict(plane: []u16, stride: usize, p: Params) void {
    const w = @as(usize, 1) << p.log2w;
    const h = @as(usize, 1) << p.log2h;
    const n = w + h;
    const pos = p.y * stride + p.x;
    var above_buf: Edge = undefined;
    var left_buf: Edge = undefined;
    const above = above_buf[pad..];
    const left = left_buf[pad..];
    const mid = @as(u16, 1) << (p.bit_depth - 1);

    if (p.have_above) {
        const row = plane[pos - stride ..];
        const limit = @min(p.max_x, p.x + (if (p.have_above_right) 2 * w else w) - 1) - p.x;
        const direct = @min(limit + 1, n);
        @memcpy(above[0..direct], row[0..direct]);
        @memset(above[direct..n], row[limit]);
    } else {
        @memset(above[0..n], if (p.have_left) plane[pos - 1] else mid - 1);
    }
    if (p.have_left) {
        const limit = @min(p.max_y, p.y + (if (p.have_below_left) 2 * h else h) - 1) - p.y;
        const direct = @min(limit + 1, n);
        for (left[0..direct], 0..) |*l, i| l.* = plane[pos + i * stride - 1];
        @memset(left[direct..n], left[direct - 1]);
    } else {
        @memset(left[0..n], if (p.have_above) plane[pos - stride] else mid + 1);
    }
    const corner = if (p.have_above and p.have_left)
        plane[pos - stride - 1]
    else if (p.have_above)
        plane[pos - stride]
    else if (p.have_left) plane[pos - 1] else mid;
    above_buf[pad - 1] = corner;
    left_buf[pad - 1] = corner;

    const dst = plane[pos..];
    if (p.filter_mode) |fm| {
        recursive(dst, stride, w, h, above, left, corner, fm, p.bit_depth);
    } else if (isDirectional(p.mode)) {
        directional(dst, stride, w, h, &above_buf, &left_buf, p);
    } else switch (p.mode) {
        smooth_pred, smooth_v_pred, smooth_h_pred => smooth(dst, stride, w, h, above, left, p),
        paeth_pred => paeth(dst, stride, w, h, above, left, corner),
        else => dc(dst, stride, w, h, above, left, p),
    }
}

fn fill(dst: []u16, stride: usize, w: usize, h: usize, v: u16) void {
    for (0..h) |i| @memset(dst[i * stride ..][0..w], v);
}

fn dc(dst: []u16, stride: usize, w: usize, h: usize, above: []const u16, left: []const u16, p: Params) void {
    var sum: u32 = 0;
    if (p.have_left) for (left[0..h]) |v| {
        sum += v;
    };
    if (p.have_above) for (above[0..w]) |v| {
        sum += v;
    };
    const count: u32 = @intCast((if (p.have_left) h else 0) + (if (p.have_above) w else 0));
    const v = if (count == 0) @as(u32, 1) << (p.bit_depth - 1) else (sum + count / 2) / count;
    fill(dst, stride, w, h, @intCast(v));
}

fn paeth(dst: []u16, stride: usize, w: usize, h: usize, above: []const u16, left: []const u16, corner: u16) void {
    const tl: i32 = corner;
    for (0..h) |i| {
        const l: i32 = left[i];
        for (dst[i * stride ..][0..w], above[0..w]) |*d, a| {
            const base = @as(i32, a) + l - tl;
            const p_left = @abs(base - l);
            const p_top = @abs(base - a);
            const p_tl = @abs(base - tl);
            d.* = if (p_left <= p_top and p_left <= p_tl) left[i] else if (p_top <= p_tl) a else corner;
        }
    }
}

fn smoothWeights(n: usize) []const u8 {
    return switch (n) {
        4 => &t.sm_weights_tx_4x4,
        8 => &t.sm_weights_tx_8x8,
        16 => &t.sm_weights_tx_16x16,
        32 => &t.sm_weights_tx_32x32,
        else => &t.sm_weights_tx_64x64,
    };
}

fn smooth(dst: []u16, stride: usize, w: usize, h: usize, above: []const u16, left: []const u16, p: Params) void {
    const wx = smoothWeights(w)[0..w];
    const wy = smoothWeights(h)[0..h];
    const right: u32 = above[w - 1];
    const bottom: u32 = left[h - 1];
    for (0..h) |i| {
        const row = dst[i * stride ..][0..w];
        const y: u32 = wy[i];
        const l: u32 = left[i];
        switch (p.mode) {
            smooth_pred => for (row, above[0..w], wx) |*d, a, x| {
                const s = y * a + (256 - y) * bottom + x * l + (256 - @as(u32, x)) * right;
                d.* = @intCast((s + 256) >> 9);
            },
            smooth_v_pred => for (row, above[0..w]) |*d, a| {
                d.* = @intCast((y * a + (256 - y) * bottom + 128) >> 8);
            },
            else => for (row, wx) |*d, x| {
                d.* = @intCast((x * l + (256 - @as(u32, x)) * right + 128) >> 8);
            },
        }
    }
}

fn recursive(
    dst: []u16,
    stride: usize,
    w: usize,
    h: usize,
    above: []const u16,
    left: []const u16,
    corner: u16,
    filter_mode: u8,
    bit_depth: u4,
) void {
    const max = (@as(i32, 1) << bit_depth) - 1;
    const taps = &t.intra_filter_taps[filter_mode];
    var y: usize = 0;
    while (y < h) : (y += 2) {
        var x: usize = 0;
        while (x < w) : (x += 4) {
            var p: [7]i32 = undefined;
            if (y == 0) {
                p[0] = if (x == 0) corner else above[x - 1];
                for (0..4) |i| p[1 + i] = above[x + i];
            } else {
                const up = (y - 1) * stride + x;
                p[0] = if (x == 0) left[y - 1] else dst[up - 1];
                for (0..4) |i| p[1 + i] = dst[up + i];
            }
            for (0..2) |i| p[5 + i] = if (x == 0) left[y + i] else dst[(y + i) * stride + x - 1];
            for (0..2) |r| for (0..4) |c| {
                var s: i32 = 0;
                for (taps[r * 4 + c], p) |tap, v| s += tap * v;
                // Round2Signed( s, 4 )
                const v = if (s < 0) -((-s + 8) >> 4) else (s + 8) >> 4;
                dst[(y + r) * stride + x + c] = @intCast(std.math.clamp(v, 0, max));
            };
        }
    }
}

fn edgeFilterStrength(blk: usize, smooth_type: bool, delta: i32) u2 {
    const d = @abs(delta);
    if (!smooth_type) {
        if (blk <= 8) return if (d >= 56) 1 else 0;
        if (blk <= 16) return if (d >= 40) 1 else 0;
        if (blk <= 24) return if (d >= 32) 3 else if (d >= 16) 2 else if (d >= 8) 1 else 0;
        if (blk <= 32) return if (d >= 32) 3 else if (d >= 4) 2 else 1;
        return 3;
    }
    if (blk <= 8) return if (d >= 64) 2 else if (d >= 40) 1 else 0;
    if (blk <= 16) return if (d >= 48) 2 else if (d >= 20) 1 else 0;
    if (blk <= 24) return if (d >= 4) 3 else 0;
    return 3;
}

fn useUpsample(blk: usize, smooth_type: bool, delta: i32) bool {
    const d = @abs(delta);
    if (d == 0 or d >= 40) return false;
    return if (smooth_type) blk <= 8 else blk <= 16;
}

/// Filters entries -1..sz-2 of the edge in place; entry -1 itself is only read.
fn filterEdge(edge: *Edge, sz: usize, strength: u2) void {
    if (strength == 0) return;
    var copy: Edge = undefined;
    const src = copy[0..sz];
    @memcpy(src, edge[pad - 1 ..][0..sz]);
    const k = &t.intra_edge_kernel[strength - 1];
    for (1..sz) |i| {
        var s: u32 = 0;
        for (k, 0..) |tap, j| s += @as(u32, tap) * src[@min((i + j) -| 2, sz - 1)];
        edge[pad - 1 + i] = @intCast((s + 8) >> 4);
    }
}

fn upsampleEdge(edge: *Edge, num_px: usize, bit_depth: u4) void {
    const max = (@as(i32, 1) << bit_depth) - 1;
    var dup: [64]i32 = undefined;
    dup[0] = edge[pad - 1];
    for (0..num_px + 1) |i| dup[i + 1] = edge[pad - 1 + i];
    dup[num_px + 2] = edge[pad + num_px - 1];
    edge[pad - 2] = @intCast(dup[0]);
    for (0..num_px) |i| {
        const s = -dup[i] + 9 * dup[i + 1] + 9 * dup[i + 2] - dup[i + 3];
        edge[pad + 2 * i - 1] = @intCast(std.math.clamp((s + 8) >> 4, 0, max));
        edge[pad + 2 * i] = @intCast(dup[i + 2]);
    }
}

inline fn at(edge: *const Edge, i: i32) u32 {
    return edge[@intCast(pad + i)];
}

inline fn interp(edge: *const Edge, base: i32, shift: u32) u16 {
    return @intCast((at(edge, base) * (32 - shift) + at(edge, base + 1) * shift + 16) >> 5);
}

fn directional(dst: []u16, stride: usize, w: usize, h: usize, above: *Edge, left: *Edge, p: Params) void {
    const angle = @as(i32, t.mode_to_angle[p.mode]) + p.angle_delta * 3;
    if (angle == 90) {
        for (0..h) |i| @memcpy(dst[i * stride ..][0..w], above[pad..][0..w]);
        return;
    }
    if (angle == 180) {
        for (0..h) |i| @memset(dst[i * stride ..][0..w], left[pad + i]);
        return;
    }
    var up_above: u1 = 0;
    var up_left: u1 = 0;
    const blk = w + h;
    if (p.enable_edge_filter) {
        const st = p.smooth_neighbour;
        if (angle > 90 and angle < 180 and blk >= 24) {
            const s = @as(u32, left[pad]) * 5 + @as(u32, above[pad - 1]) * 6 + @as(u32, above[pad]) * 5;
            const v: u16 = @intCast((s + 8) >> 4);
            left[pad - 1] = v;
            above[pad - 1] = v;
        }
        if (p.have_above) {
            const n = @min(w, p.max_x - p.x + 1) + (if (angle < 90) h else 0) + 1;
            filterEdge(above, n, edgeFilterStrength(blk, st, angle - 90));
        }
        if (p.have_left) {
            const n = @min(h, p.max_y - p.y + 1) + (if (angle > 180) w else 0) + 1;
            filterEdge(left, n, edgeFilterStrength(blk, st, angle - 180));
        }
        if (useUpsample(blk, st, angle - 90)) {
            up_above = 1;
            upsampleEdge(above, w + (if (angle < 90) h else 0), p.bit_depth);
        }
        if (useUpsample(blk, st, angle - 180)) {
            up_left = 1;
            upsampleEdge(left, h + (if (angle > 180) w else 0), p.bit_depth);
        }
    }
    const derivative = struct {
        fn get(a: i32) i32 {
            return t.dr_intra_derivative[@intCast(a)];
        }
    }.get;
    const wi: i32 = @intCast(w);
    const hi: i32 = @intCast(h);
    if (angle < 90) {
        const dx = derivative(angle);
        const max_base = (wi + hi - 1) << up_above;
        const last: u16 = @intCast(at(above, max_base));
        for (0..h) |i| {
            const row = dst[i * stride ..][0..w];
            const idx = (@as(i32, @intCast(i)) + 1) * dx;
            const shift: u32 = @intCast(((idx << up_above) >> 1) & 0x1f);
            var base = idx >> (@as(u5, 6) - up_above);
            for (row) |*d| {
                d.* = if (base < max_base) interp(above, base, shift) else last;
                base += @as(i32, 1) << up_above;
            }
        }
    } else if (angle < 180) {
        const dx = derivative(180 - angle);
        const dy = derivative(angle - 90);
        for (0..h) |i| {
            const ii: i32 = @intCast(i);
            for (dst[i * stride ..][0..w], 0..) |*d, j| {
                const jj: i32 = @intCast(j);
                var idx = (jj << 6) - (ii + 1) * dx;
                var base = idx >> (@as(u5, 6) - up_above);
                if (base >= -(@as(i32, 1) << up_above)) {
                    d.* = interp(above, base, @intCast(((idx << up_above) >> 1) & 0x1f));
                } else {
                    idx = (ii << 6) - (jj + 1) * dy;
                    base = idx >> (@as(u5, 6) - up_left);
                    d.* = interp(left, base, @intCast(((idx << up_left) >> 1) & 0x1f));
                }
            }
        }
    } else {
        const dy = derivative(270 - angle);
        for (0..w) |j| {
            const idx = (@as(i32, @intCast(j)) + 1) * dy;
            const shift: u32 = @intCast(((idx << up_left) >> 1) & 0x1f);
            var base = idx >> (@as(u5, 6) - up_left);
            for (0..h) |i| {
                dst[i * stride + j] = interp(left, base, shift);
                base += @as(i32, 1) << up_left;
            }
        }
    }
}

/// predict_palette( ): `map` is the block's colour index map, 64 entries per row.
pub fn palette(dst: []u16, stride: usize, w: usize, h: usize, map: []const u8, colors: *const [8]u16) void {
    for (0..h) |i| {
        for (dst[i * stride ..][0..w], map[i * 64 ..][0..w]) |*d, c| d.* = colors[c & 7];
    }
}

pub const CflParams = struct {
    /// Position of the transform block in the chroma plane.
    x: usize,
    y: usize,
    log2w: u3,
    log2h: u3,
    ss_x: u1,
    ss_y: u1,
    /// MaxLumaW and MaxLumaH.
    max_luma_w: usize,
    max_luma_h: usize,
    alpha: i32,
    bit_depth: u4,
};

/// predict_chroma_from_luma( ): `chroma` already holds the DC prediction.
pub fn chromaFromLuma(chroma: []u16, stride: usize, luma: []const u16, luma_stride: usize, p: CflParams) void {
    const w = @as(usize, 1) << p.log2w;
    const h = @as(usize, 1) << p.log2h;
    var l: [32 * 32]i32 = undefined;
    var sum: i32 = 0;
    const scale: u5 = 3 - @as(u5, p.ss_x) - p.ss_y;
    for (0..h) |i| {
        const ly = @min((p.y + i) << p.ss_y, p.max_luma_h - (@as(usize, 1) << p.ss_y));
        for (0..w) |j| {
            const lx = @min((p.x + j) << p.ss_x, p.max_luma_w - (@as(usize, 1) << p.ss_x));
            var v: i32 = 0;
            for (0..@as(usize, p.ss_y) + 1) |dy| for (0..@as(usize, p.ss_x) + 1) |dx| {
                v += luma[(ly + dy) * luma_stride + lx + dx];
            };
            v <<= scale;
            l[i * 32 + j] = v;
            sum += v;
        }
    }
    const log2n = @as(u5, p.log2w) + p.log2h;
    const avg = (sum + (@as(i32, 1) << (log2n - 1))) >> log2n;
    const max = (@as(i32, 1) << p.bit_depth) - 1;
    const pos = p.y * stride + p.x;
    for (0..h) |i| {
        for (chroma[pos + i * stride ..][0..w], l[i * 32 ..][0..w]) |*d, v| {
            const s = p.alpha * (v - avg);
            const scaled = if (s < 0) -((-s + 32) >> 6) else (s + 32) >> 6;
            d.* = @intCast(std.math.clamp(@as(i32, d.*) + scaled, 0, max));
        }
    }
}
