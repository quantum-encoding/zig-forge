//! Decoding of Zstandard blocks, RFC 8878, with tables instead of trees.
//!
//! `Blocks` turns the blocks of one frame into data; codec.zig reads the frame's
//! header, and compares its length and checksum. Everything that comes from the
//! file is checked before it is used as an index or a length.

const std = @import("std");
const std_zstd = std.compress.zstd;

pub const Error = error{Corrupt};

pub const block_max = 128 * 1024;
/// Bytes that may be read or written past the end of a buffer, so that copying and
/// loading need not look for it each time.
pub const slack = 32;

// ── Bits ────────────────────────────────────────────────────────────────────

/// Reads a stream from its end to its beginning, as these streams are written. The
/// memory behind `b` has to go on for `slack` bytes.
const Backward = struct {
    p: [*]const u8,
    /// Bits left; negative once more were asked for.
    left: i64,

    /// The highest set bit of the last byte only marks the end.
    fn init(b: []const u8) Error!Backward {
        if (b.len == 0 or b[b.len - 1] == 0) return error.Corrupt;
        return .{ .p = b.ptr, .left = @as(i64, @intCast(b.len)) * 8 - 1 - @clz(b[b.len - 1]) };
    }

    inline fn load(r: *const Backward, at: usize) u64 {
        return std.mem.readInt(u64, r.p[at >> 3 ..][0..8], .little) >> @intCast(at & 7);
    }

    /// Up to 56 bits. Past the beginning everything is 0.
    inline fn read(r: *Backward, n: u6) u64 {
        r.left -= n;
        if (r.left < 0) return 0;
        return r.load(@intCast(r.left)) & ((@as(u64, 1) << n) - 1);
    }

    /// The next `n` bits without taking them, with zeros past the beginning.
    inline fn peek(r: *const Backward, n: u6) u64 {
        if (r.left >= n) return r.load(@intCast(r.left - n)) & ((@as(u64, 1) << n) - 1);
        if (r.left <= 0) return 0;
        const have: u6 = @intCast(r.left);
        return (r.load(0) & ((@as(u64, 1) << have) - 1)) << (n - have);
    }
};

/// Reads from the beginning, for the descriptions of tables.
const Forward = struct {
    b: []const u8,
    at: usize = 0,

    fn read(r: *Forward, n: u5) Error!u32 {
        var v: u32 = 0;
        for (0..n) |i| {
            if (r.at >= r.b.len * 8) return error.Corrupt;
            v |= @as(u32, r.b[r.at >> 3] >> @intCast(r.at & 7) & 1) << @intCast(i);
            r.at += 1;
        }
        return v;
    }
};

// ── Finite state entropy tables ─────────────────────────────────────────────

const State = struct { base: u16, bits: u8, symbol: u8 };

