//! Between searches, on level 0: tries whether assuming a clause false, one literal after
//! the other, ends before all literals are used up, and whether single literals fail.

const std = @import("std");
const types = @import("types.zig");
const Lit = types.Lit;
const Var = types.Var;
const Solver = @import("Solver.zig");
const Ref = Solver.Ref;
const Error = Solver.Error;

/// Glue of the learnt clauses that are worth it.
const max_glue = 6;

/// False when it shows a contradiction.
pub fn run(s: *Solver, steps: u64) Error!bool {
    const start = s.stats.steps;
    // Learnt clauses take most, since the search made them in a hurry.
    if (!try clauses(s, true, @min(start +| steps / 10 * 6, s.limits.steps))) return false;
    if (!try clauses(s, false, @min(start +| steps / 10 * 8, s.limits.steps))) return false;
    if (!try literals(s, @min(start +| steps, s.limits.steps))) return false;
    try s.collect();
    return true;
}

fn literals(s: *Solver, until: u64) Error!bool {
    if (s.probed_units == s.trail.items.len) return true;
    // A binary clause (a or b) is "not a, so b". A literal that implies something and is
    // implied by nothing stands for all that it implies.
    const gpa = s.gpaOf();
    var roots: std.ArrayList(Lit) = .empty;
    defer roots.deinit(gpa);
    for (0..s.varCount()) |v| for ([_]Lit{ .pos(@intCast(v)), .neg(@intCast(v)) }) |l| {
        if (s.valueOf(l) == 0 and hasBinary(s, l.not()) and !hasBinary(s, l)) try roots.append(gpa, l);
    };
    for (roots.items) |l| {
        if (s.stats.steps >= until) return true;
        if (s.valueOf(l) != 0) continue;
        try s.decide(l);
        const conflict = try s.propagate(false, 0) orelse {
            s.undo(0, false);
            continue;
        };
        try s.explain(conflict, null);
        const id = try s.lemma(s.learnt.items);
        s.undo(0, false);
        s.setUnit(l.not(), id);
        s.stats.failed_literals += 1;
        if (!try s.settle()) return false;
    }
    s.probed_units = s.trail.items.len;
    return true;
}

fn hasBinary(s: *const Solver, l: Lit) bool {
    for (s.watch.of(l)) |w| if (w.binary) return true;
    return false;
}

fn clauses(s: *Solver, redundant: bool, until: u64) Error!bool {
    const gpa = s.gpaOf();
    var list: std.ArrayList(Ref) = .empty;
    defer list.deinit(gpa);
    // How often each literal occurs: common ones first, so that clauses share decisions.
    s.counts.clearRetainingCapacity();
    try s.counts.appendNTimes(gpa, 0, 2 * s.varCount());
    for (s.clauses.items) |ref| {
        const f = s.flags(ref);
        const c = s.lits(ref);
        if (f.garbage or f.redundant != redundant or c.len == 2) continue;
        if (redundant and f.glue > max_glue) continue;
        for (c) |l| s.counts.items[l.index()] += 1;
        if (!f.vivified) try list.append(gpa, ref);
    }
    if (list.items.len == 0) {
        // All had their turn; the next round starts over.
        if (!redundant) for (s.clauses.items) |ref| {
            if (!s.flags(ref).redundant) s.flags(ref).vivified = false;
        };
        return true;
    }
    s.stats.steps += s.arena.items.len / 16;
    var sorted: std.ArrayList(Lit) = .empty;
    defer sorted.deinit(gpa);
    // The latest learnt first.
    if (redundant) std.mem.reverse(Ref, list.items);
    for (list.items) |ref| {
        if (s.stats.steps >= until) break;
        s.flags(ref).vivified = true;
        sorted.clearRetainingCapacity();
        try sorted.appendSlice(gpa, s.lits(ref));
        std.sort.pdq(Lit, sorted.items, s.counts.items, struct {
            fn lt(counts: []const u32, a: Lit, b: Lit) bool {
                const x = counts[a.index()];
                const y = counts[b.index()];
                return if (x != y) x > y else a.index() < b.index();
            }
        }.lt);
        if (!try one(s, ref, sorted.items)) return false;
    }
    s.undo(0, false);
    return true;
}

fn one(s: *Solver, ref: Ref, sorted: []const Lit) Error!bool {
    // Decisions of the clause before are kept as far as they are the same ones.
    var keep: u32 = 0;
    while (keep < s.level() and keep < sorted.len) : (keep += 1) {
        if (s.trail.items[s.control.items[keep]] != sorted[keep].not()) break;
    }
    s.undo(keep, false);
    // The clause must not be used against itself.
    for (s.lits(ref)) |l| if (s.reasons.items[l.v] == ref) s.undo(s.levels.items[l.v] - 1, false);

    var kept: ?Lit = null;
    var superfluous = false;
    const conflict = for (sorted) |l| {
        const v = s.valueOf(l);
        if (v != 0 and s.levels.items[l.v] == 0) {
            // Known for good; left to `simplify`.
            if (v > 0) return true;
            superfluous = true;
            continue;
        }
        if (v > 0) {
            kept = l;
            break s.reasons.items[l.v];
        }
        if (v < 0) {
            if (s.reasons.items[l.v] != Solver.no_reason) superfluous = true;
            continue;
        }
        try s.decide(l.not());
        if (try s.propagate(true, ref)) |c| break c;
    } else if (superfluous) ref else return true;

    try s.explain(conflict, kept);
    const c = s.learnt.items;
    if (c.len >= sorted.len) {
        // What led to a conflict must not stay.
        s.undo(s.level() -| 1, false);
        return true;
    }
    const id = try s.lemma(c);
    s.undo(0, false);
    s.stats.vivified += 1;
    s.detach(ref);
    const f = s.flags(ref).*;
    try s.discard(ref, true);
    if (c.len == 1) {
        s.setUnit(c[0], id);
        return s.settle();
    }
    const new = try s.store(id, c, .{ .redundant = f.redundant, .glue = @min(f.glue, @as(u26, @intCast(c.len - 1))), .used = f.used, .vivified = true });
    try s.attach(new);
    return true;
}
