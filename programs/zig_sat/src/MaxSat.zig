//! The cheapest way to break some clauses: hard ones must hold, each soft one costs its
//! weight when it does not. Guided by cores (Andres et al., "Unsatisfiability-based
//! optimization in clasp", ICLP 2012; Ignatiev et al., "RC2", JSAT 2019): each core proves
//! that at least its smallest weight has to be paid, and is then softened by a counter.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Lit = @import("types.zig").Lit;
const Solver = @import("Solver.zig");
const Totalizer = @import("cardinality.zig").Totalizer;
const cores = @import("cores.zig");
const MaxSat = @This();

gpa: Allocator,
solver: Solver,
/// Soft clauses as given: length, weight in two words, literals.
soft: std.ArrayList(u32) = .empty,
total: u64 = 0,
/// By literal: what has to be paid when it is false.
weights: std.ArrayList(u64) = .empty,
/// Literals that have had a weight.
known: std.ArrayList(Lit) = .empty,
counters: std.ArrayList(Totalizer) = .empty,
/// Of which counter and bound a literal is the opposite.
bounds: std.AutoHashMapUnmanaged(u32, struct { counter: usize, k: usize }) = .empty,
/// Nobody can pay less.
lower: u64 = 0,
/// What the best model found so far pays, and that model.
upper: ?u64 = null,
model: std.ArrayList(bool) = .empty,
core_count: u64 = 0,

pub const Error = Solver.Error || error{WeightTooLarge};

pub const Result = union(enum) {
    /// `value` tells a model that costs this, and none costs less.
    optimum: u64,
    /// The hard clauses have no model.
    unsat,
    /// Between `lower` and `upper`; `value` tells a model that costs `upper`, if not null.
    unknown: Solver.Unknown,
};

pub fn init(gpa: Allocator, options: Solver.Options) MaxSat {
    var o = options;
    o.single_shot = false;
    return .{ .gpa = gpa, .solver = .init(gpa, o) };
}

pub fn deinit(m: *MaxSat) void {
    for (m.counters.items) |*t| t.deinit(m.gpa);
    inline for (.{ "soft", "weights", "known", "counters", "bounds", "model" }) |f| @field(m, f).deinit(m.gpa);
    m.solver.deinit();
    m.* = undefined;
}

pub fn addHard(m: *MaxSat, lits: []const Lit) Error!void {
    m.upper = null;
    try m.solver.addClause(lits);
}

/// All variables of the caller must exist before (`solver.reserveVars`), since a soft clause
/// makes one of its own.
pub fn addSoft(m: *MaxSat, lits: []const Lit, weight: u64) Error!void {
    if (weight == 0) return;
    const total = std.math.add(u64, m.total, weight) catch return error.WeightTooLarge;
    var top: usize = 0;
    for (lits) |l| top = @max(top, @as(usize, l.v) + 1);
    try m.solver.reserveVars(top);
    try m.soft.ensureUnusedCapacity(m.gpa, 3 + lits.len);
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    m.soft.appendSliceAssumeCapacity(&.{ @intCast(lits.len), @truncate(weight), @intCast(weight >> 32) });
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    m.soft.appendSliceAssumeCapacity(@ptrCast(lits));
    m.total = total;
    m.upper = null;
    const holds: Lit = if (lits.len == 1) lits[0] else l: {
        const l: Lit = .pos(try m.solver.newVar());
        const c = try m.gpa.alloc(Lit, lits.len + 1);
        defer m.gpa.free(c);
        @memcpy(c[0..lits.len], lits);
        c[lits.len] = l.not();
        try m.solver.addClause(c);
        break :l l;
    };
    try m.pay(holds, weight);
}

fn pay(m: *MaxSat, l: Lit, weight: u64) Allocator.Error!void {
    if (l.index() >= m.weights.items.len)
        try m.weights.appendNTimes(m.gpa, 0, l.index() + 1 - m.weights.items.len);
    if (m.weights.items[l.index()] == 0) try m.known.append(m.gpa, l);
    m.weights.items[l.index()] += weight;
}

/// May be called again after a limit was reached, and goes on from there; also after more
/// clauses were added.
pub fn solve(m: *MaxSat, limits: Solver.Limits) Error!Result {
    const s = &m.solver;
    const until: Solver.Limits = .{
        .conflicts = s.stats.conflicts +| limits.conflicts,
        .steps = s.stats.steps +| limits.steps,
    };
    var assumed: std.ArrayList(Lit) = .empty;
    defer assumed.deinit(m.gpa);
    var core: std.ArrayList(Lit) = .empty;
    defer core.deinit(m.gpa);
    // Expensive ones first: their cores raise the bound most.
    var least: u64 = std.math.maxInt(u64);
    while (true) {
        least = m.nextStratum(least);
        while (true) {
            try m.collect(&assumed, least);
            switch (try s.solve(assumed.items, cores.left(s, until))) {
                .unknown => |why| return .{ .unknown = why },
                .sat => {
                    try m.remember();
                    break;
                },
                .unsat => {
                    if (s.core().len == 0) return .unsat;
                    core.clearRetainingCapacity();
                    try core.appendSlice(m.gpa, s.core());
                    if (try cores.shrink(m.gpa, s, &core, until)) |why| return .{ .unknown = why };
                    try m.soften(core.items);
                },
            }
        }
        if (m.upper.? == m.lower) return .{ .optimum = m.lower };
        // With every weight assumed the model pays the bound and nothing else.
        std.debug.assert(least > 1);
    }
}

