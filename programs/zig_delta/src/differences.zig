//! Coding of differences: an arithmetic coder of bits, whose probabilities come from
//! what differed before and from the old file, which both sides have. The numbers that
//! matter most are addresses in programs. When something moved, all that points to it
//! differs by the same amount, so the place that an old byte's number points to tells
//! more about its difference than the bytes before it. FORMAT.md has every step.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Bytes of the source that are needed around those that are coded.
pub const margin = 4;
const views = 7;
const table_log = 18;
/// As many bytes without a difference are taken at once after as many before them.
pub const quiet = 32;

/// The bytes of `old` from `margin` before `at` to `margin` behind `n`; 0 where it has none.
pub fn around(out: []u8, old: []const u8, at: usize, n: usize) void {
    const before = @min(at, margin);
    const behind = @min(old.len - at - n, margin);
    @memset(out[0 .. margin - before], 0);
    @memcpy(out[margin - before ..][0 .. before + n + behind], old[at - before ..][0 .. before + n + behind]);
    @memset(out[margin + n + behind ..][0 .. margin - behind], 0);
}

/// 4096 / (1 + e^(-x/256)), and its inverse.
const squash = blk: {
    @setEvalBranchQuota(100_000);
    var t: [4096]u16 = undefined;
    for (&t, 0..) |*y, i| {
        const x: f64 = @floatFromInt(@as(i32, i) - 2048);
        y.* = @intFromFloat(@min(4095, @max(1, @round(4096 / (1 + @exp(-x / 256))))));
    }
    break :blk t;
};
const stretch = blk: {
    @setEvalBranchQuota(100_000);
    var t: [4096]i16 = undefined;
    t[0] = -2047;
    for (t[1..], 1..) |*y, i| {
        const p: f64 = @floatFromInt(i);
        y.* = @intFromFloat(@min(2047, @max(-2047, @round(256 * @log(p / (4096 - p))))));
    }
    break :blk t;
};

fn mix(a: u32, b: u32) u32 {
    const x = (a ^ (b *% 0x9E3779B1)) *% 0x85EBCA6B;
    return x ^ x >> 15;
}

const Set = struct {
    odds: *[views][1 << table_log]u16,
    weights: [256][views]i32,

    fn clear(s: *Set) void {
        for (s.odds) |*t| @memset(t, 1 << 15);
        s.weights = @splat(@splat(20000));
    }

    /// Code one bit, seen in `views` ways.
    inline fn bit(s: *Set, comptime way: Way, c: *Coder(way), at: [views]u32, choice: u8, given: u1) u1 {
        const w = &s.weights[choice];
        var p: [views]*u16 = undefined;
        var x: [views]i32 = undefined;
        var sum: i64 = 0;
        for (&p, &x, w, s.odds, at) |*pi, *xi, wi, *t, a| {
            pi.* = &t[a >> 32 - table_log];
            xi.* = stretch[pi.*.* >> 4];
            sum += @as(i64, xi.*) * wi;
        }
        const guess = squash[@intCast(std.math.clamp(sum >> 16, -2047, 2047) + 2048)];
        const b = c.bit(guess, given);
        const wrong = ((@as(i32, b) << 12) - guess) * 6;
        for (w, x) |*wi, xi| wi.* = std.math.clamp(wi.* + ((xi * wrong + (1 << 13)) >> 14), -(1 << 20), 1 << 20);
        for (p) |pi| learn(pi, b);
        return b;
    }
};

/// The upper 12 bits are the odds of a 1, the lower 4 how often they were changed: what is
/// seen first counts most.
inline fn learn(p: *u16, b: u1) void {
    const n: usize = p.* & 15;
    const odds: i32 = p.* >> 4;
    const to: i32 = if (b == 1) 4095 else 0;
    const next = odds + (((to - odds) * share[n] + (1 << 15)) >> 16);
    p.* = @as(u16, @intCast(next)) << 4 | @as(u16, @intCast(@min(n + 1, 6)));
}

/// 65536 / (n + 1.6)
const share = [7]i32{ 40960, 25206, 18204, 14247, 11703, 9930, 8623 };

pub const Way = enum { encode, decode };

