//! Between searches, on level 0: drops clauses that others contain, takes literals away
//! that another clause makes superfluous, and removes variables by putting all resolvents
//! in the place of their clauses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const Lit = types.Lit;
const Var = types.Var;
const Lists = @import("watches.zig").Lists;
const Solver = @import("Solver.zig");
const Ref = Solver.Ref;
const Error = Solver.Error;

const max_resolvent = 100;
const max_occurrences = 1000;
const max_grow = 16;

/// The clauses of removed variables: they give those variables their values in a model, and
/// come back when a new clause or an assumption has the variable.
pub const Extension = struct {
    records: std.ArrayList(Record) = .empty,
    /// Of each clause the length, the number in two words, the literals.
    words: std.ArrayList(u32) = .empty,
    /// By variable, its latest record.
    of: std.ArrayList(u32) = .empty,

    const Record = struct { v: Var, start: usize, end: usize, live: bool };

    pub fn deinit(e: *Extension, gpa: Allocator) void {
        e.records.deinit(gpa);
        e.words.deinit(gpa);
        e.of.deinit(gpa);
        e.* = undefined;
    }

    fn save(e: *Extension, gpa: Allocator, id: u64, c: []const Lit) Allocator.Error!void {
        try e.words.ensureUnusedCapacity(gpa, 3 + c.len);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above
        e.words.appendSliceAssumeCapacity(&.{ @intCast(c.len), @truncate(id), @intCast(id >> 32) });
        // zig-lens-ignore: ASSUME-CAPACITY reserved above
        e.words.appendSliceAssumeCapacity(@ptrCast(c));
    }

    pub const Saved = struct { id: u64, lits: []const Lit };

    /// Takes `v` out of the search. `pair` are clauses that only the proof has, and that say
    /// all there is to say about it.
    pub fn record(e: *Extension, s: *Solver, v: Var, pair: []const Saved) Error!void {
        const start = e.words.items.len;
        for (pair) |c| {
            try e.save(s.gpaOf(), c.id, c.lits);
            // While it can come back, the proof has to keep them.
            if (s.options.single_shot) if (s.options.proof) |p| try p.delete(c.id, c.lits);
        }
        try e.close(s, v, start);
    }

    fn close(e: *Extension, s: *Solver, v: Var, start: usize) Error!void {
        const gpa = s.gpaOf();
        if (e.of.items.len < s.varCount()) try e.of.appendNTimes(gpa, 0, s.varCount() - e.of.items.len);
        e.of.items[v] = @intCast(e.records.items.len);
        try e.records.append(gpa, .{ .v = v, .start = start, .end = e.words.items.len, .live = true });
        s.states.items[v] = .eliminated;
        s.queue.remove(v);
        s.n_eliminated += 1;
    }

    const Clauses = struct {
        words: []const u32,

        fn next(it: *Clauses) ?Saved {
            if (it.words.len == 0) return null;
            const n = it.words[0];
            const id = @as(u64, it.words[2]) << 32 | it.words[1];
            const c: []const Lit = @ptrCast(it.words[3..][0..n]);
            it.words = it.words[3 + n ..];
            return .{ .id = id, .lits = c };
        }
    };

    fn clauses(e: *const Extension, r: Record) Clauses {
        return .{ .words = e.words.items[r.start..r.end] };
    }

    /// Values for the removed variables, the last removed first: the others in its clauses
    /// were still there when it went.
    pub fn complete(e: *const Extension, model: []bool) void {
        var i = e.records.items.len;
        while (i > 0) {
            i -= 1;
            const r = e.records.items[i];
            if (!r.live) continue;
            var it = e.clauses(r);
            // False, unless a clause needs it true. No clause can need it false then: the
            // resolvent of the two is satisfied.
            model[r.v] = while (it.next()) |c| {
                var other_true = false;
                var positive = false;
                for (c.lits) |l| {
                    if (l.v == r.v) positive = !l.negative //
                    else other_true = other_true or model[l.v] != l.negative;
                }
                if (positive and !other_true) break true;
            } else false;
        }
    }
};

