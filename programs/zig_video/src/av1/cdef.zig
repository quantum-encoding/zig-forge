//! The constrained directional enhancement filter (AV1 spec section 7.15).

const std = @import("std");
const t = @import("tables.zig");
const frame = @import("frame.zig");
const Frame = frame.Frame;

/// Samples filtered side by side; 1 is the scalar form.
pub const default_lanes = 8;

/// Marks samples outside the picture in the padded copy of a block.
const absent: i16 = std.math.maxInt(i16);
const pad = 2;
const pad_stride = 8 + 2 * pad;
/// Vectors of 8 starting anywhere in a row stay inside.
const Padded = [(8 + 2 * pad) * pad_stride + 8]i16;

/// Filters the 8x8 blocks of rows `row_start`..`row_end` (4x4 units), reading `src` and writing
/// the blocks that change into `dst`, which starts as a copy of `src`.
pub fn filterRows(comptime lanes: comptime_int, f: *const Frame, src: *const frame.Planes, dst: *frame.Planes, row_start: usize, row_end: usize) void {
    const h = f.hdr;
    const cd = &h.cdef;
    const shift: u4 = f.bit_depth - 8;
    var r = row_start;
    while (r < row_end) : (r += 2) {
        var c: usize = 0;
        while (c < f.mi_cols) : (c += 2) {
            const idx = f.cdef_idx[(r >> 4) * f.cdef_stride + (c >> 4)];
            if (idx < 0) continue;
            if (f.miAt(r, c).skip and f.miAt(r + 1, c).skip and f.miAt(r, c + 1).skip and f.miAt(r + 1, c + 1).skip) continue;
            const i: usize = @intCast(idx);
            const y_pri = @as(i32, cd.y_pri[i]) << shift;
            const y_sec = @as(i32, cd.y_sec[i]) << shift;
            const uv_pri = @as(i32, cd.uv_pri[i]) << shift;
            const uv_sec = @as(i32, cd.uv_sec[i]) << shift;
            var dir: u3 = 0;
            var variance: u32 = 0;
            if (y_pri != 0 or uv_pri != 0) direction(&src[0], c * 4, r * 4, shift, &dir, &variance);
            const damping = @as(i32, cd.damping) + shift;
            var pri: i32 = 0;
            if (variance != 0) {
                const v6 = variance >> 6;
                const strength: i32 = if (v6 != 0) @min(std.math.log2_int(u32, v6), 12) else 0;
                pri = (y_pri * (4 + strength) + 8) >> 4;
            }
            filterBlock(lanes, f, 0, src, dst, r, c, pri, y_sec, damping, if (y_pri == 0) 0 else dir);
            if (f.num_planes == 1) continue;
            const uv_dir: u3 = if (uv_pri == 0) 0 else @intCast(t.cdef_uv_dir[f.ss_x][f.ss_y][dir]);
            for (1..3) |plane| filterBlock(lanes, f, plane, src, dst, r, c, uv_pri, uv_sec, damping - 1, uv_dir);
        }
    }
}

