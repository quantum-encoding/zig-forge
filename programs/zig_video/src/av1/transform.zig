//! Inverse transforms (AV1 spec section 7.13) and the reconstruction add (7.12.3 step 3).
//!
//! The 1D transforms are the specification's butterfly networks, written once over a vector of
//! `lanes` independent transforms: `lanes = 1` is the scalar decoder and wider vectors run the
//! same operations side by side, so both give the same bits by construction; a test compares them.
//!
//! Conforming streams never exceed the ranges the specification promises. Hostile ones can, so
//! the arithmetic wraps instead of trapping.

const std = @import("std");
const t = @import("tables.zig");

/// Default number of transforms run side by side.
pub const default_lanes = 8;

// Transform types, in the specification's order.
pub const dct_dct = 0;
pub const idtx = 9;
pub const v_dct = 10;
pub const h_dct = 11;
pub const v_adst = 12;
pub const h_adst = 13;
pub const v_flipadst = 14;
pub const h_flipadst = 15;

const Kind = enum { dct, adst, identity };

const RowCol = struct { row: Kind, col: Kind, flip_ud: bool, flip_lr: bool };

const kinds: [16]RowCol = blk: {
    const D = Kind.dct;
    const A = Kind.adst;
    const I = Kind.identity;
    // Named <column>_<row> in the specification.
    break :blk .{
        .{ .row = D, .col = D, .flip_ud = false, .flip_lr = false }, // DCT_DCT
        .{ .row = D, .col = A, .flip_ud = false, .flip_lr = false }, // ADST_DCT
        .{ .row = A, .col = D, .flip_ud = false, .flip_lr = false }, // DCT_ADST
        .{ .row = A, .col = A, .flip_ud = false, .flip_lr = false }, // ADST_ADST
        .{ .row = D, .col = A, .flip_ud = true, .flip_lr = false }, // FLIPADST_DCT
        .{ .row = A, .col = D, .flip_ud = false, .flip_lr = true }, // DCT_FLIPADST
        .{ .row = A, .col = A, .flip_ud = true, .flip_lr = true }, // FLIPADST_FLIPADST
        .{ .row = A, .col = A, .flip_ud = false, .flip_lr = true }, // ADST_FLIPADST
        .{ .row = A, .col = A, .flip_ud = true, .flip_lr = false }, // FLIPADST_ADST
        .{ .row = I, .col = I, .flip_ud = false, .flip_lr = false }, // IDTX
        .{ .row = I, .col = D, .flip_ud = false, .flip_lr = false }, // V_DCT
        .{ .row = D, .col = I, .flip_ud = false, .flip_lr = false }, // H_DCT
        .{ .row = I, .col = A, .flip_ud = false, .flip_lr = false }, // V_ADST
        .{ .row = A, .col = I, .flip_ud = false, .flip_lr = false }, // H_ADST
        .{ .row = I, .col = A, .flip_ud = true, .flip_lr = false }, // V_FLIPADST
        .{ .row = A, .col = I, .flip_ud = false, .flip_lr = true }, // H_FLIPADST
    };
};

fn cos128(comptime angle: comptime_int) comptime_int {
    const a = angle & 255;
    if (a <= 64) return t.cos128_lookup[a];
    if (a <= 128) return -@as(comptime_int, t.cos128_lookup[128 - a]);
    if (a <= 192) return -@as(comptime_int, t.cos128_lookup[a - 128]);
    return t.cos128_lookup[256 - a];
}

fn brev(comptime bits: comptime_int, comptime x: comptime_int) comptime_int {
    var r = 0;
    for (0..bits) |i| r += ((x >> i) & 1) << (bits - 1 - i);
    return r;
}