/// Brings a removed variable back, and those that are missing in its clauses.
pub fn restore(s: *Solver, first: Var) Error!void {
    const gpa = s.gpaOf();
    var back: std.ArrayList(Var) = .empty;
    defer back.deinit(gpa);
    try back.append(gpa, first);
    s.states.items[first] = .active;
    var i: usize = 0;
    while (i < back.items.len) : (i += 1) {
        const v = back.items[i];
        s.frozen.items[v] = true;
        s.queue.append(v);
        s.scores.insert(v);
        s.n_eliminated -= 1;
        s.stats.restored += 1;
        const r = &s.extension.records.items[s.extension.of.items[v]];
        r.live = false;
        var it = s.extension.clauses(r.*);
        while (it.next()) |c| for (c.lits) |l| if (s.states.items[l.v] == .eliminated) {
            s.states.items[l.v] = .active;
            try back.append(gpa, l.v);
        };
    }
    for (back.items) |v| {
        var it = s.extension.clauses(s.extension.records.items[s.extension.of.items[v]]);
        while (it.next()) |c| {
            s.scratch.clearRetainingCapacity();
            try s.scratch.appendSlice(gpa, c.lits);
            try s.install(c.id, false);
        }
    }
}

const Entry = struct { ref: Ref, signature: u64, queued: bool };

