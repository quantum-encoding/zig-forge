//! Which version of which package, as zpkg's src/resolve.zig decides it, but asked of the
//! SAT solver. The order of preference is the same: settle one need after the other, each
//! with the best package for which the rest still works out. zpkg finds out by trying, here
//! each question is one call of `solve`.
//!
//!     versions [SECONDS [SEED]]
//!
//! compares the two on random problems and shows where they differ.

const std = @import("std");
const sat = @import("sat");
const zpkg = @import("zpkg");
const Lit = sat.Lit;
const Candidate = zpkg.resolve.Candidate;
const Constraint = zpkg.version.Constraint;
const Problem = zpkg.resolve.Problem;

const Need = struct { name: []const u8, constraint: Constraint };

pub const Solution = struct {
    /// Null when there is none; then `blame` has the wants that cannot be had together.
    chosen: ?[]const Candidate,
    blame: []const usize = &.{},
};

/// zpkg's rule, taken from `Search.unsettled` and `Search.options`: whether a package that
/// is chosen satisfies a need, and whether a need may choose it.
fn accepts(need: Need, c: Candidate) bool {
    return need.constraint.len == 0 or need.constraint.allows(c.version);
}
fn offers(need: Need, c: Candidate) bool {
    return need.constraint.allows(c.version) or (c.id == null and need.constraint.len == 0);
}

pub fn solve(arena: std.mem.Allocator, problem: Problem, checker: *sat.Checker) !Solution {
    var s: sat.Solver = .init(arena, .{ .proof = checker.sink() });
    defer s.deinit();
    // One variable for each package that may be installed: never one older than what is.
    var all: std.ArrayList(Candidate) = .empty;
    try all.appendSlice(arena, problem.installed);
    for (problem.available) |c| {
        const older = for (problem.installed) |have| {
            if (std.mem.eql(u8, have.info.name, c.info.name) and zpkg.version.order(c.version, have.version) != .gt) break true;
        } else false;
        if (!older) try all.append(arena, c);
    }
    try s.reserveVars(all.items.len);

    // One version of each.
    for (all.items, 0..) |a, i| {
        for (all.items[0..i], 0..) |b, j| if (std.mem.eql(u8, a.info.name, b.info.name))
            try s.addClause(&.{ .neg(@intCast(i)), .neg(@intCast(j)) });
    }
    // Each brings what it depends on.
    var clause: std.ArrayList(Lit) = .empty;
    for (all.items, 0..) |a, i| for (a.info.depends) |d| {
        const need: Need = .{ .name = d.name, .constraint = try .parse(d.version) };
        clause.clearRetainingCapacity();
        try clause.append(arena, .neg(@intCast(i)));
        try fitting(arena, all.items, need, &clause);
        try s.addClause(clause.items);
    };
    // A pre-release needs somebody who asks for it, or it is the one installed. Whoever is
    // chosen and takes any version does not count.
    for (all.items, 0..) |c, i| {
        if (c.version.pre == null or c.id == null) continue;
        clause.clearRetainingCapacity();
        try clause.append(arena, .neg(@intCast(i)));
        const asked = for (problem.wants) |w| {
            if (std.mem.eql(u8, w.name, c.info.name) and w.constraint.allows(c.version)) break true;
        } else false;
        if (asked) continue;
        for (all.items, 0..) |a, j| for (a.info.depends) |d| {
            if (std.mem.eql(u8, d.name, c.info.name) and (try Constraint.parse(d.version)).allows(c.version))
                try clause.append(arena, .pos(@intCast(j)));
        };
        try s.addClause(clause.items);
    }
    // The wants are assumptions, so that a refusal tells which of them are to blame.
    var fixed: std.ArrayList(Lit) = .empty;
    for (problem.wants) |w| {
        const l: Lit = .neg(try s.newVar());
        try fixed.append(arena, l);
        clause.clearRetainingCapacity();
        try clause.append(arena, l.not());
        try fitting(arena, all.items, .{ .name = w.name, .constraint = w.constraint }, &clause);
        try s.addClause(clause.items);
    }

    if (!try ask(arena, &s, problem, all.items, fixed.items)) {
        var core: std.ArrayList(Lit) = .empty;
        try core.appendSlice(arena, s.core());
        _ = try sat.cores.shrink(arena, &s, &core, .{});
        if (!checker.refutes(s.coreId(), s.core())) return error.Unproved;
        const blame = try arena.alloc(usize, core.items.len);
        for (blame, core.items) |*b, l| b.* = l.v - all.items.len;
        std.mem.sort(usize, blame, {}, std.sort.asc(usize));
        return .{ .chosen = null, .blame = blame };
    }

    // Now need by need, the best that still leaves a model.
    var open: std.ArrayList(Need) = .empty;
    for (problem.wants) |w| try open.append(arena, .{ .name = w.name, .constraint = w.constraint });
    var chosen: std.ArrayList(Candidate) = .empty;
    var at: usize = 0;
    while (at < open.items.len) : (at += 1) {
        const need = open.items[at];
        const settled = for (chosen.items) |c| {
            if (std.mem.eql(u8, c.info.name, need.name)) break true;
        } else false;
        if (settled) continue;
        var options: std.ArrayList(usize) = .empty;
        for (all.items, 0..) |c, i| if (std.mem.eql(u8, c.info.name, need.name) and accepts(need, c)) try options.append(arena, i);
        std.mem.sort(usize, options.items, Preference{ .all = all.items, .need = need, .upgrade = problem.upgrade }, Preference.lessThan);
        const best = for (options.items) |i| {
            try fixed.append(arena, .pos(@intCast(i)));
            if (try ask(arena, &s, problem, all.items, fixed.items)) break i;
            _ = fixed.pop();
        } else unreachable;
        const c = all.items[best];
        try chosen.append(arena, c);
        for (c.info.depends) |d| try open.append(arena, .{ .name = d.name, .constraint = try .parse(d.version) });
    }
    return .{ .chosen = chosen.items };
}

