//! Literals, and the limits on what the solver takes.

const std = @import("std");

pub const Var = u31;

/// Variables are numbered from 0; DIMACS numbers them from 1.
pub const max_vars = 1 << 28;
/// Literals of one clause.
pub const max_clause = 1 << 24;

pub const Lit = packed struct(u32) {
    negative: bool,
    v: Var,

    pub fn pos(v: Var) Lit {
        return .{ .negative = false, .v = v };
    }

    pub fn neg(v: Var) Lit {
        return .{ .negative = true, .v = v };
    }

    pub fn not(l: Lit) Lit {
        return .{ .negative = !l.negative, .v = l.v };
    }

    /// A dense number: twice the variable, plus one when negated.
    pub fn index(l: Lit) u32 {
        return @bitCast(l);
    }

    /// Null for 0 and for a variable beyond `max_vars`.
    pub fn fromDimacs(n: i64) ?Lit {
        if (n == 0 or @abs(n) > max_vars) return null;
        return .{ .negative = n < 0, .v = @intCast(@abs(n) - 1) };
    }

    pub fn toDimacs(l: Lit) i32 {
        const n = @as(i32, l.v) + 1;
        return if (l.negative) -n else n;
    }

    pub fn lessThan(_: void, a: Lit, b: Lit) bool {
        return a.index() < b.index();
    }
};

test "literals and DIMACS numbers" {
    try std.testing.expectEqual(null, Lit.fromDimacs(0));
    try std.testing.expectEqual(null, Lit.fromDimacs(max_vars + 1));
    try std.testing.expectEqual(null, Lit.fromDimacs(std.math.minInt(i64)));
    for ([_]i32{ 1, -1, 7, -7, max_vars, -max_vars }) |n| try std.testing.expectEqual(n, Lit.fromDimacs(n).?.toDimacs());
    try std.testing.expectEqual(Lit.neg(3), Lit.pos(3).not());
}
