//! Inter prediction (AV1 spec section 7.11.3): translational, scaled and warped motion
//! compensation, overlapped motion compensation and every way of blending two predictions.

const std = @import("std");
const t = @import("tables.zig");
const header = @import("header.zig");
const frame = @import("frame.zig");
const tile = @import("tile.zig");
const intra = @import("intra.zig");
const TileDecoder = tile.TileDecoder;
const Frame = frame.Frame;
const Mv = frame.Mv;

const max_block = 128;
/// Reference samples one block can need per dimension: 2:1 scaling, plus the filter taps.
const max_ref = 2 * max_block + 16;

pub const Scratch = struct {
    /// 32 bits: with 10-bit samples a compound prediction can reach 36955 before it is rounded.
    preds: [2][max_block * max_block]i32,
    mask: [max_block * max_block]u8,
    intermediate: [max_ref * max_block]i16,
    /// Reference block rebuilt with repeated borders when it leaves the picture.
    edge: [max_ref * max_ref]u16,
};

fn refIndex(f: *const Frame, ref: i8) *frame.Picture {
    // Headers with a missing reference are refused before any tile is decoded.
    return f.ref_pics[@intCast(ref)].?;
}

/// Size of a reference relative to the current frame, 14 fractional bits.
const Scale = struct { x: i64, y: i64 };

fn scaleOf(f: *const Frame, ref: i8) Scale {
    const cur = f.hdr.size;
    const r = refIndex(f, ref).meta.size;
    return .{
        .x = ((@as(u32, r.upscaled_width) << 14) + cur.frame_width / 2) / cur.frame_width,
        .y = ((@as(u32, r.frame_height) << 14) + cur.frame_height / 2) / cur.frame_height,
    };
}

/// is_scaled( refFrame ).
pub fn isScaled(f: *const Frame, ref: i8) bool {
    const s = scaleOf(f, ref);
    return s.x != 1 << 14 or s.y != 1 << 14;
}

fn round2Signed(v: i64, bits: u6) i64 {
    if (bits == 0) return v;
    const r = @as(i64, 1) << (bits - 1);
    return if (v < 0) -((-v + r) >> bits) else (v + r) >> bits;
}

// ---- warp models -----------------------------------------------------------------------------

const Shear = struct { valid: bool, alpha: i32, beta: i32, gamma: i32, delta: i32 };

const Divisor = struct { shift: i32, factor: i64 };

fn resolveDivisor(d: i64) Divisor {
    const a = @abs(d);
    const n: u6 = @intCast(63 - @clz(a));
    const e = a - (@as(u64, 1) << n);
    const f = if (n > 8) (e + (@as(u64, 1) << (n - 9))) >> (n - 8) else e << (8 - n);
    const factor: i64 = t.div_lut[@intCast(f)];
    return .{ .shift = @as(i32, n) + 14, .factor = if (d < 0) -factor else factor };
}

fn clip16(v: i64) i32 {
    return @intCast(std.math.clamp(v, -32768, 32767));
}

fn setupShear(m: [6]i32) Shear {
    // Both sources of models keep the diagonal within 1/8 of 1.0, so this only guards the division.
    if (m[2] <= 0) return .{ .valid = false, .alpha = 0, .beta = 0, .gamma = 0, .delta = 0 };
    const div = resolveDivisor(m[2]);
    const shift: u6 = @intCast(div.shift);
    const v = @as(i64, m[4]) << 16;
    const w = @as(i64, m[3]) * m[4];
    const reduce = struct {
        fn call(x: i32) i32 {
            return @intCast(round2Signed(x, 6) << 6);
        }
    }.call;
    const alpha = reduce(clip16(@as(i64, m[2]) - (1 << 16)));
    const beta = reduce(clip16(m[3]));
    const gamma = reduce(clip16(round2Signed(v * div.factor, shift)));
    const delta = reduce(clip16(@as(i64, m[5]) - round2Signed(w * div.factor, shift) - (1 << 16)));
    const valid = 4 * @abs(alpha) + 7 * @abs(beta) < 1 << 16 and 4 * @abs(gamma) + 4 * @abs(delta) < 1 << 16;
    return .{ .valid = valid, .alpha = alpha, .beta = beta, .gamma = gamma, .delta = delta };
}

