//! Huffman codes of the literals: choosing, describing and writing them.

const std = @import("std");
const bits = @import("bits.zig");
const fse_encode = @import("fse_encode.zig");
const huffman = @import("huffman.zig");
const tables = @import("tables.zig");

const bits_max = tables.huffman_bits_max;

pub const Code = struct {
    len: [256]u8 = @splat(0),
    word: [256]u16 = undefined,
    /// One more than the last symbol with a code; 0 if there is no code.
    count: usize = 0,
    log: u4 = 0,

    /// The best code of at most `most` bits, by package-merge. Null for less than two
    /// different symbols.
    pub fn from(counts: *const [256]u32, most: u4) ?Code {
        var order: [256]u8 = undefined;
        var n: usize = 0;
        for (counts, 0..) |c, s| if (c != 0) {
            order[n] = @intCast(s);
            n += 1;
        };
        if (n < 2) return null;
        std.debug.assert(n <= @as(usize, 1) << most);
        std.sort.pdq(u8, order[0..n], counts, struct {
            fn less(c: *const [256]u32, a: u8, b: u8) bool {
                return c[a] < c[b] or (c[a] == c[b] and a > b);
            }
        }.less);

        // On every level the symbols and the pairs of the level before, by weight.
        // It is enough to know which of them are symbols.
        var leaf: [bits_max][512]bool = undefined;
        var sums: [2][512]u32 = undefined;
        var len: usize = 0;
        for (0..most) |level| {
            const before = &sums[level & 1];
            const now = &sums[level & 1 ^ 1];
            const pairs = len / 2;
            var i: usize = 0;
            var p: usize = 0;
            while (i < n or p < pairs) {
                const pair = if (p < pairs) before[2 * p] + before[2 * p + 1] else 0;
                const take = p == pairs or (i < n and counts[order[i]] <= pair);
                leaf[level][i + p] = take;
                now[i + p] = if (take) counts[order[i]] else pair;
                if (take) i += 1 else p += 1;
            }
            len = i + p;
        }
        var c: Code = .{};
        var take = 2 * n - 2;
        var level: usize = most;
        while (level > 0 and take > 0) {
            level -= 1;
            var k: usize = 0;
            for (leaf[level][0..take]) |x| k += @intFromBool(x);
            for (order[0..k]) |s| c.len[s] += 1;
            take = 2 * (take - k);
        }
        c.words();
        return c;
    }

    pub fn fromWeights(w: *const huffman.Weights) Code {
        var c: Code = .{};
        for (w.w[0..w.count], c.len[0..w.count]) |x, *l| l.* = if (x == 0) 0 else w.log + 1 - x;
        c.words();
        return c;
    }

    fn words(c: *Code) void {
        c.log = 0;
        for (c.len, 0..) |l, s| if (l > 0) {
            c.log = @max(c.log, @as(u4, @intCast(l)));
            c.count = s + 1;
        };
        // The longest codes come first.
        var count: [bits_max + 2]u32 = @splat(0);
        for (c.len[0..c.count]) |l| count[l] += 1;
        var next: [bits_max + 2]u32 = @splat(0);
        var at: u32 = 0;
        var l: usize = c.log;
        while (l > 0) : (l -= 1) {
            next[l] = at;
            at = (at + count[l]) >> 1;
        }
        for (c.len[0..c.count], c.word[0..c.count]) |x, *w| {
            w.* = @intCast(next[x] & 0xffff);
            next[x] += 1;
        }
    }

    /// Bytes that literals with these counts take, or null if one has no code.
    pub fn cost(c: *const Code, counts: *const [256]u32) ?usize {
        var sum: usize = 0;
        for (counts, c.len) |n, l| {
            if (n != 0 and l == 0) return null;
            sum += @as(usize, n) * l;
        }
        return (sum + 7) / 8;
    }

    /// The description. Null if there is no way to describe the code or no space.
    pub fn describe(c: *const Code, out: []u8) ?usize {
        if (out.len < 1) return null;
        var w: [256]u8 = undefined;
        // The last weight is not written.
        const n = c.count - 1;
        var counts: [bits_max + 1]u32 = @splat(0);
        for (c.len[0..n], w[0..n]) |l, *x| {
            x.* = if (l == 0) 0 else @as(u8, c.log) + 1 - l;
            counts[x.*] += 1;
        }
        const coded = weights(w[0..n], &counts, out[1..]);
        if (coded) |k| if (k < 128 and (n > 128 or k < (n + 1) / 2)) {
            out[0] = @intCast(k);
            return 1 + k;
        };
        const size = 1 + (n + 1) / 2;
        if (n > 128 or out.len < size) return null;
        out[0] = @intCast(127 + n);
        w[n] = 0;
        for (out[1..size], 0..) |*o, i| o.* = w[2 * i] << 4 | w[2 * i + 1];
        return size;
    }

    fn weights(w: []const u8, counts: []const u32, out: []u8) ?usize {
        if (w.len <= 2) return null;
        var last: usize = 0;
        for (counts, 0..) |k, i| {
            if (k == w.len) return null;
            if (k != 0) last = i;
        }
        const total: u32 = @intCast(w.len);
        const norm: fse_encode.Norm = .from(counts[0 .. last + 1], total, fse_encode.tableLog(total, last + 1, 6));
        var writer: bits.Writer = .{ .b = out };
        norm.write(&writer);
        const head = writer.finish() orelse return null;
        var t: fse_encode.Table = .{};
        t.build(norm.slice(), norm.log);
        writer = .{ .b = out[head..] };
        // Two states take turns, the first one for the even places.
        var state: [2]u32 = undefined;
        for (0..2) |i| state[(w.len - 1 - i) & 1] = t.start(w[w.len - 1 - i]);
        var i = w.len - 2;
        while (i > 0) {
            i -= 1;
            t.put(&writer, &state[i & 1], w[i]);
            writer.flush();
        }
        t.end(&writer, state[1]);
        t.end(&writer, state[0]);
        return head + (writer.finishMarked() orelse return null);
    }

    fn stream(c: *const Code, b: []const u8, out: []u8) ?usize {
        var w: bits.Writer = .{ .b = out };
        var i = b.len;
        while (i % 5 != 0) {
            i -= 1;
            w.add(c.word[b[i]], c.len[b[i]]);
            w.flush();
        }
        while (i > 0) {
            i -= 5;
            // At most 55 bits, and 7 that are waiting.
            inline for (.{ 4, 3, 2, 1, 0 }) |k| {
                const s = b[i + k];
                w.word |= @as(u64, c.word[s]) << @truncate(w.n);
                w.n += c.len[s];
            }
            w.flush();
        }
        return w.finishMarked();
    }

    /// The literals in one stream or in four. Null if they do not fit.
    pub fn write(c: *const Code, b: []const u8, four: bool, out: []u8) ?usize {
        if (!four) return c.stream(b, out);
        const part = (b.len + 3) / 4;
        if (out.len < 6) return null;
        var at: usize = 6;
        for (0..4) |i| {
            const n = c.stream(b[part * i .. if (i < 3) part * (i + 1) else b.len], out[at..]) orelse return null;
            if (i < 3) std.mem.writeInt(u16, out[2 * i ..][0..2], std.math.cast(u16, n) orelse return null, .little);
            at += n;
        }
        return at;
    }
};