/// Heaviest first, then by number. Drops those that are paid for.
fn collect(m: *MaxSat, out: *std.ArrayList(Lit), least: u64) Allocator.Error!void {
    var n: usize = 0;
    for (m.known.items) |l| if (m.weights.items[l.index()] != 0) {
        m.known.items[n] = l;
        n += 1;
    };
    m.known.shrinkRetainingCapacity(n);
    std.sort.pdq(Lit, m.known.items, m.weights.items, struct {
        fn lt(w: []const u64, a: Lit, b: Lit) bool {
            const x = w[a.index()];
            const y = w[b.index()];
            return if (x != y) x > y else a.index() < b.index();
        }
    }.lt);
    out.clearRetainingCapacity();
    for (m.known.items) |l| {
        if (m.weights.items[l.index()] < least) break;
        try out.append(m.gpa, l);
    }
}

/// The largest weight below `now` that takes in many more literals than there are weights
/// among them; 1 at the end.
fn nextStratum(m: *MaxSat, now: u64) u64 {
    var w = now;
    while (true) {
        var next: u64 = 0;
        for (m.known.items) |l| {
            const x = m.weights.items[l.index()];
            if (x < w) next = @max(next, x);
        }
        if (next <= 1) return 1;
        w = next;
        // At least a factor of two, so that there are at most 64 rounds.
        if (now == std.math.maxInt(u64) or w <= now / 2) return w;
    }
}

/// Not all of `core` can hold: pay the least of them, and one more only for each beyond one.
fn soften(m: *MaxSat, core: []const Lit) Error!void {
    m.core_count += 1;
    var least: u64 = std.math.maxInt(u64);
    for (core) |l| least = @min(least, m.weights.items[l.index()]);
    m.lower += least;
    for (core) |l| {
        m.weights.items[l.index()] -= least;
        // "At most k" failed; now "at most k + 1" is what one would like.
        if (m.bounds.get(l.index())) |b|
            try m.wish(b.counter, b.k + 1, least);
    }
    if (core.len == 1) return;
    const broken = try m.gpa.alloc(Lit, core.len);
    defer m.gpa.free(broken);
    for (broken, core) |*x, l| x.* = l.not();
    try m.counters.ensureUnusedCapacity(m.gpa, 1);
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    m.counters.appendAssumeCapacity(try .init(m.gpa, broken));
    try m.wish(m.counters.items.len - 1, 1, least);
}

fn wish(m: *MaxSat, counter: usize, k: usize, weight: u64) Error!void {
    const more = try m.counters.items[counter].moreThan(m.gpa, &m.solver, k) orelse return;
    try m.bounds.put(m.gpa, more.not().index(), .{ .counter = counter, .k = k });
    try m.pay(more.not(), weight);
}

fn remember(m: *MaxSat) Error!void {
    var cost: u64 = 0;
    const g = m.soft.items;
    var at: usize = 0;
    while (at < g.len) {
        const c: []const Lit = @ptrCast(g[at + 3 ..][0..g[at]]);
        const weight = @as(u64, g[at + 2]) << 32 | g[at + 1];
        at += 3 + c.len;
        for (c) |l| {
            if (m.solver.value(l)) break;
        } else cost += weight;
    }
    if (m.upper != null and m.upper.? <= cost) return;
    m.model.clearRetainingCapacity();
    try m.model.appendSlice(m.gpa, m.solver.model.items);
    m.upper = cost;
}

/// Of the best model so far.
pub fn value(m: *const MaxSat, l: Lit) bool {
    return (l.v < m.model.items.len and m.model.items[l.v]) != l.negative;
}

test "a core that has to be paid for more than once" {
    const gpa = std.testing.allocator;
    var m: MaxSat = .init(gpa, .{});
    defer m.deinit();
    const all = [_]Lit{ .pos(0), .pos(1), .pos(2), .pos(3), .pos(4) };
    for (all) |l| try m.addSoft(&.{l}, 7);
    // Any four can hold, so the five are one core.
    var none = all;
    for (&none) |*l| l.* = l.not();
    try m.addHard(&none);
    try std.testing.expectEqual(Result{ .optimum = 7 }, try m.solve(.{}));
    // Only one of them can: the same core costs three times more.
    for (0..all.len) |i| for (0..i) |j| try m.addHard(&.{ none[i], none[j] });
    try std.testing.expectEqual(Result{ .optimum = 28 }, try m.solve(.{}));
}