fn Table(comptime max_log: u4) type {
    return struct {
        const Self = @This();
        s: [1 << max_log]State = undefined,
        log: u4 = 0,
        ready: bool = false,

        /// A table that always gives the same symbol.
        fn single(t: *Self, symbol: u8) void {
            t.s[0] = .{ .base = 0, .bits = 0, .symbol = symbol };
            t.log = 0;
            t.ready = true;
        }

        /// Build from probabilities, of which -1 stands for "less than one".
        fn build(t: *Self, norm: []const i16, log: u4) Error!void {
            const size = @as(usize, 1) << log;
            var next: [256]u16 = undefined;
            var high = size;
            for (norm, 0..) |p, i| {
                if (p == -1) {
                    high -= 1;
                    t.s[high].symbol = @intCast(i);
                    next[i] = 1;
                } else next[i] = @intCast(p);
            }
            const step = (size >> 1) + (size >> 3) + 3;
            var pos: usize = 0;
            for (norm, 0..) |p, i| {
                if (p <= 0) continue;
                for (0..@intCast(p)) |_| {
                    t.s[pos].symbol = @intCast(i);
                    pos = (pos + step) & (size - 1);
                    while (pos >= high) pos = (pos + step) & (size - 1);
                }
            }
            if (pos != 0) return error.Corrupt;
            for (t.s[0..size]) |*x| {
                const n = next[x.symbol];
                next[x.symbol] += 1;
                const bits: u4 = log - std.math.log2_int(u16, n);
                x.bits = bits;
                x.base = @intCast((@as(usize, n) << bits) - size);
            }
            t.log = log;
            t.ready = true;
        }

        /// Read a description and build. Returns the bytes it took.
        fn describe(t: *Self, b: []const u8, symbols: usize) Error!usize {
            var r: Forward = .{ .b = b };
            const log = try r.read(4) + 5;
            if (log > max_log) return error.Corrupt;
            var norm: [256]i16 = @splat(0);
            var left: i32 = @as(i32, 1) << @intCast(log);
            var n: usize = 0;
            while (left > 0) {
                if (n >= symbols) return error.Corrupt;
                // Values up to left + 1, of which the small ones take a bit less.
                const bits: u5 = std.math.log2_int(u32, @intCast(left + 1)) + 1;
                const low = (@as(u32, 1) << (bits - 1)) - 1;
                const short = (@as(u32, 1) << bits) - 1 - @as(u32, @intCast(left + 1));
                var v = try r.read(bits - 1);
                if (v >= short) {
                    v |= try r.read(1) << (bits - 1);
                    if (v > low) v -= short;
                }
                const p = @as(i32, @intCast(v)) - 1;
                left -= if (p < 0) 1 else p;
                norm[n] = @intCast(p);
                n += 1;
                if (p == 0) while (true) {
                    // How many more zeros follow, three meaning "and maybe more".
                    const more = try r.read(2);
                    n += more;
                    if (n > symbols) return error.Corrupt;
                    if (more != 3) break;
                };
            }
            if (left != 0) return error.Corrupt;
            try t.build(norm[0..n], @intCast(log));
            return (r.at + 7) / 8;
        }
    };
}

// ── Huffman codes of the literals ───────────────────────────────────────────

const Code = struct { symbol: u8, bits: u8 };
const max_code = 11;

const Huffman = struct {
    t: [1 << max_code]Code = undefined,
    log: u4 = 0,

    /// Read a description and build. Returns the bytes it took.
    fn describe(h: *Huffman, b: []const u8) Error!usize {
        if (b.len == 0) return error.Corrupt;
        var weights: [256]u8 = @splat(0);
        var n: usize = 0;
        var used: usize = 1;
        if (b[0] >= 128) {
            n = b[0] - 127;
            used += (n + 1) / 2;
            if (b.len < used) return error.Corrupt;
            for (weights[0..n], 0..) |*w, i| w.* = if (i % 2 == 0) b[1 + i / 2] >> 4 else b[1 + i / 2] & 15;
        } else {
            used += b[0];
            if (b.len < used) return error.Corrupt;
            var t: Table(6) = .{};
            const at = try t.describe(b[1..used], 13);
            if (at > b[0]) return error.Corrupt;
            var r: Backward = try .init(b[1 + at .. used]);
            var one: usize = @intCast(r.read(t.log));
            var two: usize = @intCast(r.read(t.log));
            if (r.left < 0) return error.Corrupt;
            // Two states take turns until the bits run out.
            while (true) {
                if (n + 2 > 255) return error.Corrupt;
                weights[n] = t.s[one].symbol;
                n += 1;
                one = t.s[one].base + @as(usize, @intCast(r.read(@intCast(t.s[one].bits))));
                if (r.left < 0) {
                    weights[n] = t.s[two].symbol;
                    n += 1;
                    break;
                }
                std.mem.swap(usize, &one, &two);
            }
        }
        // The last weight is left out: it fills the total up to a power of two.
        var total: u32 = 0;
        for (weights[0..n]) |w| {
            if (w > max_code) return error.Corrupt;
            if (w > 0) total += @as(u32, 1) << @intCast(w - 1);
        }
        if (total == 0) return error.Corrupt;
        const log = @as(u32, std.math.log2_int(u32, total)) + 1;
        if (log > max_code) return error.Corrupt;
        const rest = (@as(u32, 1) << @intCast(log)) - total;
        if (!std.math.isPowerOfTwo(rest)) return error.Corrupt;
        weights[n] = @as(u8, std.math.log2_int(u32, rest)) + 1;
        n += 1;

        var at: usize = 0;
        for (1..log + 1) |w| for (weights[0..n], 0..) |x, i| {
            if (x != w) continue;
            const size = @as(usize, 1) << @intCast(w - 1);
            @memset(h.t[at..][0..size], .{ .symbol = @intCast(i), .bits = @intCast(log + 1 - w) });
            at += size;
        };
        h.log = @intCast(log);
        return used;
    }

    fn decode(h: *const Huffman, b: []const u8, out: []u8) Error!void {
        var r: Backward = try .init(b);
        const log: u6 = h.log;
        var i: usize = 0;
        // Five codes of up to 11 bits fit in one load.
        while (r.left >= 56 and out.len - i >= 5) {
            var w = r.load(@intCast(r.left - 56)) << 8;
            var used: u32 = 0;
            for (out[i..][0..5]) |*o| {
                const c = h.t[@intCast(w >> @intCast(@as(u7, 64) - log))];
                o.* = c.symbol;
                w <<= @intCast(c.bits);
                used += c.bits;
            }
            r.left -= used;
            i += 5;
        }
        for (out[i..]) |*o| {
            const c = h.t[@intCast(r.peek(log))];
            o.* = c.symbol;
            r.left -= c.bits;
        }
        if (r.left != 0) return error.Corrupt;
    }
};

