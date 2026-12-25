//! Between searches, on level 0: literals that imply each other through binary clauses are
//! the same, so one of them takes the place of all.

const std = @import("std");
const types = @import("types.zig");
const Lit = types.Lit;
const Var = types.Var;
const Solver = @import("Solver.zig");
const simplify = @import("simplify.zig");
const Error = Solver.Error;

const Frame = struct { l: Lit, next: u32 };

const Pass = struct {
    s: *Solver,
    gpa: std.mem.Allocator,
    /// Tarjan's algorithm: when a literal was met, and the earliest one it leads back to.
    met: []u32,
    low: []u32,
    clock: u32 = 0,
    calls: std.ArrayList(Frame) = .empty,
    open: std.ArrayList(Lit) = .empty,
    /// By literal: what it is replaced by, and the number of the clause "it implies that".
    to: []Lit,
    because: []u64,
    members: std.ArrayList(Lit) = .empty,
    found: std.ArrayList(Lit) = .empty,
    replaced: std.ArrayList(Var) = .empty,

    const closed = std.math.maxInt(u32);

    /// Finds the components that `root` leads to.
    fn visit(p: *Pass, root: Lit) Error!void {
        const s = p.s;
        try p.push(root);
        while (p.calls.items.len != 0) {
            const f = &p.calls.items[p.calls.items.len - 1];
            const l = f.l;
            // The clause "not l, or b" is watched by "not l": l implies b.
            const list = s.watch.of(l.not());
            if (f.next < list.len) {
                const w = list[f.next];
                f.next += 1;
                if (!w.binary) continue;
                const b = w.blocker();
                if (s.valueOf(b) != 0) continue;
                if (p.met[b.index()] == 0) try p.push(b) //
                else if (p.met[b.index()] != closed) p.low[l.index()] = @min(p.low[l.index()], p.met[b.index()]);
                continue;
            }
            _ = p.calls.pop();
            if (p.calls.items.len != 0) {
                const above = p.calls.items[p.calls.items.len - 1].l.index();
                p.low[above] = @min(p.low[above], p.low[l.index()]);
            }
            if (p.low[l.index()] != p.met[l.index()]) continue;
            var n = p.open.items.len;
            while (true) {
                n -= 1;
                if (p.open.items[n] == l) break;
            }
            if (p.open.items.len - n > 1) {
                p.members.clearRetainingCapacity();
                try p.members.appendSlice(p.gpa, p.open.items[n..]);
            }
            const several = p.open.items.len - n > 1;
            for (p.open.items[n..]) |x| p.met[x.index()] = closed;
            p.open.shrinkRetainingCapacity(n);
            if (several) try p.component();
            if (s.contradiction) return;
        }
    }

    fn push(p: *Pass, l: Lit) Error!void {
        p.clock += 1;
        p.met[l.index()] = p.clock;
        p.low[l.index()] = p.clock;
        try p.calls.append(p.gpa, .{ .l = l, .next = 0 });
        try p.open.append(p.gpa, l);
    }

    /// All of `members` imply each other. Their opposites make a component of their own,
    /// which is dealt with here too.
    fn component(p: *Pass) Error!void {
        const s = p.s;
        // Every one of them was given a place already with the opposites?
        if (p.to[p.members.items[0].index()] != p.members.items[0]) return;
        var r = p.members.items[0];
        for (p.members.items) |l| {
            if (p.to[l.index()] != l or p.because[l.index()] != 0) return;
            const a = s.frozen.items[l.v];
            const b = s.frozen.items[r.v];
            if (if (a != b) a else l.v < r.v) r = l;
        }
        for (p.members.items) |l| p.low[l.index()] = member;
        defer for (p.members.items) |l| {
            p.low[l.index()] = 0;
        };
        // Breadth first from r, so that each one's clause follows from its parent's and one
        // binary clause: first along the implications, then against them.
        for ([_]bool{ true, false }) |along| {
            p.found.clearRetainingCapacity();
            try p.found.append(p.gpa, r);
            const from: u32 = if (along) member else reached;
            p.low[r.index()] = from + 1;
            var at: usize = 0;
            while (at < p.found.items.len) : (at += 1) {
                const x = p.found.items[at];
                for (s.watch.of(if (along) x.not() else x)) |w| {
                    if (!w.binary) continue;
                    const y = if (along) w.blocker() else w.blocker().not();
                    if (p.low[y.index()] != from) continue;
                    p.low[y.index()] = from + 1;
                    try p.found.append(p.gpa, y);
                    // Along: "not r, or y", which is what "not y" needs to become "not r".
                    // Against: "not y, or r".
                    const c: [2]Lit = if (along) .{ r.not(), y } else .{ y.not(), r };
                    const before = p.because[(if (along) x.not() else x).index()];
                    s.hints.clearRetainingCapacity();
                    if (along and x != r) try s.hint(before);
                    try s.hint(s.idOf(w.ref));
                    if (!along and x != r) try s.hint(before);
                    if (y == r.not()) {
                        // r implies its opposite.
                        const id = try s.lemma(&.{r.not()});
                        return simplify.learnUnit(s, r.not(), id);
                    }
                    p.because[(if (along) y.not() else y).index()] = try s.lemma(&c);
                }
            }
        }
        for (p.members.items) |l| {
            if (l == r) continue;
            if (s.frozen.items[l.v]) {
                // Two that must both stay. The two clauses are true and not needed.
                try p.forget(l, r);
                continue;
            }
            p.to[l.index()] = r;
            p.to[l.not().index()] = r.not();
            try p.replaced.append(p.gpa, l.v);
        }
    }

    const member = closed - 2;
    const reached = closed - 1;

    fn forget(p: *Pass, l: Lit, r: Lit) Error!void {
        const s = p.s;
        if (s.options.proof) |x| {
            try x.delete(p.because[l.index()], &.{ l.not(), r });
            try x.delete(p.because[l.not().index()], &.{ l, r.not() });
        }
    }

    /// One clause with every literal replaced.
    fn rewrite(p: *Pass, ref: Solver.Ref) Error!void {
        const s = p.s;
        const c = s.lits(ref);
        var changed = false;
        for (c) |l| {
            if (s.valueOf(l) > 0) return s.discard(ref, true);
            changed = changed or p.to[l.index()] != l;
        }
        if (!changed) return;
        s.scratch.clearRetainingCapacity();
        s.hints.clearRetainingCapacity();
        for (c) |l| {
            try s.scratch.append(s.gpaOf(), p.to[l.index()]);
            if (p.to[l.index()] != l) try s.hint(p.because[l.index()]);
        }
        try s.hint(s.idOf(ref));
        const new = s.scratch.items;
        std.mem.sort(Lit, new, {}, Lit.lessThan);
        var n: usize = 0;
        for (new, 0..) |l, i| {
            if (i != 0 and new[n - 1] == l) continue;
            if (i != 0 and new[n - 1] == l.not()) return s.discard(ref, true);
            new[n] = l;
            n += 1;
        }
        const id = try s.lemma(new[0..n]);
        if (n == 1) {
            try simplify.learnUnit(s, new[0], id);
            return s.discard(ref, true);
        }
        if (s.options.proof) |x| try x.delete(s.idOf(ref), c);
        @memcpy(c[0..n], new[0..n]);
        s.arena.items[ref] = @intCast(n);
        s.setId(ref, id);
        s.wasted += c.len - n;
        if (!s.flags(ref).redundant) for (new[0..n]) |l| {
            s.touched.items[l.v] = true;
        };
    }
};

