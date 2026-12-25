//! Lossy WebP pictures: VP8 key frames (RFC 6386), decoded. The pixels are exactly libwebp's,
//! chroma smoothing included.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tables = @import("vp8_tables.zig");
const types = @import("types.zig");
const Error = types.Error;
const Context = types.Context;

/// The arithmetic decoder of RFC 6386, section 7. Past the end it reads zeros.
const Bools = struct {
    d: []const u8,
    i: usize = 0,
    value: u64 = 0,
    range: u32 = 255,
    /// Bits held below the byte being compared.
    bits: i32 = -8,
    /// How many of the bits held are past the end of the data, and whether one was used.
    padding: i32 = 0,
    ended: bool = false,

    fn init(d: []const u8) Bools {
        var b: Bools = .{ .d = d };
        b.fill();
        return b;
    }

    fn fill(b: *Bools) void {
        while (b.bits <= 40) {
            b.value <<= 8;
            if (b.i < b.d.len) {
                b.value |= b.d[b.i];
                b.i += 1;
            } else b.padding += 8;
            b.bits += 8;
        }
    }

    fn bit(b: *Bools, prob: u8) bool {
        if (b.bits < 0) b.fill();
        if (b.bits < b.padding) b.ended = true;
        const split = 1 + ((b.range - 1) * prob >> 8);
        const big = @as(u64, split) << @intCast(b.bits);
        const set = b.value >= big;
        if (set) {
            b.range -= split;
            b.value -= big;
        } else b.range = split;
        const shift = @clz(b.range) - 24;
        b.range <<= @intCast(shift);
        b.bits -= shift;
        return set;
    }

    fn one(b: *Bools) u1 {
        return @intFromBool(b.bit(128));
    }

    fn number(b: *Bools, n: usize) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | b.one();
        return v;
    }

    fn signed(b: *Bools, n: usize) i32 {
        const v: i32 = @intCast(b.number(n));
        return if (b.one() == 1) -v else v;
    }

    fn optional(b: *Bools, n: usize) i32 {
        return if (b.one() == 1) b.signed(n) else 0;
    }
};

const Mode = enum(u8) { dc, tm, ve, he, ld, rd, vr, vl, hd, hu };

const Quant = struct { y: [2]i32, y2: [2]i32, uv: [2]i32 };

const Filter = struct { limit: u8 = 0, inner_limit: u8 = 0, high: u8 = 0, inner: bool = false };

const Planes = struct {
    /// Whole macroblocks, before cropping.
    y: []u8,
    u: []u8,
    v: []u8,
    across: usize,
};