/// warp estimation process: least squares fit of the block's samples.
fn estimateWarp(b: *tile.Block) void {
    var a: [2][2]i64 = @splat(@splat(0));
    var bx: [2]i64 = @splat(0);
    var by: [2]i64 = @splat(0);
    const mid_y = @as(i64, b.mi_row) * 4 + b.bh4 * 2 - 1;
    const mid_x = @as(i64, b.mi_col) * 4 + b.bw4 * 2 - 1;
    const suy = mid_y * 8;
    const sux = mid_x * 8;
    const duy = suy + b.mv[0].row;
    const dux = sux + b.mv[0].col;
    const ls = struct {
        fn product(x: i64, y: i64) i64 {
            return ((x * y) >> 2) + (x + y);
        }
    }.product;
    for (b.cand_list[0..b.num_samples]) |c| {
        const sy = c[0] - suy;
        const sx = c[1] - sux;
        const dy = c[2] - duy;
        const dx = c[3] - dux;
        if (@abs(sx - dx) >= 256 or @abs(sy - dy) >= 256) continue;
        a[0][0] += ls(sx, sx) + 8;
        a[0][1] += ls(sx, sy) + 4;
        a[1][1] += ls(sy, sy) + 8;
        bx[0] += ls(sx, dx) + 8;
        bx[1] += ls(sy, dx) + 4;
        by[0] += ls(sx, dy) + 4;
        by[1] += ls(sy, dy) + 8;
    }
    const det = a[0][0] * a[1][1] - a[0][1] * a[0][1];
    b.local_valid = det != 0;
    if (det == 0) return;
    const div = resolveDivisor(det);
    var shift = div.shift - 16;
    var factor = div.factor;
    if (shift < 0) {
        factor <<= @intCast(-shift);
        shift = 0;
    }
    const divide = struct {
        fn call(v: i128, fac: i64, sh: i32, center: i32) i32 {
            const p = v * fac;
            const s: u7 = @intCast(sh);
            const rnd = if (s == 0) 0 else @as(i128, 1) << (s - 1);
            const q = if (p < 0) -((-p + rnd) >> s) else (p + rnd) >> s;
            return @intCast(std.math.clamp(q, center - (1 << 13) + 1, center + (1 << 13) - 1));
        }
    }.call;
    const m = &b.local_warp;
    m[2] = divide(@as(i128, a[1][1]) * bx[0] - @as(i128, a[0][1]) * bx[1], factor, shift, 1 << 16);
    m[3] = divide(-@as(i128, a[0][1]) * bx[0] + @as(i128, a[0][0]) * bx[1], factor, shift, 0);
    m[4] = divide(@as(i128, a[1][1]) * by[0] - @as(i128, a[0][1]) * by[1], factor, shift, 0);
    m[5] = divide(-@as(i128, a[0][1]) * by[0] + @as(i128, a[0][0]) * by[1], factor, shift, 1 << 16);
    const vx = @as(i64, b.mv[0].col) * (1 << 13) - (mid_x * (m[2] - (1 << 16)) + mid_y * m[3]);
    const vy = @as(i64, b.mv[0].row) * (1 << 13) - (mid_x * m[4] + mid_y * (m[5] - (1 << 16)));
    const lim = 1 << 23;
    m[0] = @intCast(std.math.clamp(vx, -lim, lim - 1));
    m[1] = @intCast(std.math.clamp(vy, -lim, lim - 1));
}

// ---- reference fetch and filters -------------------------------------------------------------

const RefPlane = struct {
    data: []const u16,
    stride: usize,
    last_x: i64,
    last_y: i64,
};

fn refPlane(d: *const TileDecoder, plane: usize, ref: i8) RefPlane {
    const f = d.f;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    if (d.b.use_intrabc) {
        const p = &f.planes[plane];
        return .{
            .data = p.data,
            .stride = p.stride,
            .last_x = ((@as(i64, f.mi_cols) * 4 + sx) >> sx) - 1,
            .last_y = ((@as(i64, f.mi_rows) * 4 + sy) >> sy) - 1,
        };
    }
    const pic = refIndex(f, ref);
    const p = &pic.planes[plane];
    return .{
        .data = p.data,
        .stride = p.stride,
        .last_x = ((@as(i64, pic.meta.size.upscaled_width) + sx) >> sx) - 1,
        .last_y = ((@as(i64, pic.meta.size.frame_height) + sy) >> sy) - 1,
    };
}

const Window = struct { data: []const u16, stride: usize };

/// The `w` x `h` reference samples whose top left is (x, y), with positions clamped to the
/// picture. Points into the reference when nothing needs clamping.
fn window(r: RefPlane, x: i64, y: i64, w: usize, h: usize, buf: *[max_ref * max_ref]u16) Window {
    const wi: i64 = @intCast(w);
    const hi: i64 = @intCast(h);
    if (x >= 0 and y >= 0 and x + wi - 1 <= r.last_x and y + hi - 1 <= r.last_y) {
        return .{ .data = r.data[@as(usize, @intCast(y)) * r.stride + @as(usize, @intCast(x)) ..], .stride = r.stride };
    }
    // Columns left of the picture, inside it, and right of it.
    const before: usize = @intCast(std.math.clamp(-x, 0, wi));
    const inside_end: usize = @intCast(std.math.clamp(r.last_x + 1 - x, 0, wi));
    for (0..h) |i| {
        const sy: usize = @intCast(std.math.clamp(y + @as(i64, @intCast(i)), 0, r.last_y));
        const row = r.data[sy * r.stride ..][0..@intCast(r.last_x + 1)];
        const out = buf[i * max_ref ..][0..w];
        @memset(out[0..before], row[0]);
        if (inside_end > before) {
            const from: usize = @intCast(x + @as(i64, @intCast(before)));
            @memcpy(out[before..inside_end], row[from..][0 .. inside_end - before]);
        }
        if (inside_end < w) @memset(out[@max(before, inside_end)..], row[row.len - 1]);
    }
    return .{ .data = buf, .stride = max_ref };
}

