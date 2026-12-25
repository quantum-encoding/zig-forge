//! Conflict-driven clause learning. The solver learns only clauses that follow from the
//! ones it was given, and reports each to the proof sink with the clauses it follows from.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const Lit = types.Lit;
const Var = types.Var;
const Limited = @import("Limited.zig");
const watches = @import("watches.zig");
const Watch = watches.Watch;
const order = @import("order.zig");
const proof = @import("proof.zig");
const vivify = @import("vivify.zig");
const simplify = @import("simplify.zig");
const Solver = @This();

pub const Ref = watches.Ref;
pub const no_reason: Ref = std.math.maxInt(Ref);

pub const Options = struct {
    /// Sees every clause and every step. Without one nothing is recorded.
    proof: ?proof.Sink = null,
    /// Bytes held at one time.
    memory_max: usize = std.math.maxInt(usize),
    /// Keep the clauses as they were given and evaluate them before a model is handed out.
    check_models: bool = true,
    /// Remove variables, shorten clauses and drop needless ones between searches.
    inprocess: bool = true,
    /// `solve` is called once and nothing is added after it: removed variables can be
    /// forgotten, and the proof says that their clauses are gone.
    single_shot: bool = false,
    decide: Decide = .alternate,
    /// The value that a variable is first tried with.
    phase: bool = true,

    pub const Decide = enum { alternate, vsids, vmtf };
};

/// For one call of `solve`. A step is about one cache line of clauses or watches read.
pub const Limits = struct {
    conflicts: u64 = std.math.maxInt(u64),
    steps: u64 = std.math.maxInt(u64),
};

pub const Error = proof.Error || error{
    TooManyVariables,
    ClauseTooLong,
    /// An earlier call ran out of memory or lost its proof, or a single shot was fired.
    Spent,
    /// A model did not satisfy the clauses. The solver is wrong; the model is withheld.
    WrongModel,
    OutOfMemory,
};

pub const Unknown = enum { conflicts, steps, memory };
pub const Result = union(enum) {
    /// `value` tells the model.
    sat,
    /// `core` tells which assumptions are to blame; when empty, there never will be a model.
    unsat,
    unknown: Unknown,
};

pub const Stats = struct {
    conflicts: u64 = 0,
    decisions: u64 = 0,
    propagations: u64 = 0,
    restarts: u64 = 0,
    reductions: u64 = 0,
    learnt_literals: u64 = 0,
    minimised_literals: u64 = 0,
    simplifications: u64 = 0,
    eliminated: u64 = 0,
    substituted: u64 = 0,
    restored: u64 = 0,
    subsumed: u64 = 0,
    strengthened: u64 = 0,
    vivified: u64 = 0,
    failed_literals: u64 = 0,
    /// All work, in steps.
    steps: u64 = 0,
};

pub const Flags = packed struct(u32) {
    redundant: bool = false,
    garbage: bool = false,
    /// The reason for a value: must stay.
    reason: bool = false,
    vivified: bool = false,
    /// Reductions that it survives without being used.
    used: u2 = 0,
    /// Decision levels among its literals when it was learnt, less one.
    glue: u26 = 0,
};

const State = enum(u8) { active, eliminated };

const Seen = packed struct(u8) {
    /// Met while resolving.
    source: bool = false,
    removable: bool = false,
    needed: bool = false,
    /// A literal of the clause that others make superfluous.
    removed: bool = false,
    /// Its reason is part of the proof step.
    chained: bool = false,
    _: u3 = 0,

    fn any(s: Seen) bool {
        return @as(u8, @bitCast(s)) != 0;
    }
};

pub const header = 4;
const tier1 = 2;
const tier2 = 6;

memory: Limited,
options: Options,
limits: Limits = .{},
stats: Stats = .{},
/// Nothing but `deinit` works any more.
spent: bool = false,
/// The empty clause was derived; `empty_id` is its number.
contradiction: bool = false,
empty_id: u64 = 0,
next_id: u64 = 1,

/// Clauses: length, flags, the number in two words, then the literals.
arena: std.ArrayList(u32) = .empty,
wasted: usize = 0,
clauses: std.ArrayList(Ref) = .empty,
n_irredundant: usize = 0,
watch: watches.Watches = .{},

/// By literal: 1 true, -1 false, 0 open.
values: std.ArrayList(i8) = .empty,
levels: std.ArrayList(u32) = .empty,
reasons: std.ArrayList(Ref) = .empty,
positions: std.ArrayList(u32) = .empty,
/// By variable: the number of the unit clause that gives it its value for good.
units: std.ArrayList(u64) = .empty,
states: std.ArrayList(State) = .empty,
/// Restored or assumed: not removed again.
frozen: std.ArrayList(bool) = .empty,
/// An irredundant clause with this variable went away, so removing it may pay now.
touched: std.ArrayList(bool) = .empty,
trail: std.ArrayList(Lit) = .empty,
/// Where in the trail each level starts.
control: std.ArrayList(u32) = .empty,
next_propagate: usize = 0,
n_eliminated: usize = 0,

scores: order.Scores = .{},
queue: order.Queue = .{},
stable: bool = false,
saved: std.ArrayList(bool) = .empty,
/// 1 true, -1 false, 0 none.
target: std.ArrayList(i8) = .empty,
best: std.ArrayList(i8) = .empty,
target_size: usize = 0,
best_size: usize = 0,

seen: std.ArrayList(Seen) = .empty,
marked: std.ArrayList(Var) = .empty,
learnt: std.ArrayList(Lit) = .empty,
antecedents: std.ArrayList(Var) = .empty,
used_units: std.ArrayList(Var) = .empty,
dfs: std.ArrayList(Frame) = .empty,
hints: std.ArrayList(u64) = .empty,
stamps: std.ArrayList(u32) = .empty,
stamp: u32 = 0,
scratch: std.ArrayList(Lit) = .empty,
counts: std.ArrayList(u32) = .empty,