/// The 1D transforms over `lanes` columns at once.
fn Net(comptime lanes: comptime_int) type {
    return struct {
        const V = @Vector(lanes, i32);

        fn splat(v: i32) V {
            return @splat(v);
        }

        inline fn round(v: V, comptime bits: comptime_int) V {
            return (v +% splat(1 << (bits - 1))) >> @splat(bits);
        }

        inline fn b(T: []V, comptime x: comptime_int, comptime y: comptime_int, comptime angle: comptime_int, comptime flip: bool) void {
            const c = splat(cos128(angle));
            const s = splat(cos128(angle - 64));
            const p = round(T[x] *% c -% T[y] *% s, 12);
            const q = round(T[x] *% s +% T[y] *% c, 12);
            T[x] = if (flip) q else p;
            T[y] = if (flip) p else q;
        }

        inline fn h(T: []V, comptime x: comptime_int, comptime y: comptime_int, comptime flip: bool, hi: V) void {
            const p = if (flip) y else x;
            const q = if (flip) x else y;
            const lo = ~hi;
            const a = T[p];
            const c = T[q];
            T[p] = @min(@max(a +% c, lo), hi);
            T[q] = @min(@max(a -% c, lo), hi);
        }

        /// Section 7.13.2.3; the step numbers are the specification's. `hi` is the largest value of
        /// the intermediate clamping range.
        fn dct(T: []V, comptime n: comptime_int, hi: V) void {
            @setEvalBranchQuota(20000);
            var copy: [1 << n]V = undefined;
            @memcpy(&copy, T[0 .. 1 << n]);
            inline for (0..1 << n) |i| T[i] = copy[brev(n, i)]; // 1
            if (n == 6) inline for (0..16) |i| b(T, 32 + i, 63 - i, 63 - 4 * brev(4, i), false); // 2
            if (n >= 5) inline for (0..8) |i| b(T, 16 + i, 31 - i, 6 + (brev(3, 7 - i) << 3), false); // 3
            if (n == 6) inline for (0..16) |i| h(T, 32 + i * 2, 33 + i * 2, i & 1 == 1, hi); // 4
            if (n >= 4) inline for (0..4) |i| b(T, 8 + i, 15 - i, 12 + (brev(2, 3 - i) << 4), false); // 5
            if (n >= 5) inline for (0..8) |i| h(T, 16 + 2 * i, 17 + 2 * i, i & 1 == 1, hi); // 6
            if (n == 6) inline for (0..4) |i| inline for (0..2) |j| // 7
                b(T, 62 - i * 4 - j, 33 + i * 4 + j, 60 - 16 * brev(2, i) + 64 * j, true);
            if (n >= 3) inline for (0..2) |i| b(T, 4 + i, 7 - i, 56 - 32 * i, false); // 8
            if (n >= 4) inline for (0..4) |i| h(T, 8 + 2 * i, 9 + 2 * i, i & 1 == 1, hi); // 9
            if (n >= 5) inline for (0..2) |i| inline for (0..2) |j| // 10
                b(T, 30 - 4 * i - j, 17 + 4 * i + j, 24 + (j << 6) + ((1 - i) << 5), true);
            if (n == 6) inline for (0..8) |i| inline for (0..2) |j| // 11
                h(T, 32 + i * 4 + j, 35 + i * 4 - j, i & 1 == 1, hi);
            inline for (0..2) |i| b(T, 2 * i, 2 * i + 1, 32 + 16 * i, i == 0); // 12
            if (n >= 3) inline for (0..2) |i| h(T, 4 + 2 * i, 5 + 2 * i, i == 1, hi); // 13
            if (n >= 4) inline for (0..2) |i| b(T, 14 - i, 9 + i, 48 + 64 * i, true); // 14
            if (n >= 5) inline for (0..4) |i| inline for (0..2) |j| // 15
                h(T, 16 + 4 * i + j, 19 + 4 * i - j, i & 1 == 1, hi);
            if (n == 6) inline for (0..2) |i| inline for (0..4) |j| // 16
                b(T, 61 - i * 8 - j, 34 + i * 8 + j, 56 - i * 32 + (j >> 1) * 64, true);
            inline for (0..2) |i| h(T, i, 3 - i, false, hi); // 17
            if (n >= 3) b(T, 6, 5, 32, true); // 18
            if (n >= 4) inline for (0..2) |i| inline for (0..2) |j| // 19
                h(T, 8 + 4 * i + j, 11 + 4 * i - j, i == 1, hi);
            if (n >= 5) inline for (0..4) |i| b(T, 29 - i, 18 + i, 48 + (i >> 1) * 64, true); // 20
            if (n == 6) inline for (0..4) |i| inline for (0..4) |j| // 21
                h(T, 32 + 8 * i + j, 39 + 8 * i - j, i & 1 == 1, hi);
            if (n >= 3) inline for (0..4) |i| h(T, i, 7 - i, false, hi); // 22
            if (n >= 4) inline for (0..2) |i| b(T, 13 - i, 10 + i, 32, true); // 23
            if (n >= 5) inline for (0..2) |i| inline for (0..4) |j| // 24
                h(T, 16 + i * 8 + j, 23 + i * 8 - j, i == 1, hi);
            if (n == 6) inline for (0..8) |i| b(T, 59 - i, 36 + i, if (i < 4) 48 else 112, true); // 25
            if (n >= 4) inline for (0..8) |i| h(T, i, 15 - i, false, hi); // 26
            if (n >= 5) inline for (0..4) |i| b(T, 27 - i, 20 + i, 32, true); // 27
            if (n == 6) inline for (0..8) |i| { // 28
                h(T, 32 + i, 47 - i, false, hi);
                h(T, 48 + i, 63 - i, true, hi);
            };
            if (n >= 5) inline for (0..16) |i| h(T, i, 31 - i, false, hi); // 29
            if (n == 6) inline for (0..8) |i| b(T, 55 - i, 40 + i, 32, true); // 30
            if (n == 6) inline for (0..32) |i| h(T, i, 63 - i, false, hi); // 31
        }

        fn adst4(T: []V) void {
            const s1 = splat(1321);
            const s2 = splat(2482);
            const s3 = splat(3344);
            const s4 = splat(3803);
            const a = s1 *% T[0] +% s4 *% T[2] +% s2 *% T[3];
            const c = s2 *% T[0] -% s1 *% T[2] -% s4 *% T[3];
            const m = s3 *% T[1];
            const d = s3 *% (T[0] -% T[2] +% T[3]);
            T[0] = round(a +% m, 12);
            T[1] = round(c +% m, 12);
            T[2] = round(d, 12);
            T[3] = round(a +% c -% m, 12);
        }

        fn adstIn(T: []V, comptime n: comptime_int) void {
            const n0 = 1 << n;
            var copy: [n0]V = undefined;
            @memcpy(&copy, T[0..n0]);
            inline for (0..n0) |i| T[i] = copy[if (i & 1 == 1) i - 1 else n0 - i - 1];
        }

        fn adstOut(T: []V, comptime n: comptime_int) void {
            const n0 = 1 << n;
            var copy: [n0]V = undefined;
            @memcpy(&copy, T[0..n0]);
            inline for (0..n0) |i| {
                const a = (i >> 3) & 1;
                const bb = ((i >> 2) & 1) ^ ((i >> 3) & 1);
                const c = ((i >> 1) & 1) ^ ((i >> 2) & 1);
                const d = (i & 1) ^ ((i >> 1) & 1);
                const idx = ((d << 3) | (c << 2) | (bb << 1) | a) >> (4 - n);
                T[i] = if (i & 1 == 1) splat(0) -% copy[idx] else copy[idx];
            }
        }

        fn adst8(T: []V, hi: V) void {
            adstIn(T, 3);
            inline for (0..4) |i| b(T, 2 * i, 2 * i + 1, 60 - 16 * i, true);
            inline for (0..4) |i| h(T, i, 4 + i, false, hi);
            inline for (0..2) |i| b(T, 4 + 3 * i, 5 + i, 48 - 32 * i, true);
            inline for (0..2) |i| inline for (0..2) |j| h(T, 4 * j + i, 2 + 4 * j + i, false, hi);
            inline for (0..2) |i| b(T, 2 + 4 * i, 3 + 4 * i, 32, true);
            adstOut(T, 3);
        }

        fn adst16(T: []V, hi: V) void {
            @setEvalBranchQuota(4000);
            adstIn(T, 4);
            inline for (0..8) |i| b(T, 2 * i, 2 * i + 1, 62 - 8 * i, true);
            inline for (0..8) |i| h(T, i, 8 + i, false, hi);
            inline for (0..2) |i| {
                b(T, 8 + 2 * i, 9 + 2 * i, 56 - 32 * i, true);
                b(T, 13 + 2 * i, 12 + 2 * i, 8 + 32 * i, true);
            }
            inline for (0..4) |i| inline for (0..2) |j| h(T, 8 * j + i, 4 + 8 * j + i, false, hi);
            inline for (0..2) |i| inline for (0..2) |j| b(T, 4 + 8 * j + 3 * i, 5 + 8 * j + i, 48 - 32 * i, true);
            inline for (0..2) |i| inline for (0..4) |j| h(T, 4 * j + i, 2 + 4 * j + i, false, hi);
            inline for (0..4) |i| b(T, 2 + 4 * i, 3 + 4 * i, 32, true);
            adstOut(T, 4);
        }

        fn identity(T: []V, n: u3) void {
            switch (n) {
                2 => for (T[0..4]) |*v| {
                    v.* = round(v.* *% splat(5793), 12);
                },
                3 => for (T[0..8]) |*v| {
                    v.* = v.* *% splat(2);
                },
                4 => for (T[0..16]) |*v| {
                    v.* = round(v.* *% splat(11586), 12);
                },
                else => for (T[0..32]) |*v| {
                    v.* = v.* *% splat(4);
                },
            }
        }

        fn wht(T: []V, comptime shift: comptime_int) void {
            var a = T[0] >> @splat(shift);
            var c = T[1] >> @splat(shift);
            var d = T[2] >> @splat(shift);
            var bb = T[3] >> @splat(shift);
            a +%= c;
            d -%= bb;
            const e = (a -% d) >> @splat(1);
            bb = e -% bb;
            c = e -% c;
            a -%= bb;
            d +%= c;
            T[0] = a;
            T[1] = bb;
            T[2] = c;
            T[3] = d;
        }

        fn run(T: []V, kind: Kind, n: u3, hi: i32) void {
            const top = splat(hi);
            switch (kind) {
                .dct => switch (n) {
                    2 => dct(T, 2, top),
                    3 => dct(T, 3, top),
                    4 => dct(T, 4, top),
                    5 => dct(T, 5, top),
                    else => dct(T, 6, top),
                },
                .adst => switch (n) {
                    2 => adst4(T),
                    3 => adst8(T, top),
                    // Larger blocks have no ADST; get_tx_set( ) never selects one.
                    else => adst16(T, top),
                },
                .identity => identity(T, n),
            }
        }

        /// Row transforms i..i+lanes-1. `coefs` has `tw` columns per row.
        fn rows(coefs: []const i32, tw: usize, i: usize, residual: []i32, p: Params) void {
            const w = @as(usize, 1) << p.log2w;
            var T: [64]V = undefined;
            for (T[0..tw], 0..) |*v, j| {
                var a: [lanes]i32 = undefined;
                for (&a, 0..) |*e, k| e.* = coefs[(i + k) * tw + j];
                v.* = a;
            }
            for (T[tw..w]) |*v| v.* = splat(0);
            const diff = if (p.log2w > p.log2h) p.log2w - p.log2h else p.log2h - p.log2w;
            if (diff == 1) for (T[0..tw]) |*v| {
                v.* = round(v.* *% splat(2896), 12);
            };
            if (p.lossless) wht(&T, 2) else run(&T, kinds[p.tx_type].row, p.log2w, (@as(i32, 1) << (@as(u5, p.bit_depth) + 7)) - 1);
            const shift: u5 = if (p.lossless) 0 else @intCast(t.transform_row_shift[p.tx_size]);
            const rnd = splat((@as(i32, 1) << shift) >> 1);
            const hi = splat((@as(i32, 1) << (@max(@as(u5, p.bit_depth) + 6, 16) - 1)) - 1);
            for (T[0..w], 0..) |v, j| {
                const r: [lanes]i32 = @min(@max((v +% rnd) >> @splat(shift), ~hi), hi);
                for (r, 0..) |e, k| residual[(i + k) * w + j] = e;
            }
        }

        /// Column transforms j..j+lanes-1, in place.
        fn cols(residual: []i32, j: usize, p: Params) void {
            const w = @as(usize, 1) << p.log2w;
            const h_ = @as(usize, 1) << p.log2h;
            var T: [64]V = undefined;
            for (T[0..h_], 0..) |*v, i| v.* = residual[i * w + j ..][0..lanes].*;
            if (p.lossless) {
                wht(&T, 0);
            } else {
                run(&T, kinds[p.tx_type].col, p.log2h, (@as(i32, 1) << (@max(@as(u5, p.bit_depth) + 6, 16) - 1)) - 1);
                for (T[0..h_]) |*v| v.* = round(v.*, 4);
            }
            for (T[0..h_], 0..) |v, i| residual[i * w + j ..][0..lanes].* = v;
        }
    };
}