const Lossy = struct {
    a: Allocator,
    b: Bools,
    w: u32,
    h: u32,
    mbw: usize,
    mbh: usize,
    complete: bool = true,
    probs: [4][8][3][11]u8 = tables.coefficients,
    planes: Planes,

    const zigzag = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
    const bands = [17]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0 };

    fn quantizer(q: i32, delta: [5]i32) Quant {
        const at = struct {
            fn f(v: i32, top: i32) usize {
                return @intCast(std.math.clamp(v, 0, top));
            }
        }.f;
        return .{
            .y = .{ tables.dc[at(q + delta[0], 127)], tables.ac[at(q, 127)] },
            .y2 = .{ @as(i32, tables.dc[at(q + delta[1], 127)]) * 2, @max(8, @divTrunc(@as(i32, tables.ac[at(q + delta[2], 127)]) * 155, 100)) },
            .uv = .{ tables.dc[at(q + delta[3], 117)], tables.ac[at(q + delta[4], 127)] },
        };
    }

    /// Read one block's coefficients. Gives the place after the last one that is not zero.
    fn block(l: *const Lossy, b: *Bools, kind: usize, first: usize, ctx_in: usize, q: [2]i32, out: *[16]i16) usize {
        var n = first;
        var p = &l.probs[kind][bands[n]][ctx_in];
        while (n < 16) {
            if (!b.bit(p[0])) return n;
            while (!b.bit(p[1])) {
                n += 1;
                if (n == 16) return 16;
                p = &l.probs[kind][bands[n]][0];
            }
            var v: i32 = 1;
            var ctx: usize = 1;
            if (b.bit(p[2])) {
                ctx = 2;
                v = large(b, p);
            }
            if (b.bit(128)) v = -v;
            out[zigzag[n]] = @truncate(v * q[@intFromBool(n > 0)]);
            n += 1;
            p = &l.probs[kind][bands[n]][ctx];
        }
        return 16;
    }

    fn large(b: *Bools, p: *const [11]u8) i32 {
        const bit = struct {
            fn f(x: *Bools, prob: u8) i32 {
                return @intFromBool(x.bit(prob));
            }
        }.f;
        if (!b.bit(p[3])) return if (!b.bit(p[4])) 2 else 3 + bit(b, p[5]);
        if (!b.bit(p[6])) {
            if (!b.bit(p[7])) return 5 + bit(b, 159);
            const high = bit(b, 165);
            return 7 + 2 * high + bit(b, 145);
        }
        const high: usize = @intFromBool(b.bit(p[8]));
        const cat = 2 * high + @intFromBool(b.bit(p[9 + high]));
        const extra = [4][]const u8{ &.{ 173, 148, 140 }, &.{ 176, 155, 140, 135 }, &.{ 180, 157, 141, 134, 130 }, &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 } };
        var v: i32 = 0;
        for (extra[cat]) |x| v = v * 2 + bit(b, x);
        return v + 3 + (@as(i32, 8) << @intCast(cat));
    }

    fn smallMode(b: *Bools, p: *const [9]u8) Mode {
        if (!b.bit(p[0])) return .dc;
        if (!b.bit(p[1])) return .tm;
        if (!b.bit(p[2])) return .ve;
        if (!b.bit(p[3])) {
            if (!b.bit(p[4])) return .he;
            return if (!b.bit(p[5])) .rd else .vr;
        }
        if (!b.bit(p[6])) return .ld;
        if (!b.bit(p[7])) return .vl;
        return if (!b.bit(p[8])) .hd else .hu;
    }
};

fn clip(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// The inverse transform of section 14, added to what is predicted.
fn addResidue(c: *const [16]i16, to: []u8, stride: usize) void {
    const m1 = struct {
        fn f(v: i32) i32 {
            return @as(i32, @intCast(@as(i64, v) * 20091 >> 16)) + v;
        }
    }.f;
    const m2 = struct {
        fn f(v: i32) i32 {
            return @intCast(@as(i64, v) * 35468 >> 16);
        }
    }.f;
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a = @as(i32, c[i]) + c[8 + i];
        const b = @as(i32, c[i]) - c[8 + i];
        const d = m2(c[4 + i]) - m1(c[12 + i]);
        const e = m1(c[4 + i]) + m2(c[12 + i]);
        t[i * 4 + 0] = a + e;
        t[i * 4 + 1] = b + d;
        t[i * 4 + 2] = b - d;
        t[i * 4 + 3] = a - e;
    }
    for (0..4) |i| {
        const dc = t[i] + 4;
        const a = dc + t[8 + i];
        const b = dc - t[8 + i];
        const d = m2(t[4 + i]) - m1(t[12 + i]);
        const e = m1(t[4 + i]) + m2(t[12 + i]);
        const row = to[i * stride ..][0..4];
        for (row, [4]i32{ a + e, b + d, b - d, a - e }) |*o, v| o.* = clip(o.* + (v >> 3));
    }
}

/// The transform that joins the sixteen luma blocks' first coefficients.
fn spreadFirst(c: *const [16]i16, out: *[16][16]i16) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a0 = @as(i32, c[i]) + c[12 + i];
        const a1 = @as(i32, c[4 + i]) + c[8 + i];
        const a2 = @as(i32, c[4 + i]) - c[8 + i];
        const a3 = @as(i32, c[i]) - c[12 + i];
        t[i] = a0 + a1;
        t[8 + i] = a0 - a1;
        t[4 + i] = a3 + a2;
        t[12 + i] = a3 - a2;
    }
    for (0..4) |i| {
        const r = t[i * 4 ..][0..4];
        const dc = r[0] + 3;
        const a0 = dc + r[3];
        const a1 = r[1] + r[2];
        const a2 = r[1] - r[2];
        const a3 = dc - r[3];
        for ([4]i32{ a0 + a1, a3 + a2, a0 - a1, a3 - a2 }, 0..) |v, k| out[i * 4 + k][0] = @truncate(v >> 3);
    }
}

