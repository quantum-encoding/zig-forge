//! Finding matches: hash tables for the fast levels, rows of candidates with tags for
//! the middle ones and binary trees for the high ones.
//!
//! Positions are places in one buffer; 0 in a table is no position. When the buffer is
//! moved down, `slide` moves them all.

const std = @import("std");
const bits = @import("bits.zig");
const Params = @import("params.zig").Params;
const block_encode = @import("block_encode.zig");
const Sequence = block_encode.Sequence;
const Repeat = block_encode.Repeat;
const read32 = bits.read32;
const read64 = bits.read64;

/// The sequences and literals of a block.
pub const Store = struct {
    seqs: []Sequence,
    n: usize = 0,
    literals: []u8,
    at: usize = 0,

    /// `b[from..to]` and then a match.
    pub inline fn put(s: *Store, b: []const u8, from: usize, to: usize, match: usize, offset: usize) void {
        const n = to - from;
        // Most runs are short: 16 bytes at once, when there are that many on both sides.
        if (n <= 16 and s.literals.len - s.at >= 16 and b.len - from >= 16) {
            s.literals[s.at..][0..16].* = b[from..][0..16].*;
        } else @memcpy(s.literals[s.at..][0..n], b[from..to]);
        s.at += n;
        s.seqs[s.n] = .{ .literals = @intCast(n), .match = @intCast(match), .offset = @intCast(offset) };
        s.n += 1;
    }
};

pub inline fn hashOf(comptime n: u4, b: []const u8, at: usize, log: u6) u32 {
    const v = read64(b, at);
    return @intCast(switch (n) {
        3 => (@as(u32, @truncate(v << 8)) *% 506832829) >> @intCast(32 - @as(u7, log)),
        4 => (@as(u32, @truncate(v)) *% 2654435761) >> @intCast(32 - @as(u7, log)),
        5 => ((v << 24) *% 889523592379) >> @intCast(64 - @as(u7, log)),
        6 => ((v << 16) *% 227718039650203) >> @intCast(64 - @as(u7, log)),
        7 => ((v << 8) *% 58295818150454627) >> @intCast(64 - @as(u7, log)),
        8 => (v *% 0xCF1BBCDCB7A56463) >> @intCast(64 - @as(u7, log)),
        else => comptime unreachable,
    });
}

/// How many bytes from `q` on are the same as from `p` on, `p` going up to `end`.
pub inline fn common(b: []const u8, p: usize, q: usize, end: usize) usize {
    var i: usize = 0;
    while (p + i + 8 <= end) : (i += 8) {
        const x = read64(b, p + i) ^ read64(b, q + i);
        if (x != 0) return i + (@ctz(x) >> 3);
    }
    while (p + i < end and b[p + i] == b[q + i]) i += 1;
    return i;
}

pub const Match = struct { len: u32, offset: u32 };