const Pass = struct {
    s: *Solver,
    gpa: Allocator,
    until: u64,
    entries: std.ArrayList(Entry) = .empty,
    occurs: Lists(u32) = .{},
    /// By literal.
    marks: std.ArrayList(bool) = .empty,
    queue: std.ArrayList(u32) = .empty,
    /// Entries of the queue that are done.
    head: usize = 0,
    found: std.ArrayList(u32) = .empty,
    pos: std.ArrayList(u32) = .empty,
    neg: std.ArrayList(u32) = .empty,
    resolvent: std.ArrayList(Lit) = .empty,
    /// Units on the trail whose clauses have been dealt with.
    settled: usize,

    fn deinit(p: *Pass) void {
        inline for (.{ "entries", "occurs", "marks", "queue", "found", "pos", "neg", "resolvent" }) |f| @field(p, f).deinit(p.gpa);
    }

    fn over(p: *const Pass) bool {
        return p.s.stats.steps >= p.until;
    }

    fn work(p: *Pass, n: usize) void {
        p.s.stats.steps += 1 + n / 16;
    }

    fn clause(p: *const Pass, e: u32) []Lit {
        return p.s.lits(p.entries.items[e].ref);
    }

    fn gone(p: *const Pass, e: u32) bool {
        return p.s.flags(p.entries.items[e].ref).garbage;
    }

    fn enter(p: *Pass, ref: Ref) Error!void {
        const e: u32 = @intCast(p.entries.items.len);
        try p.entries.append(p.gpa, .{ .ref = ref, .signature = signatureOf(p.s.lits(ref)), .queued = false });
        for (p.s.lits(ref)) |l| try p.occurs.push(p.gpa, l, e);
        try p.enqueue(e);
    }

    fn enqueue(p: *Pass, e: u32) Error!void {
        if (p.entries.items[e].queued) return;
        p.entries.items[e].queued = true;
        try p.queue.append(p.gpa, e);
    }

    /// A unit clause with this number is known.
    fn unit(p: *Pass, l: Lit, id: u64) Error!void {
        try learnUnit(p.s, l, id);
    }

    /// Takes the literals out of `e` that are false for good, and `extra`, which the clause
    /// numbered `because` makes superfluous.
    fn shorten(p: *Pass, e: u32, extra: ?Lit, because: u64) Error!void {
        const s = p.s;
        const ref = p.entries.items[e].ref;
        for (s.lits(ref)) |l| {
            if (s.valueOf(l) < 0 or (extra != null and extra.? == l)) p.leave(l, e);
            s.touched.items[l.v] = true;
        }
        const left = try cut(s, ref, extra, because);
        p.entries.items[e].signature = signatureOf(s.lits(ref));
        switch (left) {
            0 => {},
            1 => {
                const l = s.lits(ref)[0];
                try p.unit(l, s.idOf(ref));
                // The unit clause is needed for good: gone here, but not in the proof.
                try s.discard(ref, false);
            },
            else => try p.enqueue(e),
        }
    }

    fn leave(p: *Pass, l: Lit, e: u32) void {
        const list = p.occurs.of(l);
        p.work(list.len / 4);
        for (list, 0..) |x, i| if (x == e) return p.occurs.take(l, i);
    }

    /// Deals with the clauses of every unit that was found.
    fn spread(p: *Pass) Error!bool {
        const s = p.s;
        while (!s.contradiction and p.settled < s.trail.items.len) {
            const l = s.trail.items[p.settled];
            p.settled += 1;
            for (p.occurs.of(l)) |e| if (!p.gone(e)) try s.discard(p.entries.items[e].ref, true);
            // `shorten` changes the list.
            try p.live(l.not(), &p.found);
            for (p.found.items) |e| {
                if (!p.gone(e) and !s.contradiction and !satisfied(s, p.entries.items[e].ref)) try p.shorten(e, null, 0);
            }
        }
        return !s.contradiction;
    }

    fn live(p: *Pass, l: Lit, out: *std.ArrayList(u32)) Error!void {
        out.clearRetainingCapacity();
        const list = p.occurs.of(l);
        p.work(list.len);
        var n: usize = 0;
        for (list) |e| if (!p.gone(e)) {
            list[n] = e;
            n += 1;
            try out.append(p.gpa, e);
        };
        p.occurs.shrink(l, n);
    }

    fn subsumeAll(p: *Pass) Error!bool {
        defer if (p.head == p.queue.items.len) {
            p.queue.clearRetainingCapacity();
            p.head = 0;
        };
        while (p.head < p.queue.items.len and !p.over()) {
            const e = p.queue.items[p.head];
            p.head += 1;
            p.entries.items[e].queued = false;
            if (p.gone(e)) continue;
            try p.subsume(e);
            if (!try p.spread()) return false;
        }
        return true;
    }

    /// Looks for clauses that contain `e`, or do but for one literal that is turned round.
    fn subsume(p: *Pass, e: u32) Error!void {
        const s = p.s;
        const c = p.clause(e);
        const id = s.idOf(p.entries.items[e].ref);
        const signature = p.entries.items[e].signature;
        var rarest = c[0];
        var fewest: usize = std.math.maxInt(usize);
        for (c) |l| {
            const n = p.occurs.of(l).len + p.occurs.of(l.not()).len;
            if (n < fewest) {
                fewest = n;
                rarest = l;
            }
        }
        if (fewest > max_occurrences) return;
        p.found.clearRetainingCapacity();
        for ([_]Lit{ rarest, rarest.not() }) |l| for (p.occurs.of(l)) |d| {
            const x = p.entries.items[d];
            if (d == e or signature & ~x.signature != 0 or p.gone(d) or s.lits(x.ref).len < c.len) continue;
            try p.found.append(p.gpa, d);
        };
        p.work(fewest);
        for (c) |l| p.marks.items[l.index()] = true;
        defer for (c) |l| {
            p.marks.items[l.index()] = false;
        };
        for (p.found.items) |d| {
            var same: usize = 0;
            var turned: ?Lit = null;
            const long = p.clause(d);
            p.work(long.len);
            for (long) |l| {
                if (p.marks.items[l.index()]) same += 1 //
                else if (p.marks.items[l.not().index()]) {
                    if (turned != null) break;
                    turned = l;
                }
            }
            if (same == c.len) {
                try s.discard(p.entries.items[d].ref, true);
                s.stats.subsumed += 1;
            } else if (turned != null and same + 1 == c.len) {
                s.stats.strengthened += 1;
                try p.shorten(d, turned, id);
                // A new unit can concern all the others.
                if (s.trail.items.len != p.settled or s.contradiction) return p.enqueue(e);
            }
        }
    }

    const Candidate = struct { v: Var, cost: u64 };

    fn eliminateAll(p: *Pass) Error!bool {
        const s = p.s;
        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(p.gpa);
        for (0..s.varCount()) |i| {
            const v: Var = @intCast(i);
            if (!s.touched.items[v] or s.frozen.items[v] or s.states.items[v] != .active or s.valueOf(.pos(v)) != 0) continue;
            const a: u64 = p.occurs.of(.pos(v)).len;
            const b: u64 = p.occurs.of(.neg(v)).len;
            try candidates.append(p.gpa, .{ .v = v, .cost = a * b });
        }
        std.sort.pdq(Candidate, candidates.items, {}, struct {
            fn lt(_: void, a: Candidate, b: Candidate) bool {
                return if (a.cost != b.cost) a.cost < b.cost else a.v < b.v;
            }
        }.lt);
        for (candidates.items) |x| {
            if (p.over()) break;
            s.touched.items[x.v] = false;
            if (s.valueOf(.pos(x.v)) != 0) continue;
            try p.eliminate(x.v);
            if (!try p.spread()) return false;
        }
        return true;
    }

    fn eliminate(p: *Pass, v: Var) Error!void {
        const s = p.s;
        try p.live(.pos(v), &p.pos);
        try p.live(.neg(v), &p.neg);
        const before = p.pos.items.len + p.neg.items.len;
        if (@min(p.pos.items.len, p.neg.items.len) > max_occurrences / 10 or before > max_occurrences) return;
        if (!p.worthwhile(v, before + s.grow)) return;
        for (p.pos.items) |a| for (p.neg.items) |b| {
            if (s.contradiction) return;
            try p.resolve(v, a, b);
        };
        if (s.contradiction) return;

        const x = &s.extension;
        const start = x.words.items.len;
        for ([_][]const u32{ p.pos.items, p.neg.items }, 0..) |side, i| for (side) |e| {
            const ref = p.entries.items[e].ref;
            if (i == 0 or !s.options.single_shot) try x.save(p.gpa, s.idOf(ref), s.lits(ref));
            // While it can come back, the proof has to keep it.
            try s.discard(ref, s.options.single_shot);
        };
        try x.close(s, v, start);
        s.stats.eliminated += 1;
    }

    fn worthwhile(p: *Pass, v: Var, most: usize) bool {
        var n: usize = 0;
        for (p.pos.items) |a| {
            const c = p.clause(a);
            for (c) |l| p.marks.items[l.index()] = true;
            defer for (c) |l| {
                p.marks.items[l.index()] = false;
            };
            for (p.neg.items) |b| {
                const d = p.clause(b);
                p.work(d.len);
                var size = c.len - 1;
                for (d) |l| {
                    if (l.v == v) continue;
                    if (p.marks.items[l.not().index()]) break;
                    if (!p.marks.items[l.index()]) size += 1;
                } else {
                    n += 1;
                    if (n > most or size > max_resolvent) return false;
                }
            }
            if (p.over()) return false;
        }
        return true;
    }

    fn resolve(p: *Pass, v: Var, a: u32, b: u32) Error!void {
        const s = p.s;
        const c = p.clause(a);
        for (c) |l| p.marks.items[l.index()] = true;
        defer for (p.clause(a)) |l| {
            p.marks.items[l.index()] = false;
        };
        p.resolvent.clearRetainingCapacity();
        for (c) |l| if (l.v != v) try p.resolvent.append(p.gpa, l);
        for (p.clause(b)) |l| {
            if (l.v == v) continue;
            if (p.marks.items[l.not().index()]) return;
            if (!p.marks.items[l.index()]) try p.resolvent.append(p.gpa, l);
        }
        s.hints.clearRetainingCapacity();
        try s.hint(s.idOf(p.entries.items[a].ref));
        try s.hint(s.idOf(p.entries.items[b].ref));
        const id = try s.lemma(p.resolvent.items);
        switch (p.resolvent.items.len) {
            0 => {
                s.empty_id = id;
                s.contradiction = true;
            },
            1 => try p.unit(p.resolvent.items[0], id),
            else => try p.enter(try s.store(id, p.resolvent.items, .{})),
        }
    }
};