pub fn Coder(comptime way: Way) type {
    return switch (way) {
        .encode => struct {
            gpa: Allocator,
            out: std.ArrayList(u8) = .empty,
            low: u32 = 0,
            high: u32 = 0xffffffff,
            failed: bool = false,

            inline fn bit(c: *@This(), p: u16, b: u1) u1 {
                const mid = c.low + @as(u32, @intCast(@as(u64, c.high - c.low) * p >> 12));
                if (b == 1) c.high = mid else c.low = mid + 1;
                while ((c.low ^ c.high) >> 24 == 0) {
                    c.put(@intCast(c.high >> 24));
                    c.low <<= 8;
                    c.high = c.high << 8 | 255;
                }
                return b;
            }

            fn put(c: *@This(), x: u8) void {
                c.out.append(c.gpa, x) catch {
                    c.failed = true;
                };
            }

            /// The end of what one decoder reads.
            pub fn end(c: *@This()) void {
                for (0..4) |i| c.put(@truncate(c.low >> @intCast(24 - 8 * i)));
                c.low = 0;
                c.high = 0xffffffff;
            }
        },
        .decode => struct {
            in: []const u8,
            at: usize = 0,
            low: u32 = 0,
            high: u32 = 0xffffffff,
            value: u32 = 0,
            /// More was read than there is.
            short: bool = false,

            pub fn init(in: []const u8) @This() {
                var c: @This() = .{ .in = in };
                for (0..4) |_| c.next();
                return c;
            }

            inline fn bit(c: *@This(), p: u16, _: u1) u1 {
                const mid = c.low + @as(u32, @intCast(@as(u64, c.high - c.low) * p >> 12));
                const b = @intFromBool(c.value <= mid);
                if (b == 1) c.high = mid else c.low = mid + 1;
                while ((c.low ^ c.high) >> 24 == 0) {
                    c.low <<= 8;
                    c.high = c.high << 8 | 255;
                    c.next();
                }
                return b;
            }

            fn next(c: *@This()) void {
                c.value <<= 8;
                if (c.at < c.in.len) {
                    c.value |= c.in[c.at];
                    c.at += 1;
                } else c.short = true;
            }
        },
    };
}

