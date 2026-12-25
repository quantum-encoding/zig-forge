//! Decoding of LZMA2: chunks of LZMA or of plain data around one dictionary. A chunk's
//! compressed data is wholly in memory, and decoding stops wherever it is told to.

const std = @import("std");

pub const Error = error{Corrupt};

/// A chunk's data at most, compressed or plain.
pub const chunk_max = 65536;
/// Bytes that can be read after the compressed data. A symbol has 48 bits at most, each
/// of which takes a byte at most, and only between symbols is the end looked for.
pub const slack = 64;

const Prob = u16;
const half: Prob = 0x400;

const Lengths = struct {
    choice: Prob = half,
    choice2: Prob = half,
    low: [16][8]Prob = @splat(@splat(half)),
    mid: [16][8]Prob = @splat(@splat(half)),
    high: [256]Prob = @splat(half),
};

const Probs = struct {
    is_match: [12][16]Prob = @splat(@splat(half)),
    is_rep: [12]Prob = @splat(half),
    is_rep0: [12]Prob = @splat(half),
    is_rep1: [12]Prob = @splat(half),
    is_rep2: [12]Prob = @splat(half),
    is_rep0_long: [12][16]Prob = @splat(@splat(half)),
    slot: [4][64]Prob = @splat(@splat(half)),
    /// Of distances 4 to 127; the first is unused.
    special: [128]Prob = @splat(half),
    alignment: [16]Prob = @splat(half),
    match_len: Lengths = .{},
    rep_len: Lengths = .{},
    literal: [16][0x300]Prob = @splat(@splat(half)),
};

/// The range decoder. All of its methods are inlined, so that it lives in registers.
const Range = struct {
    range: u32 = 0,
    code: u32 = 0,
    in: *const [chunk_max + slack]u8,
    at: usize = 0,

    inline fn normalize(r: *Range) void {
        if (r.range < 1 << 24) {
            r.range <<= 8;
            r.code = r.code << 8 | r.in[r.at];
            r.at += 1;
        }
    }

    inline fn bit(r: *Range, p: *Prob) u1 {
        r.normalize();
        const bound = (r.range >> 11) * p.*;
        if (r.code < bound) {
            r.range = bound;
            p.* += (0x800 - p.*) >> 5;
            return 0;
        }
        r.range -= bound;
        r.code -= bound;
        p.* -= p.* >> 5;
        return 1;
    }

    /// The same without a branch, for bits that cannot be predicted. Returns `m << 1`
    /// with the bit at its end; `p` is `table[m]`.
    inline fn next(r: *Range, p: *Prob, m: u32) u32 {
        r.normalize();
        const v: u32 = p.*;
        const bound = (r.range >> 11) * v;
        const rest = r.code -% bound;
        // All ones if the bit is 0.
        const zero = 0 -% @as(u32, @intFromBool(r.code < bound));
        r.range = (r.range -% bound) +% (zero & (bound +% bound -% r.range));
        r.code = rest +% (zero & bound);
        // Down by a 32nd, or up by a 32nd of what is missing to 0x800.
        const change = (@as(i32, p.*) + (@as(i32, @bitCast(zero)) & (31 - 0x800))) >> 5;
        p.* = @intCast(@as(i32, p.*) - change);
        return (m << 1) +% 1 +% zero;
    }

    /// `n` bits, the highest first.
    inline fn tree(r: *Range, comptime n: u5, p: *[1 << n]Prob) u32 {
        var m: u32 = 1;
        inline for (0..n) |_| m = r.next(&p[m], m);
        return m - (1 << n);
    }

    inline fn length(r: *Range, l: *Lengths, pos: usize) usize {
        if (r.bit(&l.choice) == 0) return 2 + r.tree(3, &l.low[pos]);
        if (r.bit(&l.choice2) == 0) return 10 + r.tree(3, &l.mid[pos]);
        return 18 + r.tree(8, &l.high);
    }
};