/// Whether there is a model in which every package is needed. Clauses alone let packages
/// hold each other up in a circle, so whenever a model has such a circle, clauses say that
/// somebody outside has to need one of its members.
fn ask(arena: std.mem.Allocator, s: *sat.Solver, problem: Problem, all: []const Candidate, assumed: []const Lit) !bool {
    const reached = try arena.alloc(bool, all.len);
    var clause: std.ArrayList(Lit) = .empty;
    while (try s.solve(assumed, .{}) == .sat) {
        for (reached, all, 0..) |*r, c, i| r.* = s.value(.pos(@intCast(i))) and wanted(problem, c);
        var more = true;
        while (more) {
            more = false;
            for (all, 0..) |c, i| if (!reached[i] and s.value(.pos(@intCast(i)))) {
                for (all, reached) |a, r| if (r and try needs(a, c)) {
                    reached[i] = true;
                    more = true;
                    break;
                };
            };
        }
        const model = try arena.alloc(bool, all.len);
        for (model, 0..) |*m, i| m.* = s.value(.pos(@intCast(i)));
        // Whoever is not in the circle and needs one that is; and for each member, that
        // there is such a one.
        clause.clearRetainingCapacity();
        try clause.append(arena, undefined);
        for (all, model, reached, 0..) |a, am, ar, j| {
            if (am and !ar) continue;
            for (all, model, reached) |c, m, r| if (m and !r and try needs(a, c)) {
                try clause.append(arena, .pos(@intCast(j)));
                break;
            };
        }
        var floating = false;
        for (model, reached, 0..) |m, r, i| if (m and !r) {
            floating = true;
            clause.items[0] = .neg(@intCast(i));
            try s.addClause(clause.items);
        };
        if (!floating) return true;
    }
    return false;
}

fn wanted(problem: Problem, c: Candidate) bool {
    for (problem.wants) |w| if (std.mem.eql(u8, w.name, c.info.name) and accepts(.{ .name = w.name, .constraint = w.constraint }, c)) return true;
    return false;
}

fn needs(a: Candidate, c: Candidate) !bool {
    for (a.info.depends) |d| if (std.mem.eql(u8, d.name, c.info.name))
        return accepts(.{ .name = d.name, .constraint = try .parse(d.version) }, c);
    return false;
}

