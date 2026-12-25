//! Huffman codes of the literals, RFC 8878 section 4.2: reading.

const std = @import("std");
const bits = @import("bits.zig");
const fse = @import("fse.zig");
const tables = @import("tables.zig");

pub const Error = error{Corrupt};
const bits_usual = tables.huffman_bits_max;
/// The RFC stops at 11, but zstd reads 12, and one of the dictionaries that it is tested
/// with has such a code.
const bits_max = 12;

pub const Weights = struct {
    /// 0 for a symbol without a code, else one more than the longest code is longer
    /// than its own.
    w: [256]u8 = @splat(0),
    count: usize = 0,
    /// Bits of the longest code.
    log: u4 = 0,

    /// Returns the bytes it took.
    pub fn read(self: *Weights, b: []const u8) Error!usize {
        if (b.len == 0) return error.Corrupt;
        self.w = @splat(0);
        const w = &self.w;
        var n: usize = 0;
        var used: usize = 1;
        if (b[0] >= 128) {
            n = b[0] - 127;
            used += (n + 1) / 2;
            if (b.len < used) return error.Corrupt;
            for (w[0..n], 0..) |*x, i| x.* = if (i % 2 == 0) b[1 + i / 2] >> 4 else b[1 + i / 2] & 15;
        } else {
            used += b[0];
            if (b.len < used) return error.Corrupt;
            var norm: [bits_max + 1]i16 = undefined;
            const d = try fse.describe(b[1..used], &norm, 6);
            var t: [64]fse.State = undefined;
            fse.build(&t, norm[0..d.count], d.log);
            var r: bits.Backward = try .init(b[1 + d.bytes .. used]);
            var one: usize = @intCast(r.read(d.log));
            var two: usize = @intCast(r.read(d.log));
            if (r.overrun()) return error.Corrupt;
            // Two states take turns until the bits run out.
            while (true) {
                if (n + 2 > 255) return error.Corrupt;
                w[n] = t[one].symbol;
                n += 1;
                r.refill();
                one = t[one].next + @as(usize, @intCast(r.read(@intCast(t[one].bits))));
                if (r.overrun()) {
                    w[n] = t[two].symbol;
                    n += 1;
                    break;
                }
                std.mem.swap(usize, &one, &two);
            }
        }
        // The last weight is left out: it fills the total up to a power of two.
        var total: u32 = 0;
        var ones: u32 = 0;
        for (w[0..n]) |x| {
            if (x > 0) total += @as(u32, 1) << @intCast(x - 1);
            ones += @intFromBool(x == 1);
        }
        if (total == 0) return error.Corrupt;
        const log = @as(u32, std.math.log2_int(u32, total)) + 1;
        if (log > bits_max) return error.Corrupt;
        const rest = (@as(u32, 1) << @intCast(log)) - total;
        if (!std.math.isPowerOfTwo(rest)) return error.Corrupt;
        w[n] = @as(u8, std.math.log2_int(u32, rest)) + 1;
        ones += @intFromBool(w[n] == 1);
        // A complete code has at least two of its longest words.
        if (ones < 2) return error.Corrupt;
        self.count = n + 1;
        self.log = @intCast(log);
        return used;
    }
};

const Entry = packed struct(u16) { bits: u8, symbol: u8 };