test "literals are read back" {
    var prng: std.Random.DefaultPrng = .init(4);
    const r = prng.random();
    var plain: [5000]u8 = undefined;
    var got: [5000]u8 = undefined;
    var out: [8000]u8 = undefined;
    var undescribed: usize = 0;
    for (0..1500) |round| {
        const n = 8 + r.uintLessThan(usize, plain.len - 8);
        const symbols = 2 + r.uintLessThan(u32, 255);
        const shape = r.uintLessThan(u32, 12);
        for (plain[0..n]) |*x| {
            var v = r.uintLessThan(u32, symbols);
            for (0..shape) |_| v = @min(v, r.uintLessThan(u32, symbols));
            x.* = @intCast(v);
        }
        plain[0] = 0;
        plain[1] = 1;
        var counts: [256]u32 = @splat(0);
        for (plain[0..n]) |x| counts[x] += 1;
        const c = Code.from(&counts, 11).?;
        const head = c.describe(&out) orelse {
            undescribed += 1;
            continue;
        };
        const four = round & 1 == 1;
        const len = c.write(plain[0..n], four, out[head..]).?;
        var w: huffman.Weights = .{};
        try std.testing.expectEqual(head, try w.read(out[0..head]));
        try std.testing.expectEqualSlices(u8, c.len[0..c.count], Code.fromWeights(&w).len[0..w.count]);
        var t: huffman.Table = .{};
        t.build(&w);
        if (four) try t.decode4(out[head..][0..len], got[0..n]) else try t.decode1(out[head..][0..len], got[0..n]);
        try std.testing.expectEqualSlices(u8, plain[0..n], got[0..n]);
    }
    try std.testing.expect(undescribed < 100);
}