/// CDEF direction process.
fn direction(p: *const frame.Plane, x0: usize, y0: usize, shift: u4, dir: *u3, variance: *u32) void {
    var partial: [8][15]i32 = @splat(@splat(0));
    for (0..8) |i| {
        for (p.data[(y0 + i) * p.stride + x0 ..][0..8], 0..) |v, j| {
            const x = @as(i32, v >> shift) - 128;
            partial[0][i + j] += x;
            partial[1][i + j / 2] += x;
            partial[2][i] += x;
            partial[3][3 + i - j / 2] += x;
            partial[4][7 + i - j] += x;
            partial[5][3 - i / 2 + j] += x;
            partial[6][j] += x;
            partial[7][i / 2 + j] += x;
        }
    }
    var cost: [8]i32 = @splat(0);
    const sq = struct {
        inline fn call(v: i32) i32 {
            return v * v;
        }
    }.call;
    for (0..8) |i| {
        cost[2] += sq(partial[2][i]);
        cost[6] += sq(partial[6][i]);
    }
    cost[2] *= t.div_table[8];
    cost[6] *= t.div_table[8];
    for (0..7) |i| {
        cost[0] += (sq(partial[0][i]) + sq(partial[0][14 - i])) * t.div_table[i + 1];
        cost[4] += (sq(partial[4][i]) + sq(partial[4][14 - i])) * t.div_table[i + 1];
    }
    cost[0] += sq(partial[0][7]) * t.div_table[8];
    cost[4] += sq(partial[4][7]) * t.div_table[8];
    for ([_]usize{ 1, 3, 5, 7 }) |i| {
        for (0..5) |j| cost[i] += sq(partial[i][3 + j]);
        cost[i] *= t.div_table[8];
        for (0..3) |j| cost[i] += (sq(partial[i][j]) + sq(partial[i][10 - j])) * t.div_table[2 * j + 2];
    }
    var best: i32 = 0;
    dir.* = 0;
    for (cost, 0..) |v, i| if (v > best) {
        best = v;
        dir.* = @intCast(i);
    };
    variance.* = @intCast((best - cost[(@as(usize, dir.*) + 4) & 7]) >> 10);
}

fn filterBlock(
    comptime lanes: comptime_int,
    f: *const Frame,
    plane: usize,
    src: *const frame.Planes,
    dst: *frame.Planes,
    r: usize,
    c: usize,
    pri: i32,
    sec: i32,
    damping: i32,
    dir: u3,
) void {
    if (pri == 0 and sec == 0) return;
    const sx: u1 = if (plane > 0) f.ss_x else 0;
    const sy: u1 = if (plane > 0) f.ss_y else 0;
    const x0 = (c * 4) >> sx;
    const y0 = (r * 4) >> sy;
    const w = @as(usize, 8) >> sx;
    const h = @as(usize, 8) >> sy;
    const full_w = (f.mi_cols * 4) >> sx;
    const full_h = (f.mi_rows * 4) >> sy;
    const s = &src[plane];

    var buf: Padded = @splat(absent);
    const left: usize = if (x0 == 0) 0 else pad;
    const right: usize = if (x0 + w >= full_w) 0 else pad;
    const first: usize = if (y0 == 0) pad else 0;
    const last = if (y0 + h >= full_h) pad + h else 2 * pad + h;
    for (first..last) |i| {
        const from = s.data[(y0 + i - pad) * s.stride + x0 - left ..][0 .. left + w + right];
        for (buf[i * pad_stride + pad - left ..][0..from.len], from) |*o, v| o.* = @intCast(v);
    }
    const d = &dst[plane];
    const n = @min(lanes, w);
    const k: Strength = .{
        .pri = pri,
        .sec = sec,
        .pri_shift = dampingShift(pri, damping),
        .sec_shift = dampingShift(sec, damping),
        .taps = t.cdef_pri_taps[@intCast((pri >> (f.bit_depth - 8)) & 1)],
        .dir = dir,
    };
    for (0..h) |i| {
        const row = d.data[(y0 + i) * d.stride + x0 ..][0..w];
        const at = (i + pad) * pad_stride + pad;
        switch (n) {
            8 => filterRow(8, &buf, at, row, k),
            4 => filterRow(4, &buf, at, row, k),
            else => filterRow(1, &buf, at, row, k),
        }
    }
}

const Strength = struct { pri: i32, sec: i32, pri_shift: u4, sec_shift: u4, taps: [2]u8, dir: u3 };

fn dampingShift(strength: i32, damping: i32) u4 {
    if (strength == 0) return 0;
    return @intCast(@max(0, damping - std.math.log2_int(u32, @intCast(strength))));
}