/// False when it shows a contradiction. Everything is propagated and watched before and
/// after.
pub fn run(s: *Solver) Error!bool {
    const gpa = s.gpaOf();
    const n = 2 * s.varCount();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var p: Pass = .{
        .s = s,
        .gpa = arena,
        .met = try arena.alloc(u32, n),
        .low = try arena.alloc(u32, n),
        .to = try arena.alloc(Lit, n),
        .because = try arena.alloc(u64, n),
    };
    @memset(p.met, 0);
    @memset(p.low, 0);
    @memset(p.because, 0);
    for (p.to, 0..) |*l, i| l.* = @bitCast(@as(u32, @intCast(i)));
    for (0..n) |i| {
        const l: Lit = @bitCast(@as(u32, @intCast(i)));
        if (p.met[i] != 0 or s.valueOf(l) != 0 or s.states.items[l.v] != .active) continue;
        try p.visit(l);
        if (s.contradiction) return false;
        // A literal that fails is found again without this; the rest can wait for it.
        if (s.next_propagate != s.trail.items.len) break;
    }
    s.stats.steps += n / 8 + s.arena.items.len / 16;
    if (p.replaced.items.len == 0) return s.settle();

    for (s.clauses.items) |ref| {
        if (!s.flags(ref).garbage) try p.rewrite(ref);
        if (s.contradiction) return false;
    }
    for (p.replaced.items) |v| {
        const l: Lit = .pos(v);
        const r = p.to[l.index()];
        try s.extension.record(s, v, &.{
            .{ .id = p.because[l.not().index()], .lits = &.{ l, r.not() } },
            .{ .id = p.because[l.index()], .lits = &.{ l.not(), r } },
        });
        s.stats.substituted += 1;
    }
    try s.collect();
    s.next_propagate = 0;
    return s.settle();
}

test "a ring of literals becomes one, and its memory is the solver's" {
    const gpa = std.testing.allocator;
    var checker: @import("Checker.zig") = .init(gpa);
    defer checker.deinit();
    var s: Solver = .init(gpa, .{ .proof = checker.sink() });
    defer s.deinit();
    s.simplify_at = std.math.maxInt(u64);
    s.probe_at = std.math.maxInt(u64);
    // 0 implies not 1, that implies 2, and so on round to 0.
    const ring = 40;
    var all: [ring]Lit = undefined;
    for (&all, 0..) |*l, i| l.* = .{ .v = @intCast(i), .negative = i % 2 != 0 };
    for (all, 0..) |l, i| try s.addClause(&.{ l.not(), all[(i + 1) % ring] });
    var long = all;
    long[0] = .pos(ring);
    long[1] = .pos(ring + 1);
    try s.addClause(&long);
    try std.testing.expectEqual(.sat, try s.solve(&.{}, .{}));
    s.scratch.clearAndFree(gpa);
    try std.testing.expect(try run(&s));
    try std.testing.expectEqual(ring - 1, s.stats.substituted);
    // It is used again, and what was replaced comes back.
    try s.addClause(&long);
    try std.testing.expectEqual(.sat, try s.solve(&.{ no(ring), no(ring + 1) }, .{}));
    for (all) |l| try std.testing.expect(s.value(l));
    try std.testing.expectEqual(.unsat, try s.solve(&.{ no(ring), no(ring + 1), all[7].not() }, .{}));
    try std.testing.expect(checker.refutes(s.coreId(), s.core()));
}

fn no(v: Var) Lit {
    return Lit.pos(v).not();
}