pub const Finder = struct {
    gpa: std.mem.Allocator,
    p: Params,
    b: []const u8 = &.{},
    /// Of `fast` the only table, of `double` that of 8 bytes, of rows their entries.
    hash: []u32 = &.{},
    /// Of `double` that of few bytes, of trees the two children of each position.
    chain: []u32 = &.{},
    /// Of matches of 3 bytes.
    hash3: []u32 = &.{},
    /// A byte of the hash for each entry of a row, and where its newest one is.
    tags: []u8 = &.{},
    heads: []u8 = &.{},
    /// The first position that is not in the tables.
    next: usize = 1,
    /// How far the buffer was moved, for places that depend on the position.
    turn: u32 = 0,
    /// The first position that matches may refer to.
    low: usize = 1,
    size: usize = 0,

    pub fn init(gpa: std.mem.Allocator, p: Params) error{OutOfMemory}!Finder {
        var f: Finder = .{ .gpa = gpa, .p = p, .size = @as(usize, 1) << p.window };
        errdefer f.deinit();
        f.hash = try gpa.alloc(u32, @as(usize, 1) << p.hash);
        switch (p.strategy) {
            .fast => {},
            .double => f.chain = try gpa.alloc(u32, @as(usize, 1) << p.chain),
            .greedy, .lazy, .lazy2 => {
                const row = f.rowLog();
                f.p.hash = @max(p.hash, row + 1);
                if (f.p.hash != p.hash) f.hash = try gpa.realloc(f.hash, @as(usize, 1) << f.p.hash);
                f.tags = try gpa.alloc(u8, f.hash.len);
                f.heads = try gpa.alloc(u8, f.hash.len >> row);
            },
            .tree, .optimal, .ultra, .ultra2 => {
                f.chain = try gpa.alloc(u32, @as(usize, 1) << p.chain);
                if (p.min == 3) f.hash3 = try gpa.alloc(u32, @as(usize, 1) << @min(17, p.window));
            },
        }
        f.clear();
        return f;
    }

    pub fn deinit(f: *Finder) void {
        inline for (.{ "hash", "chain", "hash3", "tags", "heads" }) |k| f.gpa.free(@field(f, k));
        f.* = undefined;
    }

    pub fn clear(f: *Finder) void {
        inline for (.{ "hash", "chain", "hash3", "tags", "heads" }) |k| @memset(@field(f, k), 0);
        f.next = 1;
        f.turn = 0;
        f.low = 1;
    }

    fn rowLog(f: *const Finder) u3 {
        return @intCast(std.math.clamp(f.p.search, 4, 6));
    }

    /// The buffer's first `n` bytes are gone.
    pub fn slide(f: *Finder, n: u32) void {
        inline for (.{ "hash", "chain", "hash3" }) |k| {
            for (@field(f, k)) |*x| x.* -|= n;
        }
        f.next = @max(f.next -| n, 1);
        f.low = @max(f.low -| n, 1);
        f.turn +%= n;
    }

    /// The first position that a match for `at` may begin at.
    inline fn lowest(f: *const Finder, at: usize) usize {
        return @max(f.low, at -| f.size);
    }

    /// Put `b[from..to]` into the tables, which nothing is looked up for.
    pub fn load(f: *Finder, to: usize) void {
        if (to < 8) return;
        const end = to - 8;
        switch (f.p.strategy) {
            .fast => switch (f.p.min) {
                inline 5, 6, 7 => |n| {
                    var i = f.next;
                    while (i <= end) : (i += 1) f.hash[hashOf(n, f.b, i, f.p.hash)] = @intCast(i);
                },
                else => {
                    var i = f.next;
                    while (i <= end) : (i += 1) f.hash[hashOf(4, f.b, i, f.p.hash)] = @intCast(i);
                },
            },
            .double => {
                var i = f.next;
                while (i <= end) : (i += 1) {
                    f.hash[hashOf(8, f.b, i, f.p.hash)] = @intCast(i);
                    switch (f.p.min) {
                        inline 5, 6, 7 => |n| f.chain[hashOf(n, f.b, i, f.p.chain)] = @intCast(i),
                        else => f.chain[hashOf(4, f.b, i, f.p.chain)] = @intCast(i),
                    }
                }
            },
            .greedy, .lazy, .lazy2 => switch (f.p.min) {
                inline 5, 6 => |n| f.rowFill(n, end + 1),
                else => f.rowFill(4, end + 1),
            },
            .tree, .optimal, .ultra, .ultra2 => f.treeFill(end + 1, to),
        }
        f.next = @max(f.next, end + 1);
    }

    // ── One candidate ───────────────────────────────────────────────────────

    /// Returns where the literals begin that are left at the end.
    pub fn fast(f: *Finder, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        return switch (f.p.min) {
            inline 5, 6, 7 => |n| f.fastOf(n, start, end, r, s),
            else => f.fastOf(4, start, end, r, s),
        };
    }

    fn fastOf(f: *Finder, comptime n: u4, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        var anchor = start;
        if (end - start < 16) return anchor;
        const b = f.b;
        const t = f.hash;
        const log = f.p.hash;
        const low = f.lowest(end);
        const last = end - 9;
        const step0: usize = @max(f.p.target, 1);
        var r0: usize = r.r[0];
        var r1: usize = r.r[1];
        var ip = @max(start, 1);
        while (ip < last) {
            var from: usize = undefined;
            var len: usize = undefined;
            const h = hashOf(n, b, ip, log);
            const m: usize = t[h];
            t[h] = @intCast(ip);
            const now = ip;
            if (r0 + low <= ip + 1 and read32(b, ip + 1) == read32(b, ip + 1 - r0)) {
                ip += 1;
                from = ip - r0;
                len = 4 + common(b, ip + 4, from + 4, end);
            } else if (m >= low and read32(b, m) == read32(b, ip)) {
                from = m;
                len = 4 + common(b, ip + 4, m + 4, end);
                while (ip > anchor and from > low and b[ip - 1] == b[from - 1]) {
                    ip -= 1;
                    from -= 1;
                    len += 1;
                }
                if (ip - from != r0) {
                    r1 = r0;
                    r0 = ip - from;
                }
            } else {
                ip += step0 + ((ip - anchor) >> 7);
                continue;
            }
            s.put(b, anchor, ip, len, ip - from);
            ip += len;
            anchor = ip;
            if (ip >= last) break;
            t[hashOf(n, b, now + 2, log)] = @intCast(now + 2);
            t[hashOf(n, b, ip - 2, log)] = @intCast(ip - 2);
            while (ip < last and r1 + low <= ip and read32(b, ip) == read32(b, ip - r1)) {
                const k = 4 + common(b, ip + 4, ip + 4 - r1, end);
                t[hashOf(n, b, ip, log)] = @intCast(ip);
                s.put(b, ip, ip, k, r1);
                std.mem.swap(usize, &r0, &r1);
                ip += k;
                anchor = ip;
            }
        }
        r.r = .{ @intCast(r0), @intCast(r1), r.r[2] };
        return anchor;
    }

    // ── One long and one short candidate ────────────────────────────────────

    pub fn double(f: *Finder, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        return switch (f.p.min) {
            inline 5, 6, 7 => |n| f.doubleOf(n, start, end, r, s),
            else => f.doubleOf(4, start, end, r, s),
        };
    }

    fn doubleOf(f: *Finder, comptime n: u4, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        var anchor = start;
        if (end - start < 16) return anchor;
        const b = f.b;
        const long = f.hash;
        const short = f.chain;
        const long_log = f.p.hash;
        const short_log = f.p.chain;
        const low = f.lowest(end);
        const last = end - 9;
        var r0: usize = r.r[0];
        var r1: usize = r.r[1];
        var ip = @max(start, 1);
        while (ip < last) {
            const now = ip;
            const hl = hashOf(8, b, ip, long_log);
            const hs = hashOf(n, b, ip, short_log);
            const ml: usize = long[hl];
            const ms: usize = short[hs];
            long[hl] = @intCast(ip);
            short[hs] = @intCast(ip);
            var from: usize = undefined;
            var len: usize = undefined;
            if (r0 + low <= ip + 1 and read32(b, ip + 1) == read32(b, ip + 1 - r0)) {
                ip += 1;
                from = ip - r0;
                len = 4 + common(b, ip + 4, from + 4, end);
            } else {
                if (ml >= low and read64(b, ml) == read64(b, ip)) {
                    from = ml;
                    len = 8 + common(b, ip + 8, ml + 8, end);
                } else if (ms >= low and read32(b, ms) == read32(b, ip)) {
                    // The next byte may begin a longer one.
                    const h = hashOf(8, b, ip + 1, long_log);
                    const m: usize = long[h];
                    long[h] = @intCast(ip + 1);
                    if (m >= low and read64(b, m) == read64(b, ip + 1)) {
                        ip += 1;
                        from = m;
                        len = 8 + common(b, ip + 8, m + 8, end);
                    } else {
                        from = ms;
                        len = 4 + common(b, ip + 4, ms + 4, end);
                    }
                } else {
                    ip += 1 + ((ip - anchor) >> 8);
                    continue;
                }
                while (ip > anchor and from > low and b[ip - 1] == b[from - 1]) {
                    ip -= 1;
                    from -= 1;
                    len += 1;
                }
                if (ip - from != r0) {
                    r1 = r0;
                    r0 = ip - from;
                }
            }
            s.put(b, anchor, ip, len, ip - from);
            ip += len;
            anchor = ip;
            if (ip >= last) break;
            long[hashOf(8, b, now + 2, long_log)] = @intCast(now + 2);
            short[hashOf(n, b, now + 2, short_log)] = @intCast(now + 2);
            long[hashOf(8, b, ip - 2, long_log)] = @intCast(ip - 2);
            short[hashOf(n, b, ip - 1, short_log)] = @intCast(ip - 1);
            while (ip < last and r1 + low <= ip and read32(b, ip) == read32(b, ip - r1)) {
                const k = 4 + common(b, ip + 4, ip + 4 - r1, end);
                long[hashOf(8, b, ip, long_log)] = @intCast(ip);
                short[hashOf(n, b, ip, short_log)] = @intCast(ip);
                s.put(b, ip, ip, k, r1);
                std.mem.swap(usize, &r0, &r1);
                ip += k;
                anchor = ip;
            }
        }
        r.r = .{ @intCast(r0), @intCast(r1), r.r[2] };
        return anchor;
    }

    // ── Rows ────────────────────────────────────────────────────────────────

    const Place = struct { row: usize, tag: u8 };

    inline fn place(f: *const Finder, comptime n: u4, at: usize, row: u3) Place {
        const h = hashOf(n, f.b, at, @as(u6, f.p.hash - row) + 8);
        return .{ .row = h >> 8, .tag = @truncate(h) };
    }

    inline fn rowPut(f: *Finder, x: Place, at: usize, row: u3) void {
        const mask = (@as(u8, 1) << row) - 1;
        const k = (f.heads[x.row] -% 1) & mask;
        f.heads[x.row] = k;
        const i = (x.row << row) + k;
        f.tags[i] = x.tag;
        f.hash[i] = @intCast(at);
    }

    fn rowFill(f: *Finder, comptime n: u4, to: usize) void {
        const row = f.rowLog();
        while (f.next < to) : (f.next += 1) f.rowPut(f.place(n, f.next, row), f.next, row);
    }

    inline fn rowFind(f: *Finder, comptime n: u4, comptime row: u3, at: usize, end: usize, best: *Match) void {
        const b = f.b;
        // In long matches most positions are left out.
        if (at - f.next > 384) {
            @branchHint(.unlikely);
            const to = f.next + 96;
            while (f.next < to) : (f.next += 1) f.rowPut(f.place(n, f.next, row), f.next, row);
            f.next = at - 32;
        }
        while (f.next < at) : (f.next += 1) f.rowPut(f.place(n, f.next, row), f.next, row);
        const x = f.place(n, at, row);
        const size = 1 << row;
        const V = @Vector(size, u8);
        const M = switch (row) {
            4 => u16,
            5 => u32,
            else => u64,
        };
        const tags: V = f.tags[x.row << row ..][0..size].*;
        var hit: M = @bitCast(tags == @as(V, @splat(x.tag)));
        const head = f.heads[x.row];
        hit = std.math.rotr(M, hit, head);
        const low = f.lowest(at);
        const entries = f.hash[x.row << row ..][0..size];
        var tries = @as(u32, 1) << f.p.search;
        while (hit != 0 and tries > 0) : (tries -= 1) {
            const k = (@as(usize, @ctz(hit)) + head) & (size - 1);
            hit &= hit - 1;
            const m: usize = entries[k];
            // They go from new to old.
            if (m < low) break;
            const len = best.len;
            // Only a longer one is of use, and that has these four bytes in common.
            if (at + len + 1 > end) break;
            if (len >= 3) {
                if (read32(b, m + len - 3) != read32(b, at + len - 3)) continue;
            } else if (read32(b, m) != read32(b, at)) continue;
            const l = common(b, at, m, end);
            if (l > len) {
                best.* = .{ .len = @intCast(l), .offset = @intCast(at - m) };
                if (at + l == end) break;
            }
        }
        f.rowPut(x, at, row);
        f.next = at + 1;
    }

    // ── Trees ───────────────────────────────────────────────────────────────

    /// Put `at` at the root of its tree and sort the rest below it. Matches longer than
    /// `best` go to `out`, from short to long. Returns their number.
    fn tree(f: *Finder, comptime n: u4, at: usize, end: usize, longest: usize, comptime found: bool, out: []Match) usize {
        const b = f.b;
        const h = hashOf(n, b, at, f.p.hash);
        var m: usize = f.hash[h];
        f.hash[h] = @intCast(at);
        const mask = (@as(usize, 1) << (f.p.chain - 1)) - 1;
        const oldest = at -| mask;
        const low = f.lowest(at);
        const chain = f.chain;
        const turn = f.turn;
        const root = 2 * ((at +% turn) & mask);
        var smaller: ?*u32 = &chain[root];
        var larger: ?*u32 = &chain[root + 1];
        var with_smaller: usize = 0;
        var with_larger: usize = 0;
        var best = longest;
        var count: usize = 0;
        // Behind this the data repeats what is in the tree.
        var repeats = at + 9;
        var tries = @as(u32, 1) << f.p.search;
        while (tries > 0 and m >= low) : (tries -= 1) {
            const pair = chain[2 * ((m +% turn) & mask) ..][0..2];
            var len = @min(with_smaller, with_larger);
            len += common(b, at + len, m + len, end);
            if (len > best) {
                best = len;
                if (len > repeats - m) repeats = m + len;
                if (found) {
                    out[count] = .{ .len = @intCast(len), .offset = @intCast(at - m) };
                    count += 1;
                }
                if (len > 4096) break;
            }
            // Which of them is larger cannot be known: drop the rest, so that the order
            // is right.
            if (at + len >= end) break;
            if (b[m + len] < b[at + len]) {
                smaller.?.* = @intCast(m);
                with_smaller = len;
                if (m <= oldest) {
                    smaller = null;
                    break;
                }
                smaller = &pair[1];
                m = pair[1];
            } else {
                larger.?.* = @intCast(m);
                with_larger = len;
                if (m <= oldest) {
                    larger = null;
                    break;
                }
                larger = &pair[0];
                m = pair[0];
            }
        }
        if (smaller) |x| x.* = 0;
        if (larger) |x| x.* = 0;
        f.next = if (found) repeats - 8 else at + @max(
            if (best > 384) @min(192, best - 384) else 1,
            repeats - 8 - at,
        );
        return count;
    }

    fn treeFill(f: *Finder, to: usize, end: usize) void {
        switch (f.p.min) {
            inline 5, 6 => |n| while (f.next < to) {
                _ = f.tree(n, f.next, end, 7, false, &.{});
            },
            else => while (f.next < to) {
                _ = f.tree(4, f.next, end, 7, false, &.{});
            },
        }
    }

    /// The best match by length and cost of its offset.
    fn treeFind(f: *Finder, comptime n: u4, at: usize, end: usize, best: *Match) void {
        if (at < f.next) return;
        f.treeFill(at, end);
        if (at < f.next) return;
        var out: [512]Match = undefined;
        const count = f.tree(n, at, end, 3, true, &out);
        for (out[0..count]) |x| {
            if (best.len == 0 or 4 * @as(i64, x.len - best.len) > cost(x.offset + 3) - cost(best.offset + 3)) best.* = x;
        }
    }

    /// All matches for `at`, each longer than the one before, from `min` bytes on.
    pub fn all(f: *Finder, at: usize, end: usize, out: *[600]Match) []Match {
        if (at < f.next) return out[0..0];
        f.treeFill(at, end);
        if (at < f.next) return out[0..0];
        var n: usize = 0;
        if (f.p.min == 3) {
            const log: u6 = std.math.log2_int(usize, f.hash3.len);
            const h = hashOf(3, f.b, at, log);
            const m: usize = f.hash3[h];
            f.hash3[h] = @intCast(at);
            if (m >= f.lowest(at) and at - m < 1 << 18) {
                const len = common(f.b, at, m, end);
                if (len >= 3) {
                    out[0] = .{ .len = @intCast(len), .offset = @intCast(at - m) };
                    n = 1;
                }
            }
        }
        const longest = if (n > 0) @max(out[0].len, 3) else 3;
        n += switch (f.p.min) {
            inline 5, 6 => |k| f.tree(k, at, end, longest, true, out[n..]),
            else => f.tree(4, at, end, longest, true, out[n..]),
        };
        return out[0..n];
    }

    /// Forget the positions from `start` on, which were all put in after it.
    pub fn forget(f: *Finder, start: usize, end: usize) void {
        var i = start;
        while (i + 8 <= end) : (i += 1) {
            switch (f.p.min) {
                inline 5, 6 => |n| f.hash[hashOf(n, f.b, i, f.p.hash)] = 0,
                else => f.hash[hashOf(4, f.b, i, f.p.hash)] = 0,
            }
            if (f.hash3.len > 0) f.hash3[hashOf(3, f.b, i, std.math.log2_int(usize, f.hash3.len))] = 0;
        }
        f.next = start;
    }

    // ── Greedy and lazy ─────────────────────────────────────────────────────

    pub fn lazy(f: *Finder, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        switch (f.p.strategy) {
            .greedy => return f.lazyRow(0, start, end, r, s),
            .lazy => return f.lazyRow(1, start, end, r, s),
            .lazy2 => return f.lazyRow(2, start, end, r, s),
            else => return switch (f.p.min) {
                inline 5, 6 => |n| f.lazyOf(n, 0, 2, start, end, r, s),
                else => f.lazyOf(4, 0, 2, start, end, r, s),
            },
        }
    }

    fn lazyRow(f: *Finder, comptime depth: u2, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        return switch (f.rowLog()) {
            inline 4, 5, 6 => |row| switch (f.p.min) {
                inline 5, 6 => |n| f.lazyOf(n, row, depth, start, end, r, s),
                else => f.lazyOf(4, row, depth, start, end, r, s),
            },
            else => unreachable,
        };
    }

    inline fn find(f: *Finder, comptime n: u4, comptime row: u3, at: usize, end: usize) Match {
        var m: Match = .{ .len = 0, .offset = 0 };
        if (row == 0) f.treeFind(n, at, end, &m) else f.rowFind(n, row, at, end, &m);
        return m;
    }

    inline fn repeated(f: *const Finder, at: usize, offset: usize, end: usize) usize {
        if (offset + f.lowest(at) > at or read32(f.b, at) != read32(f.b, at - offset)) return 0;
        return 4 + common(f.b, at + 4, at + 4 - offset, end);
    }

    fn lazyOf(f: *Finder, comptime n: u4, comptime row: u3, comptime depth: u2, start: usize, end: usize, r: *Repeat, s: *Store) usize {
        const b = f.b;
        var anchor = start;
        if (end - start < 24) return anchor;
        // Hashes read 8 bytes, and up to two positions are looked ahead.
        const last = end - 11;
        var r0: usize = r.r[0];
        var r1: usize = r.r[1];
        var ip = @max(start, 1);
        while (ip < last) {
            // An offset of 0 is the last one again, which costs 1.
            var at = ip + 1;
            var len = f.repeated(ip + 1, r0, end);
            var offset: usize = 0;
            if (depth > 0 or len == 0) {
                const m = f.find(n, row, ip, end);
                if (m.len > len) {
                    at = ip;
                    len = m.len;
                    offset = m.offset;
                }
            }
            if (len < 4) {
                ip += 1 + ((ip - anchor) >> 8);
                continue;
            }
            search: while (depth > 0 and ip < last) {
                inline for (1..@as(usize, depth) + 1) |k| {
                    ip += 1;
                    const again = f.repeated(ip, r0, end);
                    const now: i64 = @intCast(len);
                    if (again > 0 and @as(i64, @intCast(again * (k + 2))) > now * (k + 2) - cost(offset) + 1) {
                        len = again;
                        offset = 0;
                        at = ip;
                    }
                    const m = f.find(n, row, ip, end);
                    if (m.len >= 4 and @as(i64, m.len) * 4 - cost(m.offset + 3) > @as(i64, @intCast(len)) * 4 - cost(offset) + (if (k == 1) 4 else 7)) {
                        len = m.len;
                        offset = m.offset;
                        at = ip;
                        continue :search;
                    }
                    if (ip >= last) break :search;
                }
                break;
            }
            if (offset == 0) {
                offset = r0;
            } else {
                const low = f.lowest(at);
                while (at > anchor and at - offset > low and b[at - 1] == b[at - offset - 1]) {
                    at -= 1;
                    len += 1;
                }
                if (offset != r0) {
                    r1 = r0;
                    r0 = offset;
                }
            }
            s.put(b, anchor, at, len, offset);
            ip = at + len;
            anchor = ip;
            while (ip < last) {
                const k = f.repeated(ip, r1, end);
                if (k == 0) break;
                s.put(b, ip, ip, k, r1);
                std.mem.swap(usize, &r0, &r1);
                ip += k;
                anchor = ip;
            }
        }
        r.r = .{ @intCast(r0), @intCast(r1), r.r[2] };
        return anchor;
    }
};

/// The bits of an offset, roughly.
inline fn cost(value: usize) i64 {
    return std.math.log2_int(usize, value + 1);
}