/// A unit clause with this number is known.
pub fn learnUnit(s: *Solver, l: Lit, id: u64) Error!void {
    const v = s.valueOf(l);
    if (v > 0) return;
    if (v == 0) return s.setUnit(l, id);
    s.hints.clearRetainingCapacity();
    try s.hint(s.units.items[l.v]);
    try s.hint(id);
    s.empty_id = try s.lemma(&.{});
    s.contradiction = true;
}

fn signatureOf(c: []const Lit) u64 {
    var x: u64 = 0;
    for (c) |l| x |= @as(u64, 1) << @truncate((@as(u32, l.v) *% 0x9E3779B1) >> 26);
    return x;
}

fn satisfied(s: *const Solver, ref: Ref) bool {
    for (s.lits(ref)) |l| if (s.valueOf(l) > 0) return true;
    return false;
}

/// Shortens a clause in its place and gives it a new number. One of a single literal is
/// left for the caller to deal with.
fn cut(s: *Solver, ref: Ref, extra: ?Lit, because: u64) Error!usize {
    const c = s.lits(ref);
    s.learnt.clearRetainingCapacity();
    s.hints.clearRetainingCapacity();
    for (c) |l| {
        if (s.valueOf(l) < 0) {
            try s.hint(s.units.items[l.v]);
        } else if (extra == null or extra.? != l) try s.learnt.append(s.gpaOf(), l);
    }
    if (extra != null and s.valueOf(extra.?) == 0) try s.hint(because);
    try s.hint(s.idOf(ref));
    const n = s.learnt.items.len;
    const id = try s.lemma(s.learnt.items);
    if (s.options.proof) |p| try p.delete(s.idOf(ref), c);
    @memcpy(c[0..n], s.learnt.items);
    s.arena.items[ref] = @intCast(n);
    s.setId(ref, id);
    s.wasted += c.len - n;
    if (n == 0) {
        s.empty_id = id;
        s.contradiction = true;
    }
    return n;
}