fn filterIndex(filter: u8, len: usize) usize {
    if (len > 4) return filter;
    return switch (filter) {
        header.eighttap, header.eighttap_sharp => 4,
        header.eighttap_smooth => 5,
        else => filter,
    };
}

const Position = struct { x: i64, y: i64, step_x: i64, step_y: i64 };

/// motion vector scaling process.
fn scalePosition(d: *const TileDecoder, plane: usize, ref: i8, x: usize, y: usize, mv: Mv) Position {
    const f = d.f;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    const s: Scale = if (d.b.use_intrabc) .{ .x = 1 << 14, .y = 1 << 14 } else scaleOf(f, ref);
    const orig_x = (@as(i64, @intCast(x)) << 4) + ((2 * @as(i64, mv.col)) >> sx) + 8;
    const orig_y = (@as(i64, @intCast(y)) << 4) + ((2 * @as(i64, mv.row)) >> sy) + 8;
    return .{
        .x = round2Signed(orig_x * s.x - (8 << 14), 8) + 32,
        .y = round2Signed(orig_y * s.y - (8 << 14), 8) + 32,
        .step_x = round2Signed(s.x, 4),
        .step_y = round2Signed(s.y, 4),
    };
}

/// block inter prediction process: `w` x `h` samples into `pred`, `max_block` per row.
fn blockInter(d: *TileDecoder, plane: usize, ref: i8, pos: Position, w: usize, h: usize, filters: [2]u8, round1: u5, pred: []i32) void {
    const s = &d.pred;
    const r = refPlane(d, plane, ref);
    const fx: i64 = pos.x & 1023;
    const fy: i64 = pos.y & 1023;
    const rows: usize = @intCast((((@as(i64, @intCast(h)) - 1) * pos.step_y + fy) >> 10) + 8);
    const cols: usize = @intCast((((@as(i64, @intCast(w)) - 1) * pos.step_x + fx) >> 10) + 8);
    const win = window(r, (pos.x >> 10) - 3, (pos.y >> 10) - 3, cols, rows, &s.edge);
    const hf = &t.subpel_filters[filterIndex(filters[1], w)];
    const vf = &t.subpel_filters[filterIndex(filters[0], h)];
    if (pos.step_x == 1024 and pos.step_y == 1024) {
        const taps_x = &hf[@intCast(fx >> 6)];
        const taps_y = &vf[@intCast(fy >> 6)];
        convolve(default_lanes, win, taps_x, taps_y, w, h, round1, &s.intermediate, pred);
        return;
    }
    for (0..rows) |y| {
        const src = win.data[y * win.stride ..][0..cols];
        for (s.intermediate[y * max_block ..][0..w], 0..) |*out, c| {
            const p: usize = @intCast(fx + pos.step_x * @as(i64, @intCast(c)));
            const taps = &hf[(p >> 6) & 15];
            var sum: i32 = 0;
            for (taps, src[p >> 10 ..][0..8]) |tap, v| sum += @as(i32, tap) * v;
            out.* = @intCast((sum + 4) >> 3);
        }
    }
    const rnd = @as(i32, 1) << (round1 - 1);
    for (0..h) |y| {
        const p: usize = @intCast(fy + pos.step_y * @as(i64, @intCast(y)));
        const taps = &vf[(p >> 6) & 15];
        const base = (p >> 10) * max_block;
        for (pred[y * max_block ..][0..w], 0..) |*out, c| {
            var sum: i32 = 0;
            for (taps, 0..) |tap, k| sum += @as(i32, tap) * s.intermediate[base + k * max_block + c];
            out.* = (sum + rnd) >> round1;
        }
    }
}

pub const default_lanes = 16;

/// Unscaled two-pass convolution with one filter per direction. `lanes = 1` is the scalar form.
fn convolve(
    comptime lanes: comptime_int,
    win: Window,
    taps_x: *const [8]i16,
    taps_y: *const [8]i16,
    w: usize,
    h: usize,
    round1: u5,
    tmp: []i16,
    pred: []i32,
) void {
    for (0..h + 7) |y| {
        const src = win.data[y * win.stride ..][0 .. w + 7];
        const out = tmp[y * max_block ..][0..w];
        if (taps_x[3] == 128) {
            // Whole samples: 128 * v, rounded by 3 bits.
            for (out, src[3..][0..w]) |*o, v| o.* = @intCast(v << 4);
        } else filterRow(lanes, u16, i16, out, src, 1, taps_x, 3);
    }
    for (0..h) |y| {
        const src = tmp[y * max_block ..][0 .. 7 * max_block + w];
        if (taps_y[3] == 128) {
            const shift = round1 - 7;
            const rnd = (@as(i32, 1) << shift) >> 1;
            for (pred[y * max_block ..][0..w], src[3 * max_block ..][0..w]) |*o, v| o.* = (v + rnd) >> shift;
            continue;
        }
        filterRow(lanes, i16, i32, pred[y * max_block ..][0..w], src, max_block, taps_y, round1);
    }
}

