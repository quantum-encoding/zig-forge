//! The deblocking loop filter (AV1 spec section 7.14).

const std = @import("std");
const t = @import("tables.zig");
const header = @import("header.zig");
const frame = @import("frame.zig");
const tile = @import("tile.zig");
const Frame = frame.Frame;
const ModeInfo = frame.ModeInfo;

fn clampLevel(v: i32) i32 {
    return std.math.clamp(v, 0, 63);
}

/// adaptive filter strength (selection) process: the level for one side of an edge.
fn filterLevel(f: *const Frame, m: *const ModeInfo, plane: usize, pass: usize) u8 {
    const h = f.hdr;
    const i = if (plane == 0) pass else plane + 1;
    const delta: i32 = m.delta_lf[if (h.delta_lf_multi) i else 0];
    var lvl = clampLevel(delta + h.lf.level[i]);
    const feature = header.seg_lvl_alt_lf_y_v + i;
    if (h.seg.featureActive(m.segment_id, feature))
        lvl = clampLevel(lvl + h.seg.params.feature_data[m.segment_id][feature]);
    if (h.lf.delta_enabled) {
        const shift: u5 = @intCast(lvl >> 5);
        const ref: usize = @intCast(@max(m.ref_frame[0], 0));
        var d = @as(i32, h.lf.deltas.ref[ref]) << shift;
        if (ref != header.intra_frame) {
            const moving = m.y_mode >= tile.nearestmv and m.y_mode != tile.globalmv and m.y_mode != tile.global_globalmv;
            d += @as(i32, h.lf.deltas.mode[@intFromBool(moving)]) << shift;
        }
        lvl = clampLevel(lvl + d);
    }
    return @intCast(lvl);
}

/// Filters the 4x4 units of rows `row_start`..`row_end` (luma units) for one plane and pass.
/// Horizontal edges read and write up to 7 samples above their row.
pub fn filterRows(f: *Frame, plane: usize, pass: usize, row_start: usize, row_end: usize) void {
    const h = f.hdr;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    const p = &f.planes[plane];
    const lf_tx = f.lf_tx[@intFromBool(plane > 0)];
    // Distance between samples across the edge, and along it.
    const across: usize = if (pass == 0) 1 else p.stride;
    const along: usize = if (pass == 0) p.stride else 1;
    const sharp = h.lf.sharpness;
    const sharp_shift: u3 = if (sharp > 4) 2 else if (sharp > 0) 1 else 0;
    const bd_shift: u4 = f.bit_depth - 8;
    const rows = @min(row_end, std.math.divCeil(usize, h.size.frame_height, 4) catch unreachable);
    const cols = std.math.divCeil(usize, h.size.frame_width, 4) catch unreachable;

    var r = row_start;
    while (r < rows) : (r += @as(usize, 1) << sy) {
        if (pass == 1 and r == 0) continue;
        var c: usize = if (pass == 0) @as(usize, 1) << sx else 0;
        while (c < cols) : (c += @as(usize, 1) << sx) {
            const row = r | sy;
            const col = c | sx;
            const xp = (c * 4) >> sx;
            const yp = (r * 4) >> sy;
            const at = (row >> sy) * f.mi_cols + (col >> sx);
            const tx = lf_tx[at];
            const tx_len: usize = if (pass == 0) t.tx_width[tx] else t.tx_height[tx];
            const pos_len = if (pass == 0) xp else yp;
            if (pos_len & (tx_len - 1) != 0) continue;
            const m = f.miAt(row, col);
            if (m.skip and m.ref_frame[0] > header.intra_frame) {
                const size = t.subsampled_size[m.size][sx][sy];
                const blk: usize = if (pass == 0) tile.blockWidth(size) else tile.blockHeight(size);
                if (pos_len & (blk - 1) != 0) continue;
            }
            const prev = if (pass == 0) f.miAt(row, col - (@as(usize, 1) << sx)) else f.miAt(row - (@as(usize, 1) << sy), col);
            var lvl = filterLevel(f, m, plane, pass);
            if (lvl == 0) lvl = filterLevel(f, prev, plane, pass);
            if (lvl == 0) continue;
            const prev_tx = lf_tx[if (pass == 0) at - 1 else at - f.mi_cols];
            const prev_len: usize = if (pass == 0) t.tx_width[prev_tx] else t.tx_height[prev_tx];
            const size = @min(@min(prev_len, tx_len), if (plane == 0) @as(usize, 16) else 8);

            var limit: i32 = lvl >> sharp_shift;
            if (sharp > 0) limit = @min(limit, 9 - @as(i32, sharp));
            limit = @max(limit, 1);
            const th: Thresholds = .{
                .limit = limit << bd_shift,
                .blimit = (2 * (@as(i32, lvl) + 2) + limit) << bd_shift,
                .hev = @as(i32, lvl >> 4) << bd_shift,
                .flat = @as(i32, 1) << bd_shift,
            };
            const pos = yp * p.stride + xp;
            // Taps read on each side of the edge.
            const kind: Kind = if (size == 4) .narrow else if (plane > 0) .chroma else if (size == 8) .eight else .sixteen;
            for (0..4) |i| filterSample(p.data, pos + i * along, across, kind, th, f.bit_depth);
        }
    }
}

