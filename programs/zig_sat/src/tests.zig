//! The solver against every assignment of small formulas, with each step of its reasoning
//! checked.

const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const Lit = types.Lit;
const Var = types.Var;
const Solver = @import("Solver.zig");
const Checker = @import("Checker.zig");
const MaxSat = @import("MaxSat.zig");
const proof = @import("proof.zig");

fn holds(clauses: []const []const Lit, assumed: []const Lit, x: u32) bool {
    for (assumed) |l| if ((x >> @intCast(l.v) & 1 != 0) == l.negative) return false;
    for (clauses) |c| {
        for (c) |l| {
            if ((x >> @intCast(l.v) & 1 != 0) != l.negative) break;
        } else return false;
    }
    return true;
}

fn satisfiable(clauses: []const []const Lit, assumed: []const Lit, vars: u5) bool {
    for (0..@as(u32, 1) << vars) |x| if (holds(clauses, assumed, @intCast(x))) return true;
    return false;
}

fn randomClause(r: std.Random, arena: std.mem.Allocator, vars: u5) ![]const Lit {
    const n: usize = switch (r.uintLessThan(u8, 20)) {
        0 => 1,
        1...6 => 2,
        19 => r.uintLessThan(usize, 8),
        else => 3,
    };
    const c = try arena.alloc(Lit, n);
    for (c) |*l| l.* = .{ .negative = r.boolean(), .v = r.uintLessThan(u5, vars) };
    return c;
}

/// What comes round only after thousands of conflicts is due now.
pub fn hurry(s: *Solver) void {
    s.simplify_at = 0;
    s.probe_at = 0;
    s.probed_units = std.math.maxInt(usize);
    s.reduce_at = 0;
    s.reduce_interval = 1;
    // Whoever needs these next has to grow them, and with the right allocator.
    inline for (.{ &s.scratch, &s.hints, &s.counts }) |list| list.clearAndFree(s.gpaOf());
}

/// One life of a solver: clauses and questions in turn, each answer compared.
pub fn life(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var checker: Checker = .init(gpa);
    defer checker.deinit();
    const single = r.uintLessThan(u8, 4) == 0;
    var s: Solver = .init(gpa, .{
        .proof = checker.sink(),
        .single_shot = single,
        .inprocess = r.uintLessThan(u8, 8) != 0,
        .decide = r.enumValue(Solver.Options.Decide),
        .phase = r.boolean(),
    });
    defer s.deinit();
    const vars = r.intRangeAtMost(u5, 1, 14);
    var clauses: std.ArrayList([]const Lit) = .empty;
    const calls: usize = if (single) 1 else 6;
    for (0..calls) |call| {
        const more = if (call == 0) r.uintAtMost(usize, @as(usize, vars) * 5) else r.uintAtMost(usize, vars);
        for (0..more) |_| {
            const c = try randomClause(r, arena, vars);
            try clauses.append(arena, c);
            try s.addClause(c);
        }
        // Have the rarely run parts run.
        if (r.boolean()) hurry(&s);
        const assumed = try arena.alloc(Lit, if (r.boolean()) 0 else r.uintLessThan(usize, 6));
        for (assumed) |*l| l.* = .{ .negative = r.boolean(), .v = r.uintLessThan(u5, vars) };
        const want = satisfiable(clauses.items, assumed, vars);
        switch (try s.solve(assumed, .{})) {
            .sat => {
                try testing.expect(want);
                var x: u32 = 0;
                for (0..vars) |v| if (s.value(.pos(@intCast(v)))) {
                    x |= @as(u32, 1) << @intCast(v);
                };
                try testing.expect(holds(clauses.items, assumed, x));
            },
            .unsat => {
                try testing.expect(!want);
                const core = s.core();
                for (core) |l| try testing.expect(std.mem.indexOfScalar(u32, @ptrCast(assumed), l.index()) != null);
                try testing.expect(!satisfiable(clauses.items, core, vars));
                if (s.coreId() == 0) {
                    try testing.expect(core.len == 2 and core[0] == core[1].not());
                } else try testing.expect(checker.refutes(s.coreId(), core));
                if (core.len == 0) try testing.expect(checker.refuted);
                if (!single) {
                    const copy = try arena.dupe(Lit, core);
                    try testing.expectEqual(.unsat, try s.solve(s.core(), .{}));
                    try testing.expect(!satisfiable(clauses.items, copy, vars));
                }
            },
            .unknown => return error.TestUnexpectedResult,
        }
    }
}

