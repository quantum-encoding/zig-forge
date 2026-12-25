//! Checks a proof step by step as it is made or read. It shares nothing with the solver but
//! the literals and does as little as it can: a lemma holds when, with all its literals
//! assumed false, the clauses named in its hints each leave one literal in turn and the
//! last one leaves none. Such a lemma follows from the clauses there are.
//!
//! `addRat` also takes the other kind of step that LRAT has, resolution asymmetric
//! tautologies. Those only keep the clauses satisfiable if they were, so after one of them
//! no more originals may come and `refutes` says nothing about an earlier clause.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const Lit = types.Lit;
const proof = @import("proof.zig");
const Checker = @This();

gpa: Allocator,
literals: std.ArrayList(Lit) = .empty,
/// Literals of deleted clauses.
holes: usize = 0,
clauses: std.AutoHashMapUnmanaged(u64, Span) = .empty,
/// By literal: false in the present step when equal to `step`.
falsified: std.ArrayList(u32) = .empty,
step: u32 = 0,
/// Literals that a part of a RAT step made false, to be undone after it.
trail: std.ArrayList(Lit) = .empty,
/// The empty clause is among the clauses, so they have no model.
refuted: bool = false,
lemmas: u64 = 0,
/// Why the last call failed, and for which clause.
failure: ?Failure = null,

const Span = struct { start: usize, len: u32 };

pub const Failure = struct { id: u64, why: Reason };
pub const Reason = enum {
    out_of_memory,
    number_taken,
    no_such_clause,
    hint_not_found,
    /// A clause in the hints has two literals that are not false, or a true one.
    hint_not_unit,
    /// All hints were followed and no clause became false.
    no_conflict,
    /// A clause with the opposite of the first literal has no part in the hints of a RAT
    /// step, or a part names a clause without it.
    resolvent_missing,
    /// The clause to delete has other literals.
    other_literals,

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .out_of_memory => "out of memory",
            .number_taken => "the number is taken",
            .no_such_clause => "no such clause",
            .hint_not_found => "a hint names no clause",
            .hint_not_unit => "a hint names a clause that leaves more than one literal",
            .no_conflict => "the hints lead to no conflict",
            .resolvent_missing => "the hints do not go through all clauses with the opposite of the first literal",
            .other_literals => "the clause to delete has other literals",
        };
    }
};

pub const Error = error{BadProof};

pub fn init(gpa: Allocator) Checker {
    return .{ .gpa = gpa };
}

pub fn deinit(c: *Checker) void {
    c.literals.deinit(c.gpa);
    c.clauses.deinit(c.gpa);
    c.falsified.deinit(c.gpa);
    c.trail.deinit(c.gpa);
    c.* = undefined;
}

fn fail(c: *Checker, id: u64, why: Reason) Error {
    c.failure = .{ .id = id, .why = why };
    return error.BadProof;
}

/// A clause that is given and needs no reason.
pub fn addOriginal(c: *Checker, id: u64, lits: []const Lit) Error!void {
    if (id == 0 or c.clauses.contains(id)) return c.fail(id, .number_taken);
    try c.add(id, lits);
}

pub fn addLemma(c: *Checker, id: u64, lits: []const Lit, hints: []const u64) Error!void {
    try c.begin(id, lits);
    if (!try c.follow(id, u64, hints)) return c.fail(id, .no_conflict);
    c.lemmas += 1;
    try c.add(id, lits);
}

/// Hints as LRAT writes them. After those that hold for all of the lemma, there is a part
/// for each clause with the opposite of the first literal: its number, negated, and the hints
/// that show the resolvent of the two.
pub fn addRat(c: *Checker, id: u64, lits: []const Lit, hints: []const i64) Error!void {
    try c.begin(id, lits);
    var at = part(hints, 0);
    if (!try c.follow(id, i64, hints[0..at])) {
        if (lits.len == 0) return c.fail(id, .no_conflict);
        const turned = lits[0].not();
        var parts: usize = 0;
        var before: i64 = 0;
        while (at < hints.len) {
            const other = -%hints[at];
            // Going up, so that none is counted twice.
            if (other <= before) return c.fail(id, .resolvent_missing);
            before = other;
            const end = part(hints, at + 1);
            defer at = end;
            const x = c.clauses.get(@intCast(other)) orelse return c.fail(id, .hint_not_found);
            c.trail.clearRetainingCapacity();
            defer for (c.trail.items) |l| {
                c.falsified.items[l.index()] = 0;
            };
            var with = false;
            // A literal of the lemma turned round, or of a clause that must be true: then
            // the resolvent holds without more.
            var holds = false;
            for (c.literals.items[x.start..][0..x.len]) |l| {
                if (l == turned) with = true //
                else if (c.falsified.items[l.not().index()] == c.step) holds = true //
                else try c.falsify(id, l);
            }
            if (!with) return c.fail(id, .resolvent_missing);
            parts += 1;
            if (!holds and !try c.follow(id, i64, hints[at + 1 .. end])) return c.fail(id, .no_conflict);
        }
        var it = c.clauses.valueIterator();
        while (it.next()) |x| {
            if (std.mem.indexOfScalar(u32, @ptrCast(c.literals.items[x.start..][0..x.len]), turned.index()) == null) continue;
            if (parts == 0) return c.fail(id, .resolvent_missing);
            parts -= 1;
        }
    }
    c.lemmas += 1;
    try c.add(id, lits);
}