pub const Table = struct {
    /// By the next 11 bits, however long the codes are, or 12 if there are such.
    t: [1 << bits_max]Entry = undefined,
    wide: bool = false,

    pub fn build(h: *Table, w: *const Weights) void {
        // Where the codes of each weight begin.
        var at: [bits_max + 2]usize = @splat(0);
        var count: [bits_max + 2]usize = @splat(0);
        for (w.w[0..w.count]) |x| count[x] += 1;
        h.wide = w.log > bits_usual;
        const log: usize = if (h.wide) bits_max else bits_usual;
        const scale = log - w.log;
        var next: usize = 0;
        for (1..@as(usize, w.log) + 1) |x| {
            at[x] = next;
            next += count[x] << @intCast(x - 1 + scale);
        }
        std.debug.assert(next == @as(usize, 1) << @intCast(log));
        for (w.w[0..w.count], 0..) |x, i| {
            if (x == 0) continue;
            const size = @as(usize, 1) << @intCast(x - 1 + scale);
            @memset(h.t[at[x]..][0..size], .{ .symbol = @intCast(i), .bits = w.log + 1 - x });
            at[x] += size;
        }
    }

    pub fn decode1(h: *const Table, b: []const u8, out: []u8) Error!void {
        var r: bits.Backward = try .init(b);
        return h.tail(&r, out);
    }

    fn tail(h: *const Table, r: *bits.Backward, out: []u8) Error!void {
        return if (h.wide) h.tailOf(bits_max, r, out) else h.tailOf(bits_usual, r, out);
    }

    fn tailOf(h: *const Table, comptime log: u6, r: *bits.Backward, out: []u8) Error!void {
        // As many as fit in the 57 bits that there are.
        const once = 57 / @as(usize, log);
        var i: usize = 0;
        while (out.len - i >= once) : (i += once) {
            // Past the start only zeros follow, and `done` fails.
            r.refill();
            inline for (0..once) |k| {
                const e = h.t[@intCast(r.peek(log))];
                out[i + k] = e.symbol;
                r.used += e.bits;
            }
        }
        r.refill();
        for (out[i..]) |*o| {
            const e = h.t[@intCast(r.peek(log))];
            o.* = e.symbol;
            r.used += e.bits;
        }
        if (!r.done()) return error.Corrupt;
    }

    /// Four streams, with the sizes of the first three in front.
    pub fn decode4(h: *const Table, b: []const u8, out: []u8) Error!void {
        if (b.len < 10 or out.len < 6) return error.Corrupt;
        const part = (out.len + 3) / 4;
        var from: [5]usize = undefined;
        from[0] = 6;
        for (0..3) |i| from[i + 1] = from[i] + std.mem.readInt(u16, b[i * 2 ..][0..2], .little);
        from[4] = b.len;
        if (from[3] >= b.len) return error.Corrupt;

        // Each stream's next bits stand at the top of its word, and below them a 1
        // whose place says how many are gone.
        var word: [4]u64 = undefined;
        var at: [4]usize = undefined;
        var left: [4]usize = undefined;
        var short = false;
        for (0..4) |i| {
            const s = b[from[i]..from[i + 1]];
            if (s.len == 0 or s[s.len - 1] == 0) return error.Corrupt;
            const gone = @as(usize, @clz(s[s.len - 1])) + 1;
            left[i] = s.len * 8 - gone;
            if (s.len < 8) {
                short = true;
                continue;
            }
            at[i] = from[i + 1] - 8;
            word[i] = (bits.read64(b, at[i]) | 1) << @intCast(gone);
        }
        var n: usize = 0;
        if (!short and !h.wide) {
            const last = out.len - 3 * part;
            while (true) {
                // A round takes at most 7 bytes from a stream and gives 5.
                const count = @min((last - n) / 5, @min(@min(at[0], at[1]), @min(at[2], at[3])) / 7);
                if (count == 0) break;
                h.rounds(b, out, part, &word, &at, n, count);
                n += count * 5;
            }
            for (0..4) |i| {
                const gone = @ctz(word[i]);
                const end = at[i] * 8 + 64;
                if (end < from[i] * 8 + gone) return error.Corrupt;
                left[i] = end - gone - from[i] * 8;
            }
        }
        for (0..4) |i| {
            var r: bits.Backward = .position(b[from[i]..from[i + 1]], left[i]);
            const o = out[part * i .. if (i < 3) part * (i + 1) else out.len];
            try h.tail(&r, o[n..]);
        }
    }

    fn rounds(h: *const Table, b: []const u8, out: []u8, part: usize, word: *[4]u64, at: *[4]usize, start: usize, count: usize) void {
        var w = word.*;
        var p = at.*;
        const o: [4][*]u8 = .{ out.ptr, out.ptr + part, out.ptr + 2 * part, out.ptr + 3 * part };
        var n = start;
        const end = start + count * 5;
        std.debug.assert(3 * part + end <= out.len);
        while (n < end) : (n += 5) {
            inline for (0..5) |k| {
                inline for (0..4) |i| {
                    const e = h.t[@intCast(w[i] >> (64 - bits_usual))];
                    o[i][n + k] = e.symbol;
                    w[i] <<= @truncate(e.bits);
                }
            }
            inline for (0..4) |i| {
                const gone = @ctz(w[i]);
                p[i] -= gone >> 3;
                w[i] = (bits.read64(b, p[i]) | 1) << @intCast(gone & 7);
            }
        }
        word.* = w;
        at.* = p;
    }
};

test "weights that are no code" {
    var w: Weights = .{};
    // 12, 12, 11, 10, ... 1, 1: complete with another 12, but 13 bits long.
    try std.testing.expectError(error.Corrupt, w.read("\x8d\xcc\xba\x98\x76\x54\x32\x11"));
    // One 1 less, and no power of two is missing.
    try std.testing.expectError(error.Corrupt, w.read("\x8c\xcc\xba\x98\x76\x54\x32\x10"));
    // FSE where every state is a 1, and a stream that ends before the first two states.
    try std.testing.expectError(error.Corrupt, w.read("\x04\x10\xf8\x01\x01"));
    // The same with enough bits goes on for ever.
    try std.testing.expectError(error.Corrupt, w.read("\x06\x10\xf8\x01\x00\x00\x01"));
}

test "four streams that are none" {
    var w: Weights = .{};
    var t: Table = .{};
    _ = try w.read("\x80\x10");
    t.build(&w);
    var out: [16]u8 = undefined;
    // Three bytes hold no sizes, and five literals are too few for four streams.
    try std.testing.expectError(error.Corrupt, t.decode4("\x01\x01\x01", &out));
    try std.testing.expectError(error.Corrupt, t.decode4("\x01\x00\x01\x00\x01\x00\x07\x07\x07\x03", out[0..5]));
    try t.decode4("\x01\x00\x01\x00\x01\x00\x07\x07\x07\x04", out[0..8]);
}