test "small formulas against all assignments" {
    for (0..4000) |seed| life(testing.allocator, seed) catch |e| {
        std.debug.print("seed {d}\n", .{seed});
        return e;
    };
}

/// Pigeons in one hole fewer.
/// Too large to try all assignments. A model is evaluated and a refusal checked, so neither
/// can be wrong.
pub fn large(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var checker: Checker = .init(gpa);
    defer checker.deinit();
    var s: Solver = .init(gpa, .{ .proof = checker.sink(), .decide = r.enumValue(Solver.Options.Decide) });
    defer s.deinit();
    const vars = r.intRangeAtMost(u31, 20, 200);
    var all: std.ArrayList(Lit) = .empty;
    defer all.deinit(gpa);
    var ends: std.ArrayList(usize) = .empty;
    defer ends.deinit(gpa);
    const near: u31 = r.intRangeAtMost(u31, 5, vars);
    for (0..r.intRangeAtMost(usize, 1, 5)) |call| {
        const m = if (call == 0) @as(usize, vars) * r.intRangeAtMost(usize, 20, 46) / 10 else r.uintAtMost(usize, vars / 4);
        for (0..m) |_| {
            const n: usize = switch (r.uintLessThan(u8, 10)) {
                0...2 => 2,
                3 => r.intRangeAtMost(usize, 1, 12),
                else => 3,
            };
            const from = all.items.len;
            // Variables near each other make structure for the simplifier.
            const base = r.uintLessThan(u31, vars);
            for (0..n) |_| try all.append(gpa, .{ .v = (base + r.uintLessThan(u31, near)) % vars, .negative = r.boolean() });
            try ends.append(gpa, all.items.len);
            try s.addClause(all.items[from..]);
        }
        // Literals that are the same, some in a ring, for the simplifier to find.
        for (0..r.uintAtMost(usize, vars / 8)) |_| {
            const x: Lit = .{ .v = r.uintLessThan(u31, vars), .negative = r.boolean() };
            const y: Lit = .{ .v = r.uintLessThan(u31, vars), .negative = r.boolean() };
            for ([_][2]Lit{ .{ x, y.not() }, .{ x.not(), y } }) |c| {
                try all.appendSlice(gpa, &c);
                try ends.append(gpa, all.items.len);
                try s.addClause(&c);
            }
        }
        var assumed: [8]Lit = undefined;
        const n = r.uintAtMost(usize, assumed.len);
        for (assumed[0..n]) |*l| l.* = .{ .v = r.uintLessThan(u31, vars), .negative = r.boolean() };
        if (r.boolean()) hurry(&s);
        switch (try s.solve(assumed[0..n], .{ .conflicts = 20_000 })) {
            .unknown => {},
            .sat => {
                for (assumed[0..n]) |l| if (!s.value(l)) return error.WrongModel;
                var from: usize = 0;
                for (ends.items) |end| {
                    for (all.items[from..end]) |l| {
                        if (s.value(l)) break;
                    } else return error.WrongModel;
                    from = end;
                }
            },
            .unsat => if (s.coreId() == 0) {
                if (s.core().len != 2 or s.core()[0] != s.core()[1].not()) return error.WrongCore;
            } else if (!checker.refutes(s.coreId(), s.core())) return error.WrongCore,
        }
    }
}

test "larger formulas, every answer checked" {
    for (0..60) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try large(testing.allocator, seed);
    }
}