// ── Blocks ──────────────────────────────────────────────────────────────────

pub const Blocks = struct {
    huffman: Huffman = .{},
    has_huffman: bool = false,
    lengths: Table(9) = .{},
    offsets: Table(8) = .{},
    matches: Table(9) = .{},
    repeat: [3]u32 = .{ 1, 4, 8 },
    literals: [block_max + slack]u8 = undefined,

    /// Forget everything, for a new frame.
    pub fn reset(d: *Blocks) void {
        d.has_huffman = false;
        d.lengths.ready = false;
        d.offsets.ready = false;
        d.matches.ready = false;
        d.repeat = .{ 1, 4, 8 };
    }

    /// Decode a compressed block, whose memory has to go on for `slack` bytes, to
    /// `out[at..]`, where there is room for `limit` bytes and `slack`. What came
    /// before stands in `out[at - history .. at]`. Returns the number of bytes.
    pub fn decode(d: *Blocks, b: []const u8, out: []u8, at: usize, history: usize, limit: usize) Error!usize {
        var literals: []const u8 = &.{};
        const used = try d.readLiterals(b, limit, &literals);
        return d.sequences(b[used..], literals, out, at, history, limit);
    }

    /// The literals section. Returns its size.
    fn readLiterals(d: *Blocks, b: []const u8, limit: usize, literals: *[]const u8) Error!usize {
        if (b.len == 0) return error.Corrupt;
        const kind = b[0] & 3;
        const format = b[0] >> 2 & 3;
        if (kind < 2) {
            const head: usize = if (format & 1 == 0) 1 else if (format == 1) 2 else 3;
            if (b.len < head) return error.Corrupt;
            const v = std.mem.readVarInt(u32, b[0..head], .little);
            const n: usize = v >> if (head == 1) @as(u5, 3) else 4;
            if (n > limit) return error.Corrupt;
            if (kind == 0) {
                if (b.len - head < n) return error.Corrupt;
                literals.* = b[head..][0..n];
                return head + n;
            }
            if (b.len == head) return error.Corrupt;
            @memset(d.literals[0..n], b[head]);
            literals.* = d.literals[0..n];
            return head + 1;
        }
        const head: usize = if (format < 2) 3 else format + 2;
        if (b.len < head) return error.Corrupt;
        const v = std.mem.readVarInt(u64, b[0..head], .little) >> 4;
        const bits: u6 = switch (format) {
            0, 1 => 10,
            2 => 14,
            else => 18,
        };
        const mask = (@as(u64, 1) << bits) - 1;
        const n: usize = @intCast(v & mask);
        const size: usize = @intCast(v >> bits & mask);
        if (n > limit or b.len - head < size) return error.Corrupt;
        var s = b[head..][0..size];
        if (kind == 2) {
            d.has_huffman = false;
            s = s[try d.huffman.describe(s)..];
            d.has_huffman = true;
        } else if (!d.has_huffman) return error.Corrupt;
        const o = d.literals[0..n];
        if (format == 0) {
            try d.huffman.decode(s, o);
        } else {
            // Four streams, the sizes of the first three in front.
            if (s.len < 6) return error.Corrupt;
            const part = (n + 3) / 4;
            if (part * 3 > n) return error.Corrupt;
            var from: usize = 6;
            for (0..4) |i| {
                const len = if (i < 3) std.mem.readInt(u16, s[i * 2 ..][0..2], .little) else s.len - from;
                if (s.len - from < len) return error.Corrupt;
                try d.huffman.decode(s[from..][0..len], if (i < 3) o[part * i ..][0..part] else o[part * 3 ..]);
                from += len;
            }
        }
        literals.* = o;
        return head + size;
    }

    fn sequences(d: *Blocks, b: []const u8, literals: []const u8, out: []u8, start: usize, history: usize, limit: usize) Error!usize {
        if (b.len == 0) return error.Corrupt;
        var count: usize = b[0];
        var i: usize = 1;
        if (count >= 128) {
            const more: usize = if (count == 255) 2 else 1;
            if (b.len < 1 + more) return error.Corrupt;
            count = if (more == 1) (count - 128) * 256 + b[1] else @as(usize, std.mem.readInt(u16, b[1..3], .little)) + 0x7f00;
            i += more;
        }
        var from: usize = 0;
        var at = start;
        const end = start + limit;
        if (count == 0) {
            if (i != b.len) return error.Corrupt;
        } else {
            if (b.len <= i) return error.Corrupt;
            const modes = b[i];
            i += 1;
            if (modes & 3 != 0) return error.Corrupt;
            i += try table(&d.lengths, modes >> 6, b[i..], &std_zstd.literals_length_default_distribution, 6, 36);
            i += try table(&d.offsets, modes >> 4 & 3, b[i..], &std_zstd.offset_codes_default_distribution, 5, 32);
            i += try table(&d.matches, modes >> 2 & 3, b[i..], &std_zstd.match_lengths_default_distribution, 6, 53);

            var r: Backward = try .init(b[i..]);
            var ls: usize = @intCast(r.read(d.lengths.log));
            var os: usize = @intCast(r.read(d.offsets.log));
            var ms: usize = @intCast(r.read(d.matches.log));
            var repeat = d.repeat;
            while (true) {
                const l = d.lengths.s[ls];
                const o = d.offsets.s[os];
                const m = d.matches.s[ms];
                const raw: u64 = (@as(u64, 1) << @intCast(o.symbol)) + r.read(@intCast(o.symbol));
                const mc = std_zstd.match_length_code_table[m.symbol];
                const match: usize = mc[0] + @as(usize, @intCast(r.read(mc[1])));
                const lc = std_zstd.literals_length_code_table[l.symbol];
                const lits: usize = lc[0] + @as(usize, @intCast(r.read(lc[1])));

                var offset: u32 = undefined;
                if (raw > 3) {
                    offset = @intCast(raw - 3);
                    repeat[2] = repeat[1];
                    repeat[1] = repeat[0];
                    repeat[0] = offset;
                } else {
                    // One of the last three, or without literals the other two and
                    // one less than the last.
                    const k: usize = @intCast(raw - 1 + @intFromBool(lits == 0));
                    offset = if (k < 3) repeat[k] else repeat[0] - 1;
                    if (offset == 0) return error.Corrupt;
                    if (k > 1) repeat[2] = repeat[1];
                    if (k > 0) {
                        repeat[1] = repeat[0];
                        repeat[0] = offset;
                    }
                }

                if (lits > literals.len - from or lits + match > end - at) return error.Corrupt;
                copyWide(out[at..], literals.ptr + from, lits);
                from += lits;
                at += lits;
                if (offset > at - start + history) return error.Corrupt;
                copyMatch(out, at, offset, match);
                at += match;

                count -= 1;
                if (count == 0) break;
                ls = l.base + @as(usize, @intCast(r.read(@intCast(l.bits))));
                ms = m.base + @as(usize, @intCast(r.read(@intCast(m.bits))));
                os = o.base + @as(usize, @intCast(r.read(@intCast(o.bits))));
            }
            if (r.left != 0) return error.Corrupt;
            d.repeat = repeat;
        }
        const rest = literals[from..];
        if (rest.len > end - at) return error.Corrupt;
        @memcpy(out[at..][0..rest.len], rest);
        return at + rest.len - start;
    }
};