/// Predict a whole square block of `n` from the row above and the column to the left.
fn predict(p: []u8, at: usize, stride: usize, n: usize, mode: Mode, x: usize, y: usize) void {
    switch (mode) {
        .ve => for (0..n) |j| {
            if (y == 0) @memset(p[at + j * stride ..][0..n], 127) else @memcpy(p[at + j * stride ..][0..n], p[at - stride ..][0..n]);
        },
        .he => for (0..n) |j| {
            @memset(p[at + j * stride ..][0..n], if (x == 0) 129 else p[at + j * stride - 1]);
        },
        .tm => {
            const corner: i32 = if (y == 0) 127 else if (x == 0) 129 else p[at - stride - 1];
            for (0..n) |j| {
                const left: i32 = if (x == 0) 129 else p[at + j * stride - 1];
                for (0..n) |i| p[at + j * stride + i] = clip(left + (if (y == 0) @as(i32, 127) else p[at - stride + i]) - corner);
            }
        },
        else => {
            var sum: usize = 0;
            var count: usize = 0;
            if (y > 0) {
                for (p[at - stride ..][0..n]) |v| sum += v;
                count += n;
            }
            if (x > 0) {
                for (0..n) |j| sum += p[at + j * stride - 1];
                count += n;
            }
            const v: u8 = if (count == 0) 128 else @intCast((sum + count / 2) / count);
            for (0..n) |j| @memset(p[at + j * stride ..][0..n], v);
        },
    }
}

/// Predict a 4 by 4 block. `e` holds the pixels around it: the left column from the bottom up,
/// the corner at 4, and eight along the top.
fn predictSmall(p: []u8, at: usize, stride: usize, mode: Mode, e: *const [13]u8) void {
    const three = struct {
        fn f(a: u8, b: u8, c: u8) u8 {
            return @intCast((@as(u32, a) + 2 * @as(u32, b) + c + 2) >> 2);
        }
    }.f;
    const T = struct {
        e: *const [13]u8,
        /// The smoothed pixel at `i`, and the one half way to the next.
        fn s(t: @This(), i: usize) u8 {
            return three(t.e[i - 1], t.e[i], t.e[i + 1]);
        }
        fn h(t: @This(), i: usize) u8 {
            return @intCast((@as(u32, t.e[i]) + t.e[i + 1] + 1) >> 1);
        }
    };
    const t: T = .{ .e = e };
    var b: [4][4]u8 = undefined;
    switch (mode) {
        .dc => {
            var v: u32 = 4;
            for (0..4) |i| v += @as(u32, e[i]) + e[5 + i];
            b = @splat(@splat(@intCast(v >> 3)));
        },
        .tm => for (0..4) |r| for (0..4) |c| {
            b[r][c] = clip(@as(i32, e[3 - r]) + e[5 + c] - e[4]);
        },
        .ve => b = @splat(.{ t.s(5), t.s(6), t.s(7), t.s(8) }),
        .he => for (0..4) |r| {
            b[r] = @splat(if (r == 3) three(e[1], e[0], e[0]) else three(e[4 - r], e[3 - r], e[2 - r]));
        },
        .ld => for (0..4) |r| for (0..4) |c| {
            const i = r + c;
            b[r][c] = if (i == 6) three(e[11], e[12], e[12]) else t.s(6 + i);
        },
        .rd => for (0..4) |r| for (0..4) |c| {
            b[r][c] = t.s(4 + c - r);
        },
        .vr => b = .{
            .{ t.h(4), t.h(5), t.h(6), t.h(7) },
            .{ t.s(4), t.s(5), t.s(6), t.s(7) },
            .{ t.s(3), t.h(4), t.h(5), t.h(6) },
            .{ t.s(2), t.s(4), t.s(5), t.s(6) },
        },
        .vl => b = .{
            .{ t.h(5), t.h(6), t.h(7), t.h(8) },
            .{ t.s(6), t.s(7), t.s(8), t.s(9) },
            .{ t.h(6), t.h(7), t.h(8), t.s(10) },
            .{ t.s(7), t.s(8), t.s(9), t.s(11) },
        },
        .hd => b = .{
            .{ t.h(3), t.s(4), t.s(5), t.s(6) },
            .{ t.h(2), t.s(3), t.h(3), t.s(4) },
            .{ t.h(1), t.s(2), t.h(2), t.s(3) },
            .{ t.h(0), t.s(1), t.h(1), t.s(2) },
        },
        .hu => {
            const l = [4]u8{ e[3], e[2], e[1], e[0] };
            const h = struct {
                fn f(x: u8, y: u8) u8 {
                    return @intCast((@as(u32, x) + y + 1) >> 1);
                }
            }.f;
            const v = l[3];
            b = .{
                .{ h(l[0], l[1]), three(l[0], l[1], l[2]), h(l[1], l[2]), three(l[1], l[2], l[3]) },
                .{ h(l[1], l[2]), three(l[1], l[2], l[3]), h(l[2], l[3]), three(l[2], l[3], l[3]) },
                .{ h(l[2], l[3]), three(l[2], l[3], l[3]), v, v },
                .{ v, v, v, v },
            };
        },
    }
    for (0..4) |r| @memcpy(p[at + r * stride ..][0..4], &b[r]);
}