/// out[c] = Round2( sum of taps[k] * src[c + k * step], bits )
fn filterRow(comptime lanes: comptime_int, comptime S: type, comptime O: type, out: []O, src: []const S, step: usize, taps: *const [8]i16, bits: u5) void {
    const rnd = @as(i32, 1) << (bits - 1);
    var c: usize = 0;
    inline for (.{ lanes, 4, 1 }) |n| {
        if (n > lanes) continue;
        const V = @Vector(n, i32);
        while (c + n <= out.len) : (c += n) {
            var sum: V = @splat(rnd);
            inline for (0..8) |k| {
                const v: V = @as(@Vector(n, S), src[c + k * step ..][0..n].*);
                sum += v * @as(V, @splat(taps[k]));
            }
            out[c..][0..n].* = @as(@Vector(n, O), @intCast(sum >> @splat(bits)));
        }
    }
}

test "vector convolution equals the scalar one, bit for bit" {
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var src: [(64 + 8) * (64 + 8)]u16 = undefined;
    var tmp: [max_ref * max_block]i16 = undefined;
    var a: [64 * max_block]i32 = @splat(0);
    var b = a;
    for (0..300) |i| {
        const max: u16 = if (i % 2 == 0) 255 else 1023;
        // Extremes as well as noise, to reach the largest filter outputs.
        for (&src) |*v| v.* = if (i % 3 == 0) (if (rand.boolean()) max else 0) else rand.uintAtMost(u16, max);
        const w = @as(usize, 2) << rand.uintAtMost(u3, 5);
        const h = @as(usize, 2) << rand.uintAtMost(u3, 5);
        const win: Window = .{ .data = &src, .stride = 72 };
        const tx = &t.subpel_filters[rand.uintLessThan(usize, 6)][rand.uintLessThan(usize, 16)];
        const ty = &t.subpel_filters[rand.uintLessThan(usize, 6)][rand.uintLessThan(usize, 16)];
        const round1: u5 = if (rand.boolean()) 7 else 11;
        convolve(1, win, tx, ty, w, h, round1, &tmp, &a);
        convolve(default_lanes, win, tx, ty, w, h, round1, &tmp, &b);
        try std.testing.expectEqualSlices(i32, &a, &b);
    }
}

test "the largest possible 10-bit compound prediction fits" {
    // Every sample at the extreme its tap wants, in both directions.
    var src: [16 * 16]u16 = undefined;
    var tmp: [max_ref * max_block]i16 = undefined;
    var out: [max_block]i32 = undefined;
    for (t.subpel_filters) |set| for (set) |taps| for ([_]bool{ false, true }) |invert| {
        for (0..8) |y| for (0..8) |x| {
            const positive = (taps[x] > 0) == (taps[y] > 0);
            src[y * 16 + x] = if (positive != invert) 1023 else 0;
        };
        convolve(1, .{ .data = &src, .stride = 16 }, &taps, &taps, 1, 1, 7, &tmp, &out);
        var want: i32 = 64;
        for (taps, 0..) |ty, y| {
            var row: i32 = 4;
            for (taps, 0..) |tx, x| row += @as(i32, tx) * src[y * 16 + x];
            want += ty * (row >> 3);
        }
        try std.testing.expectEqual(want >> 7, out[0]);
    };
}

inline fn dot8(samples: *const [8]i16, taps: *const [8]i8) i32 {
    const V = @Vector(8, i32);
    return @reduce(.Add, @as(V, @as(@Vector(8, i16), samples.*)) * @as(V, @as(@Vector(8, i8), taps.*)));
}

test "the first pass of a warp fits 16 bits" {
    for (t.warped_filters) |taps| {
        var most: i32 = 0;
        var least: i32 = 0;
        for (taps) |tap| if (tap > 0) {
            most += @as(i32, tap) * 1023;
        } else {
            least += @as(i32, tap) * 1023;
        };
        try std.testing.expect((most + 4) >> 3 <= std.math.maxInt(i16) and (least + 4) >> 3 >= std.math.minInt(i16));
    }
}