fn fitting(arena: std.mem.Allocator, all: []const Candidate, need: Need, clause: *std.ArrayList(Lit)) !void {
    for (all, 0..) |c, i| if (std.mem.eql(u8, c.info.name, need.name) and accepts(need, c)) try clause.append(arena, .pos(@intCast(i)));
}

const Preference = struct {
    all: []const Candidate,
    need: Need,
    upgrade: bool,

    fn lessThan(p: Preference, i: usize, j: usize) bool {
        const a = p.all[i];
        const b = p.all[j];
        // A pre-release that only somebody else asks for comes last.
        if (offers(p.need, a) != offers(p.need, b)) return offers(p.need, a);
        if (!p.upgrade and (a.id == null) != (b.id == null)) return a.id == null;
        return switch (zpkg.version.order(a.version, b.version)) {
            .gt => true,
            .lt => false,
            .eq => (a.id orelse return true) < (b.id orelse return false),
        };
    }
};

/// Whether the packages of `chosen` satisfy every need and nothing is there without one, by
/// zpkg's own words and without either solver.
fn sound(problem: Problem, chosen: []const Candidate) !bool {
    for (problem.wants) |w| if (!met(.{ .name = w.name, .constraint = w.constraint }, chosen)) return false;
    for (chosen, 0..) |c, i| {
        for (chosen[0..i]) |b| if (std.mem.eql(u8, b.info.name, c.info.name)) return false;
        for (c.info.depends) |d| if (!met(.{ .name = d.name, .constraint = try .parse(d.version) }, chosen)) return false;
        var offered = false;
        for (problem.wants) |w| offered = offered or (std.mem.eql(u8, w.name, c.info.name) and offers(.{ .name = w.name, .constraint = w.constraint }, c));
        for (chosen) |a| for (a.info.depends) |d| {
            offered = offered or (std.mem.eql(u8, d.name, c.info.name) and offers(.{ .name = d.name, .constraint = try .parse(d.version) }, c));
        };
        if (!offered) return false;
    }
    return true;
}

fn met(need: Need, chosen: []const Candidate) bool {
    for (chosen) |c| if (std.mem.eql(u8, c.info.name, need.name)) return accepts(need, c);
    return false;
}

const Tally = struct {
    problems: u64 = 0,
    same: u64 = 0,
    both_refuse: u64 = 0,
    zpkg_gave_up: u64 = 0,
    /// zpkg says there is none, and here is one.
    zpkg_missed: u64 = 0,
    /// zpkg found one, and not the best by its own order.
    other_choice: u64 = 0,
};

pub fn compare(gpa: std.mem.Allocator, seed: u64, tally: *Tally, plain: bool, show: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const problem = try random(arena, seed, plain);
    var checker: sat.Checker = .init(gpa);
    defer checker.deinit();
    const ours = try solve(arena, problem, &checker);
    if (ours.chosen) |c| if (!try sound(problem, c)) return error.Unsound;
    var report: zpkg.resolve.Report = .{};
    const theirs: ?[]const Candidate = zpkg.resolve.resolve(arena, problem, &report) catch |e| switch (e) {
        error.Unsatisfiable => null,
        error.TooComplex => {
            tally.problems += 1;
            tally.zpkg_gave_up += 1;
            return;
        },
        else => return e,
    };
    tally.problems += 1;
    if (theirs) |t| {
        if (!try sound(problem, t)) return error.ZpkgUnsound;
        // What zpkg found is a solution, so there must be one here.
        const c = ours.chosen orelse return error.Missed;
        const same = c.len == t.len and for (c, t) |a, b| {
            if (a.id != b.id or !std.mem.eql(u8, a.info.name, b.info.name)) break false;
        } else true;
        if (same) tally.same += 1 else tally.other_choice += 1;
        if (!same and show) try print(problem, ours.chosen, theirs, seed);
    } else if (ours.chosen == null) tally.both_refuse += 1 else {
        tally.zpkg_missed += 1;
        if (show) try print(problem, ours.chosen, null, seed);
    }
}