pub const Params = struct {
    tx_size: u8,
    tx_type: u8,
    log2w: u3,
    log2h: u3,
    lossless: bool,
    bit_depth: u4,
    /// Number of coefficient rows that can be non-zero (at most 32).
    coef_rows: usize,
};

/// Inverse transform of `coefs` (Dequant, min(32, w) columns per row) added to `dst`.
pub fn reconstruct(comptime lanes: comptime_int, dst: []u16, stride: usize, coefs: []const i32, p: Params) void {
    const w = @as(usize, 1) << p.log2w;
    const h = @as(usize, 1) << p.log2h;
    const tw = @min(w, 32);
    var residual: [64 * 64]i32 = undefined;

    // Rows of zeros stay zero through every row transform.
    var i: usize = 0;
    if (lanes >= 8 and h >= 8) {
        while (i < p.coef_rows) : (i += 8) Net(8).rows(coefs, tw, i, &residual, p);
    } else if (lanes >= 4) {
        while (i < p.coef_rows) : (i += 4) Net(4).rows(coefs, tw, i, &residual, p);
    } else {
        while (i < p.coef_rows) : (i += 1) Net(1).rows(coefs, tw, i, &residual, p);
    }
    if (i < h) @memset(residual[i * w .. h * w], 0);

    var j: usize = 0;
    if (lanes >= 8 and w >= 8) {
        while (j < w) : (j += 8) Net(8).cols(&residual, j, p);
    } else if (lanes >= 4) {
        while (j < w) : (j += 4) Net(4).cols(&residual, j, p);
    } else {
        while (j < w) : (j += 1) Net(1).cols(&residual, j, p);
    }

    const k = kinds[p.tx_type];
    const max = (@as(i32, 1) << p.bit_depth) - 1;
    for (0..h) |y| {
        const src = residual[(if (k.flip_ud) h - 1 - y else y) * w ..][0..w];
        const row = dst[y * stride ..][0..w];
        if (k.flip_lr) {
            for (row, 0..) |*d, x| d.* = @intCast(std.math.clamp(@as(i32, d.*) +% src[w - 1 - x], 0, max));
        } else {
            for (row, src) |*d, r| d.* = @intCast(std.math.clamp(@as(i32, d.*) +% r, 0, max));
        }
    }
}