assumptions: []const Lit = &.{},
assumed: std.ArrayList(Lit) = .empty,
failed: std.ArrayList(Lit) = .empty,
core_id: u64 = 0,
/// The clause numbered `core_id` is only in the proof, for whoever wants to look at it.
core_is_lemma: bool = false,
model: std.ArrayList(bool) = .empty,

/// The clauses as given: length, then literals.
given: std.ArrayList(u32) = .empty,
/// How far into `given` the search knows them, and the number of the first that it does not.
taken: usize = 0,
first_waiting: u64 = 0,
extension: simplify.Extension = .{},
/// Clauses that removing a variable may add beyond those it takes away.
grow: u32 = 0,

fast_glue: Average = .{ .rate = 0.03 },
slow_glue: Average = .{ .rate = 1e-5 },
restart_at: u64 = 2,
luby: Luby = .{},
stable_restart_at: u64 = 0,
mode_conflicts: u64 = 1000,
mode_steps: u64 = 0,
mode_length: u64 = 0,
mode_changes: u64 = 0,
reduce_at: u64 = 300,
rephase_at: u64 = 1000,
rephased: u64 = 0,
probe_at: u64 = 2000,
probed: u64 = 0,
/// Conflicts from one reduction to the next grow by this each time.
reduce_interval: u64 = 300,
simplify_at: u64 = 0,
simplified: u64 = 0,
/// Search steps, without those of simplification.
search_steps: u64 = 0,
probe_steps: u64 = 0,
simplify_steps: u64 = 0,
/// Units known when failed literals were last looked for.
probed_units: usize = std.math.maxInt(usize),

const Frame = struct { v: Var, next: u32 };

/// An exponential moving average without the bias to its start.
const Average = struct {
    rate: f64,
    value: f64 = 0,
    weight: f64 = 1,

    fn add(a: *Average, x: f64) void {
        a.value += a.rate * (x - a.value);
        a.weight *= 1 - a.rate;
    }

    fn get(a: *const Average) f64 {
        return if (a.weight < 1) a.value / (1 - a.weight) else 0;
    }
};

/// 1 1 2 1 1 2 4 ... (Knuth's "reluctant doubling").
const Luby = struct {
    u: u64 = 1,
    v: u64 = 1,

    fn next(l: *Luby) u64 {
        const r = l.v;
        if (l.u & (~l.u +% 1) == l.v) {
            l.u += 1;
            l.v = 1;
        } else l.v *= 2;
        return r;
    }
};

pub fn init(gpa: Allocator, options: Options) Solver {
    return .{
        .memory = .{ .child = gpa, .max = options.memory_max },
        .options = options,
        .stable = options.decide == .vsids,
    };
}

pub fn deinit(s: *Solver) void {
    const gpa = s.memory.allocator();
    inline for (.{ "arena", "clauses", "values", "levels", "reasons", "positions", "units", "states", "frozen", "touched", "trail", "control", "saved", "target", "best", "seen", "marked", "learnt", "antecedents", "used_units", "dfs", "hints", "stamps", "scratch", "counts", "assumed", "failed", "model", "given", "watch", "scores", "queue", "extension" }) |f|
        @field(s, f).deinit(gpa);
    s.* = undefined;
}

pub fn gpaOf(s: *Solver) Allocator {
    return s.memory.allocator();
}

pub fn varCount(s: *const Solver) usize {
    return s.levels.items.len;
}

pub fn newVar(s: *Solver) Error!Var {
    const n = s.varCount();
    try s.reserveVars(n + 1);
    return @intCast(n);
}

/// Variables below `n` exist afterwards.
pub fn reserveVars(s: *Solver, n: usize) Error!void {
    if (s.spent) return error.Spent;
    const old = s.varCount();
    if (n <= old) return;
    if (n > types.max_vars) return error.TooManyVariables;
    errdefer s.spent = true;
    const gpa = s.gpaOf();
    const room = if (n - old < old / 2) old + old / 2 else n;
    // `levels` comes last: it says how many there are.
    inline for (.{ "reasons", "positions", "units", "states", "frozen", "touched", "trail", "saved", "target", "best", "seen", "marked", "antecedents", "used_units", "dfs", "levels" }) |f|
        try @field(s, f).ensureTotalCapacityPrecise(gpa, room);
    try s.learnt.ensureTotalCapacity(gpa, room + 1);
    try s.values.ensureTotalCapacity(gpa, 2 * room);
    try s.watch.heads.ensureTotalCapacity(gpa, 2 * room);
    try s.scores.reserve(gpa, room);
    try s.queue.reserve(gpa, room);
    for (old..n) |v| {
        s.values.appendNTimesAssumeCapacity(0, 2);
        s.watch.heads.appendNTimesAssumeCapacity(.{}, 2);
        put(&s.reasons, no_reason);
        put(&s.positions, 0);
        put(&s.units, 0);
        put(&s.states, .active);
        put(&s.frozen, false);
        put(&s.touched, true);
        put(&s.saved, s.options.phase);
        put(&s.target, 0);
        put(&s.best, 0);
        put(&s.seen, Seen{});
        s.scores.add(@intCast(v));
        s.queue.add(@intCast(v));
        put(&s.levels, 0);
    }
}

// Clauses.

pub fn lits(s: *const Solver, ref: Ref) []Lit {
    const a = s.arena.items;
    return @ptrCast(a[ref + header ..][0..a[ref]]);
}

pub fn flags(s: *const Solver, ref: Ref) *Flags {
    return @ptrCast(&s.arena.items[ref + 1]);
}

pub fn idOf(s: *const Solver, ref: Ref) u64 {
    const a = s.arena.items[ref + 2 ..][0..2];
    return @as(u64, a[1]) << 32 | a[0];
}

pub fn setId(s: *Solver, ref: Ref, id: u64) void {
    s.arena.items[ref + 2 ..][0..2].* = .{ @truncate(id), @intCast(id >> 32) };
}

pub fn valueOf(s: *const Solver, l: Lit) i8 {
    return s.values.items[l.index()];
}