fn print(problem: Problem, ours: ?[]const Candidate, theirs: ?[]const Candidate, seed: u64) !void {
    std.debug.print("seed {d}{s}\n", .{ seed, if (problem.upgrade) ", upgrade" else "" });
    for (problem.wants) |w| {
        std.debug.print("  want {s}", .{w.name});
        for (w.constraint.list[0..w.constraint.len]) |c| std.debug.print(" {s} {f}", .{ @tagName(c.op), c.v });
        std.debug.print("\n", .{});
    }
    for ([_][]const Candidate{ problem.installed, problem.available }, [_][]const u8{ "installed", "available" }) |list, what| for (list) |c| {
        std.debug.print("  {s} {s} {s}:", .{ what, c.info.name, c.info.version });
        for (c.info.depends) |d| std.debug.print(" {s} {s}", .{ d.name, d.version });
        std.debug.print("\n", .{});
    };
    for ([_]?[]const Candidate{ ours, theirs }, [_][]const u8{ "here", "zpkg" }) |list, who| {
        std.debug.print("  {s}:", .{who});
        for (list orelse &.{}) |c| std.debug.print(" {s} {s}", .{ c.info.name, c.info.version });
        if (list == null) std.debug.print(" none", .{});
        std.debug.print("\n", .{});
    }
}

const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
const versions = [_][]const u8{ "1.0.0", "1.1.0", "1.2.0", "2.0.0-beta.1", "2.0.0", "2.1.0", "3.0.0-rc.1", "3.0.0" };
const constraints = [_][]const u8{ "*", "*", ">=1.0.0", ">=1.1.0", "<2.0.0", ">=1.1.0,<2.0.0", "=1.2.0", ">=2.0.0", ">=2.0.0-beta.1,<3.0.0", ">1.0.0,<=2.1.0", "=3.0.0-rc.1" };

fn random(arena: std.mem.Allocator, seed: u64, plain: bool) !Problem {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const n = r.intRangeAtMost(usize, 2, names.len);
    var available: std.ArrayList(Candidate) = .empty;
    for (names[0..n]) |name| for (versions) |v| {
        if (r.uintLessThan(u8, 3) == 0 or (plain and std.mem.indexOfScalar(u8, v, '-') != null)) continue;
        try available.append(arena, try package(arena, r, name, v, n, plain, available.items.len));
    };
    r.shuffle(Candidate, available.items);
    for (available.items, 0..) |*c, i| c.id = i;
    var installed: std.ArrayList(Candidate) = .empty;
    if (r.boolean()) for (names[0..n]) |name| if (r.uintLessThan(u8, 3) == 0) {
        const v = versions[r.uintLessThan(usize, versions.len)];
        if (plain and std.mem.indexOfScalar(u8, v, '-') != null) continue;
        try installed.append(arena, try package(arena, r, name, v, n, plain, null));
    };
    var wants: std.ArrayList(zpkg.resolve.Want) = .empty;
    for (names[0..n]) |name| if (r.uintLessThan(u8, 3) == 0 or wants.items.len == 0)
        try wants.append(arena, .{ .name = name, .constraint = try .parse(pick(r, plain)) });
    return .{ .wants = wants.items, .available = available.items, .installed = installed.items, .upgrade = r.boolean() };
}

fn pick(r: std.Random, plain: bool) []const u8 {
    while (true) {
        const c = constraints[r.uintLessThan(usize, constraints.len)];
        if (!plain or std.mem.indexOfScalar(u8, c, '-') == null) return c;
    }
}

