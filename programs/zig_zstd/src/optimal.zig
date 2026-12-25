//! Choosing sequences by what they cost: the shortest way through a graph whose edges
//! are literals and matches, for up to 4096 bytes at a time. Costs are in 1/256 bit and
//! estimated from what was chosen before.

const std = @import("std");
const tables = @import("tables.zig");
const match = @import("match.zig");
const block_encode = @import("block_encode.zig");
const Finder = match.Finder;
const Store = match.Store;
const Match = match.Match;
const Repeat = block_encode.Repeat;
const literalCode = block_encode.literalCode;
const matchCode = block_encode.matchCode;

const span = 4096;
const bit = 256;
const never = std.math.maxInt(i32);

/// log2 in 1/256, straight between the powers of two.
inline fn log2(v: u32) i32 {
    const h: u5 = std.math.log2_int(u32, v);
    return @as(i32, h) * bit + @as(i32, @intCast((@as(u64, v) << 8 >> h) - bit));
}

const Node = struct {
    /// Of everything up to here.
    price: i32,
    /// The way here ends with a match of so many bytes, or 0, ...
    match: u32,
    offset: u32,
    /// ... and then so many literals.
    literals: u32,
    repeat: Repeat,
};

/// Large; belongs on the heap.
pub const Parser = struct {
    nodes: [span + 8]Node = undefined,
    literal: [256]u32 = undefined,
    literal_length: [tables.literal_codes]u32 = undefined,
    match_length: [tables.match_codes]u32 = undefined,
    offset: [tables.offset_codes]u32 = undefined,
    /// The costs that follow from these.
    literal_price: [256]i32 = undefined,
    length_price: [tables.literal_codes]i32 = undefined,
    match_price: [tables.match_codes]i32 = undefined,
    offset_price: [tables.offset_codes]i32 = undefined,
    known: bool = false,

    pub fn reset(p: *Parser) void {
        p.known = false;
    }

    fn sum(t: []const u32) u32 {
        var n: u32 = 0;
        for (t) |x| n += x;
        return n;
    }

    /// Older blocks count less and less.
    fn shrink(t: []u32, log: u5) void {
        const factor = sum(t) >> log;
        if (factor <= 1) return;
        const shift = std.math.log2_int(u32, factor);
        for (t) |*x| x.* = @intFromBool(x.* > 0) + (x.* >> shift);
    }

    fn begin(p: *Parser, b: []const u8) void {
        if (p.known) {
            shrink(&p.literal, 12);
            shrink(&p.literal_length, 11);
            shrink(&p.match_length, 11);
            shrink(&p.offset, 11);
        } else {
            p.known = true;
            p.literal = @splat(0);
            for (b) |x| p.literal[x] += 1;
            for (&p.literal) |*x| x.* = @intFromBool(x.* > 0) + (x.* >> 8);
            p.literal_length = @splat(1);
            p.literal_length[0] = 4;
            p.literal_length[1] = 2;
            p.match_length = @splat(1);
            p.offset = @splat(1);
            @memcpy(p.offset[0..12], &[12]u32{ 6, 2, 1, 1, 2, 3, 4, 4, 4, 3, 2, 1 });
        }
        p.setPrices();
    }

    fn setPrices(p: *Parser) void {
        const all = log2(sum(&p.literal) + 1);
        for (&p.literal_price, p.literal) |*x, n| x.* = @min(all - log2(n + 1), 11 * bit);
        const l = log2(sum(&p.literal_length) + 1);
        for (&p.length_price, p.literal_length, tables.literal_code) |*x, n, c| x.* = l - log2(n + 1) + @as(i32, c.extra) * bit;
        const m = log2(sum(&p.match_length) + 1);
        for (&p.match_price, p.match_length, tables.match_code) |*x, n, c| x.* = m - log2(n + 1) + @as(i32, c.extra) * bit;
        const o = log2(sum(&p.offset) + 1);
        for (&p.offset_price, p.offset, 0..) |*x, n, c| x.* = o - log2(n + 1) + @as(i32, @intCast(c)) * bit;
    }

    inline fn literalsPrice(p: *const Parser, n: u32) i32 {
        // A run as long as a block has no code of its own; it costs a bit more.
        return p.length_price[literalCode(@min(n, tables.block_max - 1))];
    }

    fn chosen(p: *Parser, b: []const u8, n: u32, len: u32, value: u32) void {
        for (b) |x| p.literal[x] += 2;
        p.literal_length[literalCode(n)] += 1;
        p.match_length[matchCode(len)] += 1;
        p.offset[std.math.log2_int(u32, value)] += 1;
    }

    /// Returns where the literals begin that are left at the end. `twice` looks at the
    /// data once only to learn what things cost, which has to be the first of a frame.
    pub fn parse(p: *Parser, f: *Finder, start: usize, end: usize, r: *Repeat, s: *Store, twice: bool) usize {
        if (twice and end - start > 1024) {
            const n = s.n;
            const at = s.at;
            const next = f.next;
            const low = f.low;
            var first = r.*;
            _ = p.once(f, start, end, &first, s);
            s.n = n;
            s.at = at;
            f.forget(next, end);
            f.low = low;
        }
        return p.once(f, start, end, r, s);
    }

    fn once(p: *Parser, f: *Finder, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        p.begin(f.b[start..end]);
        return switch (f.p.strategy) {
            .optimal => p.run(false, f, start, end, r, s),
            else => p.run(true, f, start, end, r, s),
        };
    }

    fn run(p: *Parser, comptime thorough: bool, f: *Finder, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        const b = f.b;
        var anchor = start;
        if (end - start < 16) return anchor;
        const last_start = end - 8;
        const nodes = &p.nodes;
        const enough: usize = @min(f.p.target, span - 1);
        const min: usize = if (f.p.min == 3) 3 else 4;
        var ip = @max(start, 1);
        var found: [600]Match = undefined;

        while (ip < last_start) {
            var ms = candidates(f, ip, end, r.*, ip == anchor, min, &found);
            if (ms.len == 0) {
                ip += 1;
                continue;
            }
            nodes[0] = .{ .price = p.literalsPrice(@intCast(ip - anchor)), .match = 0, .offset = 0, .literals = @intCast(ip - anchor), .repeat = r.* };
            // Of the last piece, if it was taken without looking further.
            var ending: ?Match = null;
            var cur: usize = 0;
            var last: usize = 0;
            while (true) {
                // The matches that begin here.
                if (ms.len > 0) {
                    const longest = ms[ms.len - 1];
                    if (longest.len > enough or cur + longest.len >= span) {
                        ending = longest;
                        break;
                    }
                    const here = &nodes[cur];
                    const base = here.price + p.length_price[0];
                    var from = min;
                    for (ms) |m| {
                        const value = here.repeat.value(m.offset, here.literals);
                        const code = std.math.log2_int(u32, value);
                        var fixed = base + p.offset_price[code] + bit / 5;
                        // Far away is slow to decode.
                        if (!thorough and code >= 20) fixed += @as(i32, code - 19) * 2 * bit;
                        while (last < cur + m.len) {
                            last += 1;
                            nodes[last].price = never;
                        }
                        var len: usize = m.len;
                        while (len >= from) : (len -= 1) {
                            const price = fixed + p.match_price[matchCode(@intCast(len))];
                            const to = &nodes[cur + len];
                            if (price < to.price) {
                                to.price = price;
                                to.match = @intCast(len);
                                to.offset = m.offset;
                                to.literals = 0;
                            } else if (!thorough) break;
                        }
                        from = @as(usize, m.len) + 1;
                    }
                }
                // On to the next byte, perhaps as a literal.
                cur += 1;
                if (cur > last) break;
                const before = &nodes[cur - 1];
                const here = &nodes[cur];
                const n = before.literals + 1;
                const price = before.price + p.literal_price[b[ip + cur - 1]] + p.literalsPrice(n) - p.literalsPrice(n - 1);
                if (price <= here.price) {
                    here.* = .{ .price = price, .match = before.match, .offset = before.offset, .literals = n, .repeat = before.repeat };
                } else {
                    const at = &nodes[cur - here.match];
                    here.repeat = at.repeat;
                    here.repeat.update(here.offset, at.literals);
                }
                ms = found[0..0];
                if (cur == last) break;
                if (ip + cur >= last_start) continue;
                if (!thorough and nodes[cur + 1].price <= here.price + bit / 2) continue;
                ms = candidates(f, ip + cur, end, here.repeat, here.literals == 0, min, &found);
            }
            // The way back, to the end of the last match.
            var at = cur;
            if (ending == null) at = last;
            var way: usize = span + 8;
            var tail = at;
            // The entries are used again for the way, from the end.
            if (ending) |m| {
                const x = nodes[at];
                way -= 1;
                nodes[way] = .{ .price = 0, .match = m.len, .offset = m.offset, .literals = x.literals, .repeat = x.repeat };
                tail = at + m.len;
                at -= x.literals * @intFromBool(x.match > 0);
            } else at = if (nodes[at].match == 0) 0 else at - nodes[at].literals;
            // `at` is where a match ends, unless the way has none before.
            while (at > 0) {
                const x = nodes[at];
                if (x.match == 0) break;
                const from = at - x.match;
                const y = nodes[from];
                way -= 1;
                nodes[way] = .{ .price = 0, .match = x.match, .offset = x.offset, .literals = y.literals, .repeat = y.repeat };
                at = from - y.literals * @intFromBool(y.match > 0);
                if (y.match == 0) break;
            }
            for (nodes[way..]) |x| {
                const to = anchor + x.literals;
                p.chosen(b[anchor..to], x.literals, x.match, r.value(x.offset, x.literals));
                r.update(x.offset, x.literals);
                s.put(b, anchor, to, x.match, x.offset);
                anchor = to + x.match;
            }
            ip += tail;
            p.setPrices();
        }
        return anchor;
    }
};

/// The last offsets again, and then what the tree has, each longer than the one before.
fn candidates(f: *Finder, at: usize, end: usize, r: Repeat, no_literals: bool, min: usize, out: *[600]Match) []Match {
    var found: [600]Match = undefined;
    const others = f.all(at, end, &found);
    var n: usize = 0;
    var best = min - 1;
    const offsets = if (no_literals) [3]u32{ r.r[1], r.r[2], r.r[0] - 1 } else r.r;
    const low = @max(f.low, at -| f.size);
    for (offsets) |o| {
        if (o == 0 or o + low > at) continue;
        const len = match.common(f.b, at, at - o, end);
        if (len > best) {
            best = len;
            out[n] = .{ .len = @intCast(len), .offset = o };
            n += 1;
        }
    }
    for (others) |m| if (m.len > best) {
        out[n] = m;
        n += 1;
    };
    return out[0..n];
}