/// block warp process for every 8x8 part of the block.
fn blockWarp(d: *TileDecoder, plane: usize, ref: i8, m: [6]i32, x: usize, y: usize, w: usize, h: usize, round1: u5, pred: []i32) void {
    const f = d.f;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    const r = refPlane(d, plane, ref);
    const sh = setupShear(m);
    const rnd1 = @as(i32, 1) << (round1 - 1);
    var by: usize = 0;
    while (by < h) : (by += 8) {
        var bx: usize = 0;
        while (bx < w) : (bx += 8) {
            const src_x: i64 = @intCast((x + bx + 4) << sx);
            const src_y: i64 = @intCast((y + by + 4) << sy);
            const x4 = (m[2] * src_x + m[3] * src_y + m[0]) >> sx;
            const y4 = (m[4] * src_x + m[5] * src_y + m[1]) >> sy;
            const sx4: i32 = @intCast(x4 & 0xffff);
            const sy4: i32 = @intCast(y4 & 0xffff);
            const win = window(r, (x4 >> 16) - 7, (y4 >> 16) - 7, 15, 15, &d.pred.edge);
            // One row for each output column, so that both passes read neighbouring samples.
            var tmp: [8][15]i16 = undefined;
            for (0..15) |i| {
                const src: [15]i16 = @as(@Vector(15, i16), @intCast(@as(@Vector(15, u16), win.data[i * win.stride ..][0..15].*)));
                const start = sx4 + sh.beta * (@as(i32, @intCast(i)) - 7);
                for (&tmp, 0..) |*column, j| {
                    const at = start + sh.alpha * (@as(i32, @intCast(j)) - 4);
                    const taps = &t.warped_filters[@intCast(((at + 512) >> 10) + 64)];
                    column[i] = @intCast((dot8(src[j..][0..8], taps) + 4) >> 3);
                }
            }
            for (0..8) |i| {
                const start = sy4 + sh.delta * (@as(i32, @intCast(i)) - 4);
                for (0..8) |j| {
                    const at = start + sh.gamma * (@as(i32, @intCast(j)) - 4);
                    const taps = &t.warped_filters[@intCast(((at + 512) >> 10) + 64)];
                    pred[(by + i) * max_block + bx + j] = (dot8(tmp[j][i..][0..8], taps) + rnd1) >> round1;
                }
            }
        }
    }
}

// ---- masks -----------------------------------------------------------------------------------

const master_masks: [6][64][64]u8 = blk: {
    @setEvalBranchQuota(200000);
    var m: [6][64][64]u8 = undefined;
    for (0..64) |j| {
        var shift: i32 = 16;
        var i: usize = 0;
        while (i < 64) : (i += 2) {
            const jj: i32 = @intCast(j);
            m[3][i][j] = t.wedge_master_oblique_even[@intCast(std.math.clamp(jj - shift, 0, 63))];
            shift -= 1;
            m[3][i + 1][j] = t.wedge_master_oblique_odd[@intCast(std.math.clamp(jj - shift, 0, 63))];
            m[1][i][j] = t.wedge_master_vertical[j];
            m[1][i + 1][j] = t.wedge_master_vertical[j];
        }
    }
    for (0..64) |i| for (0..64) |j| {
        const v = m[3][i][j];
        m[2][j][i] = v;
        m[4][i][63 - j] = 64 - v;
        m[5][63 - j][i] = 64 - v;
        m[0][j][i] = m[1][i][j];
    };
    break :blk m;
};

const Wedge = struct { dir: u8 = 0, x: u8 = 0, y: u8 = 0, flip: bool = false };

/// Where each wedge sits in its master mask, and its flipSign.
const wedges: [22][16]Wedge = blk: {
    @setEvalBranchQuota(200000);
    var out: [22][16]Wedge = @splat(@splat(.{}));
    for (&out, 0..) |*row, size| {
        if (t.wedge_bits[size] == 0) continue;
        const w: usize = @as(usize, t.num_4x4_blocks_wide[size]) * 4;
        const h: usize = @as(usize, t.num_4x4_blocks_high[size]) * 4;
        const shape = if (h > w) 0 else if (h < w) 1 else 2;
        for (row, t.wedge_codebook[shape]) |*e, code| {
            const x = 32 - ((code[1] * w) >> 3);
            const y = 32 - ((code[2] * h) >> 3);
            var sum: usize = 0;
            for (0..w) |i| sum += master_masks[code[0]][y][x + i];
            for (1..h) |i| sum += master_masks[code[0]][y + i][x];
            const avg = (sum + (w + h - 1) / 2) / (w + h - 1);
            e.* = .{ .dir = code[0], .x = x, .y = y, .flip = avg < 32 };
        }
    }
    break :blk out;
};

fn wedgeMask(mask: []u8, b: *const tile.Block, w: usize, h: usize) void {
    const e = wedges[b.size][b.wedge_index & 15];
    const master = &master_masks[e.dir];
    const inverse = e.flip != (b.wedge_sign == 1);
    for (0..h) |i| {
        for (mask[i * max_block ..][0..w], master[e.y + i][e.x..][0..w]) |*m, v| m.* = if (inverse) 64 - v else v;
    }
}

fn differenceMask(mask: []u8, p0: []const i32, p1: []const i32, w: usize, h: usize, shift: u5, inverse: bool) void {
    const rnd = (@as(u32, 1) << shift) >> 1;
    for (0..h) |i| {
        const at = i * max_block;
        for (mask[at..][0..w], p0[at..][0..w], p1[at..][0..w]) |*m, x, y| {
            const diff = (@abs(x - y) + rnd) >> shift;
            const v: u8 = @intCast(@min(64, 38 + diff / 16));
            m.* = if (inverse) 64 - v else v;
        }
    }
}

