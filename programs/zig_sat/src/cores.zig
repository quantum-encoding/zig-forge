//! Smaller sets of assumptions that cannot all be true.

const std = @import("std");
const Lit = @import("types.zig").Lit;
const Solver = @import("Solver.zig");

/// Conflicts for each question whether one literal can be spared.
const patience = 1000;

/// Takes out of `core`, for which `solve` gave `unsat`, what the solver finds superfluous in
/// a short time. Null when done: `s.core()` and `s.coreId()` are about the new core then.
/// Otherwise a limit was reached, and `core` is still one.
pub fn shrink(gpa: std.mem.Allocator, s: *Solver, core: *std.ArrayList(Lit), until: Solver.Limits) Solver.Error!?Solver.Unknown {
    var fixed: usize = 0;
    var current = true;
    // Those before `fixed` were needed when they were tried, or that was not found out.
    while (fixed < core.items.len and core.items.len > 1) {
        const l = core.orderedRemove(core.items.len - 1);
        const limits = left(s, until);
        switch (try s.solve(core.items, .{ .conflicts = @min(patience, limits.conflicts), .steps = limits.steps })) {
            .unsat => {
                try keep(gpa, core, s.core(), &fixed);
                current = true;
            },
            .sat, .unknown => {
                // zig-lens-ignore: ASSUME-CAPACITY room is left from the removal
                core.insertAssumeCapacity(0, l);
                fixed += 1;
                current = false;
                if (s.stats.conflicts >= until.conflicts) return .conflicts;
                if (s.stats.steps >= until.steps) return .steps;
                if (s.spent) return .memory;
            },
        }
    }
    if (!current) switch (try s.solve(core.items, left(s, until))) {
        .unsat => {
            core.clearRetainingCapacity();
            try core.appendSlice(gpa, s.core());
        },
        .unknown => |why| return why,
        .sat => unreachable,
    };
    return null;
}

/// Only what is in `smaller` stays, in the same order.
fn keep(gpa: std.mem.Allocator, core: *std.ArrayList(Lit), smaller: []const Lit, fixed: *usize) !void {
    var set: std.AutoHashMapUnmanaged(Lit, void) = .empty;
    defer set.deinit(gpa);
    for (smaller) |l| try set.put(gpa, l, {});
    var n: usize = 0;
    var still: usize = 0;
    for (core.items, 0..) |l, i| if (set.contains(l)) {
        core.items[n] = l;
        n += 1;
        if (i < fixed.*) still += 1;
    };
    fixed.* = still;
    core.shrinkRetainingCapacity(n);
}

pub fn left(s: *const Solver, until: Solver.Limits) Solver.Limits {
    return .{ .conflicts = until.conflicts -| s.stats.conflicts, .steps = until.steps -| s.stats.steps };
}

test "only what is needed remains" {
    const gpa = std.testing.allocator;
    var s: Solver = .init(gpa, .{});
    defer s.deinit();
    // 0 to 9 in a chain; the chain breaks when 0 and 9 are assumed against each other.
    for (0..9) |i| try s.addClause(&.{ .neg(@intCast(i)), .pos(@intCast(i + 1)) });
    var core: std.ArrayList(Lit) = .empty;
    defer core.deinit(gpa);
    for ([_]Lit{ .pos(20), .pos(0), .pos(4), .neg(9), .neg(21) }) |l| try core.append(gpa, l);
    try std.testing.expectEqual(.unsat, try s.solve(core.items, .{}));
    try std.testing.expectEqual(null, try shrink(gpa, &s, &core, .{}));
    try std.testing.expectEqual(2, core.items.len);
    try std.testing.expectEqual(2, s.core().len);
}

test "no literal of a small core can be spared" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0);
    const r = prng.random();
    var several: usize = 0;
    for (0..400) |_| {
        var s: Solver = .init(gpa, .{});
        defer s.deinit();
        for (0..r.intRangeAtMost(usize, 10, 50)) |_| {
            var c: [3]Lit = undefined;
            for (&c) |*l| l.* = .{ .v = r.uintLessThan(u31, 14), .negative = r.boolean() };
            try s.addClause(&c);
        }
        var core: std.ArrayList(Lit) = .empty;
        defer core.deinit(gpa);
        for (0..14) |v| try core.append(gpa, .{ .v = @intCast(v), .negative = r.boolean() });
        r.shuffle(Lit, core.items);
        if (try s.solve(core.items, .{}) != .unsat) continue;
        // Not what `solve` left, which is small already.
        try std.testing.expectEqual(null, try shrink(gpa, &s, &core, .{}));
        try std.testing.expectEqual(.unsat, try s.solve(core.items, .{}));
        if (core.items.len > 2) several += 1;
        for (0..core.items.len) |i| {
            var less = try core.clone(gpa);
            defer less.deinit(gpa);
            _ = less.orderedRemove(i);
            // One literal alone is not tried.
            if (less.items.len != 0) try std.testing.expectEqual(.sat, try s.solve(less.items, .{}));
        }
    }
    try std.testing.expect(several > 50);
}