/// Random 3-SAT where it is hardest, so that much is learnt, thrown away and simplified.
pub fn hard(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var checker: Checker = .init(gpa);
    defer checker.deinit();
    var s: Solver = .init(gpa, .{ .proof = checker.sink() });
    defer s.deinit();
    const vars = 100;
    var all: [vars * 426 / 100][3]Lit = undefined;
    for (&all) |*c| {
        for (c, 0..) |*l, i| {
            l.* = .{ .v = r.uintLessThan(u31, vars), .negative = r.boolean() };
            while (std.mem.indexOfScalar(u32, @ptrCast(c[0..i]), l.index()) != null) l.v = r.uintLessThan(u31, vars);
        }
        try s.addClause(c);
    }
    // In parts, with everything due again each time.
    var assumed: [3]Lit = undefined;
    for (0..12) |part| {
        for (&assumed) |*l| l.* = .{ .v = r.uintLessThan(u31, vars), .negative = r.boolean() };
        hurry(&s);
        s.simplify_at = s.stats.conflicts + 100;
        s.probe_at = s.stats.conflicts + 200;
        const given = assumed[0..if (part % 2 == 0) 0 else assumed.len];
        switch (try s.solve(given, .{ .conflicts = 400 })) {
            .unknown => {},
            .sat => {
                for (given) |l| try testing.expect(s.value(l));
                for (all) |c| try testing.expect(s.value(c[0]) or s.value(c[1]) or s.value(c[2]));
            },
            .unsat => if (s.coreId() != 0) try testing.expect(checker.refutes(s.coreId(), s.core())),
        }
    }
}

test "hard formulas in parts" {
    for (0..40) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try hard(testing.allocator, seed);
    }
}

fn pigeons(s: *Solver, holes: u31) !void {
    for (0..holes + 1) |p| {
        var c: [16]Lit = undefined;
        for (0..holes) |h| c[h] = .pos(@intCast(p * holes + h));
        try s.addClause(c[0..holes]);
    }
    for (0..holes) |h| for (0..holes + 1) |p| for (0..p) |q|
        try s.addClause(&.{ .neg(@intCast(p * holes + h)), .neg(@intCast(q * holes + h)) });
}

test "pigeons, limits, and the same twice" {
    var stats: [2]Solver.Stats = undefined;
    for (&stats) |*x| {
        var checker: Checker = .init(testing.allocator);
        defer checker.deinit();
        var s: Solver = .init(testing.allocator, .{ .proof = checker.sink() });
        defer s.deinit();
        try pigeons(&s, 7);
        try testing.expectEqual(Solver.Result{ .unknown = .conflicts }, try s.solve(&.{}, .{ .conflicts = 10 }));
        try testing.expectEqual(10, s.stats.conflicts);
        try testing.expectEqual(Solver.Result{ .unknown = .steps }, try s.solve(&.{}, .{ .steps = 1000 }));
        try testing.expectEqual(.unsat, try s.solve(&.{}, .{}));
        try testing.expect(checker.refuted);
        x.* = s.stats;
    }
    try testing.expectEqual(stats[0], stats[1]);
}

test "out of memory at every allocation" {
    // A refusal for want of memory is an answer; whatever else is said has to be right.
    var limit: usize = 1000;
    while (limit < 200_000) : (limit += limit / 9) {
        var s: Solver = .init(testing.allocator, .{ .memory_max = limit });
        defer s.deinit();
        pigeons(&s, 5) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            try testing.expectError(error.Spent, s.solve(&.{}, .{}));
            continue;
        };
        switch (try s.solve(&.{}, .{})) {
            .sat => return error.TestUnexpectedResult,
            .unsat => {},
            .unknown => |w| {
                try testing.expectEqual(.memory, w);
                try testing.expectError(error.Spent, s.solve(&.{}, .{}));
            },
        }
    }
}

test "a proof that cannot be written gives no answer" {
    var buffer: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    var f: proof.File = .{ .w = &w, .format = .lrat };
    var s: Solver = .init(testing.allocator, .{ .proof = f.sink() });
    defer s.deinit();
    try pigeons(&s, 5);
    try testing.expectError(error.ProofFailed, s.solve(&.{}, .{}));
    try testing.expectError(error.Spent, s.solve(&.{}, .{}));
}