test "vector transforms equal the scalar ones, bit for bit" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    for (0..19) |sz| for (0..16) |ty| for ([_]u4{ 8, 10 }) |bd| for (0..4) |round_no| {
        const log2w: u3 = @intCast(t.tx_width_log2[sz]);
        const log2h: u3 = @intCast(t.tx_height_log2[sz]);
        const big = @max(log2w, log2h);
        if (big == 6 and ty != dct_dct) continue;
        if (big == 5 and ty != dct_dct and ty != idtx) continue;
        const tw = @min(@as(usize, 1) << log2w, 32);
        const th = @min(@as(usize, 1) << log2h, 32);
        var coefs: [1024]i32 = @splat(0);
        const range = @as(i32, 1) << (@as(u5, bd) + 7);
        for (coefs[0 .. @as(usize, tw) * th]) |*c| c.* = switch (round_no) {
            0 => rand.intRangeAtMost(i32, -64, 64),
            1 => rand.intRangeLessThan(i32, -range, range),
            2 => if (rand.boolean()) range - 1 else -range,
            else => if (rand.uintLessThan(u8, 16) == 0) rand.intRangeLessThan(i32, -4096, 4096) else 0,
        };
        const p: Params = .{
            .tx_size = @intCast(sz),
            .tx_type = @intCast(ty),
            .log2w = log2w,
            .log2h = log2h,
            .lossless = sz == 0 and ty == 0 and round_no == 0,
            .bit_depth = bd,
            .coef_rows = th,
        };
        var a: [64 * 64]u16 = @splat(100);
        var b8 = a;
        reconstruct(1, &a, 64, &coefs, p);
        reconstruct(8, &b8, 64, &coefs, p);
        try std.testing.expectEqualSlices(u16, &a, &b8);
    };
}