pub const Size = struct { w: u32, h: u32 };

pub fn sizeOf(d: []const u8) Error!Size {
    if (d.len < 10) return error.Damaged;
    // Only key frames stand alone.
    if (d[0] & 1 != 0 or !std.mem.eql(u8, d[3..6], "\x9d\x01\x2a")) return error.Damaged;
    return .{ .w = std.mem.readInt(u16, d[6..8], .little) & 0x3fff, .h = std.mem.readInt(u16, d[8..10], .little) & 0x3fff };
}

/// Draw the picture into `out`, four bytes a pixel, with `alpha` for the fourth. The caller has
/// checked the size. False when the data ended early and only part of the picture is right.
pub fn decode(c: Context, a: Allocator, d: []const u8, alpha: ?[]const u8, out: []u8) Error!bool {
    const s = try sizeOf(d);
    const first_size: usize = std.mem.readInt(u24, d[0..3], .little) >> 5;
    const rest = d[10..];
    if (first_size > rest.len) return error.Damaged;
    const mbw: usize = (s.w + 15) / 16;
    const mbh: usize = (s.h + 15) / 16;
    const planes: Planes = .{
        .y = try a.alloc(u8, mbw * mbh * 256),
        .u = try a.alloc(u8, mbw * mbh * 64),
        .v = try a.alloc(u8, mbw * mbh * 64),
        .across = mbw * 16,
    };
    @memset(planes.y, 0);
    @memset(planes.u, 128);
    @memset(planes.v, 128);
    var l: Lossy = .{ .a = a, .b = .init(rest[0..first_size]), .w = s.w, .h = s.h, .mbw = mbw, .mbh = mbh, .planes = planes };
    const filters = try reconstruct(&l, rest[first_size..]);
    if (!l.complete) try c.damaged();
    if (filters.list.len > 0) smooth(&l, filters);
    paint(&l, out, alpha);
    return l.complete;
}

const Filters = struct { list: []Filter, simple: bool };