/// Make a table ready as the mode says: usual, one symbol, described, or as before.
/// Returns the bytes that it took.
fn table(t: anytype, mode: u8, b: []const u8, usual: []const i16, log: u4, symbols: usize) Error!usize {
    switch (mode) {
        0 => {
            try t.build(usual, log);
            return 0;
        },
        1 => {
            if (b.len == 0 or b[0] >= symbols) return error.Corrupt;
            t.single(b[0]);
            return 1;
        },
        2 => {
            t.ready = false;
            return t.describe(b, symbols);
        },
        else => return if (t.ready) 0 else error.Corrupt,
    }
}

/// Copy `n` bytes, or up to `slack` / 2 more.
inline fn copyWide(to: []u8, from: [*]const u8, n: usize) void {
    if (n <= 16) {
        to[0..16].* = from[0..16].*;
    } else @memcpy(to[0..n], from[0..n]);
}

/// Repeat what stands `offset` bytes back, which may run into the copy itself.
/// Writes up to `slack` / 2 bytes too many.
inline fn copyMatch(out: []u8, at: usize, offset: usize, n: usize) void {
    const from = at - offset;
    if (offset >= 16) {
        const to = out[at..][0 .. n + 16];
        const source = out[from..][0 .. n + 16];
        var i: usize = 0;
        while (i < n) : (i += 16) to[i..][0..16].* = source[i..][0..16].*;
    } else if (offset == 1) {
        @memset(out[at..][0..n], out[from]);
    } else {
        const to = out[at..][0..n];
        const source = out[from..][0..n];
        for (to, source) |*d, s| d.* = s;
    }
}

