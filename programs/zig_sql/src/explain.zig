//! EXPLAIN: a plan as rows of (id, parent, detail).

const std = @import("std");
const plan = @import("plan.zig");
const schema = @import("schema.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;

pub fn rows(a: Allocator, p: *const plan.Plan) Error![]plan.ExplainRow {
    var e: Explainer = .{ .a = a };
    switch (p.*) {
        .query => |q| try e.query(q, 0),
        .insert => |i| {
            const at = try e.add(0, "INSERT INTO {s}", .{i.table.name});
            if (i.source) |q| try e.query(q, at);
        },
        .update => |u| {
            const at = try e.add(0, "UPDATE {s}", .{u.table.name});
            try e.query(u.query, at);
            for (u.set) |s| try e.expr(s.x, at);
        },
        .delete => |d| try e.query(d.query, try e.add(0, "DELETE FROM {s}", .{d.table.name})),
        .other, .explain => {},
    }
    return e.out.items;
}

const Explainer = struct {
    a: Allocator,
    out: std.ArrayList(plan.ExplainRow) = .empty,

    fn add(e: *Explainer, parent: i64, comptime fmt: []const u8, args: anytype) Error!i64 {
        const id: i64 = @intCast(e.out.items.len + 1);
        try e.out.append(e.a, .{ .id = id, .parent = parent, .detail = try std.fmt.allocPrint(e.a, fmt, args) });
        return id;
    }

    fn query(e: *Explainer, q: *const plan.Query, parent: i64) Error!void {
        var at = parent;
        if (q.cores.len > 1) at = try e.add(parent, "COMPOUND QUERY", .{});
        for (q.cores) |c| {
            const under = switch (c.op) {
                .first => at,
                .union_ => try e.add(at, "UNION", .{}),
                .union_all => try e.add(at, "UNION ALL", .{}),
                .intersect => try e.add(at, "INTERSECT", .{}),
                .except => try e.add(at, "EXCEPT", .{}),
            };
            switch (c.body) {
                .values => |v| _ = try e.add(under, "{d} ROW{s} OF VALUES", .{ v.rows.len, if (v.rows.len == 1) "" else "S" }),
                .select => |s| try e.select(s, under),
            }
        }
        if (q.order.len > 0 and !q.presorted) _ = try e.add(at, "SORT FOR ORDER BY", .{});
        if (q.limit) |x| try e.expr(x, at);
    }

    fn select(e: *Explainer, s: *const plan.Select, at: i64) Error!void {
        if (s.loops.len == 0) _ = try e.add(at, "SCAN CONSTANT ROW", .{});
        for (s.loops) |*l| {
            const src = &s.sources[l.src];
            const id = try e.add(at, "{s}", .{try e.access(l, src)});
            if (src.kind == .query) try e.query(src.kind.query, id);
            for (l.on) |x| try e.expr(x, id);
            for (l.build) |x| try e.expr(x, id);
            for (l.where) |x| try e.expr(x, id);
        }
        for (s.pre) |x| try e.expr(x, at);
        if (s.group) |g| if (g.keys.len > 0) {
            _ = try e.add(at, "HASH AND SORT FOR GROUP BY", .{});
        };
        for (s.result) |x| try e.expr(x, at);
        if (s.group) |g| {
            for (g.calls) |c| if (c.arg) |x| try e.expr(x, at);
            if (g.having) |x| try e.expr(x, at);
        }
        if (s.distinct) _ = try e.add(at, "HASH TABLE FOR DISTINCT", .{});
    }

    fn access(e: *Explainer, l: *const plan.Loop, src: *const plan.Source) Error![]const u8 {
        var b: std.ArrayList(u8) = .empty;
        const searching = l.access != .scan and !(l.access == .index and l.access.index.eq.len == 0 and l.access.index.in == null and l.access.index.lo == null and l.access.index.hi == null);
        try e.print(&b, "{s} ", .{if (searching) "SEARCH" else "SCAN"});
        switch (src.kind) {
            .table => |t| {
                try e.print(&b, "{s}", .{t.name});
                if (!common.eqlName(t.name, src.name)) try e.print(&b, " AS {s}", .{src.name});
            },
            .query => try e.print(&b, "SUBQUERY {s}", .{src.name}),
            .catalog => try e.print(&b, "{s}", .{src.name}),
        }
        switch (l.access) {
            .scan => |s| if (s.reverse) try e.print(&b, " BACKWARDS", .{}),
            .rowid_eq => try e.print(&b, " USING ROWID (rowid=?)", .{}),
            .rowid_in => |x| try e.print(&b, " USING ROWID (rowid IN {d} VALUES)", .{x.len}),
            .rowid_range => |r| {
                try e.print(&b, " USING ROWID (", .{});
                try e.range(&b, "rowid", r.lo, r.hi, true);
                try e.print(&b, "){s}", .{if (r.reverse) " BACKWARDS" else ""});
            },
            .index => |x| {
                try e.print(&b, " USING INDEX {s}", .{x.index.name});
                if (searching) {
                    try e.print(&b, " (", .{});
                    const cols = x.index.table.cols;
                    for (x.eq, x.index.cols[0..x.eq.len], 0..) |_, c, i| try e.print(&b, "{s}{s}=?", .{ if (i > 0) " AND " else "", cols[c.col].name });
                    const more = x.eq.len < x.index.cols.len;
                    const next = if (more) cols[x.index.cols[x.eq.len].col].name else "";
                    if (x.in) |list| try e.print(&b, "{s}{s} IN {d} VALUES", .{ if (x.eq.len > 0) " AND " else "", next, list.len });
                    try e.range(&b, next, x.lo, x.hi, x.eq.len == 0);
                    try e.print(&b, ")", .{});
                }
                if (x.reverse) try e.print(&b, " BACKWARDS", .{});
            },
            .hash => |h| try e.print(&b, " USING HASH TABLE ({d} KEY{s})", .{ h.own.len, if (h.own.len == 1) "" else "S" }),
        }
        if (l.left) try e.print(&b, " LEFT-JOIN", .{});
        return b.items;
    }

    fn range(e: *Explainer, b: *std.ArrayList(u8), name: []const u8, lo: ?plan.Bound, hi: ?plan.Bound, first: bool) Error!void {
        if (lo) |x| try e.print(b, "{s}{s}>{s}?", .{ if (first) "" else " AND ", name, if (x.inclusive) "=" else "" });
        if (hi) |x| try e.print(b, "{s}{s}<{s}?", .{ if (first and lo == null) "" else " AND ", name, if (x.inclusive) "=" else "" });
    }

    fn print(e: *Explainer, b: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Error!void {
        try b.appendSlice(e.a, try std.fmt.allocPrint(e.a, fmt, args));
    }

    /// The subqueries inside an expression.
    fn expr(e: *Explainer, x: *const plan.X, at: i64) Error!void {
        switch (x.op) {
            .lit, .param, .col, .agg => {},
            .unary => |u| try e.expr(u.e, at),
            .binary => |b| {
                try e.expr(b.l, at);
                try e.expr(b.r, at);
            },
            .cmp => |c| {
                try e.expr(c.l, at);
                try e.expr(c.r, at);
            },
            .and_, .or_ => |p| for (p) |k| try e.expr(k, at),
            .is_null => |n| try e.expr(n.e, at),
            .is_bool => |n| try e.expr(n.e, at),
            .between => |n| for ([_]*const plan.X{ n.e, n.lo, n.hi }) |k| try e.expr(k, at),
            .in_list => |n| {
                try e.expr(n.e, at);
                for (n.list) |k| try e.expr(k, at);
            },
            .like => |n| {
                try e.expr(n.e, at);
                try e.expr(n.pattern, at);
            },
            .case => |c| {
                if (c.base) |k| try e.expr(k, at);
                for (c.whens) |w| {
                    try e.expr(w.when, at);
                    try e.expr(w.then, at);
                }
                if (c.else_) |k| try e.expr(k, at);
            },
            .cast => |c| try e.expr(c.e, at),
            .call => |c| for (c.args) |k| try e.expr(k, at),
            .in_query => |n| {
                try e.expr(n.e, at);
                try e.sub(n.q, "IN", at);
            },
            .exists => |q| try e.sub(q, "EXISTS", at),
            .scalar => |q| try e.sub(q, "SCALAR", at),
        }
    }

    fn sub(e: *Explainer, q: *const plan.Query, what: []const u8, at: i64) Error!void {
        const id = try e.add(at, "{s}{s} SUBQUERY", .{ if (q.correlated) "CORRELATED " else "", what });
        try e.query(q, id);
    }
};
