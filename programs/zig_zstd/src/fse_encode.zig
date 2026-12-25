//! Finite state entropy: choosing probabilities, describing them, and coding.

const std = @import("std");
const bits = @import("bits.zig");
const fse = @import("fse.zig");
const tables = @import("tables.zig");

const symbols_max = tables.match_codes;

/// log2 of 1 to 512 in 1/256.
const log2_table = blk: {
    @setEvalBranchQuota(100000);
    var t: [513]u16 = undefined;
    t[0] = 0;
    for (t[1..], 1..) |*x, i| x.* = @intFromFloat(@log2(@as(f64, @floatFromInt(i))) * 256 + 0.5);
    break :blk t;
};

pub const Norm = struct {
    n: [symbols_max]i16 = @splat(0),
    count: usize = 0,
    log: u4 = 0,

    pub fn slice(x: *const Norm) []const i16 {
        return x.n[0..x.count];
    }

    /// Probabilities for `counts`, whose last is not 0 and of which two or more are not.
    pub fn from(counts: []const u32, total: u32, log: u4) Norm {
        var x: Norm = .{ .count = counts.len, .log = log };
        const size = @as(u32, 1) << log;
        var sum: u32 = 0;
        for (counts, x.n[0..counts.len]) |c, *n| {
            if (c == 0) continue;
            const v: u32 = @intCast((@as(u64, c) * size + total / 2) / total);
            n.* = if (@as(u64, c) * size < total) -1 else @intCast(@max(v, 1));
            sum += @max(v, 1);
        }
        // What is over or missing goes where it costs the least.
        while (sum != size) {
            const more = sum < size;
            var best: usize = 0;
            var value: f32 = if (more) -1 else std.math.inf(f32);
            for (counts, x.n[0..counts.len], 0..) |c, n, i| {
                if (c == 0 or (!more and n <= 1)) continue;
                const p: f32 = @floatFromInt(@abs(n));
                const v = @as(f32, @floatFromInt(c)) / if (more) p + 0.5 else p - 0.5;
                if (if (more) v > value else v < value) {
                    value = v;
                    best = i;
                }
            }
            const p: i16 = @intCast(@abs(x.n[best]));
            x.n[best] = if (more) p + 1 else p - 1;
            if (more) sum += 1 else sum -= 1;
        }
        return x;
    }

    /// As RFC 8878 section 4.1.1 has it.
    pub fn write(x: *const Norm, w: *bits.Writer) void {
        w.add(x.log - 5, 4);
        var left = (@as(u32, 1) << x.log) + 1;
        var threshold = @as(u32, 1) << x.log;
        var wide: u32 = @as(u32, x.log) + 1;
        var s: usize = 0;
        while (left > 1) {
            const n = x.n[s];
            s += 1;
            const max = 2 * threshold - 1 - left;
            left -= @abs(n);
            var v: u32 = @intCast(n + 1);
            if (v >= threshold) v += max;
            w.add(v, wide - @intFromBool(v < max));
            w.flush();
            if (n == 0) {
                var zeros: usize = 0;
                while (x.n[s] == 0) : (s += 1) zeros += 1;
                while (zeros >= 3) : (zeros -= 3) {
                    w.add(3, 2);
                    w.flush();
                }
                w.add(zeros, 2);
            }
            while (left < threshold) {
                wide -= 1;
                threshold >>= 1;
            }
        }
    }

    /// Bits that `counts` take, in 1/256; null if there is a symbol without a place.
    pub fn cost(x: *const Norm, counts: []const u32) ?u64 {
        if (counts.len > x.count) return null;
        var sum: u64 = 0;
        for (counts, x.n[0..counts.len]) |c, n| {
            if (c == 0) continue;
            if (n == 0) return null;
            sum += @as(u64, c) * (@as(u32, x.log) * 256 - log2_table[@abs(n)]);
        }
        return sum;
    }
};

