//! The planner: for each SELECT, the order of its nested loops and how each table is read.
//!
//! Join order is greedy: from the tables that may come next, take the one that adds the
//! least work; with few tables every table is tried as the first. A table is read by rowid,
//! by an index, through a hash table built on the fly when only an equality is known, or in
//! full. An access path only narrows what is read: every condition it did not decide exactly
//! is still checked on the row.

const std = @import("std");
const ast = @import("ast.zig");
const plan = @import("plan.zig");
const schema = @import("schema.zig");
const value = @import("value.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const X = plan.X;
const Affinity = value.Affinity;

/// Table sizes, as far as they are known.
pub const Stats = struct {
    ctx: ?*anyopaque = null,
    rowsFn: ?*const fn (ctx: *anyopaque, t: *const schema.Table) f64 = null,

    fn rows(s: *const Stats, t: *const schema.Table) f64 {
        const f = s.rowsFn orelse return 1000;
        return @max(f(s.ctx.?, t), 1);
    }
};

/// One condition of an AND chain. `left`: from the ON of the LEFT JOIN of that table.
pub const Term = struct { x: *X, left: ?u16 };

pub const Order = []const plan.SortKey;

const Op = enum { eq, is, lt, le, gt, ge, in };

/// A condition on one column of a table: `col op rhs`.
const Constraint = struct {
    term: u32,
    col: u16,
    op: Op,
    rhs: *X,
    list: []*X = &.{},
    aff: Affinity,
    coll: value.Collation,
    /// The condition is nothing but this constraint.
    whole: bool,
};

const Choice = struct {
    access: plan.Access,
    /// Work to set the access up once, and per pass.
    setup: f64,
    cost: f64,
    /// Rows per pass that survive every condition checkable by then.
    rows: f64,
    /// Terms the access decides exactly.
    exact: []const u32 = &.{},
};

const Planner = struct {
    a: Allocator,
    sel: *plan.Select,
    kinds: []const ast.JoinKind,
    terms: []const Term,
    sizes: []f64,
    /// Constraints per table.
    cons: [][]Constraint,
    /// Passes over the table being chosen for: rows of the loops around it.
    outer: f64 = 1,

    fn bit(i: usize) u64 {
        return @as(u64, 1) << @intCast(i);
    }

    fn collect(p: *Planner) Error!void {
        for (p.cons, 0..) |*out, i| {
            var list: std.ArrayList(Constraint) = .empty;
            const s: u16 = @intCast(i);
            for (p.terms, 0..) |t, n| {
                if (t.x.vol) continue;
                // A LEFT JOIN's table is narrowed by its own ON alone; WHERE comes after.
                if (p.kinds[i] == .left and t.left != s) continue;
                if (p.kinds[i] != .left and t.left != null) continue;
                try addConstraints(p.a, &list, t.x, @intCast(n), s);
            }
            out.* = list.items;
        }
    }

    fn addConstraints(a: Allocator, out: *std.ArrayList(Constraint), x: *X, term: u32, s: u16) Error!void {
        switch (x.op) {
            .cmp => |c| {
                const op: Op = switch (c.op) {
                    .eq => .eq,
                    .is => .is,
                    .lt => .lt,
                    .le => .le,
                    .gt => .gt,
                    .ge => .ge,
                    .ne, .is_not => return,
                };
                if (ownColumn(c.l, c.r, s)) |col| try out.append(a, .{ .term = term, .col = col, .op = op, .rhs = c.r, .aff = c.aff, .coll = c.coll, .whole = true });
                if (ownColumn(c.r, c.l, s)) |col| {
                    const flipped: Op = switch (op) {
                        .lt => .gt,
                        .le => .ge,
                        .gt => .lt,
                        .ge => .le,
                        else => op,
                    };
                    try out.append(a, .{ .term = term, .col = col, .op = flipped, .rhs = c.l, .aff = c.aff, .coll = c.coll, .whole = true });
                }
            },
            .between => |b| {
                if (b.not) return;
                if (ownColumn(b.e, b.lo, s)) |col| try out.append(a, .{ .term = term, .col = col, .op = .ge, .rhs = b.lo, .aff = b.lo_aff, .coll = b.lo_coll, .whole = false });
                if (ownColumn(b.e, b.hi, s)) |col| try out.append(a, .{ .term = term, .col = col, .op = .le, .rhs = b.hi, .aff = b.hi_aff, .coll = b.hi_coll, .whole = false });
            },
            .in_list => |l| {
                if (l.not or l.list.len == 0) return;
                for (l.list) |i| if (i.refs & bit(s) != 0) return;
                const col = l.e.localCol() orelse return;
                if (col.src == s) try out.append(a, .{ .term = term, .col = col.col, .op = .in, .rhs = l.list[0], .list = l.list, .aff = l.aff, .coll = l.coll, .whole = true });
            },
            .is_null => |n| {
                if (n.not) return;
                const col = n.e.localCol() orelse return;
                if (col.src != s) return;
                const nul = try a.create(X);
                nul.* = .{ .op = .{ .lit = .null } };
                try out.append(a, .{ .term = term, .col = col.col, .op = .is, .rhs = nul, .aff = .none, .coll = .binary, .whole = true });
            },
            else => {},
        }
    }

    fn ownColumn(x: *const X, other: *const X, s: u16) ?u16 {
        const c = x.localCol() orelse return null;
        return if (c.src == s and other.refs & bit(s) == 0) c.col else null;
    }

    fn rhsReady(c: *const Constraint, bound: u64) bool {
        for (c.list) |i| if (i.refs & ~bound != 0) return false;
        return c.rhs.refs & ~bound == 0;
    }

    /// The best way to read table `s` when the tables in `bound` have a row.
    fn choose(p: *Planner, s: usize, bound: u64) Error!Choice {
        const n = p.sizes[s];
        const src = &p.sel.sources[s];
        var best: Choice = .{ .access = .{ .scan = .{} }, .setup = 0, .cost = n + 1, .rows = n };
        const cons = p.cons[s];
        if (src.kind == .table) {
            const t = src.kind.table;
            try p.tryRowid(&best, cons, src.ncols, n, bound);
            for (t.indexes) |ix| try p.tryIndex(&best, cons, ix, n, bound);
        }
        if (n > 4 and bound != 0) try p.tryHash(&best, cons, n, bound);

        // Conditions the access did not count still thin the rows out.
        var thin: f64 = 1;
        for (p.terms) |t| {
            if (t.x.refs & bit(s) == 0 or t.x.refs & ~(bound | bit(s)) != 0) continue;
            if (t.left != null and t.left != @as(u16, @intCast(s))) continue;
            thin *= if (t.x.op == .cmp and t.x.op.cmp.op == .eq) 0.1 else 0.4;
        }
        best.rows = @min(best.rows, @max(n * thin, 0.01));
        if (p.kinds[s] == .left) best.rows = @max(best.rows, 1);
        return best;
    }

    /// Take `c` if it is less work over all passes; setting up is paid once.
    fn offer(p: *const Planner, best: *Choice, c: Choice) void {
        if (c.setup + p.outer * c.cost < best.setup + p.outer * best.cost) best.* = c;
    }

    fn tryRowid(p: *Planner, best: *Choice, cons: []const Constraint, rowid: u16, n: f64, bound: u64) Error!void {
        var lo: ?plan.Bound = null;
        var hi: ?plan.Bound = null;
        for (cons) |*c| {
            if (c.col != rowid or !rhsReady(c, bound)) continue;
            switch (c.op) {
                .eq, .is => p.offer(best, .{ .access = .{ .rowid_eq = c.rhs }, .setup = 0, .cost = 1.1, .rows = 1 }),
                .in => {
                    const k: f64 = @floatFromInt(c.list.len);
                    p.offer(best, .{ .access = .{ .rowid_in = c.list }, .setup = 0, .cost = 1.1 * k, .rows = @min(k, n) });
                },
                .gt, .ge => if (lo == null) {
                    lo = .{ .x = c.rhs, .inclusive = c.op == .ge };
                },
                .lt, .le => if (hi == null) {
                    hi = .{ .x = c.rhs, .inclusive = c.op == .le };
                },
            }
        }
        if (lo == null and hi == null) return;
        const part: f64 = if (lo != null and hi != null) 0.1 else 0.35;
        p.offer(best, .{ .access = .{ .rowid_range = .{ .lo = lo, .hi = hi } }, .setup = 0, .cost = n * part + 1, .rows = n * part });
    }

    fn fits(ix: *const schema.Index, at: usize, c: *const Constraint, bound: u64) bool {
        const ic = ix.cols[at];
        if (c.col != ic.col or !rhsReady(c, bound)) return false;
        if (c.op == .is and c.rhs.op == .lit and c.rhs.op.lit == .null) return true;
        return c.coll == ic.coll and ix.table.cols[ic.col].aff.indexable(c.aff);
    }

    fn tryIndex(p: *Planner, best: *Choice, cons: []const Constraint, ix: *schema.Index, n: f64, bound: u64) Error!void {
        var eq: std.ArrayList(plan.Probe) = .empty;
        var rows = n;
        var access: plan.IndexAccess = .{ .index = ix, .eq = &.{} };
        var one_row = ix.unique;
        var times: f64 = 1;
        next: for (0..ix.cols.len) |at| {
            for (cons) |*c| if ((c.op == .eq or c.op == .is) and fits(ix, at, c, bound)) {
                try eq.append(p.a, .{ .x = c.rhs, .aff = c.aff, .nulls = c.op == .is });
                rows *= if (at == 0) 0.1 else 0.3;
                if (c.op == .is) one_row = false;
                continue :next;
            };
            one_row = false;
            for (cons) |*c| if (c.op == .in and fits(ix, at, c, bound)) {
                access.in = c.list;
                access.in_aff = c.aff;
                times = @floatFromInt(c.list.len);
                rows = @min(rows * 0.1 * times, n);
                break :next;
            };
            for (cons) |*c| {
                const low = c.op == .gt or c.op == .ge;
                const high = c.op == .lt or c.op == .le;
                if (!(low and access.lo == null or high and access.hi == null) or !fits(ix, at, c, bound)) continue;
                // One conversion serves both ends.
                if ((access.lo != null or access.hi != null) and access.range_aff != c.aff) continue;
                access.range_aff = c.aff;
                const b: plan.Bound = .{ .x = c.rhs, .inclusive = c.op == .ge or c.op == .le };
                if (low) access.lo = b else access.hi = b;
                rows *= 0.3;
            }
            break;
        }
        if (eq.items.len == 0 and access.in == null and access.lo == null and access.hi == null) return;
        access.eq = eq.items;
        if (one_row) rows = 1;
        // Every entry found costs a second lookup, for its row.
        p.offer(best, .{ .access = .{ .index = access }, .setup = 0, .cost = 1.2 * times + rows * 2, .rows = rows });
    }

    fn tryHash(p: *Planner, best: *Choice, cons: []const Constraint, n: f64, bound: u64) Error!void {
        var own: std.ArrayList(*X) = .empty;
        var probe: std.ArrayList(*X) = .empty;
        var affs: std.ArrayList(Affinity) = .empty;
        var colls: std.ArrayList(value.Collation) = .empty;
        var exact: std.ArrayList(u32) = .empty;
        var rows = n;
        for (cons) |*c| {
            if (c.op != .eq or !c.whole or c.rhs.refs == 0 or !rhsReady(c, bound)) continue;
            const cmp = p.terms[c.term].x.op.cmp;
            try own.append(p.a, if (cmp.r == c.rhs) cmp.l else cmp.r);
            try probe.append(p.a, c.rhs);
            try affs.append(p.a, c.aff);
            try colls.append(p.a, c.coll);
            try exact.append(p.a, c.term);
            rows *= 0.1;
        }
        if (own.items.len == 0) return;
        p.offer(best, .{
            .access = .{ .hash = .{ .own = own.items, .probe = probe.items, .affs = affs.items, .colls = colls.items } },
            // Building pays off only over several passes.
            .setup = 1.5 * n,
            .cost = 1 + rows,
            .rows = rows,
            .exact = exact.items,
        });
    }

    const Path = struct { order: []u16, picks: []Choice, cost: f64 };

    /// Greedy order, beginning with `first` when given.
    fn walk(p: *Planner, first: ?usize) Error!?Path {
        const n = p.sel.sources.len;
        const order = try p.a.alloc(u16, n);
        const picks = try p.a.alloc(Choice, n);
        var bound: u64 = 0;
        var outer: f64 = 1;
        var total: f64 = 0;
        for (0..n) |step| {
            var best: ?usize = null;
            var best_score: f64 = std.math.inf(f64);
            var pick: Choice = undefined;
            for (0..n) |s| {
                if (bound & bit(s) != 0) continue;
                if (step == 0) if (first) |f| if (f != s) continue;
                // A LEFT JOIN comes after everything written before it.
                if (p.kinds[s] == .left and bound & (bit(s) - 1) != bit(s) - 1) continue;
                p.outer = outer;
                const c = try p.choose(s, bound);
                const score = c.setup + outer * c.cost + outer * c.rows;
                if (score < best_score) {
                    best_score = score;
                    best = s;
                    pick = c;
                }
            }
            const s = best orelse return null;
            order[step] = @intCast(s);
            picks[step] = pick;
            bound |= bit(s);
            total += pick.setup + outer * pick.cost;
            outer *= pick.rows;
        }
        return .{ .order = order, .picks = picks, .cost = total + outer };
    }
};

/// Fill in `sel.loops` and `sel.pre`. `order`: what the rows should be sorted by, if this
/// SELECT's own rows are what gets sorted; `presorted` is set when no sort is needed.
pub fn select(a: Allocator, stats: *const Stats, sel: *plan.Select, kinds: []const ast.JoinKind, terms: []const Term, order: Order, has_limit: bool, presorted: ?*bool) Error!void {
    const n = sel.sources.len;
    var pre: std.ArrayList(*X) = .empty;
    if (n == 0) {
        for (terms) |t| try pre.append(a, t.x);
        sel.pre = pre.items;
        return;
    }
    const sizes = try a.alloc(f64, n);
    for (sel.sources, sizes) |*s, *z| z.* = switch (s.kind) {
        .table => |t| stats.rows(t),
        .query => 100,
        .catalog => 20,
    };
    var p: Planner = .{ .a = a, .sel = sel, .kinds = kinds, .terms = terms, .sizes = sizes, .cons = try a.alloc([]Constraint, n) };
    try p.collect();

    var path = (try p.walk(null)).?;
    if (n > 1 and n <= 8) for (0..n) |first| if (kinds[first] == .inner) {
        const other = (try p.walk(first)) orelse continue;
        if (other.cost < path.cost) path = other;
    };

    const loops = try a.alloc(plan.Loop, n);
    var bound: u64 = 0;
    const placed = try a.alloc(bool, terms.len);
    @memset(placed, false);
    for (terms, placed) |t, *done| if (t.x.refs == 0 and t.left == null and !t.x.vol) {
        try pre.append(a, t.x);
        done.* = true;
    };
    sel.pre = pre.items;
    for (path.order, path.picks, loops, 0..) |s, pick, *l, step| {
        const own = Planner.bit(s);
        bound |= own;
        const left = kinds[s] == .left;
        const last = step == n - 1;
        for (pick.exact) |i| placed[i] = true;
        var on: std.ArrayList(*X) = .empty;
        var where: std.ArrayList(*X) = .empty;
        var early: std.ArrayList(*X) = .empty;
        for (terms, placed) |t, *done| {
            if (done.*) continue;
            const mine = t.left == s;
            if (t.left != null and !mine) continue;
            if (!mine and (t.x.refs & ~bound != 0 or (t.x.vol and !last))) continue;
            done.* = true;
            if (pick.access == .hash and mine == left and t.x.refs == own and !t.x.vol) {
                try early.append(a, t.x);
            } else if (mine) try on.append(a, t.x) else try where.append(a, t.x);
        }
        l.* = .{ .src = s, .access = pick.access, .left = left, .on = on.items, .build = early.items, .where = where.items, .rows = pick.rows };
    }
    sel.loops = loops;
    if (order.len > 0) presorted.?.* = sorted(sel, order, has_limit);
}

/// Whether the first loop can deliver `order`, turning it around or switching a full scan
/// to an index when that is what it takes.
fn sorted(sel: *plan.Select, order: Order, has_limit: bool) bool {
    const l = &sel.loops[0];
    const src = &sel.sources[l.src];
    if (src.kind != .table) return false;
    const desc = order[0].desc;
    const lead = sel.result[order[0].col].localCol() orelse return false;
    if (lead.src != l.src) return false;
    if (lead.col == src.ncols and (l.access == .scan or l.access == .rowid_range)) {
        // Rowids are unique: keys after the first matter only if they read another table.
        if (!onlyFrom(sel, l.src, order)) return false;
        switch (l.access) {
            .scan => |*s| s.reverse = desc,
            .rowid_range => |*r| r.reverse = desc,
            else => unreachable,
        }
        return true;
    }
    if (l.access == .index) {
        if (l.access.index.in != null) return false;
        if (!covers(sel, l.src, src.ncols, l.access.index.index, l.access.index.eq.len, order)) return false;
        l.access.index.reverse = desc;
        return true;
    }
    // Reading everything through an index costs a lookup per row; worth it only to stop early.
    if (l.access != .scan or !has_limit) return false;
    for (src.kind.table.indexes) |ix| if (covers(sel, l.src, src.ncols, ix, 0, order)) {
        l.access = .{ .index = .{ .index = ix, .eq = &.{}, .reverse = desc } };
        return true;
    };
    return false;
}

/// One row of `src` may meet many of the other tables, which these keys then cannot order.
fn onlyFrom(sel: *const plan.Select, src: u16, order: Order) bool {
    if (sel.loops.len == 1) return true;
    for (order) |k| if (sel.result[k.col].refs != @as(u64, 1) << @intCast(src)) return false;
    return true;
}

fn covers(sel: *const plan.Select, src: u16, rowid: u16, ix: *const schema.Index, fixed: usize, order: Order) bool {
    if (ix.long_keys) return false;
    var at = fixed;
    keys: for (order) |k| {
        const c = sel.result[k.col].localCol() orelse return false;
        if (c.src != src) return false;
        for (ix.cols[0..fixed]) |f| if (f.col == c.col and f.coll == k.coll) continue :keys;
        if (k.desc != order[0].desc or k.nulls_first == k.desc) return false;
        if (at == ix.cols.len) return c.col == rowid and onlyFrom(sel, src, order);
        if (ix.cols[at].col != c.col or ix.cols[at].coll != k.coll) return false;
        at += 1;
    }
    return true;
}