/// The dictionary, in turns.
pub const Ring = struct {
    buf: []u8,
    pos: usize = 0,
    /// Bytes since it was cleared.
    len: usize = 0,

    /// Back at the beginning when the end is reached. What was written since the last
    /// time has to be used first.
    pub fn wrap(r: *Ring) void {
        if (r.pos == r.buf.len) r.pos = 0;
    }

    /// Plain data, no more than there is space up to the end.
    pub fn put(r: *Ring, b: []const u8) void {
        @memcpy(r.buf[r.pos..][0..b.len], b);
        r.pos += b.len;
        r.len +|= b.len;
    }
};

pub const Decoder = struct {
    probs: Probs = .{},
    state: usize = 0,
    /// The last four distances, less one.
    rep: [4]u32 = @splat(0),
    lc: u4 = 0,
    lp: u4 = 0,
    pb: u4 = 0,
    // Of the chunk:
    range: Range,
    size: usize = 0,
    left: usize = 0,
    /// Bytes still missing from the last match.
    rest: usize = 0,

    pub fn reset(d: *Decoder) void {
        d.probs = .{};
        d.state = 0;
        d.rep = @splat(0);
    }

    /// Set the numbers of context bits from their byte. False if it is not valid.
    pub fn setProperties(d: *Decoder, b: u8) bool {
        if (b >= 225) return false;
        const lc = b % 9;
        const lp = b / 9 % 5;
        if (lc + lp > 4) return false;
        d.lc = @intCast(lc);
        d.lp = @intCast(lp);
        d.pb = @intCast(b / 45);
        return true;
    }

    /// Begin a chunk of `size` bytes that become `plain`.
    pub fn begin(d: *Decoder, in: *const [chunk_max + slack]u8, size: usize, plain: usize) Error!void {
        if (size < 5 or in[0] != 0) return error.Corrupt;
        d.range = .{ .range = 0xffffffff, .code = std.mem.readInt(u32, in[1..5], .big), .in = in, .at = 5 };
        d.size = size;
        d.left = plain;
        d.rest = 0;
    }

    /// Go on with the chunk until `ring.pos` is `stop` or the chunk ends, which has to
    /// be exactly where it says.
    pub fn run(d: *Decoder, ring: *Ring, stop: usize) Error!void {
        var r = d.range;
        const p = &d.probs;
        const buf = ring.buf;
        const pos_mask = (@as(usize, 1) << d.pb) - 1;
        const lit_mask = (@as(usize, 1) << d.lp) - 1;
        const lc: u3 = @intCast(d.lc);
        var state = d.state;
        var rep = d.rep;
        var pos = ring.pos;
        var len = ring.len;
        var n = d.rest;
        const end = @min(stop, pos + d.left);
        const start = pos;
        // Positions count from where the dictionary was cleared, and never wrap in 64 bits.
        while (true) {
            if (n > 0) {
                const k = @min(n, end - pos);
                copy(buf, pos, @as(usize, rep[0]) + 1, k);
                n -= k;
                pos += k;
                len += k;
            }
            if (pos == end) break;
            if (r.at > d.size) return error.Corrupt;
            const ps = len & pos_mask;
            if (r.bit(&p.is_match[state][ps]) == 0) {
                const before: usize = if (len == 0) 0 else buf[if (pos == 0) buf.len - 1 else pos - 1];
                const t = &p.literal[((len & lit_mask) << lc) + (before >> @intCast(@as(u4, 8) - lc))];
                var m: u32 = 1;
                if (state >= 7) {
                    // The byte that would have continued the match is a hint, as long
                    // as the bits are its own.
                    const dist = @as(usize, rep[0]) + 1;
                    if (dist > len or dist > buf.len) return error.Corrupt;
                    var hint: u32 = buf[if (pos >= dist) pos - dist else pos + buf.len - dist];
                    var own: u32 = 0x100;
                    inline for (0..8) |_| {
                        hint <<= 1;
                        const h = hint & own;
                        m = r.next(&t[own + h + m], m);
                        own &= if (m & 1 == 0) ~hint else hint;
                    }
                } else inline for (0..8) |_| {
                    m = r.next(&t[m], m);
                }
                buf[pos] = @truncate(m);
                pos += 1;
                len += 1;
                state = if (state < 4) 0 else if (state < 10) state - 3 else state - 6;
                continue;
            }
            if (r.bit(&p.is_rep[state]) == 0) {
                n = r.length(&p.match_len, ps);
                front(&rep, 3, distance(&r, p, n));
                state = if (state < 7) 7 else 10;
            } else if (r.bit(&p.is_rep0[state]) == 0) {
                if (r.bit(&p.is_rep0_long[state][ps]) == 0) {
                    n = 1;
                    state = if (state < 7) 9 else 11;
                } else {
                    n = r.length(&p.rep_len, ps);
                    state = if (state < 7) 8 else 11;
                }
            } else {
                if (r.bit(&p.is_rep1[state]) == 0) {
                    front(&rep, 1, rep[1]);
                } else if (r.bit(&p.is_rep2[state]) == 0) {
                    front(&rep, 2, rep[2]);
                } else front(&rep, 3, rep[3]);
                n = r.length(&p.rep_len, ps);
                state = if (state < 7) 8 else 11;
            }
            // The mark of an end, distance 2^32, is not allowed in a chunk; it fails
            // here like any other distance beyond the dictionary.
            const dist = @as(usize, rep[0]) + 1;
            if (dist > len or dist > buf.len or n > d.left - (pos - start)) return error.Corrupt;
        }
        d.left -= pos - start;
        if (d.left == 0) {
            r.normalize();
            if (r.at != d.size or r.code != 0) return error.Corrupt;
        }
        d.range = r;
        d.rest = n;
        d.state = state;
        d.rep = rep;
        ring.pos = pos;
        ring.len = len;
    }
};

