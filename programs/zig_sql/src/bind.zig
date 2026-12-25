//! Syntax tree to plan: resolves names, expands `*`, views and WITH tables, and works out
//! affinities and collations. Choosing access paths and join order is optimize.zig's.

const std = @import("std");
const ast = @import("ast.zig");
const value = @import("value.zig");
const schema = @import("schema.zig");
const func = @import("func.zig");
const common = @import("common.zig");
const plan = @import("plan.zig");
const optimize = @import("optimize.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const X = plan.X;
const Affinity = value.Affinity;
const Collation = value.Collation;
const eqlName = common.eqlName;

/// One SELECT's names. `parent` is the SELECT its expressions may also read from.
const Scope = struct {
    parent: ?*Scope,
    sources: []plan.Source = &.{},
    /// Per source: columns merged by USING or NATURAL into an earlier one.
    merged: [][]const []const u8 = &.{},
    /// How many sources can be seen yet (ON sees only the tables to its left and its own).
    visible: usize = 0,
    aliases: []const ast.ResultColumn = &.{},
    /// Collects aggregate calls where they are allowed.
    aggs: ?*std.ArrayList(plan.AggCall) = null,
    in_agg: bool = false,
    refs: u64 = 0,
    correlated: bool = false,
    vol: bool = false,
    /// A column was read outside aggregate arguments, or by a subquery.
    bare: bool = false,
};

const Ctes = struct { list: []ast.Cte, parent: ?*const Ctes };

pub const Binder = struct {
    a: Allocator,
    sch: *const schema.Schema,
    limits: *const common.Limits,
    diag: *common.Diag,
    stats: optimize.Stats,
    /// Source text of the statement (result column names come from it).
    sql: []const u8,
    next_id: u32 = 0,
    nodes: u32 = 0,
    depth: u32 = 0,
    height: u32 = 0,
    ctes: ?*const Ctes = null,
    /// Text for "prohibited in ..." where subqueries and parameters may not stand.
    restricted: ?[]const u8 = null,

    // ---- statements -------------------------------------------------------------------

    pub fn statement(b: *Binder, s: *ast.Statement) Error!plan.Plan {
        return switch (s.*) {
            .select => |q| .{ .query = try b.query(q, null) },
            .insert => |i| .{ .insert = try b.insert(i) },
            .update => |u| .{ .update = try b.update(u) },
            .delete => |d| .{ .delete = try b.delete(d) },
            else => .{ .other = s },
        };
    }

    fn create(b: *Binder, v: anytype) Error!*@TypeOf(v) {
        const p = try b.a.create(@TypeOf(v));
        p.* = v;
        return p;
    }

    fn newId(b: *Binder) u32 {
        b.next_id += 1;
        return b.next_id - 1;
    }

    fn mk(b: *Binder, x: X) Error!*X {
        b.nodes += 1;
        if (b.nodes > b.limits.nodes) return b.diag.fail(error.Limit, "statement too complex after expanding its views", .{});
        return b.create(x);
    }

    fn writableTable(b: *Binder, name: []const u8) Error!*schema.Table {
        const o = b.sch.find(name) orelse {
            if (isCatalogName(name)) return b.diag.fail(error.Sql, "table {s} may not be modified", .{name});
            return b.diag.fail(error.Sql, "no such table: {s}", .{name});
        };
        return switch (o) {
            .table => |t| t,
            .view => b.diag.fail(error.Sql, "cannot modify {s} because it is a view", .{name}),
            .index => b.diag.fail(error.Sql, "no such table: {s}", .{name}),
        };
    }

    fn tableSource(b: *Binder, t: *schema.Table, alias: ?[]const u8) Error!plan.Source {
        const names = try b.a.alloc([]const u8, t.cols.len);
        for (t.cols, names) |c, *n| n.* = c.name;
        return .{ .name = alias orelse t.name, .kind = .{ .table = t }, .ncols = @intCast(t.cols.len), .names = names };
    }

    fn oneTableScope(b: *Binder, sources: []plan.Source) Error!Scope {
        const merged = try b.a.alloc([]const []const u8, sources.len);
        @memset(merged, &.{});
        return .{ .parent = null, .sources = sources, .merged = merged, .visible = sources.len };
    }

    pub fn checksOf(b: *Binder, t: *schema.Table) Error![]plan.Check {
        const out = try b.a.alloc(plan.Check, t.checks.len);
        if (out.len == 0) return out;
        const src = try b.a.alloc(plan.Source, 1);
        src[0] = try b.tableSource(t, null);
        for (t.checks, out) |c, *o| {
            var scope = try b.oneTableScope(src);
            o.* = .{ .x = try b.restrictedExpr(c.e, &scope, "CHECK constraints"), .name = c.name orelse c.text };
        }
        return out;
    }

    /// CREATE TABLE: refuse CHECK and DEFAULT clauses that could never be evaluated.
    pub fn checkTable(b: *Binder, t: *schema.Table) Error!void {
        _ = try b.checksOf(t);
        _ = try b.defaultsOf(t);
    }

    fn defaultsOf(b: *Binder, t: *schema.Table) Error![]?*X {
        const out = try b.a.alloc(?*X, t.cols.len);
        for (t.cols, out) |c, *o| {
            var none: Scope = .{ .parent = null };
            o.* = if (c.default) |d| try b.restrictedExpr(d, &none, "DEFAULT clauses") else null;
        }
        return out;
    }

    /// A DEFAULT clause on its own.
    pub fn constant(b: *Binder, e: *ast.Expr) Error!*X {
        var none: Scope = .{ .parent = null };
        return b.restrictedExpr(e, &none, "DEFAULT clauses");
    }

    fn restrictedExpr(b: *Binder, e: *ast.Expr, scope: *Scope, where: []const u8) Error!*X {
        b.restricted = where;
        defer b.restricted = null;
        return b.expr(e, scope);
    }

    fn insert(b: *Binder, ins: *ast.Insert) Error!*plan.Insert {
        const t = try b.writableTable(ins.table);
        const from = try b.a.alloc(?u16, t.cols.len);
        @memset(from, null);
        var rowid_from: ?u16 = null;
        var width: usize = t.cols.len;
        if (ins.columns) |names| {
            width = names.len;
            for (names, 0..) |n, i| {
                if (t.column(n)) |c| {
                    if (from[c] == null) from[c] = @intCast(i); // the first mention wins, as in SQLite
                } else if (t.isRowidName(n)) {
                    if (rowid_from == null) rowid_from = @intCast(i);
                } else return b.diag.fail(error.Sql, "table {s} has no column named {s}", .{ t.name, n });
            }
        } else if (ins.source != null) for (from, 0..) |*f, i| {
            f.* = @intCast(i);
        };
        const source = if (ins.source) |s| try b.query(s, null) else null;
        if (source) |q| if (q.ncols() != width) {
            if (ins.columns != null) return b.diag.fail(error.Sql, "{d} values for {d} columns", .{ q.ncols(), width });
            return b.diag.fail(error.Sql, "table {s} has {d} columns but {d} values were supplied", .{ t.name, width, q.ncols() });
        };
        return b.create(plan.Insert{
            .table = t,
            .source = source,
            .from = from,
            .rowid_from = rowid_from,
            .defaults = try b.defaultsOf(t),
            .checks = try b.checksOf(t),
            .conflict = if (ins.conflict_given) ins.conflict else null,
            .upsert = if (ins.upsert) |u| try b.upsert(u, t, ins.alias) else null,
        });
    }

    fn upsert(b: *Binder, u: ast.Upsert, t: *schema.Table, alias: ?[]const u8) Error!plan.Upsert {
        var out: plan.Upsert = .{ .target = .any, .set = null, .where = null };
        if (u.target) |cols| {
            out.target = blk: {
                if (cols.len == 1 and t.rowid_col != null and t.column(cols[0].name) == t.rowid_col) break :blk .rowid;
                next: for (t.indexes) |ix| {
                    if (!ix.unique or ix.cols.len != cols.len) continue;
                    for (ix.cols) |ic| {
                        for (cols) |c| {
                            if (t.column(c.name) != ic.col) continue;
                            const coll = if (c.collation) |n| Collation.named(n) else t.cols[ic.col].coll;
                            if (coll == ic.coll) break;
                        } else continue :next;
                    }
                    break :blk .{ .index = ix };
                }
                return b.diag.fail(error.Sql, "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint", .{});
            };
        } else if (u.set != null) return b.diag.fail(error.Unsupported, "DO UPDATE without a conflict target is not supported", .{});
        const set = u.set orelse return out;
        const src = try b.a.alloc(plan.Source, 2);
        src[0] = try b.tableSource(t, alias);
        src[1] = try b.tableSource(t, "excluded");
        // Unqualified names mean the row already there.
        var scope = try b.oneTableScope(src);
        scope.merged[1] = src[1].names;
        out.set = try b.assignments(set, t, &scope);
        if (u.where) |w| out.where = try b.expr(w, &scope);
        return out;
    }

    fn assignments(b: *Binder, set: []ast.Assignment, t: *schema.Table, scope: *Scope) Error![]plan.Assignment {
        const out = try b.a.alloc(plan.Assignment, set.len);
        for (set, out) |s, *o| {
            const col: u16 = t.column(s.column) orelse if (t.isRowidName(s.column)) @intCast(t.cols.len) else return b.diag.fail(error.Sql, "no such column: {s}", .{s.column});
            o.* = .{ .col = col, .x = try b.expr(s.e, scope) };
        }
        return out;
    }

    /// SELECT rowid FROM t WHERE ..., as a query.
    fn rowidQuery(b: *Binder, t: *schema.Table, alias: ?[]const u8, where: ?*ast.Expr) Error!*plan.Query {
        const src = try b.a.alloc(plan.Source, 1);
        src[0] = try b.tableSource(t, alias);
        var scope = try b.oneTableScope(src);
        var terms: std.ArrayList(optimize.Term) = .empty;
        if (where) |w| try b.conjuncts(w, &scope, null, &terms);
        const result = try b.a.alloc(*X, 1);
        result[0] = try b.mk(.{ .op = .{ .col = .{ .depth = 0, .src = 0, .col = src[0].ncols } }, .aff = .integer, .refs = 1 });
        const sel = try b.create(plan.Select{ .id = b.newId(), .sources = src, .loops = &.{}, .pre = &.{}, .group = null, .result = result, .visible = 1, .distinct = false });
        try optimize.select(b.a, &b.stats, sel, &.{.inner}, terms.items, &.{}, false, null);
        const cores = try b.a.alloc(plan.Core, 1);
        cores[0] = .{ .op = .first, .body = .{ .select = sel } };
        const names = try b.a.alloc([]const u8, 1);
        names[0] = "rowid";
        const affs = try b.a.alloc(Affinity, 1);
        affs[0] = .integer;
        const colls = try b.a.alloc(Collation, 1);
        colls[0] = .binary;
        return b.create(plan.Query{ .id = b.newId(), .names = names, .affs = affs, .colls = colls, .correlated = false, .vol = false, .cores = cores, .order = &.{}, .limit = null, .offset = null });
    }

    fn update(b: *Binder, u: *ast.Update) Error!*plan.Update {
        const t = try b.writableTable(u.table);
        const q = try b.rowidQuery(t, u.alias, u.where);
        const src = try b.a.alloc(plan.Source, 1);
        src[0] = try b.tableSource(t, u.alias);
        var scope = try b.oneTableScope(src);
        return b.create(plan.Update{
            .table = t,
            .query = q,
            .set = try b.assignments(u.set, t, &scope),
            .defaults = try b.defaultsOf(t),
            .checks = try b.checksOf(t),
            .conflict = if (u.conflict_given) u.conflict else null,
        });
    }

    fn delete(b: *Binder, d: *ast.Delete) Error!*plan.Delete {
        const t = try b.writableTable(d.table);
        return b.create(plan.Delete{ .table = t, .query = try b.rowidQuery(t, d.alias, d.where) });
    }

    // ---- queries ----------------------------------------------------------------------

    pub fn query(b: *Binder, s: *ast.Select, parent: ?*Scope) Error!*plan.Query {
        b.depth += 1;
        defer b.depth -= 1;
        if (b.depth > b.limits.select_depth) return b.diag.fail(error.Limit, "SELECT nested too deeply (limit {d})", .{b.limits.select_depth});
        const saved = b.ctes;
        defer b.ctes = saved;
        // Each WITH table sees the ones before it.
        for (0..s.with.len) |i| {
            const c = try b.a.create(Ctes);
            c.* = .{ .list = s.with[i..][0..1], .parent = b.ctes };
            b.ctes = c;
        }

        const cores = try b.a.alloc(plan.Core, s.cores.len);
        const q = try b.create(plan.Query{ .id = b.newId(), .names = &.{}, .affs = &.{}, .colls = &.{}, .correlated = false, .vol = false, .cores = cores, .order = &.{}, .limit = null, .offset = null });
        // LIMIT and OFFSET read no table.
        var none: Scope = .{ .parent = null };
        if (s.limit) |e| q.limit = try b.expr(e, &none);
        if (s.offset) |e| q.offset = try b.expr(e, &none);
        // The result columns of every part, for their common affinity.
        var parts: std.ArrayList([]const *X) = .empty;
        for (s.cores, cores) |*c, *out| {
            out.op = c.op;
            const first = c.op == .first;
            switch (c.body) {
                .select => |*simple| out.body = .{ .select = try b.simpleSelect(simple, parent, q, if (s.cores.len == 1) s.order_by else null, first) },
                .values => |rows| out.body = .{ .values = .{ .id = b.newId(), .rows = try b.values(rows, parent, q, first) } },
            }
            const width = switch (out.body) {
                .select => |x| x.visible,
                .values => |v| v.rows[0].len,
            };
            switch (out.body) {
                .select => |x| try parts.append(b.a, x.result),
                .values => |v| for (v.rows) |row| try parts.append(b.a, row),
            }
            if (!first and width != q.ncols()) {
                const names = std.EnumArray(ast.Compound, []const u8).init(.{ .first = "", .union_ = "UNION", .union_all = "UNION ALL", .intersect = "INTERSECT", .except = "EXCEPT" });
                return b.diag.fail(error.Sql, "SELECTs to the left and right of {s} do not have the same number of result columns", .{names.get(c.op)});
            }
        }
        for (q.affs, 0..) |*f, i| f.* = commonAffinity(parts.items, i);
        q.value_aff = parts.items[parts.items.len - 1][0].aff;
        if (s.order_by.len > 0 and (s.cores.len > 1 or s.cores[0].body == .values)) try b.compoundOrder(s, q);
        return q;
    }

    /// The affinity of column `i` of a compound query in FROM: that of the first part that
    /// has one, unless other parts may yield values it would convert (SQLite's
    /// sqlite3SubqueryColumnTypes).
    fn commonAffinity(parts: []const []const *X, i: usize) Affinity {
        var classes: Classes = .{};
        var at: usize = 0;
        while (parts[at][i].aff == .none and at + 1 < parts.len) : (at += 1) classes.add(classesOf(parts[at][i]));
        const aff = parts[at][i].aff;
        if (parts.len == 1 or aff == .none or aff == .blob) return aff;
        for (parts[at + 1 ..]) |p| classes.add(classesOf(p[i]));
        if (aff == .text) return if (classes.number) .blob else .text;
        if (classes.text) return .blob;
        return if (parts[0][i].op == .cast) .numeric else aff;
    }

    /// The storage classes an expression may yield, as far as its form tells.
    const Classes = struct {
        number: bool = false,
        text: bool = false,

        fn add(c: *Classes, o: Classes) void {
            c.number = c.number or o.number;
            c.text = c.text or o.text;
        }
    };

    fn classesOf(x: *const X) Classes {
        const all: Classes = .{ .number = true, .text = true };
        return switch (x.op) {
            .lit => |v| switch (v) {
                .null, .blob => .{},
                .text => .{ .text = true },
                .int, .real => .{ .number = true },
            },
            .param, .agg, .call => all,
            .col, .scalar, .cast => if (x.aff.isNumeric()) .{ .number = true } else if (x.aff == .text) .{ .text = true } else all,
            .unary => |u| if (u.op == .pos) classesOf(u.e) else .{ .number = true },
            .binary => |b| if (b.op == .concat) .{ .text = true } else .{ .number = true },
            .case => |c| blk: {
                var out: Classes = .{};
                for (c.whens) |w| out.add(classesOf(w.then));
                if (c.else_) |e| out.add(classesOf(e));
                break :blk out;
            },
            else => .{ .number = true },
        };
    }

    fn values(b: *Binder, rows: [][]*ast.Expr, parent: ?*Scope, q: *plan.Query, first: bool) Error![][]*X {
        const out = try b.a.alloc([]*X, rows.len);
        for (rows, out) |row, *o| {
            var scope: Scope = .{ .parent = parent };
            o.* = try b.a.alloc(*X, row.len);
            for (row, o.*) |e, *x| x.* = try b.expr(e, &scope);
            q.correlated = q.correlated or scope.correlated;
            q.vol = q.vol or scope.vol;
        }
        if (first) {
            const names = try b.a.alloc([]const u8, rows[0].len);
            for (names, 1..) |*n, i| n.* = try std.fmt.allocPrint(b.a, "column{d}", .{i});
            try b.describe(q, names, out[0]);
        } else collate(q, out[0]);
        return out;
    }

    fn describe(b: *Binder, q: *plan.Query, names: [][]const u8, cols: []*X) Error!void {
        q.names = names;
        q.affs = try b.a.alloc(Affinity, names.len);
        q.colls = try b.a.alloc(Collation, names.len);
        q.ranked = try b.a.alloc(bool, names.len);
        @memset(q.colls, .binary);
        @memset(q.ranked, false);
        collate(q, cols);
    }

    /// Let one more SELECT of a compound settle the collations still open.
    fn collate(q: *plan.Query, cols: []const *X) void {
        const n = @min(q.ranked.len, cols.len);
        for (cols[0..n], q.ranked[0..n], q.colls[0..n]) |x, *done, *c| if (!done.* and x.coll_rank != .none) {
            c.* = x.coll;
            done.* = true;
        };
    }

    fn simpleSelect(b: *Binder, s: *ast.Simple, parent: ?*Scope, q: *plan.Query, order_by: ?[]ast.OrderTerm, first: bool) Error!*plan.Select {
        const id = b.newId();
        const n = s.from.len;
        if (n > b.limits.from_items or n > 64) return b.diag.fail(error.Limit, "at most {d} tables in a join", .{@min(b.limits.from_items, 64)});
        var scope: Scope = .{ .parent = parent };
        scope.sources = try b.a.alloc(plan.Source, n);
        scope.merged = try b.a.alloc([]const []const u8, n);
        const kinds = try b.a.alloc(ast.JoinKind, n);
        for (s.from, scope.sources, scope.merged, kinds) |*f, *src, *m, *k| {
            src.* = try b.fromSource(f, parent, &scope);
            m.* = &.{};
            k.* = f.join;
        }

        var terms: std.ArrayList(optimize.Term) = .empty;
        for (s.from, 0..) |*f, i| {
            const left: ?u16 = if (f.join == .left) @intCast(i) else null;
            var using = f.using;
            if (f.natural) using = try b.naturalColumns(&scope, i);
            for (using) |name| {
                const l = (try b.findColumn(scope.sources[0..i], scope.merged[0..i], null, name)) orelse
                    return b.diag.fail(error.Sql, "cannot join using column {s} - column not present in both tables", .{name});
                const r = b.columnOf(&scope.sources[i], name) orelse
                    return b.diag.fail(error.Sql, "cannot join using column {s} - column not present in both tables", .{name});
                const lx = try b.localColumn(&scope, l.src, l.col);
                const rx = try b.localColumn(&scope, @intCast(i), r);
                const c = try b.compare(.eq, lx, rx);
                try terms.append(b.a, .{ .x = c, .left = left });
            }
            scope.merged[i] = using;
            scope.visible = i + 1;
            if (f.on) |on| {
                scope.visible = i + 1;
                try b.conjuncts(on, &scope, left, &terms);
            }
        }
        scope.visible = n;
        scope.aliases = s.columns;
        if (s.where) |w| try b.conjuncts(w, &scope, null, &terms);

        // Result columns, `*` expanded.
        var aggs: std.ArrayList(plan.AggCall) = .empty;
        scope.aggs = &aggs;
        scope.aliases = &.{}; // one result column cannot name another
        var result: std.ArrayList(*X) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var exprs: std.ArrayList(?*ast.Expr) = .empty;
        for (s.columns) |c| switch (c) {
            .star, .table_star => {
                const only: ?[]const u8 = if (c == .table_star) c.table_star else null;
                if (n == 0) return b.diag.fail(error.Sql, "no tables specified", .{});
                var hit = false;
                for (scope.sources, 0..) |src, i| {
                    if (only) |o| if (!eqlName(o, src.name)) continue;
                    hit = true;
                    for (src.names, 0..) |name, k| {
                        if (only == null and hasName(scope.merged[i], name)) continue;
                        try result.append(b.a, try b.localColumn(&scope, @intCast(i), @intCast(k)));
                        try names.append(b.a, name);
                        try exprs.append(b.a, null);
                    }
                    if (only != null) break;
                }
                if (!hit) return b.diag.fail(error.Sql, "no such table: {s}", .{only.?});
            },
            .expr => |r| {
                const x = try b.expr(r.e, &scope);
                try result.append(b.a, x);
                try names.append(b.a, r.alias orelse if (r.e.node == .column) r.e.node.column.name else b.textOf(r.e.span));
                try exprs.append(b.a, r.e);
            },
        };
        if (result.items.len > b.limits.columns) return b.diag.fail(error.Limit, "too many columns in result set", .{});
        const visible = result.items.len;

        scope.aliases = s.columns;
        scope.aggs = null;
        const keys = try b.a.alloc(*X, s.group_by.len);
        for (s.group_by, keys, 1..) |e, *k, nth| {
            k.* = if (try b.ordinal(e, visible, nth, "GROUP")) |i| blk: {
                const again = exprs.items[i] orelse break :blk result.items[i];
                break :blk try b.expr(again, &scope); // reports an aggregate used as a key
            } else try b.expr(e, &scope);
        }
        scope.aggs = &aggs;
        const having = if (s.having) |h| try b.expr(h, &scope) else null;

        // ORDER BY: a result column by place or name, or any expression.
        var order: std.ArrayList(plan.SortKey) = .empty;
        if (order_by) |list| for (list, 1..) |t, nth| {
            var bare = t.e;
            var coll: ?Collation = null;
            while (bare.node == .collate) : (bare = bare.node.collate.e) {
                if (coll == null) coll = try b.collationNamed(bare.node.collate.name);
            }
            const at = (try b.ordinal(bare, visible, nth, "ORDER")) orelse aliasIndex(bare, s.columns, names.items) orelse blk: {
                const x = try b.expr(bare, &scope);
                try result.append(b.a, x);
                break :blk result.items.len - 1;
            };
            try order.append(b.a, .{ .col = @intCast(at), .desc = t.desc, .nulls_first = t.nulls_first orelse !t.desc, .coll = coll orelse result.items[at].coll });
        };

        var group: ?plan.Grouping = null;
        if (s.group_by.len > 0 or aggs.items.len > 0) {
            var row_of: ?u16 = null;
            var extremes: usize = 0;
            for (aggs.items, 0..) |c, i| if (c.kind == .min or c.kind == .max) {
                row_of = @intCast(i);
                extremes += 1;
            };
            group = .{ .keys = keys, .calls = aggs.items, .having = having, .row_of = if (extremes == 1) row_of else null, .bare = scope.bare };
        } else if (having != null) return b.diag.fail(error.Sql, "HAVING clause on a non-aggregate query", .{});

        if (first) try b.describe(q, names.items, result.items) else collate(q, result.items[0..visible]);
        q.order = order.items;
        q.correlated = q.correlated or scope.correlated;
        q.vol = q.vol or scope.vol;
        const sel = try b.create(plan.Select{
            .id = id,
            .sources = scope.sources,
            .loops = &.{},
            .pre = &.{},
            .group = group,
            .result = if (order_by == null) result.items[0..visible] else result.items,
            .visible = visible,
            .distinct = s.distinct,
            .correlated = scope.correlated,
        });
        const want: optimize.Order = if (order.items.len > 0 and group == null) order.items else &.{};
        try optimize.select(b.a, &b.stats, sel, kinds, terms.items, want, q.limit != null, &q.presorted);
        return sel;
    }

    fn textOf(b: *Binder, span: ast.Span) []const u8 {
        // Expressions of a stored view carry spans of the view's own text.
        return if (span.end <= b.sql.len and span.start < span.end) b.sql[span.start..span.end] else "?";
    }

    /// `ORDER BY 2`: the index of result column 2.
    fn ordinal(b: *Binder, e: *ast.Expr, n: usize, nth: usize, what: []const u8) Error!?usize {
        if (e.node != .literal or e.node.literal != .int) return null;
        const i = e.node.literal.int;
        if (i < 1 or i > n) {
            const suffix = if (nth % 100 / 10 == 1) "th" else switch (nth % 10) {
                1 => "st",
                2 => "nd",
                3 => "rd",
                else => "th",
            };
            return b.diag.fail(error.Sql, "{d}{s} {s} BY term out of range - should be between 1 and {d}", .{ nth, suffix, what, n });
        }
        return @intCast(i - 1);
    }

    /// `ORDER BY x` where x is an alias in the result list.
    fn aliasIndex(e: *ast.Expr, columns: []const ast.ResultColumn, names: []const []const u8) ?usize {
        if (e.node != .column or e.node.column.table != null) return null;
        for (columns) |c| if (c != .expr) return null; // places shift behind a `*`; the column itself does as well
        for (columns, names, 0..) |c, name, i| if (c.expr.alias != null and eqlName(name, e.node.column.name)) return i;
        return null;
    }

    fn compoundOrder(b: *Binder, s: *ast.Select, q: *plan.Query) Error!void {
        const out = try b.a.alloc(plan.SortKey, s.order_by.len);
        for (s.order_by, out, 1..) |t, *o, nth| {
            var bare = t.e;
            var coll: ?Collation = null;
            while (bare.node == .collate) : (bare = bare.node.collate.e) {
                if (coll == null) coll = try b.collationNamed(bare.node.collate.name);
            }
            const at = (try b.ordinal(bare, q.ncols(), nth, "ORDER")) orelse b.matchCompound(s, q, bare) orelse
                return b.diag.fail(error.Sql, "ORDER BY term {d} does not match any column in the result set", .{nth});
            o.* = .{ .col = @intCast(at), .desc = t.desc, .nulls_first = t.nulls_first orelse !t.desc, .coll = coll orelse q.colls[at] };
        }
        q.order = out;
    }

    fn matchCompound(b: *Binder, s: *ast.Select, q: *plan.Query, e: *ast.Expr) ?usize {
        if (e.node == .column and e.node.column.table == null)
            for (q.names, 0..) |n, i| if (eqlName(n, e.node.column.name)) return i;
        const text = b.textOf(e.span);
        for (s.cores) |c| if (c.body == .select) for (c.body.select.columns, 0..) |rc, i| {
            if (rc != .expr) break;
            if (rc.expr.alias) |al| if (e.node == .column and e.node.column.table == null and eqlName(al, e.node.column.name)) return i;
            if (std.ascii.eqlIgnoreCase(b.textOf(rc.expr.e.span), text)) return i;
        };
        return null;
    }

    fn fromSource(b: *Binder, f: *ast.FromItem, parent: ?*Scope, scope: *Scope) Error!plan.Source {
        switch (f.source) {
            .select => |s| return b.querySource(try b.query(s, parent), f.alias orelse "", null, scope),
            .table => |t| {
                if (t.schema == null) {
                    var c = b.ctes;
                    while (c) |x| : (c = x.parent) if (eqlName(x.list[0].name, t.name)) {
                        const saved = b.ctes;
                        defer b.ctes = saved;
                        b.ctes = x.parent; // not itself: that would be recursive
                        return b.querySource(try b.query(x.list[0].select, parent), f.alias orelse t.name, x.list[0].columns, scope);
                    };
                }
                if (b.sch.find(t.name)) |o| switch (o) {
                    .table => |tab| return b.tableSource(tab, f.alias),
                    .view => |v| {
                        const saved = .{ b.ctes, b.sql };
                        defer {
                            b.ctes = saved[0];
                            b.sql = saved[1];
                        }
                        b.ctes = null;
                        b.sql = v.sql;
                        return b.querySource(try b.query(v.select, null), f.alias orelse v.name, v.columns, scope);
                    },
                    .index => {},
                };
                if (isCatalogName(t.name)) {
                    const names = &[_][]const u8{ "type", "name", "tbl_name", "rootpage", "sql" };
                    return .{ .name = f.alias orelse t.name, .kind = .catalog, .ncols = names.len, .names = names };
                }
                return b.diag.fail(error.Sql, "no such table: {s}", .{t.name});
            },
        }
    }

    fn querySource(b: *Binder, q: *plan.Query, name: []const u8, columns: ?[][]const u8, scope: *Scope) Error!plan.Source {
        if (q.correlated) scope.correlated = true;
        if (q.vol) scope.vol = true;
        if (columns) |c| if (c.len != q.ncols()) return b.diag.fail(error.Sql, "table {s} has {d} values for {d} columns", .{ name, q.ncols(), c.len });
        return .{ .name = name, .kind = .{ .query = q }, .ncols = @intCast(q.ncols()), .names = columns orelse q.names };
    }

    fn naturalColumns(b: *Binder, scope: *Scope, i: usize) Error![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (scope.sources[i].names) |name| {
            for (scope.sources[0..i]) |*s| if (b.columnOf(s, name) != null) {
                try out.append(b.a, name);
                break;
            };
        }
        return out.items;
    }

    // ---- names ------------------------------------------------------------------------

    fn hasName(list: []const []const u8, name: []const u8) bool {
        for (list) |n| if (eqlName(n, name)) return true;
        return false;
    }

    fn columnOf(_: *Binder, s: *const plan.Source, name: []const u8) ?u16 {
        for (s.names, 0..) |n, i| if (eqlName(n, name)) return @intCast(i);
        return null;
    }

    const Found = struct { src: u16, col: u16 };

    fn findColumn(b: *Binder, sources: []plan.Source, merged: []const []const []const u8, table: ?[]const u8, name: []const u8) Error!?Found {
        var found: ?Found = null;
        for (sources, 0..) |*s, i| {
            if (table) |t| if (!eqlName(t, s.name)) continue;
            const c = b.columnOf(s, name) orelse continue;
            if (table == null and hasName(merged[i], name)) continue;
            if (found != null) return b.diag.fail(error.Sql, "ambiguous column name: {s}{s}{s}", .{ table orelse "", if (table != null) "." else "", name });
            found = .{ .src = @intCast(i), .col = c };
        }
        if (found != null) return found;
        // rowid and its other names, unless a column took them.
        for (sources, 0..) |*s, i| {
            if (table) |t| if (!eqlName(t, s.name)) continue;
            if (s.kind != .table or !s.kind.table.isRowidName(name)) continue;
            if (found != null) return b.diag.fail(error.Sql, "ambiguous column name: {s}", .{name});
            found = .{ .src = @intCast(i), .col = s.ncols };
        }
        return found;
    }

    /// Column `col` of table `src` in `scope` itself.
    fn localColumn(b: *Binder, scope: *Scope, src: u16, col: u16) Error!*X {
        return b.columnAt(scope, 0, .{ .src = src, .col = col });
    }

    fn columnAt(b: *Binder, scope: *Scope, depth: u16, f: Found) Error!*X {
        const s = &scope.sources[f.src];
        var x: X = .{ .op = .{ .col = .{ .depth = depth, .src = f.src, .col = f.col } } };
        const bit = @as(u64, 1) << @intCast(f.src);
        scope.refs |= bit;
        if (depth > 0 or scope.aggs != null) scope.bare = true;
        if (depth == 0) x.refs = bit;
        if (f.col < s.ncols) s.needed = @max(s.needed, f.col + 1);
        switch (s.kind) {
            .table => |t| if (f.col == t.cols.len) {
                x.aff = .integer;
            } else {
                x.aff = t.cols[f.col].aff;
                x.coll = t.cols[f.col].coll;
                x.coll_rank = .column;
                if (t.rowid_col == f.col) x.op.col.col = s.ncols; // the rowid itself
            },
            .query => |q| {
                x.aff = q.affs[f.col];
                x.coll = q.colls[f.col];
                x.coll_rank = .column;
            },
            .catalog => x.aff = if (f.col == 3) .integer else .text,
        }
        return b.mk(x);
    }

    fn column(b: *Binder, c: ast.Column, scope: *Scope) Error!*X {
        var at: ?*Scope = scope;
        var depth: u16 = 0;
        while (at) |s| : ({
            at = s.parent;
            depth += 1;
        }) {
            const n = s.visible;
            if (try b.findColumn(s.sources[0..n], s.merged[0..n], c.table, c.name)) |f| {
                var inner: *Scope = scope;
                while (inner != s) : (inner = inner.parent.?) inner.correlated = true;
                return b.columnAt(s, depth, f);
            }
            if (c.table == null) for (s.aliases) |rc| {
                if (rc != .expr or rc.expr.alias == null or !eqlName(rc.expr.alias.?, c.name)) continue;
                if (depth > 0) return b.diag.fail(error.Unsupported, "a subquery using the result alias {s} of the outer query is not supported", .{c.name});
                const saved = s.aliases;
                s.aliases = &.{};
                defer s.aliases = saved;
                return b.expr(rc.expr.e, s);
            };
        }
        if (c.table) |t| return b.diag.fail(error.Sql, "no such column: {s}.{s}", .{ t, c.name });
        return b.diag.fail(error.Sql, "no such column: {s}", .{c.name});
    }

    // ---- expressions ------------------------------------------------------------------

    /// Bind each term of an AND chain on its own. `left`: they are the ON of that LEFT JOIN.
    fn conjuncts(b: *Binder, e0: *ast.Expr, scope: *Scope, left: ?u16, out: *std.ArrayList(optimize.Term)) Error!void {
        // The chain leans left: walk down it and add its terms in source order.
        var rights: std.ArrayList(*ast.Expr) = .empty;
        var e = e0;
        while (e.node == .and_) : (e = e.node.and_.l) try rights.append(b.a, e.node.and_.r);
        try out.append(b.a, .{ .x = try b.expr(e, scope), .left = left });
        while (rights.pop()) |r| {
            if (r.node == .and_) {
                try b.enter();
                defer b.height -= 1;
                try b.conjuncts(r, scope, left, out);
            } else try out.append(b.a, .{ .x = try b.expr(r, scope), .left = left });
        }
    }

    fn enter(b: *Binder) Error!void {
        b.height += 1;
        if (b.height > b.limits.expr_height) return b.diag.fail(error.Limit, "Expression tree is too large (maximum depth {d})", .{b.limits.expr_height});
    }

    fn collationNamed(b: *Binder, name: []const u8) Error!Collation {
        return Collation.named(name) orelse b.diag.fail(error.Sql, "no such collation sequence: {s}", .{name});
    }

    fn pickCollation(l: *const X, r: *const X) Collation {
        if (l.coll_rank == .explicit) return l.coll;
        if (r.coll_rank == .explicit) return r.coll;
        if (l.coll_rank == .column) return l.coll;
        return r.coll;
    }

    fn compare(b: *Binder, op: ast.CompareOp, l: *X, r: *X) Error!*X {
        return b.mk(.{
            .op = .{ .cmp = .{ .op = op, .l = l, .r = r, .aff = Affinity.ofComparison(l.aff, r.aff), .coll = pickCollation(l, r) } },
            .refs = l.refs | r.refs,
            .vol = l.vol or r.vol,
        });
    }

    /// Inherit what children pass upwards: tables read, volatility, an explicit collation.
    fn inherit(x: *X, kids: []const *const X) void {
        for (kids) |k| {
            x.refs |= k.refs;
            x.vol = x.vol or k.vol;
            if (k.coll_rank == .explicit and x.coll_rank != .explicit) {
                x.coll = k.coll;
                x.coll_rank = .explicit;
            }
        }
    }

    fn subquery(b: *Binder, s: *ast.Select, scope: *Scope, x: *X) Error!*plan.Query {
        if (b.restricted) |w| return b.diag.fail(error.Sql, "subqueries prohibited in {s}", .{w});
        const saved = scope.refs;
        scope.refs = 0;
        // An aggregate inside belongs to the subquery.
        const aggs = scope.aggs;
        scope.aggs = null;
        defer scope.aggs = aggs;
        const q = try b.query(s, scope);
        x.refs |= scope.refs;
        scope.refs |= saved;
        if (q.vol) {
            x.vol = true;
            scope.vol = true;
        }
        return q;
    }

    fn oneColumn(b: *Binder, q: *plan.Query) Error!void {
        if (q.ncols() != 1) return b.diag.fail(error.Sql, "sub-select returns {d} columns - expected 1", .{q.ncols()});
    }

    pub fn expr(b: *Binder, e: *ast.Expr, scope: *Scope) Error!*X {
        try b.enter();
        defer b.height -= 1;
        var x: X = .{ .op = .{ .lit = .null } };
        switch (e.node) {
            .literal => |v| x.op = .{ .lit = v },
            .boolean => |v| x.op = .{ .lit = value.Value.fromBool(v) },
            .param => |n| {
                if (b.restricted) |w| return b.diag.fail(error.Sql, "parameters prohibited in {s}", .{w});
                x.op = .{ .param = n - 1 };
            },
            .column => |c| return b.column(c, scope),
            .unary => |u| {
                const k = try b.expr(u.e, scope);
                if (u.op == .neg and k.op == .lit) switch (k.op.lit) {
                    .int => |i| if (i != std.math.minInt(i64)) {
                        x.op = .{ .lit = .{ .int = -i } };
                        return b.mk(x);
                    },
                    .real => |r| {
                        x.op = .{ .lit = .{ .real = -r } };
                        return b.mk(x);
                    },
                    else => {},
                };
                x.op = .{ .unary = .{ .op = u.op, .e = k } };
                inherit(&x, &.{k});
                if (u.op == .pos) {
                    x.coll = k.coll;
                    x.coll_rank = k.coll_rank;
                }
            },
            .binary => |n| {
                const l = try b.expr(n.l, scope);
                const r = try b.expr(n.r, scope);
                x.op = .{ .binary = .{ .op = n.op, .l = l, .r = r } };
                inherit(&x, &.{ l, r });
            },
            .compare => |c| {
                if ((c.op == .is or c.op == .is_not) and c.r.node == .boolean) {
                    const l = try b.expr(c.l, scope);
                    x.op = .{ .is_bool = .{ .e = l, .want = c.r.node.boolean, .not = c.op == .is_not } };
                    inherit(&x, &.{l});
                    x.coll_rank = .none;
                    return b.mk(x);
                }
                const l = try b.expr(c.l, scope);
                return b.compare(c.op, l, try b.expr(c.r, scope));
            },
            .and_, .or_ => |p| {
                const l = try b.expr(p.l, scope);
                const r = try b.expr(p.r, scope);
                x.op = if (e.node == .and_) .{ .and_ = .{ l, r } } else .{ .or_ = .{ l, r } };
                inherit(&x, &.{ l, r });
            },
            .is_null => |n| {
                const k = try b.expr(n.e, scope);
                x.op = .{ .is_null = .{ .e = k, .not = n.not } };
                inherit(&x, &.{k});
            },
            .collate => |c| {
                const k = try b.expr(c.e, scope);
                x = k.*;
                x.coll = try b.collationNamed(c.name);
                x.coll_rank = .explicit;
            },
            .cast => |c| {
                const k = try b.expr(c.e, scope);
                const to: Affinity = if (c.type_name.len == 0) .numeric else Affinity.ofType(c.type_name);
                x.op = .{ .cast = .{ .e = k, .to = to } };
                inherit(&x, &.{k});
                x.aff = to;
                x.coll = k.coll;
                x.coll_rank = k.coll_rank;
            },
            .between => |n| {
                const k = try b.expr(n.e, scope);
                const lo = try b.expr(n.lo, scope);
                const hi = try b.expr(n.hi, scope);
                x.op = .{ .between = .{
                    .e = k,
                    .lo = lo,
                    .hi = hi,
                    .not = n.not,
                    .lo_aff = Affinity.ofComparison(k.aff, lo.aff),
                    .hi_aff = Affinity.ofComparison(k.aff, hi.aff),
                    .lo_coll = pickCollation(k, lo),
                    .hi_coll = pickCollation(k, hi),
                } };
                inherit(&x, &.{ k, lo, hi });
            },
            .in_list => |n| {
                const k = try b.expr(n.e, scope);
                const list = try b.a.alloc(*X, n.list.len);
                x.op = .{ .in_list = .{ .e = k, .list = list, .not = n.not, .aff = if (k.aff == .none) .blob else k.aff, .coll = k.coll } };
                inherit(&x, &.{k});
                for (n.list, list) |i, *o| {
                    o.* = try b.expr(i, scope);
                    x.refs |= o.*.refs;
                    x.vol = x.vol or o.*.vol;
                }
            },
            .in_select => |n| {
                const k = try b.expr(n.e, scope);
                inherit(&x, &.{k});
                const q = try b.subquery(n.select, scope, &x);
                try b.oneColumn(q);
                x.op = .{ .in_query = .{ .e = k, .q = q, .not = n.not, .aff = Affinity.ofComparison(k.aff, q.value_aff), .coll = k.coll } };
            },
            .like => |n| {
                const k = try b.expr(n.e, scope);
                const p = try b.expr(n.pattern, scope);
                const esc = if (n.escape) |s| try b.expr(s, scope) else null;
                x.op = .{ .like = .{ .glob = n.glob, .e = k, .pattern = p, .escape = esc, .not = n.not } };
                inherit(&x, &.{ k, p });
                if (esc) |s| inherit(&x, &.{s});
            },
            .case => |c| {
                const base = if (c.base) |s| try b.expr(s, scope) else null;
                if (base) |s| inherit(&x, &.{s});
                const whens = try b.a.alloc(plan.When, c.whens.len);
                for (c.whens, whens) |w, *o| {
                    const wx = try b.expr(w.when, scope);
                    const tx = try b.expr(w.then, scope);
                    o.* = .{ .when = wx, .then = tx, .aff = .none, .coll = .binary };
                    if (base) |s| {
                        o.aff = Affinity.ofComparison(s.aff, wx.aff);
                        o.coll = pickCollation(s, wx);
                    }
                    inherit(&x, &.{ wx, tx });
                }
                const els = if (c.else_) |s| try b.expr(s, scope) else null;
                if (els) |s| inherit(&x, &.{s});
                x.op = .{ .case = .{ .base = base, .whens = whens, .else_ = els } };
            },
            .call => |*c| return b.call(c, scope),
            .exists => |s| {
                const q = try b.subquery(s, scope, &x);
                x.op = .{ .exists = q };
            },
            .subquery => |s| {
                const q = try b.subquery(s, scope, &x);
                try b.oneColumn(q);
                x.op = .{ .scalar = q };
                x.aff = q.value_aff;
            },
        }
        return b.mk(x);
    }

    fn aggKind(c: *const ast.Call) ?plan.AggKind {
        const names = std.StaticStringMapWithEql(plan.AggKind, std.ascii.eqlIgnoreCase).initComptime(.{
            .{ "count", .count }, .{ "sum", .sum },                   .{ "total", .total },             .{ "avg", .avg },
            .{ "min", .min },     .{ "max", .max },                   .{ "group_concat", .group_concat }, .{ "string_agg", .group_concat },
        });
        const k = names.get(c.name) orelse return null;
        if ((k == .min or k == .max) and c.args.len != 1) return null; // the scalar function
        return k;
    }

    fn call(b: *Binder, c: *const ast.Call, scope: *Scope) Error!*X {
        if (aggKind(c)) |k| return b.aggregate(k, c, scope);
        const info = func.find(c.name) orelse return b.diag.fail(error.Sql, "no such function: {s}", .{c.name});
        if (c.distinct or c.filter != null or c.order_by.len > 0) return b.diag.fail(error.Sql, "DISTINCT, FILTER and ORDER BY may only be used with aggregate functions: {s}()", .{c.name});
        if (c.star or c.args.len < info.min or c.args.len > info.max) return b.diag.fail(error.Sql, "wrong number of arguments to function {s}()", .{c.name});
        const args = try b.a.alloc(*X, c.args.len);
        var x: X = .{ .op = undefined, .vol = func.isVolatile(info.id) };
        if (x.vol) scope.vol = true;
        var coll: Collation = .binary;
        var ranked = false;
        for (c.args, args) |e, *o| {
            o.* = try b.expr(e, scope);
            inherit(&x, &.{o.*});
            if (!ranked and o.*.coll_rank != .none) {
                coll = o.*.coll;
                ranked = true;
            }
        }
        x.op = .{ .call = .{ .id = info.id, .args = args, .coll = coll } };
        return b.mk(x);
    }

    fn aggregate(b: *Binder, k: plan.AggKind, c: *const ast.Call, scope: *Scope) Error!*X {
        if (b.restricted) |w| return b.diag.fail(error.Sql, "misuse of aggregate function {s}() in {s}", .{ c.name, w });
        const list = scope.aggs orelse return b.diag.fail(error.Sql, "misuse of aggregate function {s}()", .{c.name});
        const max: usize = if (k == .group_concat) 2 else 1;
        const bad = if (c.star) k != .count else c.args.len > max or (c.args.len == 0 and k != .count);
        if (bad) return b.diag.fail(error.Sql, "wrong number of arguments to function {s}()", .{c.name});
        if (c.order_by.len > 0) return b.diag.fail(error.Unsupported, "ORDER BY inside an aggregate is not supported", .{});
        if (c.distinct and c.args.len != 1) return b.diag.fail(error.Sql, "DISTINCT aggregates must have exactly one argument", .{});
        scope.aggs = null; // aggregates do not nest
        defer scope.aggs = list;
        const was = scope.correlated;
        scope.correlated = false;
        const arg = if (c.args.len > 0) try b.expr(c.args[0], scope) else null;
        const sep = if (c.args.len > 1) try b.expr(c.args[1], scope) else null;
        const filter = if (c.filter) |f| try b.expr(f, scope) else null;
        // SQL gives an aggregate over outer columns alone to the outer query.
        if (arg != null and arg.?.refs == 0 and scope.correlated)
            return b.diag.fail(error.Unsupported, "an aggregate over columns of an outer query is not supported", .{});
        scope.correlated = scope.correlated or was;
        const n = list.items.len;
        if (n >= b.limits.columns) return b.diag.fail(error.Limit, "too many aggregates", .{});
        try list.append(b.a, .{ .kind = k, .arg = arg, .sep = sep, .distinct = c.distinct, .filter = filter, .coll = if (arg) |x| x.coll else .binary });
        return b.mk(.{ .op = .{ .agg = .{ .depth = 0, .n = @intCast(n) } }, .refs = if (arg) |x| x.refs else 0 });
    }
};

pub fn isCatalogName(name: []const u8) bool {
    return eqlName(name, "sqlite_schema") or eqlName(name, "sqlite_master");
}
