//! Evaluates a query: finds the best documents by BM25 without scoring the ones that cannot be
//! among them.
//!
//! Every scorer walks its documents in ascending order and can bound what it scores over a
//! range, from the impacts in the block headers. A disjunction splits its clauses by those
//! bounds (MaxScore, over windows in which no clause changes block): clauses that together
//! cannot lift a document over the worst hit kept so far do not propose documents, they are only
//! asked about the ones that others propose. A conjunction skips whole windows.
//!
//! Which clause is added first depends on the path taken, and floating-point sums depend on the
//! order. So every clause's score is rounded to one grid, chosen for the query so that sums on it are
//! exact: the same document has the same score, to the bit, whatever was skipped.
const std = @import("std");
const zdb = @import("zig_db");
const codec = @import("codec.zig");
const index = @import("index.zig");
const query = @import("query.zig");
const analyzer = @import("analyzer.zig");
const Index = index.Index;

pub const none = std.math.maxInt(u32);
/// The score of an impact and that of a document it bounds are rounded separately.
const slack = 1 + 1e-9;
const no_min = -std.math.inf(f64);

pub const Error = index.Error || query.Error || error{
    InvalidOptions,
    /// The prefixes stand for more terms than `Options.max_expansions`.
    PrefixTooBroad,
    /// The phrases and prefixes match more often than `Options.max_matches`.
    TooManyMatches,
};

pub const Idf = enum {
    /// ln(1 + (N - n + 0.5) / (n + 0.5)): Lucene's. Never negative.
    lucene,
    /// ln((N - n + 0.5) / (n + 0.5)), or 1e-6 if that is not positive: SQLite FTS5's.
    fts5,
};

pub const Options = struct {
    k1: f64 = 1.2,
    b: f64 = 0.75,
    idf: Idf = .lucene,
    /// What words side by side mean.
    default: query.Default = .any,
    /// Take the query as text: no operators, phrases or prefixes.
    plain: bool = false,
    /// One for each field, or none: all 1.
    weights: []const f64 = &.{},
    /// Terms that all prefixes of the query may stand for, in all fields together.
    max_expansions: u32 = 1 << 14,
    /// Matches of all phrases and prefixes of the query, in all fields together: what they may
    /// take in memory.
    max_matches: u32 = 1 << 22,
    /// Score every match. Slower, the same result: for tests and measurements.
    exhaustive: bool = false,
};

pub const Hit = struct { doc: u32, score: f64 };

const Bound = struct { max: f64, end: u32 };

/// BM25 for one clause in one field.
const Weight = struct {
    /// idf * weight * (k1 + 1)
    scale: f64 = 0,
    base: f64 = 1,
    per_word: f64 = 0,
    /// 1.5 * 2^52 steps of the grid: adding it and taking it away again rounds to the grid.
    grid: f64 = 0,

    inline fn of(w: Weight, tf: u32, len: u32) f64 {
        const f: f64 = @floatFromInt(tf);
        const x = w.scale * f / (f + w.base + w.per_word * @as(f64, @floatFromInt(len)));
        return (x + w.grid) - w.grid;
    }

    /// At least what any document scores that has `tf` at most and `len` at least. Two values
    /// that differ in their last bit may round to neighbours on the grid.
    fn bound(w: Weight, tf: u32, len: u32) f64 {
        return w.of(tf, len) + 2 * w.step();
    }

    fn most(w: Weight) f64 {
        return w.scale + 2 * w.step();
    }

    fn step(w: Weight) f64 {
        return w.grid * (std.math.floatEps(f64) / 1.5);
    }
};

// ---- scorers ----------------------------------------------------------------------------

