//! "At most k of these are true" as clauses. A literal that is named twice counts twice.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Lit = @import("types.zig").Lit;
const Solver = @import("Solver.zig");
const Error = Solver.Error;

pub fn atMost(s: *Solver, gpa: Allocator, lits: []const Lit, k: usize) Error!void {
    if (k >= lits.len) return;
    if (k == 0) {
        for (lits) |l| try s.addClause(&.{l.not()});
        return;
    }
    if (k == 1 and lits.len <= 5) {
        for (lits, 0..) |a, i| for (lits[0..i]) |b| try s.addClause(&.{ a.not(), b.not() });
        return;
    }
    var t: Totalizer = try .init(gpa, lits);
    defer t.deinit(gpa);
    try s.addClause(&.{(try t.moreThan(gpa, s, k)).?.not()});
}

pub fn atLeast(s: *Solver, gpa: Allocator, lits: []const Lit, k: usize) Error!void {
    if (k == 0) return;
    if (k > lits.len) return s.addClause(&.{});
    if (k == 1) return s.addClause(lits);
    const others = try gpa.alloc(Lit, lits.len);
    defer gpa.free(others);
    for (others, lits) |*o, l| o.* = l.not();
    try atMost(s, gpa, others, lits.len - k);
}

pub fn exactly(s: *Solver, gpa: Allocator, lits: []const Lit, k: usize) Error!void {
    try atLeast(s, gpa, lits, k);
    try atMost(s, gpa, lits, k);
}

/// Counts in unary (Bailleux and Boufkhad, "Efficient CNF Encoding of Boolean Cardinality
/// Constraints", CP 2003), only as far as somebody asks (Martins et al., "Incremental
/// Cardinality Constraints for MaxSAT", CP 2014).
pub const Totalizer = struct {
    /// The inputs first, then each node after its two children. The last is the root.
    nodes: std.ArrayList(Node) = .empty,

    const Node = struct {
        /// The i-th is true when more than i inputs below are.
        out: std.ArrayList(Lit) = .empty,
        inputs: usize = 1,
        a: usize = 0,
        b: usize = 0,
    };

    pub fn init(gpa: Allocator, lits: []const Lit) Error!Totalizer {
        std.debug.assert(lits.len != 0);
        var t: Totalizer = .{};
        errdefer t.deinit(gpa);
        try t.nodes.ensureTotalCapacityPrecise(gpa, 2 * lits.len - 1);
        for (lits) |l| {
            var n: Node = .{};
            try n.out.append(gpa, l);
            // zig-lens-ignore: ASSUME-CAPACITY 2n - 1 nodes and `new` literals reserved above
            t.nodes.appendAssumeCapacity(n);
        }
        var at: usize = 0;
        // zig-lens-ignore: ASSUME-CAPACITY 2n - 1 nodes and `new` literals reserved above
        while (at + 1 < t.nodes.items.len) : (at += 2) t.nodes.appendAssumeCapacity(.{
            .a = at,
            .b = at + 1,
            .inputs = t.nodes.items[at].inputs + t.nodes.items[at + 1].inputs,
        });
        return t;
    }

    pub fn deinit(t: *Totalizer, gpa: Allocator) void {
        for (t.nodes.items) |*n| n.out.deinit(gpa);
        t.nodes.deinit(gpa);
        t.* = undefined;
    }

    /// A literal that is true when more than `k` inputs are, and may be true otherwise. Null
    /// when there are not so many inputs.
    pub fn moreThan(t: *Totalizer, gpa: Allocator, s: *Solver, k: usize) Error!?Lit {
        const nodes = t.nodes.items;
        const root = &nodes[nodes.len - 1];
        if (k >= root.inputs) return null;
        if (k >= root.out.items.len) for (nodes) |*n| {
            const old = n.out.items.len;
            const new = @min(n.inputs, k + 1);
            if (new <= old) continue;
            try n.out.ensureTotalCapacity(gpa, new);
            for (old..new) |i| {
                const o: Lit = .pos(try s.newVar());
                // zig-lens-ignore: ASSUME-CAPACITY 2n - 1 nodes and `new` literals reserved above
                n.out.appendAssumeCapacity(o);
                if (i != 0) try s.addClause(&.{ o.not(), n.out.items[i - 1] });
            }
            const a = nodes[n.a].out.items;
            const b = nodes[n.b].out.items;
            // i of the one side and j of the other make i + j.
            for (0..@min(a.len, new) + 1) |i| {
                // Sums up to `old` are there already.
                var j = (old + 1) -| i;
                while (j <= @min(b.len, new - i)) : (j += 1) {
                    var c: [3]Lit = undefined;
                    var len: usize = 0;
                    if (i != 0) {
                        c[len] = a[i - 1].not();
                        len += 1;
                    }
                    if (j != 0) {
                        c[len] = b[j - 1].not();
                        len += 1;
                    }
                    c[len] = n.out.items[i + j - 1];
                    try s.addClause(c[0 .. len + 1]);
                }
            }
        };
        return root.out.items[k];
    }
};

test "every count of up to seven, with every bound" {
    const gpa = std.testing.allocator;
    const Kind = enum { most, least, exact };
    for (1..8) |n| for (0..n + 2) |k| for ([_]Kind{ .most, .least, .exact }) |kind| {
        var s: Solver = .init(gpa, .{});
        defer s.deinit();
        try s.reserveVars(n);
        var lits: [7]Lit = undefined;
        // Some negated.
        for (lits[0..n], 0..) |*l, i| l.* = .{ .v = @intCast(i), .negative = i % 3 == 1 };
        switch (kind) {
            .most => try atMost(&s, gpa, lits[0..n], k),
            .least => try atLeast(&s, gpa, lits[0..n], k),
            .exact => try exactly(&s, gpa, lits[0..n], k),
        }
        for (0..@as(usize, 1) << @intCast(n)) |x| {
            var assumed: [7]Lit = undefined;
            for (assumed[0..n], lits[0..n], 0..) |*a, l, i| a.* = if (x >> @intCast(i) & 1 != 0) l else l.not();
            const count = @popCount(x);
            const want = switch (kind) {
                .most => count <= k,
                .least => count >= k,
                .exact => count == k,
            };
            try std.testing.expectEqual(want, try s.solve(assumed[0..n], .{}) == .sat);
        }
    };
}

test "a bound that grows, and literals named twice" {
    const gpa = std.testing.allocator;
    var s: Solver = .init(gpa, .{});
    defer s.deinit();
    var lits: [9]Lit = undefined;
    for (&lits) |*l| l.* = .pos(try s.newVar());
    lits[8] = lits[0];
    var t: Totalizer = try .init(gpa, &lits);
    defer t.deinit(gpa);
    for ([_]usize{ 1, 2, 5, 8 }) |k| {
        const more = (try t.moreThan(gpa, &s, k)).?;
        for (0..256) |x| {
            var assumed: [9]Lit = undefined;
            for (0..8) |i| assumed[i] = if (x >> @intCast(i) & 1 != 0) lits[i] else lits[i].not();
            assumed[8] = more.not();
            const count = @popCount(x) + (x & 1);
            try std.testing.expectEqual(count <= k, try s.solve(&assumed, .{}) == .sat);
        }
    }
    try std.testing.expectEqual(null, try t.moreThan(gpa, &s, 9));
}