fn reconstruct(l: *Lossy, rest: []const u8) Error!Filters {
    const b = &l.b;
    const a = l.a;
    _ = b.number(2); // colour space and clamping
    // Segments: up to four kinds of macroblock with settings of their own.
    const segmented = b.one() == 1;
    var with_map = false;
    var absolute = false;
    var segment_q: [4]i32 = @splat(0);
    var segment_level: [4]i32 = @splat(0);
    var segment_probs: [3]u8 = @splat(255);
    if (segmented) {
        with_map = b.one() == 1;
        if (b.one() == 1) {
            absolute = b.one() == 1;
            for (&segment_q) |*q| q.* = b.optional(7);
            for (&segment_level) |*q| q.* = b.optional(6);
        }
        if (with_map) for (&segment_probs) |*p| {
            p.* = if (b.one() == 1) @intCast(b.number(8)) else 255;
        };
    }
    const simple = b.one() == 1;
    const level: i32 = @intCast(b.number(6));
    const sharpness: i32 = @intCast(b.number(3));
    const adjusted = b.one() == 1;
    var for_frame: i32 = 0;
    var for_small: i32 = 0;
    if (adjusted and b.one() == 1) {
        for (0..4) |i| {
            const v = b.optional(6);
            if (i == 0) for_frame = v;
        }
        for (0..4) |i| {
            const v = b.optional(6);
            if (i == 0) for_small = v;
        }
    }
    const parts = @as(usize, 1) << @intCast(b.number(2));
    const q: i32 = @intCast(b.number(7));
    var delta: [5]i32 = undefined;
    for (&delta) |*x| x.* = b.optional(4);
    _ = b.one();
    for (&l.probs, tables.coefficient_updates) |*p4, u4_| for (p4, u4_) |*p3, u3_| for (p3, u3_) |*p2, u2_| for (p2, u2_) |*p, u| {
        if (b.bit(u)) p.* = @intCast(b.number(8));
    };
    const skips = b.one() == 1;
    const skip_prob: u8 = if (skips) @intCast(b.number(8)) else 0;

    if (rest.len < 3 * (parts - 1)) return error.Damaged;
    var data = rest[3 * (parts - 1) ..];
    const streams = try a.alloc(Bools, parts);
    for (streams, 0..) |*s, i| {
        const n = if (i + 1 < parts) @min(std.mem.readInt(u24, rest[i * 3 ..][0..3], .little), data.len) else data.len;
        s.* = .init(data[0..n]);
        data = data[n..];
    }

    var quants: [4]Quant = undefined;
    var levels: [4]i32 = undefined;
    for (0..4) |i| {
        quants[i] = Lossy.quantizer(if (!segmented) q else if (absolute) segment_q[i] else q + segment_q[i], delta);
        levels[i] = if (!segmented) level else if (absolute) segment_level[i] else level + segment_level[i];
    }
    const filters: []Filter = if (level > 0) try a.alloc(Filter, l.mbw * l.mbh) else &.{};
    @memset(filters, .{});

    const Beside = struct { y2: bool = false, y: [4]bool = @splat(false), u: [2]bool = @splat(false), v: [2]bool = @splat(false), modes: [4]Mode = @splat(.dc) };
    const above = try a.alloc(Beside, l.mbw);
    @memset(above, .{});
    const p = l.planes;
    const across = p.across;
    for (0..l.mbh) |my| {
        const s = &streams[my % parts];
        // A row whose data ran out is the last.
        if (my > 0 and (b.ended or streams[(my - 1) % parts].ended)) {
            l.complete = false;
            break;
        }
        var left: Beside = .{};
        for (0..l.mbw) |mx| {
            const up = &above[mx];
            const segment: usize = if (!with_map) 0 else if (b.bit(segment_probs[0])) 2 + @as(usize, @intFromBool(b.bit(segment_probs[2]))) else @intFromBool(b.bit(segment_probs[1]));
            const skipped = skips and b.bit(skip_prob);
            const small = !b.bit(145);
            var modes: [16]Mode = undefined;
            var whole: Mode = .dc;
            if (small) {
                for (0..4) |r| for (0..4) |c| {
                    const m = Lossy.smallMode(b, &tables.small_modes[@intFromEnum(up.modes[c])][@intFromEnum(left.modes[r])]);
                    modes[r * 4 + c] = m;
                    up.modes[c] = m;
                    left.modes[r] = m;
                };
            } else {
                whole = if (b.bit(156)) (if (b.bit(128)) .tm else .he) else (if (b.bit(163)) .ve else .dc);
                up.modes = @splat(whole);
                left.modes = @splat(whole);
            }
            const chroma: Mode = if (!b.bit(142)) .dc else if (!b.bit(114)) .ve else if (b.bit(183)) .tm else .he;

            var c: [24][16]i16 = @splat(@splat(0));
            var any = false;
            if (!skipped) {
                const qz = &quants[segment];
                var kind: usize = 3;
                var from: usize = 0;
                if (!small) {
                    var first: [16]i16 = @splat(0);
                    const n = l.block(s, 1, 0, @as(usize, @intFromBool(up.y2)) + @intFromBool(left.y2), qz.y2, &first);
                    up.y2 = n > 0;
                    left.y2 = n > 0;
                    spreadFirst(&first, c[0..16]);
                    kind = 0;
                    from = 1;
                }
                for (0..4) |r| for (0..4) |k| {
                    const o = &c[r * 4 + k];
                    const n = l.block(s, kind, from, @as(usize, @intFromBool(up.y[k])) + @intFromBool(left.y[r]), qz.y, o);
                    up.y[k] = n > from;
                    left.y[r] = n > from;
                    any = any or n > 1 or o[0] != 0;
                };
                inline for (.{ "u", "v" }, .{ 16, 20 }) |name, base| for (0..2) |r| for (0..2) |k| {
                    const o = &c[base + r * 2 + k];
                    const n = l.block(s, 2, 0, @as(usize, @intFromBool(@field(up, name)[k])) + @intFromBool(@field(left, name)[r]), qz.uv, o);
                    @field(up, name)[k] = n > 0;
                    @field(left, name)[r] = n > 0;
                    any = any or n > 1 or o[0] != 0;
                };
            } else {
                up.y = @splat(false);
                up.u = @splat(false);
                up.v = @splat(false);
                left.y = @splat(false);
                left.u = @splat(false);
                left.v = @splat(false);
                if (!small) {
                    up.y2 = false;
                    left.y2 = false;
                }
            }

            const at = my * 16 * across + mx * 16;
            if (small) {
                // The four pixels up and to the right serve all the blocks on that side.
                var beyond: [4]u8 = @splat(127);
                if (my > 0) beyond = if (mx + 1 < l.mbw) p.y[at - across + 16 ..][0..4].* else @splat(p.y[at - across + 15]);
                for (0..16) |i| {
                    const x = i % 4;
                    const y = i / 4;
                    const o = at + y * 4 * across + x * 4;
                    const has_top = my > 0 or y > 0;
                    const has_left = mx > 0 or x > 0;
                    var e: [13]u8 = undefined;
                    for (0..4) |k| {
                        e[3 - k] = if (has_left) p.y[o + k * across - 1] else 129;
                        e[5 + k] = if (has_top) p.y[o - across + k] else 127;
                    }
                    e[4] = if (!has_top) 127 else if (!has_left) 129 else p.y[o - across - 1];
                    const upper: [4]u8 = if (x == 3) beyond else if (has_top) p.y[o - across + 4 ..][0..4].* else @splat(127);
                    e[9..13].* = upper;
                    predictSmall(p.y, o, across, modes[i], &e);
                    if (any) addResidue(&c[i], p.y[o..], across);
                }
            } else {
                predict(p.y, at, across, 16, whole, mx, my);
                if (any) for (0..16) |i| addResidue(&c[i], p.y[at + i / 4 * 4 * across + i % 4 * 4 ..], across);
            }
            const half = across / 2;
            const at2 = my * 8 * half + mx * 8;
            for ([2][]u8{ p.u, p.v }, [2]usize{ 16, 20 }) |plane, base| {
                predict(plane, at2, half, 8, chroma, mx, my);
                if (any) for (0..4) |i| addResidue(&c[base + i], plane[at2 + i / 2 * 4 * half + i % 2 * 4 ..], half);
            }

            if (filters.len > 0) {
                var v = levels[segment];
                if (adjusted) v += for_frame + if (small) for_small else 0;
                v = std.math.clamp(v, 0, 63);
                var in = v;
                if (sharpness > 0) in = @min(if (sharpness > 4) in >> 2 else in >> 1, 9 - sharpness);
                in = @max(in, 1);
                filters[my * l.mbw + mx] = if (v == 0) .{} else .{
                    .limit = @intCast(2 * v + in),
                    .inner_limit = @intCast(in),
                    .high = if (v >= 40) 2 else if (v >= 15) 1 else 0,
                    .inner = small or any,
                };
            }
        }
    }
    if (b.ended or streams[(l.mbh - 1) % parts].ended) l.complete = false;
    return .{ .list = filters, .simple = simple };
}