fn intraVariantMask(mask: []u8, mode: u8, w: usize, h: usize) void {
    const scale = 128 / @max(w, h);
    for (0..h) |i| for (mask[i * max_block ..][0..w], 0..) |*m, j| {
        m.* = switch (mode) {
            1 => t.ii_weights_1d[i * scale],
            2 => t.ii_weights_1d[j * scale],
            3 => t.ii_weights_1d[@min(i, j) * scale],
            else => 32,
        };
    };
}

fn distanceWeights(f: *const Frame, refs: [2]i8) [2]i32 {
    var dist: [2]u32 = undefined;
    for (&dist, refs) |*o, r| o.* = @min(31, @abs(f.seq.relativeDist(f.hdr.order_hints[@intCast(r)], f.hdr.order_hint)));
    const d0 = dist[1];
    const d1 = dist[0];
    const order: usize = @intFromBool(d0 <= d1);
    var i: usize = 3;
    if (d0 != 0 and d1 != 0) {
        i = 0;
        while (i < 3) : (i += 1) {
            const c0 = d0 * t.quant_dist_weight[i][order];
            const c1 = d1 * t.quant_dist_weight[i][1 - order];
            if (if (order == 1) c0 > c1 else c0 < c1) break;
        }
    }
    return .{ t.quant_dist_lookup[i][order], t.quant_dist_lookup[i][1 - order] };
}

// ---- block level -----------------------------------------------------------------------------

/// The inter part of compute_prediction( ).
pub fn predictBlock(d: *TileDecoder) tile.Error!void {
    const f = d.f;
    const b = &d.b;
    const sb_mask: u32 = if (f.seq.use_128x128_superblock) 31 else 15;
    const planes: usize = if (b.has_chroma) 3 else 1;
    if (b.motion_mode == .local_warp) {
        estimateWarp(b);
        if (b.local_valid) b.local_valid = setupShear(b.local_warp).valid;
    }
    for (0..planes) |plane| {
        const sx: u1 = if (plane > 0) f.ss_x else 0;
        const sy: u1 = if (plane > 0) f.ss_y else 0;
        const size = t.subsampled_size[b.size][sx][sy];
        const n4w: u32 = t.num_4x4_blocks_wide[size];
        const n4h: u32 = t.num_4x4_blocks_high[size];
        const base_x = (b.mi_col >> sx) * 4;
        const base_y = (b.mi_row >> sy) * 4;
        if (b.interintra) {
            const mode: u8 = switch (b.interintra_mode) {
                0 => intra.dc_pred,
                1 => intra.v_pred,
                2 => intra.h_pred,
                else => intra.smooth_pred,
            };
            const sub_row = (b.mi_row & sb_mask) >> sy;
            const sub_col = (b.mi_col & sb_mask) >> sx;
            const decoded = &d.block_decoded[plane];
            d.predictIntra(plane, base_x, base_y, .{
                .left = if (plane == 0) b.avail_l else b.avail_l_chroma,
                .above = if (plane == 0) b.avail_u else b.avail_u_chroma,
                .above_right = decoded[sub_row * 34 + sub_col + n4w + 1],
                .below_left = decoded[(sub_row + n4h + 1) * 34 + sub_col],
            }, mode, @intCast(2 + t.mi_width_log2[size]), @intCast(2 + t.mi_height_log2[size]));
        }
        // A chroma block can cover several luma blocks; when all are inter each part uses its own
        // motion, otherwise the whole block uses this one's.
        const split_w = sx == 1 and b.bw4 == 1;
        const split_h = sy == 1 and b.bh4 == 1;
        var parts = split_w or split_h;
        const first_row = b.mi_row - @intFromBool(split_h);
        const first_col = b.mi_col - @intFromBool(split_w);
        if (parts) {
            var r = first_row;
            while (r <= b.mi_row) : (r += 1) {
                var c = first_col;
                while (c <= b.mi_col) : (c += 1) if (f.miAt(r, c).ref_frame[0] <= header.intra_frame) {
                    parts = false;
                };
            }
        }
        if (!parts) {
            predictInter(d, plane, base_x, base_y, n4w * 4, n4h * 4, b.mi_row, b.mi_col);
            continue;
        }
        const pw = b.bw4 * 4 >> sx;
        const ph = b.bh4 * 4 >> sy;
        var r = first_row;
        while (r <= b.mi_row) : (r += 1) {
            var c = first_col;
            while (c <= b.mi_col) : (c += 1) {
                predictInter(d, plane, base_x + (c - first_col) * pw, base_y + (r - first_row) * ph, pw, ph, r, c);
            }
        }
    }
}