fn part(hints: []const i64, from: usize) usize {
    for (hints[from..], from..) |h, i| if (h < 0) return i;
    return hints.len;
}

/// Assumes the lemma false.
fn begin(c: *Checker, id: u64, lits: []const Lit) Error!void {
    if (id == 0 or c.clauses.contains(id)) return c.fail(id, .number_taken);
    try c.room(id, lits);
    c.nextStep();
    for (lits) |l| c.falsified.items[l.index()] = c.step;
}

fn nextStep(c: *Checker) void {
    if (c.step == std.math.maxInt(u32)) {
        @memset(c.falsified.items, 0);
        c.step = 0;
    }
    c.step += 1;
}

fn falsify(c: *Checker, id: u64, l: Lit) Error!void {
    if (c.falsified.items[l.index()] == c.step) return;
    c.falsified.items[l.index()] = c.step;
    c.trail.append(c.gpa, l) catch return c.fail(id, .out_of_memory);
}

/// True when a clause of the hints became false.
fn follow(c: *Checker, id: u64, comptime T: type, hints: []const T) Error!bool {
    const f = c.falsified.items;
    for (hints) |h| {
        const x = c.clauses.get(@intCast(h)) orelse return c.fail(id, .hint_not_found);
        var open: ?Lit = null;
        for (c.literals.items[x.start..][0..x.len]) |l| {
            if (f[l.index()] == c.step) continue;
            // The same literal twice is one literal.
            if (open != null and open.? != l) return c.fail(id, .hint_not_unit);
            open = l;
        }
        const l = open orelse return true;
        // Already true: this clause adds nothing, so the hints are not what they claim.
        if (f[l.not().index()] == c.step) return c.fail(id, .hint_not_unit);
        try c.falsify(id, l.not());
    }
    return false;
}

pub fn remove(c: *Checker, id: u64, lits: ?[]const Lit) Error!void {
    const x = c.clauses.get(id) orelse return c.fail(id, .no_such_clause);
    if (lits) |given| {
        // Same length and nothing that the other has not: enough to see a mix-up.
        const have = c.literals.items[x.start..][0..x.len];
        if (given.len != have.len) return c.fail(id, .other_literals);
        try c.room(id, given);
        c.nextStep();
        for (given) |l| c.falsified.items[l.index()] = c.step;
        for (have) |l| if (c.falsified.items[l.index()] != c.step) return c.fail(id, .other_literals);
    }
    _ = c.clauses.remove(id);
    c.holes += x.len;
    if (c.holes > 1 << 16 and c.holes > c.literals.items.len / 2) c.compact() catch return c.fail(id, .out_of_memory);
}

/// Whether clause `id` says that not all of `core` can be true. An empty clause does.
pub fn refutes(c: *const Checker, id: u64, core: []const Lit) bool {
    const x = c.clauses.get(id) orelse return false;
    for (c.literals.items[x.start..][0..x.len]) |l| {
        for (core) |a| {
            if (a == l.not()) break;
        } else return false;
    }
    return true;
}

/// Both `l` and its opposite can be marked for all literals afterwards.
fn room(c: *Checker, id: u64, lits: []const Lit) Error!void {
    var top: usize = 0;
    for (lits) |l| top = @max(top, 2 * (@as(usize, l.v) + 1));
    if (top > c.falsified.items.len)
        c.falsified.appendNTimes(c.gpa, 0, top - c.falsified.items.len) catch return c.fail(id, .out_of_memory);
}

fn add(c: *Checker, id: u64, lits: []const Lit) Error!void {
    try c.room(id, lits);
    const start = c.literals.items.len;
    c.literals.appendSlice(c.gpa, lits) catch return c.fail(id, .out_of_memory);
    c.clauses.put(c.gpa, id, .{ .start = start, .len = @intCast(lits.len) }) catch return c.fail(id, .out_of_memory);
    if (lits.len == 0) c.refuted = true;
}

fn compact(c: *Checker) Allocator.Error!void {
    var new: std.ArrayList(Lit) = try .initCapacity(c.gpa, c.literals.items.len - c.holes);
    var it = c.clauses.valueIterator();
    while (it.next()) |x| {
        const start = new.items.len;
        // zig-lens-ignore: ASSUME-CAPACITY the size of all clauses that are left
        new.appendSliceAssumeCapacity(c.literals.items[x.start..][0..x.len]);
        x.start = start;
    }
    c.literals.deinit(c.gpa);
    c.literals = new;
    c.holes = 0;
}