/// For the lists that `reserveVars` makes room in, for every variable and `learnt` for one
/// more. None of them ever has a variable twice: the marks in `seen` see to that, and in
/// `dfs` that reasons do not go round in a circle.
inline fn put(list: anytype, x: anytype) void {
    // zig-lens-ignore: ASSUME-CAPACITY see above
    list.appendAssumeCapacity(x);
}

pub fn level(s: *const Solver) u32 {
    return @intCast(s.control.items.len);
}

/// Stores a clause of at least two literals; `attach` makes it take part.
pub fn store(s: *Solver, id: u64, literals: []const Lit, f: Flags) Error!Ref {
    std.debug.assert(literals.len >= 2);
    const at = s.arena.items.len;
    if (at + header + literals.len >= no_reason) return error.OutOfMemory;
    const gpa = s.gpaOf();
    try s.clauses.ensureUnusedCapacity(gpa, 1);
    try s.arena.ensureUnusedCapacity(gpa, header + literals.len);
    // zig-lens-ignore: ASSUME-CAPACITY header and literals reserved above
    s.arena.appendSliceAssumeCapacity(&.{ @intCast(literals.len), @bitCast(f), @truncate(id), @intCast(id >> 32) });
    // zig-lens-ignore: ASSUME-CAPACITY as before
    s.arena.appendSliceAssumeCapacity(@ptrCast(literals));
    const ref: Ref = @intCast(at);
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    s.clauses.appendAssumeCapacity(ref);
    if (!f.redundant) s.n_irredundant += 1;
    return ref;
}

/// The first two literals are watched from here on.
pub fn attach(s: *Solver, ref: Ref) Error!void {
    const c = s.lits(ref);
    const a = c[0];
    const b = c[1];
    const binary = c.len == 2;
    const gpa = s.gpaOf();
    try s.watch.push(gpa, a, .init(ref, b, binary));
    try s.watch.push(gpa, b, .init(ref, a, binary));
}

pub fn detach(s: *Solver, ref: Ref) void {
    for (s.lits(ref)[0..2]) |l| {
        const list = s.watch.of(l);
        const i = for (list, 0..) |w, i| {
            if (w.ref == ref) break i;
        } else unreachable;
        s.watch.take(l, i);
    }
}

/// The clause is gone for the proof and stays in memory until `collect`. Its watches must
/// have been removed, or `collect` must run before the next propagation.
pub fn discard(s: *Solver, ref: Ref, tell: bool) Error!void {
    const f = s.flags(ref);
    std.debug.assert(!f.garbage);
    f.garbage = true;
    if (!f.redundant) {
        s.n_irredundant -= 1;
        for (s.lits(ref)) |l| s.touched.items[l.v] = true;
    }
    s.wasted += header + s.lits(ref).len;
    if (tell) if (s.options.proof) |p| try p.delete(s.idOf(ref), s.lits(ref));
}

/// Moves the clauses together and makes the watches anew.
pub fn collect(s: *Solver) Error!void {
    const a = s.arena.items;
    var to: usize = 0;
    var n: usize = 0;
    // In the order of their addresses, so that nothing is overwritten before it moved.
    for (s.clauses.items) |ref| {
        const size = header + a[ref];
        if (s.flags(ref).garbage) continue;
        const is_reason = s.flags(ref).reason;
        std.mem.copyForwards(u32, a[to..][0..size], a[ref..][0..size]);
        const new: Ref = @intCast(to);
        if (is_reason) {
            const f = s.flags(new);
            f.reason = false;
            // A reason has one true literal, and that is the one it is the reason for.
            for (s.lits(new)) |l| if (s.valueOf(l) > 0) {
                s.reasons.items[l.v] = new;
                break;
            };
        }
        s.clauses.items[n] = new;
        n += 1;
        to += size;
    }
    s.clauses.shrinkRetainingCapacity(n);
    s.arena.shrinkRetainingCapacity(to);
    s.wasted = 0;
    try s.rebuildWatches();
}

pub fn markReasons(s: *Solver) void {
    for (s.trail.items) |l| {
        const r = s.reasons.items[l.v];
        if (r != no_reason) s.flags(r).reason = true;
    }
}

fn rebuildWatches(s: *Solver) Error!void {
    const gpa = s.gpaOf();
    s.counts.clearRetainingCapacity();
    try s.counts.appendNTimes(gpa, 0, 2 * s.varCount());
    for (s.clauses.items) |ref| for (s.lits(ref)[0..2]) |l| {
        s.counts.items[l.index()] += 1;
    };
    try s.watch.reset(gpa, s.counts.items);
    // Binary clauses first: they cost least and often end the matter.
    for ([_]bool{ true, false }) |binary| for (s.clauses.items) |ref|
        if ((s.lits(ref).len == 2) == binary) try s.attach(ref);
}

/// A new number for a clause that follows from those in `hints`.
pub fn lemma(s: *Solver, literals: []const Lit) Error!u64 {
    const id = s.next_id;
    s.next_id += 1;
    if (s.options.proof) |p| try p.lemma(id, literals, s.hints.items);
    return id;
}

pub fn hint(s: *Solver, id: u64) Error!void {
    if (s.options.proof != null) try s.hints.append(s.gpaOf(), id);
}

/// Adds a clause. May be called between calls of `solve`; new variables come into being.
pub fn addClause(s: *Solver, literals: []const Lit) Error!void {
    if (s.spent) return error.Spent;
    if (literals.len > types.max_clause) return error.ClauseTooLong;
    var top: usize = 0;
    for (literals) |l| top = @max(top, @as(usize, l.v) + 1);
    try s.reserveVars(top);
    errdefer s.spent = true;
    const id = s.next_id;
    s.next_id += 1;
    if (s.options.proof) |p| try p.original(id, literals);
    if (s.taken == s.given.items.len) s.first_waiting = id;
    try s.given.ensureUnusedCapacity(s.gpaOf(), 1 + literals.len);
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    s.given.appendAssumeCapacity(@intCast(literals.len));
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    s.given.appendSliceAssumeCapacity(@ptrCast(literals));
}