/// The postings of one term.
const Term = struct {
    ix: *const Index,
    txn: *zdb.Txn,
    gpa: std.mem.Allocator,
    cur: zdb.Cursor,
    key: index.KeyBuf = undefined,
    prefix_len: usize = 0,
    term_buf: [1 + analyzer.max_term]u8 = undefined,
    term_len: usize = 0,
    w: Weight = .{},
    df: u32 = 0,
    /// The whole record of a term without blocks, and its positions, a part of it.
    own: std.ArrayList(u8) = .empty,
    own_positions: []const u8 = "",
    inlined: bool = false,

    block: codec.Block = undefined,
    /// Which parts of the block are unpacked.
    has: struct { block: bool = false, docs: bool = false, weights: bool = false, positions: bool = false, max: bool = false } = .{},
    ended: bool = false,
    max: f64 = 0,
    docs: [codec.max_block]u32 = undefined,
    tfs: [codec.max_block]u32 = undefined,
    lens: [codec.max_block]u32 = undefined,
    i: usize = 0,
    doc: u32 = 0,
    positioned: bool = false,
    positions: std.ArrayList(u8) = .empty,
    /// The posting whose positions begin at `position_at`.
    position_i: usize = 0,
    position_at: usize = 0,

    fn deinit(t: *Term) void {
        t.cur.deinit();
        t.own.deinit(t.gpa);
        t.positions.deinit(t.gpa);
    }

    /// `record` is the term's record; it is copied. The term must not point into this struct.
    fn open(t: *Term, term: []const u8, record: []const u8) Error!void {
        const rec = try index.TermRecord.parse(record);
        t.w = .{};
        t.inlined = false;
        t.has = .{};
        t.ended = false;
        t.positioned = false;
        t.doc = 0;
        t.i = 0;
        t.position_i = 0;
        t.position_at = 0;
        @memcpy(t.term_buf[0..term.len], term);
        t.term_len = term.len;
        t.df = rec.df;
        t.prefix_len = t.ix.blockKey(&t.key, .postings, term, null).len;
        if (rec.inline_ != null) {
            t.own.clearRetainingCapacity();
            try t.own.appendSlice(t.gpa, record);
            const copy = (try index.TermRecord.parse(t.own.items)).inline_.?;
            t.inlined = true;
            t.own_positions = copy.positions;
            t.block = try codec.Block.parse(copy.block);
            t.has = .{ .block = true };
        }
    }

    /// Go to the first block that ends at or after `target`, which never falls.
    fn blockAt(t: *Term, target: u32) Error!void {
        if (t.ended or (t.has.block and t.block.last >= target)) return;
        if (t.inlined) {
            t.ended = true;
            return;
        }
        const before = t.has.block;
        const old = if (before) t.block.last else 0;
        var e: ?zdb.Entry = null;
        if (before) {
            e = try t.cur.next();
            if (e) |kv| {
                if (!t.mine(kv.key)) return t.end();
                if (std.mem.readInt(u32, kv.key[t.prefix_len..][0..4], .big) < target) e = null;
            } else return t.end();
        }
        if (e == null) {
            std.mem.writeInt(u32, t.key[t.prefix_len..][0..4], target, .big);
            e = try t.cur.seek(t.key[0 .. t.prefix_len + 4]);
        }
        const kv = e orelse return t.end();
        if (!t.mine(kv.key)) return t.end();
        t.block = try codec.Block.parse(kv.value);
        if (t.block.last != std.mem.readInt(u32, kv.key[t.prefix_len..][0..4], .big)) return error.Corrupt;
        // zig_db does not promise order in a file that someone made up.
        if (t.block.last < target or (before and t.block.first <= old)) return error.Corrupt;
        t.has = .{ .block = true };
        t.i = 0;
        t.position_i = 0;
        t.position_at = 0;
    }

    fn mine(t: *const Term, key: []const u8) bool {
        return key.len == t.prefix_len + 4 and std.mem.eql(u8, key[0..t.prefix_len], t.key[0..t.prefix_len]);
    }

    fn end(t: *Term) void {
        t.ended = true;
    }

    fn advance(t: *Term, target: u32) Error!u32 {
        if (t.positioned and t.doc >= target) return t.doc;
        t.positioned = true;
        if (target != none) try t.blockAt(target);
        if (t.ended or target == none) {
            t.ended = true;
            t.doc = none;
            return none;
        }
        if (!t.has.docs) {
            try t.block.docs(&t.docs);
            t.has.docs = true;
        }
        const docs = t.docs[0..t.block.count];
        var i = t.i;
        // Near first, then by halves. The block's last document is at or after the target.
        var near: usize = 0;
        while (near < 8 and docs[i] < target) : (near += 1) i += 1;
        if (docs[i] < target) i += std.sort.lowerBound(u32, docs[i..], target, struct {
            fn order(a: u32, b: u32) std.math.Order {
                return std.math.order(a, b);
            }
        }.order);
        t.i = i;
        t.doc = docs[i];
        return t.doc;
    }

    fn unpackWeights(t: *Term) Error!void {
        if (t.has.weights) return;
        try t.block.weights(&t.tfs, &t.lens);
        t.has.weights = true;
    }

    fn score(t: *Term) Error!f64 {
        try t.unpackWeights();
        return t.w.of(t.tfs[t.i], t.lens[t.i]);
    }

    /// Add the scores of all documents from `from` to `to` to a window.
    fn addTo(t: *Term, win: *Window, from: u32, to: u32) Error!void {
        var d = try t.advance(from);
        while (d <= to) {
            try t.unpackWeights();
            const w = t.w;
            const n = t.block.count;
            var i = t.i;
            const all = t.block.last <= to;
            while (i < n and (all or t.docs[i] <= to)) : (i += 1) win.add(t.docs[i], w.of(t.tfs[i], t.lens[i]));
            if (i < n) {
                t.i = i;
                t.doc = t.docs[i];
                return;
            }
            d = try t.advance(t.block.last + 1);
        }
    }

    fn bound(t: *Term, from: u32) Error!Bound {
        try t.blockAt(from);
        if (t.ended) return .{ .max = 0, .end = none };
        if (t.block.first > from) return .{ .max = 0, .end = t.block.first - 1 };
        if (!t.has.max) {
            t.max = 0;
            for (t.block.impacts[0..t.block.impact_count]) |x| t.max = @max(t.max, t.w.bound(x.tf, x.len));
            t.has.max = true;
        }
        return .{ .max = t.max, .end = t.block.last };
    }

    /// Positions of the term in the current document, ascending.
    fn readPositions(t: *Term, out: *std.ArrayList(u32)) Error!void {
        try t.unpackWeights();
        if (!t.has.positions) {
            t.positions.clearRetainingCapacity();
            if (t.inlined) {
                try t.positions.appendSlice(t.gpa, t.own_positions);
            } else {
                var kb: index.KeyBuf = undefined;
                const k = t.ix.blockKey(&kb, .positions, t.term_buf[0..t.term_len], t.block.last);
                try t.positions.appendSlice(t.gpa, (try t.txn.getRaw(k)) orelse return error.Corrupt);
            }
            t.has.positions = true;
        }
        var r: codec.Reader = .{ .bytes = t.positions.items, .at = t.position_at };
        while (t.position_i < t.i) : (t.position_i += 1) try index.skipPositions(&r, t.tfs[t.position_i]);
        t.position_at = r.at;
        out.clearRetainingCapacity();
        const tf = t.tfs[t.i];
        // Each takes a byte at least.
        if (tf > t.positions.items.len - r.at) return error.Corrupt;
        try out.ensureTotalCapacity(t.gpa, tf);
        var p: u64 = 0;
        for (0..tf) |n| {
            const d = try r.varint(u32);
            p += d;
            if ((n > 0 and d == 0) or p >= t.lens[t.i]) return error.Corrupt;
            // zig-lens-ignore: ASSUME-CAPACITY tf were reserved
            out.appendAssumeCapacity(@intCast(p));
        }
    }
};