test "a file's clauses keep their numbers in LRAT" {
    // A unit, a repeated literal, a tautology and clauses that these shorten come first.
    var buffer: [1000]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    var f: proof.File = .{ .w = &w, .format = .lrat };
    var s: Solver = .init(testing.allocator, .{ .proof = f.sink(), .single_shot = true });
    defer s.deinit();
    const a: Lit = .pos(0);
    const b: Lit = .pos(1);
    const cnf = [_][]const Lit{ &.{a}, &.{ a.not(), b, b }, &.{ b, b.not() }, &.{ a, b.not() }, &.{ a.not(), b.not() } };
    for (cnf) |c| try s.addClause(c);
    try testing.expectEqual(.unsat, try s.solve(&.{}, .{}));

    var checker: Checker = .init(testing.allocator);
    defer checker.deinit();
    for (cnf, 1..) |c, id| try checker.addOriginal(id, c);
    var in: std.Io.Reader = .fixed(w.buffered());
    var p: @import("dimacs.zig").Lrat = .{ .input = .{ .in = &in } };
    defer p.deinit(testing.allocator);
    while (try p.step(testing.allocator, &checker)) {}
    try testing.expect(checker.refuted);
}

test "MaxSAT: small problems against all assignments" {
    const gpa = std.testing.allocator;
    for (0..1500) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try maxsatLife(gpa, seed);
    }
}

pub fn maxsatLife(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var checker: Checker = .init(gpa);
    defer checker.deinit();
    var m: MaxSat = .init(gpa, .{ .proof = checker.sink() });
    defer m.deinit();
    const vars = r.intRangeAtMost(u5, 1, 9);
    try m.solver.reserveVars(vars);
    const Clause = struct { lits: [3]Lit, n: usize, weight: u64 };
    var all: [60]Clause = undefined;
    var n: usize = 0;
    const heavy = r.boolean();
    // The second time with more clauses than the first.
    for (0..2) |_| {
        for (0..r.uintAtMost(usize, 30)) |_| {
            const c = &all[n];
            n += 1;
            c.n = r.uintAtMost(usize, 3);
            for (c.lits[0..c.n]) |*l| l.* = .{ .v = r.uintLessThan(u5, vars), .negative = r.boolean() };
            c.weight = if (c.n != 0 and r.uintLessThan(u8, 3) == 0) 0 else if (heavy) r.intRangeAtMost(u64, 1, 1 << 40) else r.intRangeAtMost(u64, 1, 3);
            if (c.weight == 0) try m.addHard(c.lits[0..c.n]) else try m.addSoft(c.lits[0..c.n], c.weight);
        }
        var best: ?u64 = null;
        for (0..@as(u32, 1) << vars) |x| {
            var cost: u64 = 0;
            for (all[0..n]) |c| {
                for (c.lits[0..c.n]) |l| {
                    if ((x >> @intCast(l.v) & 1 != 0) != l.negative) break;
                } else if (c.weight == 0) break else cost += c.weight;
            } else best = @min(best orelse cost, cost);
        }
        // Stopped and taken up again it says the same.
        var result = try m.solve(.{ .conflicts = 1 });
        if (result == .unknown) {
            if (best) |b| try testing.expect(m.lower <= b and (m.upper == null or m.upper.? >= b));
            result = try m.solve(.{});
        }
        if (best) |b| {
            try testing.expectEqual(MaxSat.Result{ .optimum = b }, result);
            var paid: u64 = 0;
            for (all[0..n]) |c| {
                for (c.lits[0..c.n]) |l| {
                    if (m.value(l)) break;
                } else {
                    try testing.expect(c.weight != 0);
                    paid += c.weight;
                }
            }
            try testing.expectEqual(b, paid);
        } else {
            try testing.expectEqual(MaxSat.Result.unsat, result);
            try testing.expect(checker.refuted);
        }
    }
}