/// Clauses wait for the next search, so that those of one file have the numbers from 1 on
/// without a lemma among them, as LRAT wants it.
fn takeIn(s: *Solver) Error!void {
    const gpa = s.gpaOf();
    var id = s.first_waiting;
    while (s.taken < s.given.items.len) : (id += 1) {
        const n = s.given.items[s.taken];
        const c: []const Lit = @ptrCast(s.given.items[s.taken + 1 ..][0..n]);
        s.taken += 1 + n;
        if (s.contradiction) continue;
        for (c) |l| if (s.states.items[l.v] == .eliminated) try simplify.restore(s, l.v);
        s.scratch.clearRetainingCapacity();
        try s.scratch.appendSlice(gpa, c);
        try s.install(id, false);
    }
    if (!s.options.check_models) {
        s.given.clearAndFree(gpa);
        s.taken = 0;
    }
}

/// Takes in the clause in `scratch`, which has the number `id`: without what is false for
/// good, and not at all when it is true for good.
pub fn install(s: *Solver, id: u64, redundant: bool) Error!void {
    std.debug.assert(s.level() == 0);
    const c = s.scratch.items;
    s.hints.clearRetainingCapacity();
    std.mem.sort(Lit, c, {}, Lit.lessThan);
    var n: usize = 0;
    var changed = false;
    for (c, 0..) |l, i| {
        if (i != 0 and c[i - 1] == l) {
            changed = true;
            continue;
        }
        const tautology = i != 0 and c[i - 1] == l.not();
        if (tautology or s.valueOf(l) > 0) {
            // It says nothing. The proof keeps it, which does no harm.
            return;
        }
        if (s.valueOf(l) < 0) {
            changed = true;
            try s.hint(s.units.items[l.v]);
            continue;
        }
        try s.keep(n, l);
        n += 1;
    }
    const kept = s.learnt.items[0..n];
    var number = id;
    if (changed) {
        try s.hint(id);
        number = try s.lemma(kept);
        if (s.options.proof) |p| try p.delete(id, c);
    }
    switch (n) {
        0 => {
            s.contradiction = true;
            s.empty_id = number;
        },
        1 => s.setUnit(kept[0], number),
        else => {
            const ref = try s.store(number, kept, .{ .redundant = redundant });
            for (kept) |l| s.touched.items[l.v] = true;
            try s.attach(ref);
        },
    }
}

fn keep(s: *Solver, n: usize, l: Lit) Error!void {
    s.learnt.shrinkRetainingCapacity(n);
    try s.learnt.append(s.gpaOf(), l);
}

// Values.

/// True for good, because of the unit clause with this number.
pub fn setUnit(s: *Solver, l: Lit, id: u64) void {
    std.debug.assert(s.level() == 0 and s.valueOf(l) == 0);
    s.units.items[l.v] = id;
    s.set(l, no_reason);
}

fn set(s: *Solver, l: Lit, reason: Ref) void {
    s.values.items[l.index()] = 1;
    s.values.items[l.not().index()] = -1;
    s.levels.items[l.v] = s.level();
    s.reasons.items[l.v] = reason;
    s.positions.items[l.v] = @intCast(s.trail.items.len);
    put(&s.trail, l);
}

/// On level 0 the consequence becomes a unit clause of its own, so that nothing on that
/// level has a reason and every clause may go.
fn imply(s: *Solver, l: Lit, reason: Ref) Error!void {
    if (s.level() != 0) return s.set(l, reason);
    s.hints.clearRetainingCapacity();
    if (s.options.proof != null) {
        for (s.lits(reason)) |q| if (q != l) try s.hint(s.units.items[q.v]);
        try s.hint(s.idOf(reason));
    }
    s.setUnit(l, try s.lemma(&.{l}));
}

pub fn decide(s: *Solver, l: Lit) Error!void {
    try s.control.append(s.gpaOf(), @intCast(s.trail.items.len));
    s.set(l, no_reason);
}

pub fn backtrack(s: *Solver, to: u32) void {
    s.undo(to, true);
}

pub fn undo(s: *Solver, to: u32, save: bool) void {
    if (s.level() <= to) return;
    const start = s.control.items[to];
    var i = s.trail.items.len;
    while (i > start) {
        i -= 1;
        const l = s.trail.items[i];
        s.values.items[l.index()] = 0;
        s.values.items[l.not().index()] = 0;
        s.reasons.items[l.v] = no_reason;
        if (save) s.saved.items[l.v] = !l.negative;
        s.scores.insert(l.v);
        s.queue.freed(l.v);
    }
    s.trail.shrinkRetainingCapacity(start);
    s.control.shrinkRetainingCapacity(to);
    s.next_propagate = @min(s.next_propagate, start);
}

/// Everything that follows by unit clauses; gives the clause that became false, if one did.
/// The clause `ignore` is passed over.
pub fn propagate(s: *Solver, comptime ignoring: bool, ignore: Ref) Error!?Ref {
    const values = s.values.items;
    const gpa = s.gpaOf();
    var steps: u64 = 0;
    const from = s.next_propagate;
    defer {
        s.stats.steps += steps;
        s.stats.propagations += s.next_propagate - from;
    }
    while (s.next_propagate < s.trail.items.len) {
        const lie = s.trail.items[s.next_propagate].not();
        s.next_propagate += 1;
        var list = s.watch.of(lie);
        steps += 1 + list.len / 8;
        var i: usize = 0;
        var j: usize = 0;
        while (i < list.len) {
            const w = list[i];
            list[j] = w;
            i += 1;
            j += 1;
            const b = w.blocker();
            const bv = values[b.index()];
            if (bv > 0) continue;
            if (ignoring and w.ref == ignore) continue;
            if (w.binary) {
                if (bv < 0) {
                    s.closeGap(lie, list, i, j);
                    return w.ref;
                }
                try s.imply(b, w.ref);
                continue;
            }
            steps += 1;
            const c = s.lits(w.ref);
            const other: Lit = if (c[0] == lie) c[1] else c[0];
            const ov = values[other.index()];
            if (ov > 0) {
                list[j - 1] = .init(w.ref, other, false);
                continue;
            }
            const k = for (c[2..], 2..) |l, k| {
                if (values[l.index()] >= 0) break k;
            } else 0;
            if (k != 0) {
                const l = c[k];
                if (values[l.index()] > 0) {
                    // Whichever is watched, it stays true at least as long as `lie` is false.
                    list[j - 1] = .init(w.ref, l, false);
                    continue;
                }
                c[0] = other;
                c[1] = l;
                c[k] = lie;
                j -= 1;
                try s.watch.push(gpa, l, .init(w.ref, other, false));
                list = s.watch.of(lie);
                continue;
            }
            if (ov < 0) {
                s.closeGap(lie, list, i, j);
                return w.ref;
            }
            try s.imply(other, w.ref);
        }
        s.watch.shrink(lie, j);
    }
    return null;
}