/// Matches worked out beforehand: of a phrase or a prefix.
const List = struct {
    hits: []const Hit,
    /// The best score of each `chunk` hits.
    maxima: []const f64,
    most: f64,
    i: usize = 0,

    const chunk = 128;

    fn init(a: std.mem.Allocator, hits: []const Hit) !List {
        const maxima = try a.alloc(f64, (hits.len + chunk - 1) / chunk);
        for (maxima, 0..) |*m, c| {
            m.* = 0;
            for (hits[c * chunk .. @min(hits.len, (c + 1) * chunk)]) |h| m.* = @max(m.*, h.score);
        }
        return .{ .hits = hits, .maxima = maxima, .most = std.mem.max(f64, maxima) };
    }

    fn doc(l: *const List) u32 {
        return if (l.i < l.hits.len) l.hits[l.i].doc else none;
    }

    fn advance(l: *List, target: u32) u32 {
        var step: usize = 1;
        // Double the step, then halve the last one.
        while (l.i + step < l.hits.len and l.hits[l.i + step].doc < target) step *= 2;
        if (l.doc() < target) {
            const from = l.i + step / 2;
            const to = @min(l.hits.len, l.i + step + 1);
            l.i = from + std.sort.lowerBound(Hit, l.hits[from..to], target, struct {
                fn order(a: u32, b: Hit) std.math.Order {
                    return std.math.order(a, b.doc);
                }
            }.order);
        }
        return l.doc();
    }

    fn bound(l: *const List, from: u32) Bound {
        // Ahead of the walk itself, which `advance` does.
        var c = l.i / chunk;
        while (c < l.maxima.len) : (c += 1) {
            const last = l.hits[@min(l.hits.len, (c + 1) * chunk) - 1].doc;
            if (last >= from) return .{ .max = l.maxima[c], .end = last };
        }
        return .{ .max = 0, .end = none };
    }
};