fn filterRow(comptime n: comptime_int, buf: *const Padded, start: usize, out: []u16, k: Strength) void {
    const V = @Vector(n, i16);
    const splat = struct {
        inline fn call(v: anytype) V {
            return @splat(@intCast(v));
        }
    }.call;
    var c: usize = 0;
    while (c < out.len) : (c += n) {
        const at = start + c;
        const x: V = buf[at..][0..n].*;
        var sum: V = @splat(0);
        var hi = x;
        var lo = x;
        const Tap = struct {
            inline fn add(b: *const Padded, pos: usize, x_: V, s: *V, h: *V, l: *V, strength: i32, shift: u4, weight: i16) void {
                const p: V = b[pos..][0..n].*;
                const missing = p == @as(V, @splat(absent));
                const v = @select(i16, missing, x_, p);
                h.* = @max(h.*, v);
                l.* = @min(l.*, v);
                if (strength == 0) return;
                // constrain( ): an absent sample has difference zero and adds nothing.
                const diff = v - x_;
                const mag: V = @intCast(@abs(diff));
                const lim = @max(splat(strength) - (mag >> @splat(shift)), splat(0));
                const m = @min(mag, lim);
                s.* += @select(i16, diff < splat(0), -m, m) * splat(weight);
            }
        };
        inline for (0..2) |i| {
            const po = offset(k.dir, i);
            const s0 = offset(k.dir +% 2, i);
            const s1 = offset(k.dir -% 2, i);
            for ([_]isize{ po, -po }) |o| Tap.add(buf, shifted(at, o), x, &sum, &hi, &lo, k.pri, k.pri_shift, k.taps[i]);
            for ([_]isize{ s0, -s0, s1, -s1 }) |o| Tap.add(buf, shifted(at, o), x, &sum, &hi, &lo, k.sec, k.sec_shift, 2 - i);
        }
        const neg = @select(i16, sum < splat(0), splat(1), splat(0));
        const y = x + ((splat(8) + sum - neg) >> @splat(4));
        out[c..][0..n].* = @as(@Vector(n, u16), @intCast(@min(@max(y, lo), hi)));
    }
}

inline fn shifted(at: usize, o: isize) usize {
    return @intCast(@as(isize, @intCast(at)) + o);
}

inline fn offset(dir: u3, i: usize) isize {
    const d = t.cdef_directions[dir][i];
    return @as(isize, d[0]) * pad_stride + d[1];
}

test "vector CDEF equals the scalar one, bit for bit" {
    var prng = std.Random.DefaultPrng.init(3);
    const rand = prng.random();
    for (0..2000) |i| {
        const shift: u4 = if (i % 2 == 0) 0 else 2;
        const max = (@as(i16, 256) << shift) - 1;
        var buf: Padded = undefined;
        for (&buf) |*v| v.* = if (rand.uintLessThan(u8, 8) == 0) absent else if (i % 3 == 0) (if (rand.boolean()) max else 0) else rand.intRangeAtMost(i16, 0, max);
        const at = 2 * pad_stride + pad;
        for (buf[at..][0..8]) |*v| v.* = @min(v.*, max);
        const pri = @as(i32, rand.uintLessThan(u8, 16)) << shift;
        const sec = @as(i32, ([4]u8{ 0, 1, 2, 4 })[rand.uintLessThan(usize, 4)]) << shift;
        const damping = @as(i32, rand.intRangeAtMost(u8, 2, 6)) + shift;
        const k: Strength = .{
            .pri = pri,
            .sec = sec,
            .pri_shift = dampingShift(pri, damping),
            .sec_shift = dampingShift(sec, damping),
            .taps = t.cdef_pri_taps[@intCast((pri >> shift) & 1)],
            .dir = rand.int(u3),
        };
        var a: [8]u16 = undefined;
        var b: [8]u16 = undefined;
        var c: [8]u16 = undefined;
        filterRow(1, &buf, at, &a, k);
        filterRow(8, &buf, at, &b, k);
        filterRow(4, &buf, at, &c, k);
        try std.testing.expectEqualSlices(u16, &a, &b);
        try std.testing.expectEqualSlices(u16, &a, &c);
    }
}