fn closeGap(s: *Solver, l: Lit, list: []Watch, i: usize, j: usize) void {
    std.mem.copyForwards(Watch, list[j..][0 .. list.len - i], list[i..]);
    s.watch.shrink(l, j + list.len - i);
}

// Conflicts.

fn mark(s: *Solver, v: Var, comptime what: []const u8) void {
    const x = &s.seen.items[v];
    if (!x.any()) put(&s.marked, v);
    @field(x, what) = true;
}

fn clearMarks(s: *Solver) void {
    for (s.marked.items) |v| s.seen.items[v] = .{};
    s.marked.clearRetainingCapacity();
    s.antecedents.clearRetainingCapacity();
    s.used_units.clearRetainingCapacity();
}

/// Notes a literal that is false for good, for the proof.
fn useUnit(s: *Solver, v: Var) void {
    if (s.options.proof == null or s.seen.items[v].any()) return;
    s.mark(v, "source");
    put(&s.used_units, v);
}

fn nextStamp(s: *Solver) Error!u32 {
    // Level 0 and one for each variable; assumptions that were true already add levels.
    const need = s.varCount() + s.assumptions.len + 1;
    if (s.stamps.items.len < need) try s.stamps.appendNTimes(s.gpaOf(), 0, need - s.stamps.items.len);
    if (s.stamp == std.math.maxInt(u32)) {
        @memset(s.stamps.items, 0);
        s.stamp = 0;
    }
    s.stamp += 1;
    return s.stamp;
}

/// How many decision levels, less one.
fn glueOf(s: *Solver, c: []const Lit) Error!u26 {
    const now = try s.nextStamp();
    var n: u26 = 0;
    for (c) |l| {
        const x = &s.stamps.items[s.levels.items[l.v]];
        if (x.* != now) n += 1;
        x.* = now;
    }
    return n -| 1;
}

fn usedInConflict(s: *Solver, ref: Ref) Error!void {
    const f = s.flags(ref);
    if (!f.redundant) return;
    if (f.glue > tier1) {
        const g = try s.glueOf(s.lits(ref));
        if (g < f.glue) {
            f.glue = g;
            f.vivified = false;
        }
    }
    f.used = if (f.glue <= tier2) 2 else 1;
}

/// Learns a clause from `conflict`, goes back to where it has one open literal, sets that.
fn analyse(s: *Solver, conflict: Ref) Error!void {
    const now = s.level();
    s.learnt.clearRetainingCapacity();
    put(&s.learnt, Lit.pos(0));
    var open: usize = 0;
    var ref = conflict;
    var at = s.trail.items.len;
    const top = while (true) {
        try s.usedInConflict(ref);
        s.stats.steps += 1;
        for (s.lits(ref)) |q| {
            if (s.levels.items[q.v] == 0) {
                s.useUnit(q.v);
                continue;
            }
            if (s.seen.items[q.v].source) continue;
            s.mark(q.v, "source");
            if (s.levels.items[q.v] == now) open += 1 else put(&s.learnt, q);
        }
        while (true) {
            at -= 1;
            if (s.seen.items[s.trail.items[at].v].source) break;
        }
        const l = s.trail.items[at];
        open -= 1;
        if (open == 0) break l;
        ref = s.reasons.items[l.v];
        put(&s.antecedents, l.v);
    };
    s.learnt.items[0] = top.not();
    s.bumpMarked();
    // Also marks the levels of the clause for `removable`.
    _ = try s.glueOf(s.learnt.items);
    try s.minimise();
    const c = s.learnt.items;
    const glue = try s.glueOf(c);
    s.stats.learnt_literals += c.len;

    try s.hintsFromMarks(conflict);
    s.clearMarks();
    const id = try s.lemma(c);
    s.fast_glue.add(@floatFromInt(glue));
    s.slow_glue.add(@floatFromInt(glue));
    if (c.len == 1) {
        s.backtrack(0);
        s.setUnit(c[0], id);
        return;
    }
    var second: usize = 1;
    for (c[1..], 1..) |l, i| {
        if (s.levels.items[l.v] > s.levels.items[c[second].v]) second = i;
    }
    std.mem.swap(Lit, &c[1], &c[second]);
    s.backtrack(s.levels.items[c[1].v]);
    const new = try s.store(id, c, .{ .redundant = true, .glue = glue, .used = if (glue <= tier2) 2 else 1 });
    try s.attach(new);
    s.set(c[0], new);
}

fn bumpMarked(s: *Solver) void {
    if (s.stable) {
        for (s.marked.items) |v| if (s.levels.items[v] != 0) s.scores.bump(v);
        // Only together with bumps: they are what keeps the step from growing without end.
        s.scores.age();
        return;
    }
    // Oldest first, so that they keep their order at the end of the queue. The order of
    // the marks means nothing to anyone else.
    std.sort.pdq(Var, s.marked.items, &s.queue, struct {
        fn lt(q: *order.Queue, a: Var, b: Var) bool {
            return q.stamp(a) < q.stamp(b);
        }
    }.lt);
    for (s.marked.items) |v| if (s.levels.items[v] != 0) s.queue.bump(v, true);
}