/// One round of all of the above, up to so many steps. False when it shows a contradiction.
/// Everything has been propagated on level 0 before.
pub fn run(s: *Solver, steps: u64) Error!bool {
    std.debug.assert(s.level() == 0);
    s.stats.simplifications += 1;
    if (!try @import("equivalence.zig").run(s)) return false;
    const gpa = s.gpaOf();
    var p: Pass = .{
        .s = s,
        .gpa = gpa,
        .until = @min(s.stats.steps +| steps, s.limits.steps),
        .settled = s.trail.items.len,
    };
    {
        defer p.deinit();
        try p.marks.appendNTimes(gpa, false, 2 * s.varCount());
        try p.occurs.heads.appendNTimes(gpa, .{}, 2 * s.varCount());
        // Without what is known for good. Nothing is watched from here to `collect`.
        s.counts.clearRetainingCapacity();
        try s.counts.appendNTimes(gpa, 0, 2 * s.varCount());
        for (s.clauses.items) |ref| {
            if (satisfied(s, ref)) {
                try s.discard(ref, true);
                continue;
            }
            // Two literals are open, or it would have been a reason.
            for (s.lits(ref)) |l| if (s.valueOf(l) < 0) {
                _ = try cut(s, ref, null, 0);
                break;
            };
            if (!s.flags(ref).redundant) for (s.lits(ref)) |l| {
                s.counts.items[l.index()] += 1;
            };
        }
        s.stats.steps += s.arena.items.len / 8;
        try p.occurs.reset(gpa, s.counts.items);
        try p.entries.ensureTotalCapacity(gpa, s.n_irredundant);
        const given = s.clauses.items.len;
        for (0..given) |i| {
            const ref = s.clauses.items[i];
            const f = s.flags(ref);
            if (!f.garbage and !f.redundant) try p.enter(ref);
        }
        var round: usize = 0;
        const done = while (round < 5) : (round += 1) {
            if (!try p.subsumeAll()) return false;
            const n = s.n_eliminated;
            if (!try p.eliminateAll()) return false;
            if (p.over()) break false;
            if (s.n_eliminated == n and p.queue.items.len == 0) break true;
        } else false;
        if (done and s.grow < max_grow) {
            s.grow = if (s.grow == 0) 8 else s.grow * 2;
            @memset(s.touched.items, true);
        }
    }
    for (s.clauses.items) |ref| {
        const f = s.flags(ref);
        if (f.garbage or !f.redundant) continue;
        for (s.lits(ref)) |l| if (s.states.items[l.v] == .eliminated) {
            try s.discard(ref, true);
            break;
        };
    }
    try s.collect();
    // Learnt clauses have not seen the new units.
    s.next_propagate = 0;
    return s.settle();
}
