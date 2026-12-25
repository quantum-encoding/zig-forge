//! Finite state entropy: tables for decoding, RFC 8878 section 4.1.

const std = @import("std");
const bits = @import("bits.zig");
const tables = @import("tables.zig");

pub const Error = error{Corrupt};

/// The next state is `next` and `bits` more bits.
pub const State = struct { next: u16, bits: u8, symbol: u8 };

/// A step through the table that visits every place: 5/8 of its size and 3.
pub inline fn step(size: usize) usize {
    return (size >> 1) + (size >> 3) + 3;
}

/// Put the symbols on the `1 << log` places. `norm` adds up to that, a -1 counting 1.
pub fn spread(places: []u8, norm: []const i16) void {
    const size = places.len;
    var high = size;
    for (norm, 0..) |p, i| if (p == -1) {
        high -= 1;
        places[high] = @intCast(i);
    };
    var pos: usize = 0;
    for (norm, 0..) |p, i| {
        if (p <= 0) continue;
        for (0..@intCast(p)) |_| {
            places[pos] = @intCast(i);
            pos = (pos + step(size)) & (size - 1);
            while (pos >= high) pos = (pos + step(size)) & (size - 1);
        }
    }
    std.debug.assert(pos == 0);
}

pub fn build(out: []State, norm: []const i16, log: u4) void {
    const size = @as(usize, 1) << log;
    var places: [1 << tables.length_log_max]u8 = undefined;
    spread(places[0..size], norm);
    var next: [256]u16 = undefined;
    for (norm, next[0..norm.len]) |p, *n| n.* = if (p == -1) 1 else @intCast(p);
    for (out[0..size], places[0..size]) |*x, s| {
        const n = next[s];
        next[s] += 1;
        const b: u4 = log - std.math.log2_int(u16, n);
        x.* = .{ .symbol = s, .bits = b, .next = @intCast((@as(usize, n) << b) - size) };
    }
}

pub const Described = struct { log: u4, count: usize, bytes: usize };

/// Read the probabilities of up to `norm.len` symbols, which add up to the size of the
/// table, at most `1 << max_log`.
pub fn describe(b: []const u8, norm: []i16, max_log: u4) Error!Described {
    var r: bits.Forward = .{ .b = b };
    const log = try r.read(4) + 5;
    if (log > max_log) return error.Corrupt;
    @memset(norm, 0);
    var left: u32 = @as(u32, 1) << @intCast(log);
    var n: usize = 0;
    while (left > 0) {
        if (n >= norm.len) return error.Corrupt;
        // Values up to left + 1, of which the small ones take a bit less.
        const wide: u5 = std.math.log2_int(u32, left + 1) + 1;
        const low = (@as(u32, 1) << (wide - 1)) - 1;
        const short = (@as(u32, 1) << wide) - 1 - (left + 1);
        var v = try r.read(wide - 1);
        if (v >= short) {
            v |= try r.read(1) << (wide - 1);
            if (v > low) v -= short;
        }
        // 0 is "less than one", which takes one place; 1 is nothing. No code stands for
        // more than is left.
        const takes = if (v == 0) 1 else v - 1;
        left -= takes;
        norm[n] = if (v == 0) -1 else @intCast(v - 1);
        n += 1;
        if (v == 1) while (true) {
            // How many more zeros follow, three meaning "and maybe more".
            const more = try r.read(2);
            n += more;
            if (more != 3) break;
        };
    }
    return .{ .log = @intCast(log), .count = n, .bytes = (r.at + 7) / 8 };
}

/// A state of one of the three codes of a sequence, with its symbol looked up.
pub const Sequence = extern struct { base: u32, next: u16, bits: u8, extra: u8 };

pub const Kind = enum {
    literal,
    offset,
    match,

    pub fn symbols(k: Kind) usize {
        return switch (k) {
            .literal => tables.literal_codes,
            .offset => tables.offset_codes,
            .match => tables.match_codes,
        };
    }
    pub fn maxLog(k: Kind) u4 {
        return if (k == .offset) tables.offset_log_max else tables.length_log_max;
    }
    pub fn code(k: Kind, symbol: u8) tables.Code {
        return switch (k) {
            .literal => tables.literal_code[symbol],
            .offset => .{ .base = @as(u32, 1) << @intCast(symbol), .extra = symbol },
            .match => tables.match_code[symbol],
        };
    }
    pub fn default(k: Kind) struct { norm: []const i16, log: u4 } {
        return switch (k) {
            .literal => .{ .norm = &tables.literal_default, .log = tables.literal_default_log },
            .offset => .{ .norm = &tables.offset_default, .log = tables.offset_default_log },
            .match => .{ .norm = &tables.match_default, .log = tables.match_default_log },
        };
    }
};

pub const SequenceTable = struct {
    s: [1 << tables.length_log_max]Sequence = undefined,
    log: u4 = 0,

    pub fn single(t: *SequenceTable, kind: Kind, symbol: u8) void {
        const c = kind.code(symbol);
        t.s[0] = .{ .base = c.base, .extra = c.extra, .next = 0, .bits = 0 };
        t.log = 0;
    }

    pub fn build(t: *SequenceTable, kind: Kind, norm: []const i16, log: u4) void {
        var s: [1 << tables.length_log_max]State = undefined;
        const size = @as(usize, 1) << log;
        fse_build(&s, norm, log);
        for (t.s[0..size], s[0..size]) |*x, y| {
            const c = kind.code(y.symbol);
            x.* = .{ .base = c.base, .extra = c.extra, .next = y.next, .bits = y.bits };
        }
        t.log = log;
    }

    pub fn initDefault(kind: Kind) SequenceTable {
        @setEvalBranchQuota(20000);
        var t: SequenceTable = .{ .s = @splat(.{ .base = 0, .next = 0, .bits = 0, .extra = 0 }) };
        t.build(kind, kind.default().norm, kind.default().log);
        return t;
    }
};
const fse_build = build;