/// What was learned. Both sides have to go through the same bytes in the same order.
pub const Model = struct {
    zero: Set,
    value: Set,
    calm: [256]u16 = undefined,
    /// Which of the last 32 differences were not zero, the latest in the lowest bit.
    history: u32 = 0,
    /// The last three differences.
    last: u32 = 0,
    /// The last one that was not zero.
    nonzero: u32 = 0,
    calms: u8 = 0,
    /// Of the field that the bytes may belong to: the number there, where it points if it
    /// is relative, how many bytes ago it began, and the differences in it.
    number: u32 = 0,
    target: u32 = 0,
    into: u32 = 0,
    field: u32 = 0,
    /// Where the bytes went.
    shift: u32 = 0,

    pub fn create(gpa: Allocator) Allocator.Error!*Model {
        const m = try gpa.create(Model);
        errdefer gpa.destroy(m);
        const T = [views][1 << table_log]u16;
        const a = try gpa.create(T);
        errdefer gpa.destroy(a);
        const b = try gpa.create(T);
        m.* = .{ .zero = .{ .odds = a, .weights = undefined }, .value = .{ .odds = b, .weights = undefined } };
        m.zero.clear();
        m.value.clear();
        @memset(&m.calm, 1 << 15);
        return m;
    }

    pub fn destroy(m: *Model, gpa: Allocator) void {
        gpa.destroy(m.zero.odds);
        gpa.destroy(m.value.odds);
        gpa.destroy(m);
    }

    /// Before the first byte of a piece, which is `shift` further on in the source.
    pub fn piece(m: *Model, shift: u32) void {
        m.history = 0;
        m.last = 0;
        m.into = 0;
        m.shift = shift;
    }

    /// Code `d`, the differences to `old[margin..][0..d.len]`, which stand at `at` in the
    /// source. Those of a piece may be coded in parts, all of which but the last are a
    /// multiple of `quiet` long.
    pub fn code(m: *Model, comptime way: Way, c: *Coder(way), old: []const u8, at: u64, d: []u8) void {
        std.debug.assert(old.len == d.len + 2 * margin);
        var i: usize = 0;
        while (i < d.len) {
            var n = d.len - i;
            if (n >= quiet and m.history == 0) {
                const p = &m.calm[m.calms];
                const all: u1 = @intFromBool(way == .encode and std.mem.allEqual(u8, d[i..][0..quiet], 0));
                const b = c.bit(@max(1, p.* >> 4), all);
                if (b == 1) p.* += (65535 - p.*) >> 5 else p.* -= p.* >> 5;
                m.calms = m.calms << 1 | b;
                if (b == 1) {
                    if (way == .decode) @memset(d[i..][0..quiet], 0);
                    m.last = 0;
                    i += quiet;
                    continue;
                }
                n = quiet;
            }
            for (0..@min(n, quiet)) |_| {
                m.byte(way, c, old, i, @truncate(at + i), &d[i]);
                i += 1;
            }
        }
    }

    inline fn byte(m: *Model, comptime way: Way, c: *Coder(way), old: []const u8, i: usize, at: u32, d: *u8) void {
        const o = old[margin + i ..];
        const b0: u32 = o[0];
        const b1: u32 = old[margin + i - 1];
        const b2: u32 = old[margin + i - 2];
        if (m.history & 15 == 0) {
            m.number = std.mem.readInt(u32, o[0..4], .little);
            m.target = m.number +% at;
            m.into = 0;
            m.field = 0;
        }
        const lane = at & 3;
        const word = m.last & ((@as(u32, 1) << @intCast(8 * lane)) - 1);
        const aim = arm(std.mem.readInt(u32, old[margin + i - lane ..][0..4], .little), at - lane);
        const k = m.into;
        const v = [views]u32{
            mix(m.history & 0xffff, 0),
            mix(mix(b0, b1), mix(m.history & 7, b2 >> 4)),
            mix(m.last, lane),
            mix(mix(m.target, k), mix(m.field, m.shift)),
            mix(mix(m.target >> 10, k | b1 << 8), mix(m.field, m.shift)),
            mix(mix(aim >> 8, word), mix(lane, m.shift)),
            mix(mix(m.number >> 8, k), m.field),
        };
        const some = m.zero.bit(way, c, v, @truncate(m.history), @intFromBool(way == .encode and d.* != 0));
        if (some == 1) {
            var node: u32 = 1;
            const choice: u8 = @intCast(@as(u32, @min(k, 3)) * 4 + lane);
            const u = [views]u32{ m.last & 0xffff, m.nonzero | 1 << 29, mix(b0, (m.last & 255) | (m.history & 15) << 8), v[3], v[4], v[5], v[6] };
            for (0..8) |j| {
                var w: [views]u32 = undefined;
                for (&w, u) |*x, y| x.* = mix(y, node *% 0x2545F491);
                const given: u1 = if (way == .encode) @truncate(d.* >> @intCast(7 - j)) else 0;
                node = node << 1 | m.value.bit(way, c, w, choice, given);
            }
            if (way == .decode) d.* = @truncate(node);
            m.nonzero = node & 255;
        } else if (way == .decode) d.* = 0;
        const x: u32 = if (some == 1) m.nonzero else 0;
        m.history = m.history << 1 | some;
        m.last = (m.last << 8 & 0xffffff) | x;
        m.field = m.field << 8 | x;
        m.into = @min(m.into + 1, 7);
    }
};

/// Where an instruction of 64-bit ARM points if it is a jump, a call or the page of an
/// address, and otherwise the instruction.
inline fn arm(w: u32, at: u32) u32 {
    if (w & 0x7c000000 == 0x14000000) return at +% ((w & 0x03ffffff) << 2);
    if (w & 0x9f000000 == 0x90000000) return (at >> 12) +% ((w >> 29 & 3) | (w >> 3 & 0x1ffffc)) +% 0x40000000;
    return w;
}

test "the tables are those of FORMAT.md" {
    // Written there, and computed by tools/reference.py as well.
    const testing = std.testing;
    try testing.expectEqual(1, squash[0]);
    try testing.expectEqual(2048, squash[2048]);
    try testing.expectEqual(4095, squash[4095]);
    var h: [32]u8 = undefined;
    var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (squash) |x| sha.update(&std.mem.toBytes(std.mem.nativeToLittle(u16, x)));
    for (stretch) |x| sha.update(&std.mem.toBytes(std.mem.nativeToLittle(i16, x)));
    sha.final(&h);
    var want: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, "067d27debb001f61de21ea166cf941964d50703c25adf4eb6ec0b9f7de52476d");
    try testing.expectEqualSlices(u8, &want, &h);
}