/// Put `v` first and move the ones before place `n` one back.
inline fn front(rep: *[4]u32, comptime n: usize, v: u32) void {
    inline for (0..n) |i| rep[n - i] = rep[n - i - 1];
    rep[0] = v;
}

inline fn distance(r: *Range, p: *Probs, n: usize) u32 {
    const slot = r.tree(6, &p.slot[@min(n - 2, 3)]);
    if (slot < 4) return slot;
    const bits: u5 = @intCast((slot >> 1) - 1);
    var v = (2 | (slot & 1)) << bits;
    if (slot < 14) {
        // The low bits, lowest first; each slot has its own part of the table.
        const base = v - slot;
        var m: u32 = 1;
        for (0..bits) |i| {
            const b = r.bit(&p.special[base + m]);
            m = m << 1 | b;
            v += @as(u32, b) << @intCast(i);
        }
        return v;
    }
    var high: u32 = 0;
    for (0..bits - 4) |_| {
        r.normalize();
        r.range >>= 1;
        const less = 0 -% @as(u32, @intFromBool(r.code < r.range));
        r.code = r.code -% r.range +% (less & r.range);
        high = (high << 1) +% 1 +% less;
    }
    v += high << 4;
    var m: u32 = 1;
    inline for (0..4) |i| {
        m = r.next(&p.alignment[m], m);
        v += (m & 1) << i;
    }
    return v;
}

/// Repeat `n` bytes from `dist` back, around the ring and perhaps into the copy itself.
inline fn copy(buf: []u8, at: usize, dist: usize, count: usize) void {
    var to = at;
    var n = count;
    if (dist > to) {
        const from = to + buf.len - dist;
        const k = @min(n, buf.len - from);
        // The source is ahead, or the distance is the whole ring.
        for (buf[to..][0..k], buf[from..][0..k]) |*x, s| x.* = s;
        to += k;
        n -= k;
        if (n == 0) return;
    }
    const from = to - dist;
    if (dist >= n) return @memcpy(buf[to..][0..n], buf[from..][0..n]);
    if (dist == 1) return @memset(buf[to..][0..n], buf[from]);
    for (buf[to..][0..n], buf[from..][0..n]) |*x, s| x.* = s;
}