/// predict_inter( ).
fn predictInter(d: *TileDecoder, plane: usize, x: usize, y: usize, w: usize, h: usize, cand_row: usize, cand_col: usize) void {
    const f = d.f;
    const b = &d.b;
    const s = &d.pred;
    const m = f.miAt(cand_row, cand_col);
    const compound = m.ref_frame[1] > header.intra_frame;
    const round1: u5 = if (compound) 7 else 11;
    const post: u5 = if (compound) 4 else 0;
    const global_mode = b.y_mode == tile.globalmv or b.y_mode == tile.global_globalmv;
    const lists: usize = if (compound) 2 else 1;
    for (0..lists) |list| {
        const ref = m.ref_frame[list];
        const pred = &s.preds[list];
        var warp: ?[6]i32 = null;
        if (w >= 8 and h >= 8 and !f.hdr.force_integer_mv) {
            if (b.motion_mode == .local_warp and b.local_valid) {
                warp = b.local_warp;
            } else if (global_mode) {
                const gm = &f.hdr.gm_params[@intCast(ref)];
                if ((gm.type == .rotzoom or gm.type == .affine) and !isScaled(f, ref) and setupShear(gm.m).valid) warp = gm.m;
            }
        }
        if (warp) |model| {
            blockWarp(d, plane, ref, model, x, y, w, h, round1, pred);
        } else {
            const pos = scalePosition(d, plane, ref, x, y, m.mv[list]);
            blockInter(d, plane, ref, pos, w, h, m.interp_filter, round1, pred);
        }
    }

    const p = &f.planes[plane];
    const max: i32 = (@as(i32, 1) << f.bit_depth) - 1;
    const dst = p.data[y * p.stride + x ..];
    if (!compound and !b.interintra) {
        for (0..h) |i| {
            blendRow(default_lanes, dst[i * p.stride ..][0..w], s.preds[0][i * max_block ..][0..w], null, .{ 1, 0 }, 0, max);
        }
        if (b.motion_mode == .obmc) overlapped(d, plane, w, h);
        return;
    }
    switch (b.compound_type) {
        .wedge => if (plane == 0) wedgeMask(&s.mask, b, w, h),
        .intra => intraVariantMask(&s.mask, b.interintra_mode, w, h),
        .diffwtd => if (plane == 0) differenceMask(&s.mask, &s.preds[0], &s.preds[1], w, h, (@as(u5, f.bit_depth) - 8) + post, b.mask_type == 1),
        else => {},
    }
    if (compound and (b.compound_type == .average or b.compound_type == .distance)) {
        const wt: [2]i32 = if (b.compound_type == .average) .{ 8, 8 } else distanceWeights(f, m.ref_frame);
        const shift = 4 + post;
        for (0..h) |i| {
            const at = i * max_block;
            blendRow(default_lanes, dst[i * p.stride ..][0..w], s.preds[0][at..][0..w], s.preds[1][at..][0..w], wt, shift, max);
        }
        return;
    }
    maskBlend(d, plane, dst, p.stride, w, h, post, max);
}

/// out[c] = Clip1( Round2( a[c] * wt[0] + b[c] * wt[1], shift ) )
fn blendRow(comptime lanes: comptime_int, out: []u16, a: []const i32, b: ?[]const i32, wt: [2]i32, shift: u5, max: i32) void {
    const rnd = (@as(i32, 1) << shift) >> 1;
    var c: usize = 0;
    inline for (.{ lanes, 4, 1 }) |n| {
        if (n > lanes) continue;
        const V = @Vector(n, i32);
        while (c + n <= out.len) : (c += n) {
            var v: V = a[c..][0..n].*;
            if (b) |second| {
                v = v * @as(V, @splat(wt[0])) + @as(V, second[c..][0..n].*) * @as(V, @splat(wt[1]));
                v = (v + @as(V, @splat(rnd))) >> @splat(shift);
            }
            out[c..][0..n].* = @as(@Vector(n, u16), @intCast(@min(@max(v, @as(V, @splat(0))), @as(V, @splat(max)))));
        }
    }
}

test "vector blending equals the scalar one, bit for bit" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var a: [128]i32 = undefined;
    var b: [128]i32 = undefined;
    var got: [2][128]u16 = undefined;
    for (0..2000) |_| {
        for (&a, &b) |*x, *y| {
            x.* = r.intRangeAtMost(i32, -9000, 37000);
            y.* = r.intRangeAtMost(i32, -9000, 37000);
        }
        const w = r.intRangeAtMost(usize, 1, 128);
        const k = r.intRangeAtMost(i32, 0, 16);
        const second: ?[]const i32 = if (r.boolean()) b[0..w] else null;
        blendRow(1, got[0][0..w], a[0..w], second, .{ k, 16 - k }, 8, 1023);
        blendRow(default_lanes, got[1][0..w], a[0..w], second, .{ k, 16 - k }, 8, 1023);
        try std.testing.expectEqualSlices(u16, got[0][0..w], got[1][0..w]);
    }
}