fn package(arena: std.mem.Allocator, r: std.Random, name: []const u8, v: []const u8, n: usize, plain: bool, id: ?usize) !Candidate {
    var depends: std.ArrayList(zpkg.manifest.Depend) = .empty;
    for (names[0..n]) |d| if (!std.mem.eql(u8, d, name) and r.uintLessThan(u8, 4) == 0)
        try depends.append(arena, .{ .name = d, .version = pick(r, plain) });
    const info: zpkg.manifest.Info = .{ .name = name, .version = v, .arch = "any", .depends = depends.items };
    try info.check();
    return .{ .info = info, .version = try zpkg.version.parse(v), .id = id };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(i96, args[1], 10) else 5;
    const first = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 0;
    for ([_]bool{ true, false }) |plain| {
        var seed = first;
        var tally: Tally = .{};
        const until = std.Io.Timestamp.now(init.io, .awake).nanoseconds + @divFloor(seconds * std.time.ns_per_s, 2);
        while (std.Io.Timestamp.now(init.io, .awake).nanoseconds < until) : (seed += 1) {
            const shown = tally.zpkg_missed + tally.other_choice;
            compare(std.heap.smp_allocator, seed, &tally, plain, shown < 2) catch |e| {
                std.debug.print("seed {d}\n", .{seed});
                return e;
            };
        }
        std.debug.print(
            "{s} pre-releases, {d} problems: {d} with the same choice, {d} refused by both, {d} too complex for zpkg,\n    {d} solved here and refused by zpkg, {d} with another choice\n",
            .{ if (plain) "without" else "with", tally.problems, tally.same, tally.both_refuse, tally.zpkg_gave_up, tally.zpkg_missed, tally.other_choice },
        );
    }
}

test "the same choice as zpkg where no pre-release is about" {
    // With them, zpkg's answer depends on the order of the needs.
    var tally: Tally = .{};
    for (0..300) |seed| try compare(std.testing.allocator, seed, &tally, true, false);
    try std.testing.expectEqual(300, tally.problems);
    try std.testing.expect(tally.same > 50 and tally.both_refuse > 20);
}

fn testPackage(name: []const u8, v: []const u8, depends: []const zpkg.manifest.Depend, id: usize) !Candidate {
    return .{ .info = .{ .name = name, .version = v, .arch = "any", .depends = depends }, .version = try zpkg.version.parse(v), .id = id };
}

test "a pre-release that a later need asks for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const available = [_]Candidate{
        try testPackage("lib", "1.0.0", &.{}, 0),
        try testPackage("lib", "2.0.0-rc.1", &.{}, 1),
        try testPackage("app", "1.0.0", &.{.{ .name = "lib", .version = "=2.0.0-rc.1" }}, 2),
    };
    // Whether "lib" or "app" is named first makes no difference here.
    for ([_][2][]const u8{ .{ "lib", "app" }, .{ "app", "lib" } }) |names_| {
        var checker: sat.Checker = .init(std.testing.allocator);
        defer checker.deinit();
        const wants = [2]zpkg.resolve.Want{ .{ .name = names_[0], .constraint = .any }, .{ .name = names_[1], .constraint = .any } };
        const x = try solve(arena, .{ .wants = &wants, .available = &available, .installed = &.{} }, &checker);
        try std.testing.expectEqual(2, x.chosen.?.len);
        try std.testing.expect(try sound(.{ .wants = &wants, .available = &available, .installed = &.{} }, x.chosen.?));
    }
}

test "a conflict that shows only at the end of a long search" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var available: std.ArrayList(Candidate) = .empty;
    var wants: std.ArrayList(zpkg.resolve.Want) = .empty;
    // Eight packages with eight versions each, and each of the eight could be the one that
    // stands in the way, for all that trying them in turn can tell.
    for (names) |name| {
        try wants.append(arena, .{ .name = name, .constraint = .any });
        for (0..8) |minor| try available.append(arena, try testPackage(name, try std.fmt.allocPrint(arena, "1.{d}.0", .{minor}), &.{}, available.items.len));
    }
    try available.append(arena, try testPackage("x", "1.0.0", &.{.{ .name = "y", .version = "<2.0.0" }}, available.items.len));
    try available.append(arena, try testPackage("y", "2.0.0", &.{}, available.items.len));
    try wants.append(arena, .{ .name = "x", .constraint = .any });
    const problem: Problem = .{ .wants = wants.items, .available = available.items, .installed = &.{} };
    var checker: sat.Checker = .init(std.testing.allocator);
    defer checker.deinit();
    const x = try solve(arena, problem, &checker);
    try std.testing.expectEqual(null, x.chosen);
    // Only the last want is to blame.
    try std.testing.expectEqualSlices(usize, &.{8}, x.blame);
    var report: zpkg.resolve.Report = .{};
    try std.testing.expectError(error.TooComplex, zpkg.resolve.resolve(arena, problem, &report));
}