/// Drops the literals that are false because others of the clause are.
fn minimise(s: *Solver) Error!void {
    const c = s.learnt.items;
    var n: usize = 1;
    const resolved = s.antecedents.items.len;
    for (c[1..]) |l| {
        if (s.removable(l.v)) {
            s.seen.items[l.v].removed = true;
            s.stats.minimised_literals += 1;
        } else {
            c[n] = l;
            n += 1;
        }
    }
    if (s.options.proof != null and n != c.len) {
        // `c` was overwritten; the removed ones are among the marked.
        for (0..s.marked.items.len) |i| {
            const v = s.marked.items[i];
            if (s.seen.items[v].removed) s.chain(v);
        }
        var i = resolved;
        while (i < s.antecedents.items.len) : (i += 1) {
            const v = s.antecedents.items[i];
            for (s.lits(s.reasons.items[v])) |q| {
                if (q.v == v) continue;
                const x = s.seen.items[q.v];
                if (s.levels.items[q.v] == 0) s.useUnit(q.v) //
                else if (!x.source) s.chain(q.v);
            }
        }
        std.sort.pdq(Var, s.antecedents.items, s.positions.items, struct {
            fn gt(p: []const u32, a: Var, b: Var) bool {
                return p[a] > p[b];
            }
        }.gt);
    }
    s.learnt.shrinkRetainingCapacity(n);
}

fn chain(s: *Solver, v: Var) void {
    if (s.seen.items[v].chained) return;
    s.mark(v, "chained");
    put(&s.antecedents, v);
}

/// Whether the value of `root` follows from the other literals of the learnt clause.
fn removable(s: *Solver, root: Var) bool {
    if (s.reasons.items[root] == no_reason) return false;
    s.dfs.clearRetainingCapacity();
    put(&s.dfs, Frame{ .v = root, .next = 0 });
    while (s.dfs.items.len != 0) {
        const f = &s.dfs.items[s.dfs.items.len - 1];
        const c = s.lits(s.reasons.items[f.v]);
        if (f.next == 0) s.stats.steps += 1;
        if (f.next == c.len) {
            s.mark(f.v, "removable");
            _ = s.dfs.pop();
            continue;
        }
        const u = c[f.next].v;
        f.next += 1;
        if (u == f.v) continue;
        const l = s.levels.items[u];
        const x = s.seen.items[u];
        if (l == 0 or x.source or x.removable) continue;
        if (x.needed or s.reasons.items[u] == no_reason or s.stamps.items[l] != s.stamp) {
            for (s.dfs.items) |g| s.mark(g.v, "needed");
            return false;
        }
        put(&s.dfs, Frame{ .v = u, .next = 0 });
    }
    return true;
}

/// Hints in the order in which the checker can follow them: what is false for good, then
/// the reasons as they came about, then the clause that is false in the end.
fn hintsFromMarks(s: *Solver, conflict: Ref) Error!void {
    if (s.options.proof == null) return;
    s.hints.clearRetainingCapacity();
    try s.hints.ensureTotalCapacity(s.gpaOf(), s.used_units.items.len + s.antecedents.items.len + 1);
    // zig-lens-ignore: ASSUME-CAPACITY one each, reserved above
    for (s.used_units.items) |v| s.hints.appendAssumeCapacity(s.units.items[v]);
    var i = s.antecedents.items.len;
    while (i > 0) {
        i -= 1;
        // zig-lens-ignore: ASSUME-CAPACITY one each, reserved above
        s.hints.appendAssumeCapacity(s.idOf(s.reasons.items[s.antecedents.items[i]]));
    }
    // zig-lens-ignore: ASSUME-CAPACITY the one more reserved above
    s.hints.appendAssumeCapacity(s.idOf(conflict));
}

/// Puts into `learnt` the clause over decisions alone that `conflict` implies, with `kept`
/// if given, which is the one literal of `conflict` that is true. The hints for it are ready
/// afterwards.
pub fn explain(s: *Solver, conflict: Ref, kept: ?Lit) Error!void {
    s.learnt.clearRetainingCapacity();
    if (kept) |k| {
        put(&s.learnt, k);
        s.mark(k.v, "source");
    }
    s.markOthers(conflict);
    const bottom = if (s.level() == 0) s.trail.items.len else s.control.items[0];
    var at = s.trail.items.len;
    while (at > bottom) {
        at -= 1;
        const l = s.trail.items[at];
        if (!s.seen.items[l.v].source) continue;
        if (kept) |k| if (k.v == l.v) continue;
        const r = s.reasons.items[l.v];
        if (r == no_reason) {
            put(&s.learnt, l.not());
        } else {
            put(&s.antecedents, l.v);
            s.markOthers(r);
        }
    }
    s.stats.steps += (s.trail.items.len - bottom) / 16;
    try s.hintsFromMarks(conflict);
    s.clearMarks();
}

fn markOthers(s: *Solver, ref: Ref) void {
    s.stats.steps += 1;
    for (s.lits(ref)) |q| {
        if (s.levels.items[q.v] == 0) s.useUnit(q.v) //
        else if (!s.seen.items[q.v].source) s.mark(q.v, "source");
    }
}

/// A clause is false on level 0.
pub fn contradict(s: *Solver, conflict: Ref) Error!void {
    std.debug.assert(s.level() == 0);
    s.hints.clearRetainingCapacity();
    if (s.options.proof != null) {
        for (s.lits(conflict)) |l| try s.hint(s.units.items[l.v]);
        try s.hint(s.idOf(conflict));
    }
    s.empty_id = try s.lemma(&.{});
    s.contradiction = true;
}

/// Propagates on level 0; false when that shows a contradiction.
pub fn settle(s: *Solver) Error!bool {
    if (s.contradiction) return false;
    if (try s.propagate(false, 0)) |c| {
        try s.contradict(c);
        return false;
    }
    return true;
}