test "a filter at a whole sample leaves the sample alone" {
    for (t.subpel_filters) |set| for (set, 0..) |taps, i| {
        try std.testing.expectEqual(i == 0, taps[3] == 128);
        if (i == 0) for (taps, 0..) |tap, k| try std.testing.expectEqual(if (k == 3) @as(i16, 128) else 0, tap);
    };
}

fn maskBlend(d: *TileDecoder, plane: usize, dst: []u16, stride: usize, w: usize, h: usize, post: u5, max: i32) void {
    const f = d.f;
    const b = &d.b;
    const s = &d.pred;
    const own_scale = plane == 0 or (f.ss_x == 0 and f.ss_y == 0) or (b.interintra and !b.wedge_interintra);
    for (0..h) |i| {
        const row = dst[i * stride ..][0..w];
        for (row, 0..) |*o, j| {
            const m: i32 = if (own_scale)
                s.mask[i * max_block + j]
            else if (f.ss_y == 0)
                (@as(i32, s.mask[i * max_block + 2 * j]) + s.mask[i * max_block + 2 * j + 1] + 1) >> 1
            else blk: {
                const at = 2 * i * max_block + 2 * j;
                break :blk (@as(i32, s.mask[at]) + s.mask[at + 1] + s.mask[at + max_block] + s.mask[at + max_block + 1] + 2) >> 2;
            };
            const p0: i32 = s.preds[0][i * max_block + j];
            if (b.interintra) {
                const inter_v = std.math.clamp(p0, 0, max);
                o.* = @intCast((m * o.* + (64 - m) * inter_v + 32) >> 6);
            } else {
                const p1: i32 = s.preds[1][i * max_block + j];
                const shift = 6 + post;
                o.* = @intCast(std.math.clamp((m * p0 + (64 - m) * p1 + (@as(i32, 1) << (shift - 1))) >> shift, 0, max));
            }
        }
    }
}

fn obmcMask(len: usize) []const u8 {
    return switch (len) {
        2 => &t.obmc_mask_2,
        4 => &t.obmc_mask_4,
        8 => &t.obmc_mask_8,
        16 => &t.obmc_mask_16,
        else => &t.obmc_mask_32,
    };
}

/// overlapped motion compensation process.
fn overlapped(d: *TileDecoder, plane: usize, w: usize, h: usize) void {
    const f = d.f;
    const b = &d.b;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    if (b.avail_u and t.subsampled_size[b.size][sx][sy] >= tile.block_8x8) {
        const limit = @min(4, t.mi_width_log2[b.size]);
        var count: u32 = 0;
        var x4 = b.mi_col;
        while (count < limit and x4 < @min(f.mi_cols, b.mi_col + b.bw4)) {
            const m = f.miAt(b.mi_row - 1, x4 | 1);
            const step: u32 = std.math.clamp(t.num_4x4_blocks_wide[m.size], 2, 16);
            if (m.ref_frame[0] > header.intra_frame) {
                count += 1;
                overlapFrom(d, plane, m, x4, b.mi_row, @min(w, (step * 4) >> sx), @min(h >> 1, @as(usize, 32) >> sy), false);
            }
            x4 += step;
        }
    }
    if (b.avail_l) {
        const limit = @min(4, t.mi_height_log2[b.size]);
        var count: u32 = 0;
        var y4 = b.mi_row;
        while (count < limit and y4 < @min(f.mi_rows, b.mi_row + b.bh4)) {
            const m = f.miAt(y4 | 1, b.mi_col - 1);
            const step: u32 = std.math.clamp(t.num_4x4_blocks_high[m.size], 2, 16);
            if (m.ref_frame[0] > header.intra_frame) {
                count += 1;
                overlapFrom(d, plane, m, b.mi_col, y4, @min(w >> 1, @as(usize, 32) >> sx), @min(h, (step * 4) >> sy), true);
            }
            y4 += step;
        }
    }
}

fn overlapFrom(d: *TileDecoder, plane: usize, m: *const frame.ModeInfo, x4: u32, y4: u32, w: usize, h: usize, from_left: bool) void {
    const f = d.f;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    const x = (x4 * 4) >> sx;
    const y = (y4 * 4) >> sy;
    const ref = m.ref_frame[0];
    // The block's own prediction is already in the frame, so preds[1] is free.
    const pred = &d.pred.preds[1];
    blockInter(d, plane, ref, scalePosition(d, plane, ref, x, y, m.mv[0]), w, h, m.interp_filter, 11, pred);
    const mask = obmcMask(if (from_left) w else h);
    const max: i32 = (@as(i32, 1) << f.bit_depth) - 1;
    const p = &f.planes[plane];
    for (0..h) |i| {
        for (p.data[(y + i) * p.stride + x ..][0..w], pred[i * max_block ..][0..w], 0..) |*o, v, j| {
            const k: i32 = mask[if (from_left) j else i];
            o.* = @intCast((k * o.* + (64 - k) * std.math.clamp(v, 0, max) + 32) >> 6);
        }
    }
}