pub fn sink(c: *Checker) proof.Sink {
    return .of(Checker, c);
}
pub fn original(c: *Checker, id: u64, lits: []const Lit) proof.Error!void {
    c.addOriginal(id, lits) catch return error.ProofFailed;
}
pub fn lemma(c: *Checker, id: u64, lits: []const Lit, hints: []const u64) proof.Error!void {
    c.addLemma(id, lits, hints) catch return error.ProofFailed;
}
pub fn delete(c: *Checker, id: u64, lits: []const Lit) proof.Error!void {
    c.remove(id, lits) catch return error.ProofFailed;
}

fn testLits(comptime ns: []const i32) [ns.len]Lit {
    var r: [ns.len]Lit = undefined;
    for (&r, ns) |*l, n| l.* = Lit.fromDimacs(n).?;
    return r;
}

test "RAT steps that leave something out" {
    var c: Checker = .init(std.testing.allocator);
    defer c.deinit();
    try c.addOriginal(1, &testLits(&.{ -3, 1 }));
    try c.addOriginal(2, &testLits(&.{ -3, 2 }));
    try c.addOriginal(3, &testLits(&.{ 4, 2 }));
    // "3 or -1 or -2" defines 3 as "1 and 2": blocked with both clauses that have -3.
    const lemma_ = testLits(&.{ 3, -1, -2 });
    const bad = [_]struct { []const i64, Reason }{
        .{ &.{}, .resolvent_missing },
        .{ &.{-1}, .resolvent_missing },
        .{ &.{ -1, -1 }, .resolvent_missing },
        .{ &.{ -2, -1 }, .resolvent_missing },
        .{ &.{ -1, -3 }, .resolvent_missing },
        .{ &.{ -1, -2, -3 }, .resolvent_missing },
        .{ &.{ -1, -9 }, .hint_not_found },
        .{ &.{std.math.minInt(i64)}, .resolvent_missing },
    };
    for (bad) |b| {
        try std.testing.expectError(error.BadProof, c.addRat(9, &lemma_, b[0]));
        try std.testing.expectEqual(b[1], c.failure.?.why);
    }
    try std.testing.expectError(error.BadProof, c.addLemma(9, &lemma_, &.{ 1, 2 }));
    try std.testing.expectError(error.BadProof, c.addRat(9, &testLits(&.{3}), &.{ -1, -2 }));
    try std.testing.expectEqual(.no_conflict, c.failure.?.why);
    try std.testing.expectError(error.BadProof, c.addRat(9, &.{}, &.{ -1, -2 }));
    try c.addRat(9, &lemma_, &.{ -1, -2 });
}

test "what is not proved is refused" {
    var c: Checker = .init(std.testing.allocator);
    defer c.deinit();
    try c.addOriginal(1, &testLits(&.{ 1, 2 }));
    try c.addOriginal(2, &testLits(&.{ 1, -2 }));
    try c.addOriginal(3, &testLits(&.{ -1, 3, 4 }));
    const bad = [_]struct { u64, []const Lit, []const u64, Reason }{
        .{ 2, &testLits(&.{1}), &.{ 1, 2 }, .number_taken },
        .{ 0, &testLits(&.{1}), &.{ 1, 2 }, .number_taken },
        .{ 9, &testLits(&.{1}), &.{1}, .no_conflict },
        .{ 9, &testLits(&.{1}), &.{}, .no_conflict },
        .{ 9, &testLits(&.{1}), &.{ 1, 7 }, .hint_not_found },
        .{ 9, &testLits(&.{1}), &.{ 1, 1, 2 }, .hint_not_unit },
        .{ 9, &testLits(&.{-1}), &.{3}, .hint_not_unit },
        .{ 9, &.{}, &.{ 1, 2 }, .hint_not_unit },
        .{ 9, &testLits(&.{2}), &.{ 1, 2 }, .hint_not_unit },
    };
    for (bad) |b| {
        try std.testing.expectError(error.BadProof, c.addLemma(b[0], b[1], b[2]));
        try std.testing.expectEqual(b[3], c.failure.?.why);
    }
    try c.addLemma(4, &testLits(&.{1}), &.{ 1, 2 });
    try std.testing.expect(!c.refuted);
    try std.testing.expect(c.refutes(4, &testLits(&.{ 5, -1 })));
    try std.testing.expect(!c.refutes(4, &testLits(&.{ 5, 1 })));
    try std.testing.expect(!c.refutes(5, &testLits(&.{-1})));
    try std.testing.expectError(error.BadProof, c.remove(4, &testLits(&.{2})));
    try std.testing.expectError(error.BadProof, c.remove(4, &testLits(&.{ 1, 2 })));
    try c.remove(4, &testLits(&.{1}));
    try std.testing.expectError(error.BadProof, c.remove(4, null));
}