// ---- the loop filter, section 15 -----------------------------------------------------------------------

fn small8(v: i32) i32 {
    return std.math.clamp(v, -128, 127);
}

fn toPixel(v: i32) u8 {
    return @intCast(small8(v) + 128);
}

const Edge = struct {
    p: []u8,
    /// From one pixel to the next across the edge.
    s: usize,

    fn at(e: Edge, o: usize) i32 {
        return @as(i32, e.p[o]) - 128;
    }

    fn within(e: Edge, o: usize, limit: i32) bool {
        const s = e.s;
        return @abs(e.at(o - s) - e.at(o)) * 2 + @abs(e.at(o - 2 * s) - e.at(o + s)) / 2 <= limit;
    }

    fn calm(e: Edge, o: usize, limit: i32) bool {
        const s = e.s;
        const near = struct {
            fn f(x: Edge, i: usize, j: usize, n: i32) bool {
                return @abs(x.at(i) - x.at(j)) <= n;
            }
        }.f;
        return near(e, o - 4 * s, o - 3 * s, limit) and near(e, o - 3 * s, o - 2 * s, limit) and near(e, o - 2 * s, o - s, limit) and
            near(e, o + 3 * s, o + 2 * s, limit) and near(e, o + 2 * s, o + s, limit) and near(e, o + s, o, limit);
    }

    fn sharp(e: Edge, o: usize, limit: i32) bool {
        return @abs(e.at(o - 2 * e.s) - e.at(o - e.s)) > limit or @abs(e.at(o + e.s) - e.at(o)) > limit;
    }

    fn adjust(e: Edge, o: usize, wide: bool) i32 {
        const s = e.s;
        const p0 = e.at(o - s);
        const q0 = e.at(o);
        const x = small8((if (wide) small8(e.at(o - 2 * s) - e.at(o + s)) else 0) + 3 * (q0 - p0));
        const b = small8(x + 3) >> 3;
        const a = small8(x + 4) >> 3;
        e.p[o] = toPixel(q0 - a);
        e.p[o - s] = toPixel(p0 + b);
        return a;
    }

    fn outer(e: Edge, o: usize, limit: i32, f: Filter) void {
        if (!e.within(o, limit) or !e.calm(o, f.inner_limit)) return;
        if (e.sharp(o, f.high)) {
            _ = e.adjust(o, true);
            return;
        }
        const s = e.s;
        const w = small8(small8(e.at(o - 2 * s) - e.at(o + s)) + 3 * (e.at(o) - e.at(o - s)));
        for ([3]i32{ 27, 18, 9 }, 0..) |k, i| {
            const a = small8((k * w + 63) >> 7);
            e.p[o + i * s] = toPixel(e.at(o + i * s) - a);
            e.p[o - (i + 1) * s] = toPixel(e.at(o - (i + 1) * s) + a);
        }
    }

    fn inner(e: Edge, o: usize, limit: i32, f: Filter) void {
        if (!e.within(o, limit) or !e.calm(o, f.inner_limit)) return;
        const s = e.s;
        const high = e.sharp(o, f.high);
        const p1 = e.at(o - 2 * s);
        const q1 = e.at(o + s);
        const a = (e.adjust(o, high) + 1) >> 1;
        if (high) return;
        e.p[o + s] = toPixel(q1 - a);
        e.p[o - 2 * s] = toPixel(p1 + a);
    }
};