/// The assumption `a` is false: which ones make it so.
fn blame(s: *Solver, a: Lit) Error!void {
    const gpa = s.gpaOf();
    s.failed.clearRetainingCapacity();
    if (s.levels.items[a.v] == 0) {
        try s.failed.append(gpa, a);
        s.core_id = s.units.items[a.v];
        return;
    }
    const r = s.reasons.items[a.v];
    if (r == no_reason) {
        // Assumed one way and the other: no clause is needed to see that.
        try s.failed.appendSlice(gpa, &.{ a.not(), a });
        s.core_id = 0;
        return;
    }
    try s.explain(r, a.not());
    s.core_id = try s.lemma(s.learnt.items);
    s.core_is_lemma = true;
    for (s.learnt.items) |l| try s.failed.append(gpa, l.not());
}

// Search.

/// Looks for a model in which all of `assumptions` are true. They hold for this call only.
/// The same calls give the same answers, on every machine.
pub fn solve(s: *Solver, assumptions: []const Lit, limits: Limits) Error!Result {
    if (s.spent) return error.Spent;
    var top: usize = 0;
    for (assumptions) |l| top = @max(top, @as(usize, l.v) + 1);
    return s.run(assumptions, top, limits) catch |e| {
        s.spent = true;
        if (e == error.OutOfMemory) return .{ .unknown = .memory };
        return e;
    };
}

fn run(s: *Solver, given_assumptions: []const Lit, vars: usize, limits: Limits) Error!Result {
    try s.reserveVars(vars);
    // A copy: they may be the core of the last call.
    s.assumed.clearRetainingCapacity();
    try s.assumed.appendSlice(s.gpaOf(), given_assumptions);
    const assumptions = s.assumed.items;
    s.model.clearRetainingCapacity();
    if (s.core_is_lemma) {
        for (s.failed.items) |*l| l.* = l.not();
        if (s.options.proof) |p| try p.delete(s.core_id, s.failed.items);
        s.core_is_lemma = false;
    }
    s.failed.clearRetainingCapacity();
    s.core_id = 0;
    s.backtrack(0);
    try s.takeIn();
    for (assumptions) |l| {
        if (s.states.items[l.v] == .eliminated) try simplify.restore(s, l.v);
        s.frozen.items[l.v] = true;
    }
    s.assumptions = assumptions;
    defer s.assumptions = &.{};
    s.limits = .{
        .conflicts = s.stats.conflicts +| limits.conflicts,
        .steps = s.stats.steps +| limits.steps,
    };
    const r = try s.search();
    if (r == .sat) try s.takeModel();
    if (r == .unsat and s.contradiction) s.core_id = s.empty_id;
    s.backtrack(0);
    if (s.options.single_shot) s.spent = true;
    return r;
}

/// Set once a limit of the present call is reached.
pub fn exhausted(s: *const Solver) ?Unknown {
    if (s.stats.conflicts >= s.limits.conflicts) return .conflicts;
    if (s.stats.steps >= s.limits.steps) return .steps;
    return null;
}

fn search(s: *Solver) Error!Result {
    if (!try s.settle()) return .unsat;
    if (s.mode_changes == 0 and s.stats.conflicts == 0) s.mode_steps = s.stats.steps;
    var before = s.stats.steps;
    while (true) {
        if (try s.propagate(false, 0)) |conflict| {
            s.stats.conflicts += 1;
            if (s.level() == 0) {
                try s.contradict(conflict);
                return .unsat;
            }
            s.notePhases(s.control.items[s.level() - 1]);
            try s.analyse(conflict);
            if (s.exhausted()) |why| return .{ .unknown = why };
            continue;
        }
        if (s.exhausted()) |why| return .{ .unknown = why };
        if (s.trail.items.len + s.n_eliminated == s.varCount()) {
            // Assumptions beyond the last level were never looked at, but have values.
            for (s.assumptions) |a| if (s.valueOf(a) < 0) {
                try s.blame(a);
                return .unsat;
            };
            return .sat;
        }
        if (s.restartDue()) {
            s.restart();
            continue;
        }
        const c = s.stats.conflicts;
        if (c >= s.reduce_at) try s.reduce();
        if (c >= s.rephase_at) s.rephase();
        if (s.options.inprocess and (c >= s.probe_at or c >= s.simplify_at)) {
            s.search_steps += s.stats.steps - before;
            s.backtrack(0);
            if (!try s.inprocess()) return .unsat;
            before = s.stats.steps;
            continue;
        }
        const at = s.level();
        if (at < s.assumptions.len) {
            const a = s.assumptions[at];
            const v = s.valueOf(a);
            if (v < 0) {
                try s.blame(a);
                return .unsat;
            }
            if (v > 0) try s.control.append(s.gpaOf(), @intCast(s.trail.items.len)) else try s.decide(a);
            continue;
        }
        s.stats.decisions += 1;
        const v = s.pick();
        const t = if (s.stable) s.target.items[v] else 0;
        const positive = if (t != 0) t > 0 else s.saved.items[v];
        try s.decide(if (positive) .pos(v) else .neg(v));
    }
}

fn pick(s: *Solver) Var {
    if (s.stable) {
        while (s.scores.first()) |v| {
            if (s.valueOf(.pos(v)) == 0 and s.states.items[v] == .active) return v;
            s.scores.pop();
        }
        unreachable;
    }
    var v = s.queue.search;
    while (s.valueOf(.pos(@intCast(v))) != 0) v = s.queue.links.items[v].prev;
    s.queue.search = v;
    return @intCast(v);
}

fn restartDue(s: *Solver) bool {
    if (s.level() <= s.assumptions.len) return false;
    const c = s.stats.conflicts;
    if (s.stable) return c >= s.stable_restart_at;
    return c >= s.restart_at and s.fast_glue.get() > 1.1 * s.slow_glue.get();
}

fn restart(s: *Solver) void {
    s.stats.restarts += 1;
    s.notePhases(s.trail.items.len);
    // The assumptions would only be made again.
    s.backtrack(@intCast(@min(s.level(), s.assumptions.len)));
    s.restart_at = s.stats.conflicts + 2;
    if (s.stable) s.stable_restart_at = s.stats.conflicts + 1024 * s.luby.next();
    if (s.options.decide == .alternate) s.changeMode();
}

