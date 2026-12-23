//! Decoding of LZMA2 chunks, for xz. The same algorithm as `std.compress.lzma`, but
//! on a chunk that is wholly in memory and with its state in local variables.

const std = @import("std");

pub const Error = error{Corrupt};

/// A chunk's compressed data at most.
pub const packed_max = 65536;
/// Zeros that have to follow the compressed data in memory. One symbol takes at most
/// some twenty bytes, and only then is looked whether the end was passed.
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
    range: u32,
    code: u32,
    in: *const [packed_max + slack]u8,
    at: usize,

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

    /// `n` bits, the highest first.
    inline fn tree(r: *Range, comptime n: u5, p: *[1 << n]Prob) u32 {
        var m: u32 = 1;
        inline for (0..n) |_| m = m << 1 | r.bit(&p[m]);
        return m - (1 << n);
    }

    inline fn length(r: *Range, l: *Lengths, pos: usize) usize {
        if (r.bit(&l.choice) == 0) return 2 + r.tree(3, &l.low[pos]);
        if (r.bit(&l.choice2) == 0) return 10 + r.tree(3, &l.mid[pos]);
        return 18 + r.tree(8, &l.high);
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

    /// Decode the `size` packed bytes at the start of `in` to exactly `plain` bytes.
    /// `ring` holds the dictionary: `buf`, `pos`, `len` (bytes since it was cleared),
    /// `sent`, `total`, and `flush`, to be called when `pos` reaches the end of `buf`.
    pub fn chunk(d: *Decoder, in: *const [packed_max + slack]u8, size: usize, ring: anytype, plain: usize) !void {
        if (size < 5 or in[0] != 0) return error.Corrupt;
        var r: Range = .{ .range = 0xffffffff, .code = std.mem.readInt(u32, in[1..5], .big), .in = in, .at = 5 };
        const p = &d.probs;
        const buf = ring.buf;
        const pos_mask = (@as(usize, 1) << d.pb) - 1;
        const lit_mask = (@as(usize, 1) << d.lp) - 1;
        const lc: u3 = @intCast(d.lc);
        var state = d.state;
        var rep = d.rep;
        var pos = ring.pos;
        var len = ring.len;
        var left = plain;
        // What was decoded before an error is kept, but for a symbol that took bytes
        // from beyond the end.
        var last: usize = 0;
        errdefer ring.pos = @max(ring.sent, pos -| last);
        while (left > 0) {
            if (r.at > size) return error.Corrupt;
            last = 0;
            const ps = len & pos_mask;
            if (r.bit(&p.is_match[state][ps]) == 0) {
                const before: usize = if (len == 0) 0 else buf[if (pos == 0) buf.len - 1 else pos - 1];
                const t = &p.literal[((len & lit_mask) << lc) + (before >> @intCast(@as(u4, 8) - lc))];
                var m: usize = 1;
                if (state >= 7) {
                    // After a match the byte that would have followed it is a hint.
                    const dist = @as(usize, rep[0]) + 1;
                    if (dist > len or dist > buf.len) return error.Corrupt;
                    var hint: usize = buf[if (pos >= dist) pos - dist else pos + buf.len - dist];
                    while (m < 0x100) {
                        hint <<= 1;
                        const h = hint >> 8 & 1;
                        const b = r.bit(&t[((1 + h) << 8) + m]);
                        m = m << 1 | b;
                        if (h != b) break;
                    }
                }
                while (m < 0x100) m = m << 1 | r.bit(&t[m]);
                buf[pos] = @truncate(m);
                pos += 1;
                len += 1;
                left -= 1;
                last = 1;
                state = if (state < 4) 0 else if (state < 10) state - 3 else state - 6;
                if (pos == buf.len) pos = try wrap(ring, pos);
                continue;
            }
            var n: usize = undefined;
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
            if (dist > len or dist > buf.len or n > left) return error.Corrupt;
            len += n;
            left -= n;
            last = n;
            var from = if (pos >= dist) pos - dist else pos + buf.len - dist;
            while (n > 0) {
                // Up to the end of the ring, for the source or the destination.
                const k = @min(n, buf.len - pos, buf.len - from);
                copy(buf, pos, from, k);
                n -= k;
                pos += k;
                from += k;
                if (from == buf.len) from = 0;
                if (pos == buf.len) pos = try wrap(ring, pos);
            }
        }
        r.normalize();
        if (r.at != size or r.code != 0) return error.Corrupt;
        d.state = state;
        d.rep = rep;
        ring.pos = pos;
        ring.len = len;
        ring.total += plain;
    }
};

/// Put `v` first and move the ones before place `n` one back.
inline fn front(rep: *[4]u32, comptime n: usize, v: u32) void {
    inline for (0..n) |i| rep[n - i] = rep[n - i - 1];
    rep[0] = v;
}

fn wrap(ring: anytype, pos: usize) !usize {
    ring.pos = pos;
    try ring.flush();
    return ring.pos;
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
        const b = @intFromBool(r.code >= r.range);
        if (b != 0) r.code -= r.range;
        high = high << 1 | b;
    }
    v += high << 4;
    var m: u32 = 1;
    inline for (0..4) |i| {
        const b = r.bit(&p.alignment[m]);
        m = m << 1 | b;
        v += @as(u32, b) << i;
    }
    return v;
}

/// Repeat `n` bytes from `from`, which may run into the copy itself.
inline fn copy(buf: []u8, to: usize, from: usize, n: usize) void {
    const apart = if (to > from) to - from else from - to;
    if (apart >= n) {
        @memcpy(buf[to..][0..n], buf[from..][0..n]);
        return;
    }
    if (from > to) return std.mem.copyForwards(u8, buf[to..][0..n], buf[from..][0..n]);
    if (apart == 1) return @memset(buf[to..][0..n], buf[from]);
    for (buf[to..][0..n], buf[from..][0..n]) |*x, s| x.* = s;
}

test "no chunk, however wrong, leads outside the buffers" {
    const Ring = struct {
        buf: []u8,
        pos: usize = 0,
        sent: usize = 0,
        len: usize = 0,
        total: u64 = 0,

        pub fn flush(d: *@This()) error{WriteFailed}!void {
            d.pos = 0;
            d.sent = 0;
        }
    };
    const a = std.testing.allocator;
    const in = try a.create([packed_max + slack]u8);
    defer a.destroy(in);
    @memset(in, 0);
    var d: Decoder = .{};
    var space: [5000]u8 = @splat('x');
    var prng: std.Random.DefaultPrng = .init(0x7a);
    const r = prng.random();
    for (0..3000) |i| {
        const size = r.uintLessThan(usize, 700);
        r.bytes(in[0..size]);
        if (i % 8 != 0) in[0] = 0;
        @memset(in[size..][0..slack], 0);
        var ring: Ring = .{ .buf = space[0 .. 1 + r.uintLessThan(usize, space.len)] };
        ring.pos = r.uintLessThan(usize, ring.buf.len);
        ring.sent = ring.pos;
        ring.len = r.uintLessThan(usize, 9000);
        if (d.setProperties(r.int(u8))) d.reset();
        d.chunk(in, size, &ring, 1 + r.uintLessThan(usize, 20000)) catch {};
        try std.testing.expect(ring.pos < ring.buf.len and ring.sent <= ring.pos);
    }
}