fn smooth(l: *const Lossy, filters: Filters) void {
    const p = l.planes;
    for (0..l.mbh) |my| for (0..l.mbw) |mx| {
        const f = filters.list[my * l.mbw + mx];
        if (f.limit == 0) continue;
        const planes = [3]struct { []u8, usize, usize }{ .{ p.y, p.across, 16 }, .{ p.u, p.across / 2, 8 }, .{ p.v, p.across / 2, 8 } };
        // Upright edges first, then level ones.
        for ([2]bool{ true, false }) |upright| for (planes[0..if (filters.simple) 1 else 3]) |q| {
            const stride = q[1];
            const n = q[2];
            const at = my * n * stride + mx * n;
            const e: Edge = .{ .p = q[0], .s = if (upright) 1 else stride };
            const along: usize = if (upright) stride else 1;
            if ((if (upright) mx else my) > 0) for (0..n) |i| {
                const o = at + i * along;
                const limit = @as(i32, f.limit) + 4;
                if (!filters.simple) e.outer(o, limit, f) else if (e.within(o, limit)) _ = e.adjust(o, true);
            };
            if (f.inner) {
                var k: usize = 4;
                while (k < n) : (k += 4) for (0..n) |i| {
                    const o = at + k * e.s + i * along;
                    if (!filters.simple) e.inner(o, f.limit, f) else if (e.within(o, f.limit)) _ = e.adjust(o, true);
                };
            }
        };
    };
}