/// Scores of a run of documents, added up clause by clause.
const Window = struct {
    const size = 4096;

    base: u32 = 0,
    /// Nonzero only where `bits` is set.
    scores: [size]f64 = @splat(0),
    bits: [size / 64]u64 = @splat(0),

    inline fn add(w: *Window, doc: u32, score: f64) void {
        const i = doc - w.base;
        w.scores[i] += score;
        w.bits[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    /// Take the first document out.
    fn take(w: *Window, word: *usize) ?Hit {
        while (word.* < w.bits.len) : (word.* += 1) {
            const b = w.bits[word.*];
            if (b == 0) continue;
            w.bits[word.*] = b & (b - 1);
            const i = word.* * 64 + @ctz(b);
            defer w.scores[i] = 0;
            return .{ .doc = w.base + @as(u32, @intCast(i)), .score = w.scores[i] };
        }
        return null;
    }
};

/// Documents that match at least one of `kids`, and none of `nots`.
const Either = struct {
    kids: []Scorer,
    nots: []Scorer,
    doc: u32 = 0,
    positioned: bool = false,
    /// Only in the root of a query, which is walked from end to end.
    window: ?*Window = null,
    word: usize = Window.size / 64,
    /// Where the window ends, the clauses by rising bound, and the bounds added up so far.
    end: ?u32 = null,
    order: []u32,
    sums: []f64,
    bounds: []f64,
    /// So many clauses, the first in `order`, were left out of the window.
    weak: usize = 0,
    /// The clauses by the most they score anywhere. The first `always` come to `weakest` at
    /// most, which a hit needs more than; that stays so, because hits only get better.
    by_most: []u32,
    always: usize = 0,
    weakest: f64 = 0,
    value: f64 = 0,

    /// How much of the worst hit's score those clauses may use up. The rest is for clauses that
    /// are weak in one window.
    const weak_share = 0.9;

    fn advance(s: *Either, target: u32, min: f64) Error!u32 {
        if (s.positioned and s.doc >= target) return s.doc;
        s.positioned = true;
        s.doc = if (s.window) |w| try s.walk(w, target, min) else try s.advanceAll(target);
        return s.doc;
    }

    fn advanceAll(s: *Either, target: u32) Error!u32 {
        var t = target;
        while (true) {
            var d: u32 = none;
            for (s.kids) |k| d = @min(d, try k.advance(t, no_min));
            if (d == none or !try excluded(s.nots, d)) return d;
            t = d + 1;
        }
    }

    fn openWindow(s: *Either, from: u32, min: f64) Error!void {
        // Clauses that are weak wherever they are, the common words, do not end windows: their
        // blocks are short and would make the windows short.
        while (s.always < s.kids.len) : (s.always += 1) {
            const sum = s.weakest + s.kids[s.by_most[s.always]].most();
            if (!(sum * slack <= min * weak_share)) break;
            s.weakest = sum;
        }
        var last: u32 = none;
        for (s.bounds) |*b| b.* = -1;
        for (s.by_most[0..s.always]) |o| s.bounds[o] = s.kids[o].most();
        for (s.kids, s.bounds, s.order, 0..) |k, *b, *o, i| {
            o.* = @intCast(i);
            if (b.* >= 0) continue;
            const x = try k.bound(from);
            b.* = x.max;
            last = @min(last, x.end);
        }
        std.sort.insertion(u32, s.order, s.bounds, struct {
            fn less(b: []const f64, x: u32, y: u32) bool {
                return b[x] < b[y];
            }
        }.less);
        var sum: f64 = 0;
        for (s.order, s.sums) |o, *x| {
            sum += s.bounds[o];
            x.* = sum * slack;
        }
        s.end = last;
    }

    /// The next match from `target` on: always the one after the last match, or 0. Documents
    /// that cannot score more than `min` may be left out.
    fn walk(s: *Either, w: *Window, target: u32, min: f64) Error!u32 {
        var t = target;
        next: while (true) {
            const h = w.take(&s.word) orelse {
                if (s.end) |end| {
                    if (end == none) return none;
                    t = @max(t, end + 1);
                }
                if (t == none) return none;
                try s.fill(w, t, min);
                continue;
            };
            var sum = h.score;
            var weak = s.weak;
            while (weak > 0) {
                if (sum + s.sums[weak - 1] <= min) continue :next;
                weak -= 1;
                const k = s.kids[s.order[weak]];
                if (try k.advance(h.doc, no_min) == h.doc) sum += try k.score();
            }
            if (sum <= min) continue;
            if (try excluded(s.nots, h.doc)) continue;
            s.value = sum;
            return h.doc;
        }
    }

    fn fill(s: *Either, w: *Window, from: u32, min: f64) Error!void {
        var t = from;
        s.weak = 0;
        if (min == no_min) {
            // Straight to where there is something.
            var d: u32 = none;
            for (s.kids) |k| d = @min(d, try k.advance(t, no_min));
            t = d;
            s.end = none;
        } else while (true) {
            try s.openWindow(t, min);
            // The clauses before `weak` cannot lift a document over `min` between them.
            while (s.weak < s.sums.len and s.sums[s.weak] <= min) s.weak += 1;
            if (s.weak < s.sums.len) break;
            s.weak = 0;
            if (s.end.? == none) return;
            t = s.end.? + 1;
        }
        if (t == none) return;
        const last = @min(s.end.?, t +| (Window.size - 1), none - 1);
        if (s.end.? > last) s.end = last;
        w.base = t;
        s.word = 0;
        for (s.order[s.weak..], 0..) |o, i| {
            const k = s.kids[if (min == no_min) i else o];
            switch (k) {
                .term => |x| try x.addTo(w, t, last),
                else => {
                    var d = try k.advance(t, no_min);
                    while (d <= last) : (d = try k.advance(d + 1, no_min)) w.add(d, try k.score());
                },
            }
        }
    }

    fn score(s: *Either) Error!f64 {
        if (s.window != null) return s.value;
        var sum: f64 = 0;
        for (s.kids) |k| if (k.doc() == s.doc) {
            sum += try k.score();
        };
        return sum;
    }

    fn bound(s: *Either, from: u32) Error!Bound {
        var b: Bound = .{ .max = 0, .end = none };
        for (s.kids) |k| {
            const x = try k.bound(from);
            b = .{ .max = b.max + x.max, .end = @min(b.end, x.end) };
        }
        return b;
    }
};

/// Documents that match all of `must`, and none of `nots`. `should` only adds to the score.
const Both = struct {
    must: []Scorer,
    should: []Scorer,
    nots: []Scorer,
    doc: u32 = 0,
    positioned: bool = false,
    window: ?Bound = null,

    fn advance(s: *Both, target: u32, min: f64) Error!u32 {
        if (s.positioned and s.doc >= target) return s.doc;
        s.positioned = true;
        s.doc = try s.find(target, min);
        return s.doc;
    }

    fn find(s: *Both, target: u32, min: f64) Error!u32 {
        var t = target;
        next: while (true) {
            if (t == none) return none;
            if (min != no_min) {
                if (s.window == null or t > s.window.?.end) s.window = try s.bound(t);
                const w = s.window.?;
                if (w.max * slack <= min) {
                    if (w.end == none) return none;
                    t = w.end + 1;
                    continue;
                }
            }
            const d = try s.must[0].advance(t, no_min);
            if (d == none) return none;
            for (s.must[1..]) |k| {
                const e = try k.advance(d, no_min);
                if (e > d) {
                    t = e;
                    continue :next;
                }
            }
            if (min != no_min and d > s.window.?.end) {
                t = d;
                continue;
            }
            if (!try excluded(s.nots, d)) return d;
            t = d + 1;
        }
    }

    fn score(s: *Both) Error!f64 {
        var sum: f64 = 0;
        for (s.must) |k| sum += try k.score();
        for (s.should) |k| if (try k.advance(s.doc, no_min) == s.doc) {
            sum += try k.score();
        };
        return sum;
    }

    fn bound(s: *Both, from: u32) Error!Bound {
        var b: Bound = .{ .max = 0, .end = none };
        for ([_][]Scorer{ s.must, s.should }) |list| for (list) |k| {
            const x = try k.bound(from);
            b = .{ .max = b.max + x.max, .end = @min(b.end, x.end) };
        };
        return b;
    }
};

fn excluded(nots: []Scorer, d: u32) Error!bool {
    for (nots) |n| if (try n.advance(d, no_min) == d) return true;
    return false;
}

const Scorer = union(enum) {
    term: *Term,
    list: *List,
    either: *Either,
    both: *Both,

    /// The first match at or after `target`, or `none`. Targets never fall. With a `min`, matches
    /// that cannot score more than that may be passed over.
    fn advance(s: Scorer, target: u32, min: f64) Error!u32 {
        return switch (s) {
            .term => |x| x.advance(target),
            .list => |x| x.advance(target),
            .either => |x| x.advance(target, min),
            .both => |x| x.advance(target, min),
        };
    }

    fn doc(s: Scorer) u32 {
        return switch (s) {
            .list => |x| x.doc(),
            inline else => |x| x.doc,
        };
    }

    /// What no match scores more than.
    fn most(s: Scorer) f64 {
        return switch (s) {
            .term => |x| x.w.most(),
            .list => |x| x.most,
            else => std.math.inf(f64),
        };
    }

    /// Of the match `advance` returned.
    fn score(s: Scorer) Error!f64 {
        return switch (s) {
            .list => |x| x.hits[x.i].score,
            inline else => |x| x.score(),
        };
    }

    /// At least the score of every match from `from`, the next target or before it, to `end`.
    fn bound(s: Scorer, from: u32) Error!Bound {
        return switch (s) {
            inline else => |x| x.bound(from),
        };
    }
};

// ---- building ---------------------------------------------------------------------------

/// A query ready to run, once. Reads the transaction it was made with.
pub const Search = struct {
    ix: *const Index,
    txn: *zdb.Txn,
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    options: Options,
    stats: index.Stats,
    terms: std.ArrayList(*Term) = .empty,
    /// Terms read only while a phrase or prefix is worked out.
    brief: std.heap.ArenaAllocator,
    brief_terms: std.ArrayList(*Term) = .empty,
    /// What is left of `max_expansions` and `max_matches`.
    expansions: u32,
    matches: u32,
    grid: f64 = 0,
    root: ?Scorer = null,

    /// `s` must not move afterwards.
    pub fn init(s: *Search, ix: *const Index, txn: *zdb.Txn, gpa: std.mem.Allocator, text: []const u8, options: Options) Error!void {
        if (!(options.k1 >= 0 and options.k1 <= 1000 and options.b >= 0 and options.b <= 1)) return error.InvalidOptions;
        if (options.weights.len != 0 and options.weights.len != ix.field_count) return error.InvalidOptions;
        for (options.weights) |w| if (!(w >= 0 and w <= 1e6)) return error.InvalidOptions;
        s.* = .{ .ix = ix, .txn = txn, .gpa = gpa, .arena = .init(gpa), .brief = .init(gpa), .options = options, .expansions = options.max_expansions, .matches = options.max_matches, .stats = try ix.stats(txn) };
        errdefer s.deinit();
        const a = s.arena.allocator();
        var words: analyzer.Analyzer = .init(gpa, ix.analyzer);
        defer words.deinit();
        const tree = if (options.plain) try query.plain(a, &words, text, options.default) else blk: {
            var p: query.Parser = .{ .a = a, .words = &words, .fields = .{ .ctx = ix, .find = findField }, .default = options.default, .s = text };
            break :blk try p.parse();
        };
        // No sum exceeds what every clause at its highest idf comes to; two bits to spare.
        const highest = @log(2 + @as(f64, @floatFromInt(s.stats.docs))) * (options.k1 + 1);
        var weights: f64 = 0;
        for (0..ix.field_count) |f| weights += if (options.weights.len > 0) options.weights[f] else 1;
        const total = @max(highest * @max(weights, 1) * @max(boosts(tree), 1), 1);
        s.grid = 1.5 * std.math.pow(f64, 2, @ceil(@log2(total)) + 2);
        s.root = try s.build(tree);
        if (s.root) |x| if (x == .either) {
            const w = try a.create(Window);
            w.* = .{};
            x.either.window = w;
        };
    }

    fn boosts(n: query.Node) f64 {
        switch (n) {
            .none, .all => return 0,
            .text => |t| return t.boost,
            .group => |g| {
                var sum: f64 = 0;
                for (g.must) |x| sum += boosts(x);
                for (g.should) |x| sum += boosts(x);
                return sum;
            },
        }
    }

    pub fn deinit(s: *Search) void {
        for (s.terms.items) |t| t.deinit();
        s.forget();
        s.brief.deinit();
        s.arena.deinit();
    }

    fn forget(s: *Search) void {
        for (s.brief_terms.items) |t| t.deinit();
        s.brief_terms = .empty;
        _ = s.brief.reset(.{ .retain_with_limit = 1 << 20 });
    }

    /// Take `n` from the matches the query has left.
    fn spend(s: *Search, n: usize) Error!void {
        if (n > s.matches) return error.TooManyMatches;
        s.matches -= @intCast(n);
    }

    fn findField(ctx: *const anyopaque, name: []const u8) ?u8 {
        const ix: *const Index = @ptrCast(@alignCast(ctx));
        return ix.fieldNamed(name);
    }

    /// The best `out.len` documents, best first, equal scores in order of number. Returns how
    /// many there are.
    pub fn top(s: *Search, out: []Hit) Error!usize {
        const root = s.root orelse return 0;
        if (out.len == 0) return 0;
        var n: usize = 0;
        var min: f64 = no_min;
        var t: u32 = 0;
        while (true) {
            const d = try root.advance(t, if (s.options.exhaustive) no_min else min);
            if (d == none) break;
            t = d + 1;
            const h: Hit = .{ .doc = d, .score = try root.score() };
            if (n < out.len) {
                out[n] = h;
                n += 1;
                siftUp(out[0..n]);
            } else if (h.score > min) {
                out[0] = h;
                siftDown(out);
            } else continue;
            if (n == out.len) min = out[0].score;
        }
        std.sort.pdq(Hit, out[0..n], {}, better);
        return n;
    }

    /// How many documents match.
    pub fn count(s: *Search) Error!u64 {
        const root = s.root orelse return 0;
        var n: u64 = 0;
        var t: u32 = 0;
        while (true) : (n += 1) {
            const d = try root.advance(t, no_min);
            if (d == none) return n;
            t = d + 1;
        }
    }

    fn build(s: *Search, n: query.Node) Error!?Scorer {
        const a = s.arena.allocator();
        switch (n) {
            .none => return null,
            .all => return try s.term(&.{ index.all_field, index.all_term[0] }, null, true),
            .text => |t| {
                if (t.field) |f| return s.leaf(f, t);
                var kids: std.ArrayList(Scorer) = .empty;
                for (0..s.ix.field_count) |f| if (try s.leaf(@intCast(f), t)) |k| try kids.append(a, k);
                return s.either(kids.items, &.{});
            },
            .group => |g| {
                var nots: std.ArrayList(Scorer) = .empty;
                for (g.not) |x| if (try s.build(x)) |k| try nots.append(a, k);
                var should: std.ArrayList(Scorer) = .empty;
                for (g.should) |x| if (try s.build(x)) |k| {
                    // One flat list of clauses gives the best bounds.
                    if (k == .either and k.either.nots.len == 0) {
                        try should.appendSlice(a, k.either.kids);
                    } else try should.append(a, k);
                };
                if (g.must.len == 0) return s.either(should.items, nots.items);
                const must = try a.alloc(Scorer, g.must.len);
                for (g.must, must) |x, *k| k.* = (try s.build(x)) orelse return null;
                // The rarest proposes.
                std.sort.insertion(Scorer, must, {}, struct {
                    fn less(_: void, x: Scorer, y: Scorer) bool {
                        return cost(x) < cost(y);
                    }
                }.less);
                const b = try a.create(Both);
                b.* = .{ .must = must, .should = should.items, .nots = nots.items };
                return .{ .both = b };
            },
        }
    }

    fn cost(x: Scorer) u64 {
        return switch (x) {
            .term => |t| t.df,
            .list => |l| l.hits.len,
            .either => |e| blk: {
                var sum: u64 = 0;
                for (e.kids) |k| sum += cost(k);
                break :blk sum;
            },
            .both => |b| cost(b.must[0]),
        };
    }

    fn either(s: *Search, kids: []Scorer, nots: []Scorer) Error!?Scorer {
        if (kids.len == 0) return null;
        if (kids.len == 1 and nots.len == 0) return kids[0];
        const a = s.arena.allocator();
        const e = try a.create(Either);
        const by_most = try a.alloc(u32, kids.len);
        for (by_most, 0..) |*o, i| o.* = @intCast(i);
        std.sort.insertion(u32, by_most, kids, struct {
            fn less(k: []Scorer, x: u32, y: u32) bool {
                return k[x].most() < k[y].most();
            }
        }.less);
        e.* = .{ .kids = kids, .nots = nots, .by_most = by_most, .order = try a.alloc(u32, kids.len), .sums = try a.alloc(f64, kids.len), .bounds = try a.alloc(f64, kids.len) };
        return .{ .either = e };
    }

    /// The statistics of a clause that is in `df` documents.
    fn weight(s: *const Search, field: u8, df: u64, boost: f64) Weight {
        const docs: f64 = @floatFromInt(s.stats.docs);
        const n: f64 = @floatFromInt(@min(df, s.stats.docs));
        const ratio = (docs - n + 0.5) / (n + 0.5);
        const idf = switch (s.options.idf) {
            .lucene => @log(1 + ratio),
            .fts5 => if (ratio > 1) @log(ratio) else 1e-6,
        };
        const w = if (s.options.weights.len > 0) s.options.weights[field] else 1;
        const k1 = s.options.k1;
        const average = @as(f64, @floatFromInt(@max(1, s.stats.tokens[field]))) / @max(1, docs);
        return .{ .scale = idf * w * boost * (k1 + 1), .base = k1 * (1 - s.options.b), .per_word = k1 * s.options.b / average, .grid = s.grid };
    }

    /// Without `lasting`, until `forget`.
    fn newTerm(s: *Search, lasting: bool) Error!*Term {
        const a = if (lasting) s.arena.allocator() else s.brief.allocator();
        const list = if (lasting) &s.terms else &s.brief_terms;
        const t = try a.create(Term);
        t.* = .{ .ix = s.ix, .txn = s.txn, .gpa = s.gpa, .cur = s.txn.cursorRaw() };
        try list.append(a, t);
        return t;
    }

    /// Null if no document has the term. Without a boost it scores 0. `lasting` as in `newTerm`.
    fn term(s: *Search, key: []const u8, boost: ?f64, lasting: bool) Error!?Scorer {
        var kb: index.KeyBuf = undefined;
        const record = (try s.txn.getRaw(s.ix.termKey(&kb, key))) orelse return null;
        const t = try s.newTerm(lasting);
        try t.open(key, record);
        if (boost) |b| t.w = s.weight(key[0], t.df, b);
        return .{ .term = t };
    }

    fn leaf(s: *Search, field: u8, x: query.Node.Text) Error!?Scorer {
        const a = s.arena.allocator();
        var key: [1 + analyzer.max_term]u8 = undefined;
        key[0] = field;
        if (x.terms.len == 1 and !x.prefix) {
            @memcpy(key[1..][0..x.terms[0].len], x.terms[0]);
            return s.term(key[0 .. 1 + x.terms[0].len], x.boost, true);
        }
        defer s.forget();
        var list: std.ArrayList(codec.Posting) = .empty;
        defer list.deinit(s.gpa);
        const found = if (x.terms.len == 1) try s.expand(&list, field, x.terms[0]) else try s.phrase(&list, field, x.terms, x.prefix);
        if (found.len == 0) return null;
        const w = s.weight(field, found.len, x.boost);
        const hits = try a.alloc(Hit, found.len);
        for (found, hits) |p, *h| h.* = .{ .doc = p.doc, .score = w.of(p.tf, p.len) };
        const l = try a.create(List);
        l.* = try .init(a, hits);
        return .{ .list = l };
    }

    /// Opens each term that begins with `prefix`, one after the other.
    const Expansion = struct {
        s: *Search,
        cur: zdb.Cursor,
        key: index.KeyBuf = undefined,
        key_len: usize,
        t: *Term,
        begun: bool = false,

        fn init(s: *Search, field: u8, prefix: []const u8) Error!Expansion {
            var k: [1 + analyzer.max_term]u8 = undefined;
            k[0] = field;
            @memcpy(k[1..][0..prefix.len], prefix);
            var e: Expansion = .{ .s = s, .cur = s.txn.cursorRaw(), .key_len = 0, .t = try s.newTerm(false) };
            e.key_len = s.ix.termKey(&e.key, k[0 .. 1 + prefix.len]).len;
            return e;
        }

        fn next(e: *Expansion) Error!?*Term {
            const kv = (if (!e.begun) try e.cur.seek(e.key[0..e.key_len]) else try e.cur.next()) orelse return null;
            if (!std.mem.startsWith(u8, kv.key, e.key[0..e.key_len])) return null;
            const name = kv.key[e.s.ix.prefixLen()..];
            if (name.len > 1 + analyzer.max_term) return error.Corrupt;
            e.begun = true;
            if (e.s.expansions == 0) return error.PrefixTooBroad;
            e.s.expansions -= 1;
            try e.t.open(name, kv.value);
            return e.t;
        }
    };

    /// All that begins with `prefix`, counted as one term.
    fn expand(s: *Search, all: *std.ArrayList(codec.Posting), field: u8, prefix: []const u8) Error![]const codec.Posting {
        var e: Expansion = try .init(s, field, prefix);
        defer e.cur.deinit();
        while (try e.next()) |t| {
            var d = try t.advance(0);
            while (d != none) : (d = try t.advance(d + 1)) {
                try t.unpackWeights();
                try s.spend(1);
                try all.append(s.gpa, .{ .doc = d, .tf = t.tfs[t.i], .len = t.lens[t.i] });
            }
        }
        std.sort.pdq(codec.Posting, all.items, {}, struct {
            fn less(_: void, x: codec.Posting, y: codec.Posting) bool {
                return x.doc < y.doc;
            }
        }.less);
        var n: usize = 0;
        for (all.items) |p| {
            if (n > 0 and all.items[n - 1].doc == p.doc) {
                all.items[n - 1].tf +|= p.tf;
            } else {
                all.items[n] = p;
                n += 1;
            }
        }
        return all.items[0..n];
    }

    /// Documents that hold the terms one behind the other, with how often. The last one may
    /// stand for all that begins with it.
    fn phrase(s: *Search, found: *std.ArrayList(codec.Posting), field: u8, terms: []const []const u8, prefix: bool) Error![]const codec.Posting {
        const a = s.brief.allocator();
        const whole = terms[0 .. terms.len - @intFromBool(prefix)];
        const cursors = try a.alloc(*Term, whole.len);
        for (whole, cursors) |x, *c| {
            var key: [1 + analyzer.max_term]u8 = undefined;
            key[0] = field;
            @memcpy(key[1..][0..x.len], x);
            c.* = ((try s.term(key[0 .. 1 + x.len], null, false)) orelse return &.{}).term;
        }
        // For a prefix: where the word behind the phrase would stand, for each find.
        var ends: std.ArrayList(u32) = .empty;
        defer ends.deinit(s.gpa);
        var starts: std.ArrayList(usize) = .empty;
        defer starts.deinit(s.gpa);
        var here: std.ArrayList(u32) = .empty;
        defer here.deinit(s.gpa);
        var more: std.ArrayList(u32) = .empty;
        defer more.deinit(s.gpa);

        const by_df = try a.dupe(*Term, cursors);
        std.sort.insertion(*Term, by_df, {}, struct {
            fn less(_: void, x: *Term, y: *Term) bool {
                return x.df < y.df;
            }
        }.less);
        var t: u32 = 0;
        next: while (true) {
            const d = try by_df[0].advance(t);
            if (d == none) break;
            for (by_df[1..]) |c| {
                const e = try c.advance(d);
                if (e > d) {
                    t = e;
                    if (e == none) break :next;
                    continue :next;
                }
            }
            t = d + 1;
            // `here`: where the word behind what has matched so far must stand.
            try cursors[0].readPositions(&here);
            for (here.items) |*p| p.* += 1;
            for (cursors[1..]) |c| {
                if (here.items.len == 0) break;
                try c.readPositions(&more);
                var n: usize = 0;
                var j: usize = 0;
                for (here.items) |p| {
                    while (j < more.items.len and more.items[j] < p) j += 1;
                    if (j == more.items.len) break;
                    if (more.items[j] != p) continue;
                    here.items[n] = p + 1;
                    n += 1;
                }
                here.shrinkRetainingCapacity(n);
            }
            if (here.items.len == 0) continue;
            try s.spend(if (prefix) 1 + here.items.len else 1);
            const c = cursors[0];
            try found.append(s.gpa, .{ .doc = d, .tf = if (prefix) 0 else @intCast(here.items.len), .len = c.lens[c.i] });
            if (prefix) {
                try starts.append(s.gpa, ends.items.len);
                try ends.appendSlice(s.gpa, here.items);
            }
        }
        if (!prefix or found.items.len == 0) return found.items;

        try starts.append(s.gpa, ends.items.len);
        var e: Expansion = try .init(s, field, terms[terms.len - 1]);
        defer e.cur.deinit();
        while (try e.next()) |c| {
            var i: usize = 0;
            while (i < found.items.len) {
                const f = &found.items[i];
                const d = try c.advance(f.doc);
                if (d == none) break;
                if (d > f.doc) {
                    i += 1;
                    while (i < found.items.len and found.items[i].doc < d) i += 1;
                    continue;
                }
                try c.readPositions(&more);
                var j: usize = 0;
                for (ends.items[starts.items[i]..starts.items[i + 1]]) |p| {
                    while (j < more.items.len and more.items[j] < p) j += 1;
                    if (j == more.items.len) break;
                    if (more.items[j] == p) f.tf += 1;
                }
                i += 1;
            }
        }
        var n: usize = 0;
        for (found.items) |p| if (p.tf > 0) {
            found.items[n] = p;
            n += 1;
        };
        return found.items[0..n];
    }
};

pub fn better(_: void, a: Hit, b: Hit) bool {
    return a.score > b.score or (a.score == b.score and a.doc < b.doc);
}

/// A heap with the worst hit on top.
fn siftUp(h: []Hit) void {
    var i = h.len - 1;
    while (i > 0) {
        const up = (i - 1) / 2;
        if (!better({}, h[up], h[i])) return;
        std.mem.swap(Hit, &h[up], &h[i]);
        i = up;
    }
}

fn siftDown(h: []Hit) void {
    var i: usize = 0;
    while (true) {
        var worst = i;
        for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |k| if (k < h.len and better({}, h[worst], h[k])) {
            worst = k;
        };
        if (worst == i) return;
        std.mem.swap(Hit, &h[worst], &h[i]);
        i = worst;
    }
}