/// Turns between many restarts and few. The first turn is counted in conflicts, the others
/// in steps, so that both get the same share of the work.
fn changeMode(s: *Solver) void {
    if (s.mode_changes == 0) {
        if (s.stats.conflicts < s.mode_conflicts) return;
        s.mode_length = @max(1000, s.stats.steps - s.mode_steps);
    } else if (s.stats.steps < s.mode_steps + s.mode_length * ((s.mode_changes + 2) / 2) * ((s.mode_changes + 2) / 2)) return;
    s.mode_changes += 1;
    s.mode_steps = s.stats.steps;
    s.stable = !s.stable;
    if (s.stable) {
        s.luby = .{};
        s.stable_restart_at = s.stats.conflicts + 1024 * s.luby.next();
        s.target_size = 0;
    }
}

/// The first `n` values of the trail led to no conflict: remember the largest such set.
fn notePhases(s: *Solver, n: usize) void {
    if (!s.stable) return;
    if (n > s.target_size) {
        for (s.trail.items[0..n]) |l| s.target.items[l.v] = if (l.negative) -1 else 1;
        s.target_size = n;
    }
    if (n > s.best_size) {
        for (s.trail.items[0..n]) |l| s.best.items[l.v] = if (l.negative) -1 else 1;
        s.best_size = n;
    }
}

fn rephase(s: *Solver) void {
    s.backtrack(@intCast(@min(s.level(), s.assumptions.len)));
    const Kind = enum { original, inverted, flipped, best };
    const kind: Kind = switch (s.rephased) {
        0 => .original,
        1 => .inverted,
        else => |n| ([_]Kind{ .best, .flipped, .best, .original, .best, .inverted })[@intCast((n - 2) % 6)],
    };
    for (s.saved.items, s.best.items) |*p, b| switch (kind) {
        .original => p.* = s.options.phase,
        .inverted => p.* = !s.options.phase,
        .flipped => p.* = !p.*,
        .best => if (b != 0) {
            p.* = b > 0;
        },
    };
    @memset(s.target.items, 0);
    s.target_size = 0;
    s.best_size = 0;
    s.rephased += 1;
    s.rephase_at = s.stats.conflicts + 1000 * (s.rephased + 1);
}

/// Throws away three quarters of the learnt clauses that did not prove useful.
fn reduce(s: *Solver) Error!void {
    const gpa = s.gpaOf();
    s.stats.reductions += 1;
    s.reduce_at = s.stats.conflicts + s.reduce_interval * (s.stats.reductions + 1);
    s.markReasons();
    var victims: std.ArrayList(Ref) = .empty;
    defer victims.deinit(gpa);
    for (s.clauses.items) |ref| {
        const f = s.flags(ref);
        if (!f.redundant or f.reason or f.glue <= tier1 or s.lits(ref).len == 2) continue;
        if (f.used != 0) {
            f.used -= 1;
            continue;
        }
        try victims.append(gpa, ref);
    }
    std.sort.pdq(Ref, victims.items, s, struct {
        fn worse(x: *Solver, a: Ref, b: Ref) bool {
            const fa = x.flags(a);
            const fb = x.flags(b);
            if (fa.glue != fb.glue) return fa.glue > fb.glue;
            const la = x.lits(a).len;
            const lb = x.lits(b).len;
            return if (la != lb) la > lb else a < b;
        }
    }.worse);
    for (victims.items[0 .. victims.items.len * 3 / 4]) |ref| try s.discard(ref, true);
    s.stats.steps += s.arena.items.len / 16;
    try s.collect();
}

/// On level 0. False when it shows a contradiction.
fn inprocess(s: *Solver) Error!bool {
    if (!try s.settle()) return false;
    const c = s.stats.conflicts;
    // Work is measured against the search, so that neither can starve the other.
    if (c >= s.simplify_at) {
        const start = s.stats.steps;
        const allowed = s.search_steps / 5 + 20 * s.arena.items.len / 16 + 1_000_000;
        if (!try simplify.run(s, allowed -| s.simplify_steps)) return false;
        s.simplify_steps += s.stats.steps - start;
        s.simplified += 1;
        s.simplify_at = s.stats.conflicts + 4000 * (s.simplified + 1);
    }
    if (c >= s.probe_at) {
        const start = s.stats.steps;
        const allowed = s.search_steps / 5 + 100_000;
        if (!try vivify.run(s, allowed -| s.probe_steps)) return false;
        s.probe_steps += s.stats.steps - start;
        s.probed += 1;
        s.probe_at = s.stats.conflicts + 2000 * (s.probed + 1);
    }
    return true;
}

// Answers.

fn takeModel(s: *Solver) Error!void {
    const gpa = s.gpaOf();
    try s.model.ensureTotalCapacity(gpa, s.varCount());
    // zig-lens-ignore: ASSUME-CAPACITY reserved above
    for (0..s.varCount()) |v| s.model.appendAssumeCapacity(s.valueOf(.pos(@intCast(v))) > 0);
    s.extension.complete(s.model.items);
    if (s.options.check_models) {
        const g = s.given.items;
        var at: usize = 0;
        while (at < g.len) {
            const c: []const Lit = @ptrCast(g[at + 1 ..][0..g[at]]);
            at += 1 + c.len;
            for (c) |l| {
                if (s.model.items[l.v] != l.negative) break;
            } else return error.WrongModel;
        }
        for (s.assumptions) |l| if (s.model.items[l.v] == l.negative) return error.WrongModel;
    }
}

/// After `sat`, until the next clause or call of `solve`: whether `l` is true in the model.
/// False for a variable that did not exist then.
pub fn value(s: *const Solver, l: Lit) bool {
    return (l.v < s.model.items.len and s.model.items[l.v]) != l.negative;
}

/// After `unsat`: assumptions that cannot all be true. Not always the smallest such set.
pub fn core(s: *const Solver) []const Lit {
    return s.failed.items;
}

/// After `unsat`: the number of the proof's clause that says so. It has the opposites of
/// `core`, or some of them, and stays until the next call. 0 when an assumption was made both ways.
pub fn coreId(s: *const Solver) u64 {
    return s.core_id;
}