// ---- colour ---------------------------------------------------------------------------------------------

fn paint(l: *const Lossy, out: []u8, cover: ?[]const u8) void {
    const p = l.planes;
    const half = p.across / 2;
    const rows = (l.h + 1) / 2;
    for (0..l.h) |y| {
        // A row lies between two rows of chroma, nearer to its own.
        const own = y / 2;
        const other = if (y % 2 == 0) own -| 1 else @min(own + 1, rows - 1);
        const row = out[y * l.w * 4 ..][0 .. @as(usize, l.w) * 4];
        const u: Chroma = .{ .near = p.u[own * half ..][0..half], .far = p.u[other * half ..][0..half], .w = l.w };
        const v: Chroma = .{ .near = p.v[own * half ..][0..half], .far = p.v[other * half ..][0..half], .w = l.w };
        for (0..l.w) |x| {
            const c = rgb(p.y[y * p.across + x], u.at(x), v.at(x));
            row[x * 4 ..][0..4].* = c ++ [1]u8{if (cover) |k| k[y * l.w + x] else 255};
        }
    }
}

const Chroma = struct {
    near: []const u8,
    far: []const u8,
    w: u32,

    /// Weighted 9, 3, 3, 1 from the four samples around, rounded in the two steps libwebp
    /// takes.
    fn at(c: Chroma, x: usize) u8 {
        const n = c.near;
        const f = c.far;
        if (x == 0 or x == c.w - 1 and c.w % 2 == 0) {
            const i = x / 2;
            return @intCast((3 * @as(u32, n[i]) + f[i] + 2) >> 2);
        }
        const i = x / 2;
        const j = if (x % 2 == 0) i - 1 else i + 1;
        const sum = @as(u32, n[i]) + n[j] + f[i] + f[j] + 8;
        const mixed = (sum + 2 * (@as(u32, n[j]) + f[i])) >> 3;
        return @intCast((mixed + n[i]) >> 1);
    }
};

fn rgb(y: u8, u: u8, v: u8) [3]u8 {
    const hi = struct {
        fn f(x: u8, k: i32) i32 {
            return @as(i32, x) * k >> 8;
        }
    }.f;
    const l = hi(y, 19077);
    const c = [3]i32{ l + hi(v, 26149) - 14234, l - hi(u, 6419) - hi(v, 13320) + 8708, l + hi(u, 33050) - 17685 };
    var out: [3]u8 = undefined;
    for (&out, c) |*o, x| o.* = clip(x >> 6);
    return out;
}