/// How large a table should be for so many symbols.
pub fn tableLog(total: u32, symbols: usize, max: u4) u4 {
    const by_total = @as(u32, std.math.log2_int(u32, total - 1)) -| 2;
    const least = @min(std.math.log2_int(u32, total) + 1, @as(u32, std.math.log2_int(usize, symbols)) + 2);
    return @intCast(std.math.clamp(@max(by_total, least), 5, max));
}

pub const Table = struct {
    next: [1 << tables.length_log_max]u16 = undefined,
    symbol: [symbols_max]struct { find: i32, bits: u32 } = undefined,
    log: u4 = 0,

    pub fn build(t: *Table, norm: []const i16, log: u4) void {
        const size = @as(u32, 1) << log;
        t.log = log;
        var places: [1 << tables.length_log_max]u8 = undefined;
        fse.spread(places[0..size], norm);
        var at: [symbols_max]u32 = undefined;
        var total: u32 = 0;
        for (norm, 0..) |n, s| {
            at[s] = total;
            const k: u32 = @abs(n);
            switch (k) {
                0 => {},
                1 => t.symbol[s] = .{ .bits = (@as(u32, log) << 16) - size, .find = @as(i32, @intCast(total)) - 1 },
                else => {
                    const most = @as(u32, log) - std.math.log2_int(u32, k - 1);
                    t.symbol[s] = .{ .bits = (most << 16) - (k << @intCast(most)), .find = @as(i32, @intCast(total)) - @as(i32, @intCast(k)) };
                },
            }
            total += k;
        }
        for (places[0..size], 0..) |s, i| {
            t.next[at[s]] = @intCast(size + i);
            at[s] += 1;
        }
    }

    /// One symbol, without bits.
    pub fn single(t: *Table, s: usize) void {
        t.log = 0;
        t.next[0] = 1;
        t.symbol[s] = .{ .bits = std.math.maxInt(u32), .find = -1 };
    }

    /// The state for the last symbol, which is the first to be coded.
    pub fn start(t: *const Table, s: usize) u32 {
        const x = t.symbol[s];
        const n = (x.bits +% (1 << 15)) >> 16;
        const v = (n << 16) -% x.bits;
        return t.next[@intCast(@as(i32, @intCast(v >> @intCast(n))) + x.find)];
    }

    pub inline fn put(t: *const Table, w: *bits.Writer, state: *u32, s: usize) void {
        const x = t.symbol[s];
        const n = (state.* +% x.bits) >> 16;
        w.add(state.* & ((@as(u32, 1) << @intCast(n)) - 1), n);
        state.* = t.next[@intCast(@as(i32, @intCast(state.* >> @intCast(n))) + x.find)];
    }

    pub fn end(t: *const Table, w: *bits.Writer, state: u32) void {
        w.add(state & ((@as(u32, 1) << t.log) - 1), t.log);
        w.flush();
    }
};

test "described probabilities are read back" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..3000) |_| {
        var counts: [symbols_max]u32 = @splat(0);
        const n = 2 + r.uintLessThan(usize, symbols_max - 1);
        var total: u32 = 0;
        for (counts[0..n]) |*c| {
            if (r.boolean()) c.* = r.uintLessThan(u32, @as(u32, 1) << r.uintLessThan(u5, 12));
        }
        counts[0] += 1;
        counts[n - 1] += 1;
        for (counts[0..n]) |c| total += c;
        const log = tableLog(total, n, 9);
        const x: Norm = .from(counts[0..n], total, log);
        var b: [200]u8 = undefined;
        var w: bits.Writer = .{ .b = &b };
        x.write(&w);
        const len = w.finish().?;
        var got: [symbols_max]i16 = undefined;
        const d = try fse.describe(b[0..len], &got, 9);
        try std.testing.expectEqual(len, d.bytes);
        try std.testing.expectEqual(log, d.log);
        try std.testing.expectEqualSlices(i16, x.slice(), got[0..d.count]);
    }
}