test "no block, however wrong, leads outside the buffers" {
    const a = std.testing.allocator;
    const d = try a.create(Blocks);
    defer a.destroy(d);
    d.* = .{};
    const out = try a.alloc(u8, 2 * block_max + slack);
    defer a.free(out);
    @memset(out, 'x');
    var b: [600 + slack]u8 = @splat(0);
    var prng: std.Random.DefaultPrng = .init(8878);
    const r = prng.random();
    for (0..40000) |i| {
        const n = r.uintLessThan(usize, 600);
        r.bytes(b[0..n]);
        if (n > 8) switch (i % 4) {
            // Raw or repeated literals, so that the sequences are reached, with each
            // way of giving their number and simple modes for the tables.
            0, 1 => {
                b[0] = r.uintLessThan(u8, 6) << 3 | @as(u8, @intCast(i % 4));
                const at: usize = if (i % 4 == 0) 1 + (b[0] >> 3) else 2;
                b[at] = switch (r.uintLessThan(u8, 4)) {
                    0 => 255,
                    1 => 128 + r.uintLessThan(u8, 127),
                    else => 1 + r.uintLessThan(u8, 30),
                };
                const modes = at + @as(usize, if (b[at] == 255) 3 else if (b[at] >= 128) 2 else 1);
                if (modes < n) b[modes] &= r.int(u8) & 0xfc;
            },
            // Described Huffman codes.
            2 => b[0] = b[0] & 0xf0 | 2 | r.uintLessThan(u8, 2) << 2,
            else => {},
        };
        const history = r.uintLessThan(usize, block_max);
        const got = d.decode(b[0..n], out, block_max, history, block_max) catch continue;
        try std.testing.expect(got <= block_max);
        if (r.uintLessThan(u8, 50) == 0) d.reset();
    }
}