const Kind = enum { narrow, chroma, eight, sixteen };
const Thresholds = struct { limit: i32, blimit: i32, hev: i32, flat: i32 };

fn far(a: i32, b: i32, limit: i32) bool {
    return @abs(a - b) > limit;
}

fn filterSample(data: []u16, pos: usize, step: usize, kind: Kind, th: Thresholds, bit_depth: u4) void {
    const at = struct {
        inline fn q(d: []const u16, p: usize, s: usize, i: usize) i32 {
            return d[p + i * s];
        }
        inline fn pp(d: []const u16, p: usize, s: usize, i: usize) i32 {
            return d[p - (i + 1) * s];
        }
    };
    const q0 = at.q(data, pos, step, 0);
    const q1 = at.q(data, pos, step, 1);
    const p0 = at.pp(data, pos, step, 0);
    const p1 = at.pp(data, pos, step, 1);
    if (far(p1, p0, th.limit) or far(q1, q0, th.limit)) return;
    if (@abs(p0 - q0) * 2 + @abs(p1 - q1) / 2 > th.blimit) return;
    var flat = false;
    if (kind != .narrow) {
        const q2 = at.q(data, pos, step, 2);
        const p2 = at.pp(data, pos, step, 2);
        if (far(p2, p1, th.limit) or far(q2, q1, th.limit)) return;
        flat = !(far(p1, p0, th.flat) or far(q1, q0, th.flat) or far(p2, p0, th.flat) or far(q2, q0, th.flat));
        if (kind != .chroma) {
            const q3 = at.q(data, pos, step, 3);
            const p3 = at.pp(data, pos, step, 3);
            if (far(p3, p2, th.limit) or far(q3, q2, th.limit)) return;
            flat = flat and !(far(p3, p0, th.flat) or far(q3, q0, th.flat));
        }
    }
    if (!flat) return narrow(data, pos, step, th.hev, bit_depth);
    if (kind == .sixteen) {
        var flat2 = true;
        for (4..7) |i| {
            if (far(at.q(data, pos, step, i), q0, th.flat) or far(at.pp(data, pos, step, i), p0, th.flat)) flat2 = false;
        }
        if (flat2) return wide(data, pos, step, 6, 1, 4);
    }
    if (kind == .chroma) wide(data, pos, step, 2, 1, 3) else wide(data, pos, step, 3, 0, 3);
}

fn narrow(data: []u16, pos: usize, step: usize, hev_limit: i32, bit_depth: u4) void {
    const half = @as(i32, 0x80) << (bit_depth - 8);
    const c = struct {
        inline fn clamp(v: i32, h: i32) i32 {
            return std.math.clamp(v, -h, h - 1);
        }
    }.clamp;
    const q0 = @as(i32, data[pos]) - half;
    const q1 = @as(i32, data[pos + step]) - half;
    const p0 = @as(i32, data[pos - step]) - half;
    const p1 = @as(i32, data[pos - 2 * step]) - half;
    const hev = far(p1, p0, hev_limit) or far(q1, q0, hev_limit);
    const base = c((if (hev) c(p1 - q1, half) else 0) + 3 * (q0 - p0), half);
    const f1 = c(base + 4, half) >> 3;
    const f2 = c(base + 3, half) >> 3;
    data[pos] = @intCast(c(q0 - f1, half) + half);
    data[pos - step] = @intCast(c(p0 + f2, half) + half);
    if (!hev) {
        const o = (f1 + 1) >> 1;
        data[pos + step] = @intCast(c(q1 - o, half) + half);
        data[pos - 2 * step] = @intCast(c(p1 + o, half) + half);
    }
}

/// wide filter process: `n` samples change on each side; taps up to `n2` away count twice.
fn wide(data: []u16, pos: usize, step: usize, comptime n: comptime_int, comptime n2: comptime_int, comptime log2: comptime_int) void {
    var s: [2 * n + 2]u32 = undefined;
    const base = pos - (n + 1) * step;
    for (&s, 0..) |*v, i| v.* = data[base + i * step];
    inline for (0..2 * n) |i| {
        var sum: u32 = 1 << (log2 - 1);
        inline for (0..2 * n + 1) |j| {
            // Index i + 1 is the sample being replaced.
            const k = @min(@max(@as(i32, i + 1 + j) - n, 0), 2 * n + 1);
            const d = if (j > n) j - n else n - j;
            sum += s[k] * (if (d <= n2) 2 else 1);
        }
        data[base + (i + 1) * step] = @intCast(sum >> log2);
    }
}
