//! Running a query: nested loops over access paths, then grouping, projection, DISTINCT,
//! set operations, sorting and LIMIT. Pull model: `next` produces one row at a time and a
//! row stays valid until the next call. Only what must be is materialised.

const std = @import("std");
const ast = @import("ast.zig");
const plan = @import("plan.zig");
const value = @import("value.zig");
const codec = @import("codec.zig");
const common = @import("common.zig");
const store = @import("store.zig");
const schema = @import("schema.zig");
const ev = @import("eval.zig");
const agg = @import("agg.zig");
const memory = @import("memory.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const Value = value.Value;
const Env = ev.Env;
const Frame = ev.Frame;
const Scratch = memory.Scratch;
const eval = ev.eval;

/// Longest encoded value part of an index key; longer ones are cut (SPEC.md).
pub const max_index_key = 480;

const KeySet = std.StringHashMapUnmanaged(void);

/// The running state of `q`, created on first use and kept for the statement's run.
pub fn queryRun(env: *Env, q: *const plan.Query) Error!*QueryRun {
    if (env.queries[q.id]) |r| return r;
    const r = try env.a.create(QueryRun);
    r.* = .{ .env = env, .q = q, .arena = .init(env.gpa), .order = .init(env.gpa) };
    env.queries[q.id] = r;
    return r;
}

fn selectRun(env: *Env, sel: *const plan.Select) Error!*SelectRun {
    if (env.selects[sel.id]) |r| return r;
    const r = try env.a.create(SelectRun);
    r.* = .{ .env = env, .sel = sel, .loops = try env.a.alloc(LoopRun, sel.loops.len), .tmp = .init(env.gpa), .out_tmp = .init(env.gpa), .arena = .init(env.gpa) };
    r.frame = .{ .parent = null, .rows = try env.a.alloc([]const Value, sel.sources.len) };
    r.out = try env.a.alloc(Value, sel.result.len);
    for (sel.loops, r.loops) |*l, *run| {
        const src = &sel.sources[l.src];
        run.* = .{ .r = r, .l = l, .src = src, .row = try env.a.alloc(Value, @as(usize, src.ncols) + 1), .arena = .init(env.gpa) };
        @memset(run.row, .null);
    }
    env.selects[sel.id] = r;
    return r;
}

/// Free what the runs of a statement hold outside its arena.
pub fn closeAll(env: *Env) void {
    for (env.queries) |*q| if (q.*) |r| {
        r.arena.deinit();
        r.order.deinit();
        q.* = null;
    };
    for (env.selects) |*s| if (s.*) |r| {
        r.tmp.deinit();
        r.out_tmp.deinit();
        r.arena.deinit();
        for (r.loops) |*l| {
            if (l.cursor) |c| c.destroy(env.gpa);
            l.buf.deinit(env.gpa);
            l.lo.deinit(env.gpa);
            l.hi.deinit(env.gpa);
            l.arena.deinit();
        }
        s.* = null;
    };
}

// ---- one query --------------------------------------------------------------------------

pub const QueryRun = struct {
    env: *Env,
    q: *const plan.Query,
    arena: std.heap.ArenaAllocator,
    /// Scratch for LIMIT and VALUES.
    order: Scratch,
    parent: ?*Frame = null,
    /// Set when the rows are collected first (sorts, set operations, VALUES).
    rows: ?[]const []const Value = null,
    at: usize = 0,
    /// Rows still to skip and to deliver; null = no limit.
    skip: u64 = 0,
    left: ?u64 = null,
    /// Result kept between evaluations of an uncorrelated subquery: it runs once per
    /// statement, also when that statement changes what it read.
    memo: union(enum) { none, scalar: Value, any: bool, set: Set } = .none,

    const Set = struct { keys: KeySet, has_null: bool, aff: value.Affinity, coll: value.Collation };

    pub fn open(r: *QueryRun, parent: ?*Frame) Error!void {
        const env = r.env;
        _ = r.arena.reset(.retain_capacity);
        r.order.reset();
        r.memo = .none;
        r.parent = parent;
        r.rows = null;
        r.at = 0;
        r.skip = 0;
        r.left = null;
        var none: Frame = .{ .parent = null, .rows = &.{} };
        const tmp = r.order.allocator();
        if (r.q.limit) |x| {
            const n = try limitValue(env, try eval(env, x, &none, tmp));
            if (n >= 0) r.left = @intCast(n);
        }
        if (r.q.offset) |x| r.skip = @intCast(@max(try limitValue(env, try eval(env, x, &none, tmp)), 0));
        if (r.left == @as(u64, 0)) {
            r.rows = &.{};
            return;
        }
        const single = r.q.cores.len == 1;
        if (single and r.q.cores[0].body == .select and (r.q.order.len == 0 or r.q.presorted)) {
            return (try selectRun(env, r.q.cores[0].body.select)).open(parent);
        }
        try r.collect(parent);
    }

    fn limitValue(env: *Env, v: Value) Error!i64 {
        const n = value.Affinity.integer.apply(v, env.a) catch return error.OutOfMemory;
        if (n != .int) return env.diag.fail(error.Mismatch, "datatype mismatch", .{});
        return n.int;
    }

    pub fn next(r: *QueryRun) Error!?[]const Value {
        if (r.left) |*n| if (n.* == 0) return null;
        while (true) {
            const row = (if (r.rows) |rows| blk: {
                if (r.at >= rows.len) break :blk null;
                r.at += 1;
                break :blk rows[r.at - 1];
            } else try r.env.selects[r.q.cores[0].body.select.id].?.next()) orelse return null;
            if (r.skip > 0) {
                r.skip -= 1;
                continue;
            }
            if (r.left) |*n| n.* -= 1;
            return row[0..r.q.ncols()];
        }
    }

    fn collect(r: *QueryRun, parent: ?*Frame) Error!void {
        const env = r.env;
        const a = r.arena.allocator();
        const q = r.q;
        var rows: std.ArrayList([]const Value) = .empty;
        for (q.cores) |*c| {
            var add: std.ArrayList([]const Value) = .empty;
            const into = if (c.op == .first or c.op == .union_all) &rows else &add;
            switch (c.body) {
                .select => |s| {
                    const run = try selectRun(env, s);
                    try run.open(parent);
                    while (try run.next()) |row| try into.append(a, try dupeRow(a, row));
                },
                .values => |v| {
                    var f: Frame = .{ .parent = parent, .rows = &.{} };
                    for (v.rows) |exprs| {
                        r.order.reset();
                        const row = try a.alloc(Value, exprs.len);
                        for (exprs, row) |x, *o| o.* = try (try eval(env, x, &f, r.order.allocator())).dupe(a);
                        try into.append(a, row);
                    }
                },
            }
            switch (c.op) {
                .first, .union_all => {},
                .union_ => {
                    try rows.appendSlice(a, add.items);
                    try r.toSet(a, &rows, null, false);
                },
                .intersect, .except => {
                    var right: KeySet = .empty;
                    for (add.items) |row| try right.put(a, try r.rowKey(a, row), {});
                    try r.toSet(a, &rows, &right, c.op == .intersect);
                },
            }
        }
        if (q.order.len > 0) std.sort.block([]const Value, rows.items, q.order, sortsBefore);
        r.rows = rows.items;
    }

    fn rowKey(r: *QueryRun, a: Allocator, row: []const Value) Error![]const u8 {
        var k: std.ArrayList(u8) = .empty;
        for (row[0..r.q.ncols()], r.q.colls) |v, c| try codec.encodeKey(&k, a, v, c);
        return k.items;
    }

    const Keyed = struct { key: []const u8, row: []const Value };

    /// Drop duplicates, and rows whose membership in `other` is not `want`; sort by value.
    fn toSet(r: *QueryRun, a: Allocator, rows: *std.ArrayList([]const Value), other: ?*const KeySet, want: bool) Error!void {
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        var out: std.ArrayList(Keyed) = .empty;
        for (rows.items) |row| {
            const k = try r.rowKey(a, row);
            if (other) |o| if (o.contains(k) != want) continue;
            const g = try seen.getOrPut(a, k);
            if (g.found_existing) {
                // Of equal rows (1 and 1.0) UNION keeps the last, as SQLite does.
                if (other == null) out.items[g.value_ptr.*].row = row;
                continue;
            }
            g.value_ptr.* = out.items.len;
            try out.append(a, .{ .key = k, .row = row });
        }
        std.mem.sortUnstable(Keyed, out.items, {}, struct {
            fn less(_: void, x: Keyed, y: Keyed) bool {
                return std.mem.lessThan(u8, x.key, y.key);
            }
        }.less);
        rows.clearRetainingCapacity();
        for (out.items) |k| try rows.append(a, k.row);
    }

    fn sortsBefore(keys: []plan.SortKey, x: []const Value, y: []const Value) bool {
        for (keys) |k| {
            const p = x[k.col];
            const q = y[k.col];
            if ((p == .null) != (q == .null)) return (p == .null) == k.nulls_first;
            const o = value.order(p, q, k.coll);
            if (o != .eq) return (o == .lt) != k.desc;
        }
        return false;
    }

    // ---- as part of an expression -------------------------------------------------------

    fn fresh(r: *QueryRun) bool {
        return !r.q.correlated and !r.q.vol;
    }

    /// EXISTS
    pub fn any(r: *QueryRun, f: *Frame) Error!bool {
        if (r.memo == .any and r.fresh()) return r.memo.any;
        try r.open(f);
        const yes = (try r.next()) != null;
        r.memo = .{ .any = yes };
        return yes;
    }

    /// The first column of the first row, or NULL.
    pub fn scalar(r: *QueryRun, f: *Frame, tmp: Allocator) Error!Value {
        if (r.memo == .scalar and r.fresh()) return r.memo.scalar;
        try r.open(f);
        const row = (try r.next()) orelse &[_]Value{.null};
        if (r.q.correlated or r.q.vol) return row[0].dupe(tmp);
        const v = try row[0].dupe(r.arena.allocator());
        r.memo = .{ .scalar = v };
        return v;
    }

    /// `v IN (query)`; null = unknown.
    pub fn contains(r: *QueryRun, v: Value, aff: value.Affinity, coll: value.Collation, f: *Frame, tmp: Allocator) Error!?bool {
        if (r.q.correlated or r.q.vol) {
            try r.open(f);
            var unknown = false;
            while (try r.next()) |row| {
                if (v == .null) return null;
                const o = (try value.compare(v, row[0], aff, coll, tmp)) orelse {
                    unknown = true;
                    continue;
                };
                if (o == .eq) return true;
            }
            return if (unknown) null else false;
        }
        if (r.memo != .set or !r.fresh()) {
            try r.open(f);
            const a = r.arena.allocator();
            var set: Set = .{ .keys = .empty, .has_null = false, .aff = aff, .coll = coll };
            var key: std.ArrayList(u8) = .empty;
            while (try r.next()) |row| {
                if (row[0] == .null) {
                    set.has_null = true;
                    continue;
                }
                key.clearRetainingCapacity();
                try codec.encodeKey(&key, a, try ev.comparable(row[0], aff, a), coll);
                const g = try set.keys.getOrPut(a, key.items);
                if (!g.found_existing) g.key_ptr.* = try a.dupe(u8, key.items);
            }
            r.memo = .{ .set = set };
        }
        const set = &r.memo.set;
        if (set.keys.count() == 0 and !set.has_null) return false;
        if (v == .null) return null;
        var key: std.ArrayList(u8) = .empty;
        try codec.encodeKey(&key, tmp, try ev.comparable(v, aff, tmp), coll);
        if (set.keys.contains(key.items)) return true;
        return if (set.has_null) null else false;
    }
};

fn dupeRow(a: Allocator, row: []const Value) Error![]Value {
    const out = try a.alloc(Value, row.len);
    for (row, out) |v, *o| o.* = try v.dupe(a);
    return out;
}

// ---- one SELECT -------------------------------------------------------------------------

pub const SelectRun = struct {
    env: *Env,
    sel: *const plan.Select,
    loops: []LoopRun,
    frame: Frame = undefined,
    out: []Value = &.{},
    /// Values made while testing conditions, and those of the current result row.
    tmp: Scratch,
    out_tmp: Scratch,
    /// Groups and the DISTINCT set.
    arena: std.heap.ArenaAllocator,
    state: enum { new, running, done } = .done,
    groups: ?agg.Groups = null,
    group_at: usize = 0,
    seen: KeySet = .empty,

    pub fn open(r: *SelectRun, parent: ?*Frame) Error!void {
        r.frame.parent = parent;
        r.frame.aggs = &.{};
        for (r.loops) |*l| r.frame.rows[l.l.src] = l.row;
        _ = r.arena.reset(.retain_capacity);
        r.seen = .empty;
        r.groups = null;
        r.group_at = 0;
        r.state = .new;
        for (r.sel.pre) |x| {
            r.tmp.reset();
            if (!try ev.holds(r.env, x, &r.frame, r.tmp.allocator())) {
                r.state = .done;
                break;
            }
        }
    }

    pub fn next(r: *SelectRun) Error!?[]const Value {
        while (true) {
            if (r.sel.group != null) {
                if (!try r.nextGroup()) return null;
            } else if (!try r.joined()) return null;
            r.out_tmp.reset();
            const tmp = r.out_tmp.allocator();
            for (r.sel.result, r.out) |x, *o| o.* = try eval(r.env, x, &r.frame, tmp);
            if (r.sel.distinct and !try r.firstSeen()) continue;
            return r.out;
        }
    }

    fn firstSeen(r: *SelectRun) Error!bool {
        const a = r.arena.allocator();
        var key: std.ArrayList(u8) = .empty;
        const tmp = r.out_tmp.allocator();
        // Hidden ORDER BY columns do not take part: the first of equal rows stands for all.
        for (r.sel.result[0..r.visible()], r.out[0..r.visible()]) |x, v| try codec.encodeKey(&key, tmp, v, x.coll);
        const g = try r.seen.getOrPut(a, key.items);
        if (g.found_existing) return false;
        g.key_ptr.* = try a.dupe(u8, key.items);
        return true;
    }

    fn visible(r: *const SelectRun) usize {
        return r.sel.visible;
    }

    /// Advance the nested loops to the next combination that satisfies every condition.
    fn joined(r: *SelectRun) Error!bool {
        const n = r.loops.len;
        var i: usize = undefined;
        switch (r.state) {
            .done => return false,
            .new => {
                r.state = .running;
                if (n == 0) {
                    r.state = .done;
                    return true;
                }
                i = 0;
                try r.loops[0].open();
            },
            .running => i = n - 1,
        }
        while (true) {
            if (try r.loops[i].step()) {
                if (i + 1 == n) return true;
                i += 1;
                try r.loops[i].open();
            } else {
                if (i == 0) {
                    r.state = .done;
                    return false;
                }
                i -= 1;
            }
        }
    }

    fn nextGroup(r: *SelectRun) Error!bool {
        const g = &r.sel.group.?;
        if (r.groups == null) {
            r.groups = try agg.Groups.init(r.env, r.arena.allocator(), g, r.sel);
            while (try r.joined()) {
                r.tmp.reset();
                try r.groups.?.add(&r.frame, r.tmp.allocator());
            }
            try r.groups.?.finish();
        }
        while (r.group_at < r.groups.?.count()) {
            try r.groups.?.load(r.group_at, &r.frame);
            r.group_at += 1;
            r.tmp.reset();
            const h = g.having orelse return true;
            if (try ev.holds(r.env, h, &r.frame, r.tmp.allocator())) return true;
        }
        return false;
    }
};

// ---- one table --------------------------------------------------------------------------

const Hash = struct {
    /// Key to the first and last of its rows.
    map: std.StringHashMapUnmanaged(struct { first: u32, last: u32 }) = .empty,
    rows: std.ArrayList([]const Value) = .empty,
    next: std.ArrayList(u32) = .empty,

    const end = std.math.maxInt(u32);
};

const LoopRun = struct {
    r: *SelectRun,
    l: *const plan.Loop,
    src: *const plan.Source,
    /// The current row: columns, then the rowid.
    row: []Value,
    cursor: ?*store.Cursor = null,
    /// Bytes of a row fetched by rowid.
    buf: std.ArrayList(u8) = .empty,
    /// Key range being read, [lo, hi).
    lo: std.ArrayList(u8) = .empty,
    hi: std.ArrayList(u8) = .empty,
    /// Holds `rows` and `hash`.
    arena: std.heap.ArenaAllocator,
    /// Rows of a subquery or the catalog, or the hash table; kept while `built` says so.
    rows: []const []const Value = &.{},
    hash: Hash = .{},
    built: bool = false,
    built_gen: u64 = 0,
    at: usize = 0,
    /// Next row of the current hash chain.
    chain: u32 = Hash.end,
    /// IN: the keys (or rowids) still to look up.
    keys: []const []const u8 = &.{},
    ids: []const i64 = &.{},
    started: bool = false,
    empty: bool = false,
    /// LEFT JOIN: some row satisfied ON; the NULL row was delivered.
    matched: bool = false,
    padded: bool = false,

    fn open(s: *LoopRun) Error!void {
        s.started = false;
        s.empty = false;
        s.matched = false;
        s.padded = false;
        s.at = 0;
        const env = s.r.env;
        s.r.tmp.reset();
        const tmp = s.r.tmp.allocator();
        const f = &s.r.frame;
        if (s.src.kind != .table and s.l.access != .hash) return s.materialize();
        switch (s.l.access) {
            .scan => try s.idRange(null, null),
            .rowid_eq => |x| {
                s.ids = &.{};
                if (ev.asRowid(try eval(env, x, f, tmp))) |id| {
                    s.buf.clearRetainingCapacity();
                    const one = try s.idBuffer(1);
                    one[0] = id;
                    s.ids = one;
                }
            },
            .rowid_in => |list| {
                const ids = try s.idBuffer(list.len);
                var n: usize = 0;
                for (list) |x| if (ev.asRowid(try eval(env, x, f, tmp))) |id| {
                    ids[n] = id;
                    n += 1;
                };
                std.mem.sortUnstable(i64, ids[0..n], {}, std.sort.asc(i64));
                var m: usize = 0;
                for (ids[0..n]) |id| if (m == 0 or ids[m - 1] != id) {
                    ids[m] = id;
                    m += 1;
                };
                s.ids = ids[0..m];
            },
            .rowid_range => |r| {
                const lo = if (r.lo) |b| try s.idBound(b, .lo, tmp) else null;
                const hi = if (r.hi) |b| try s.idBound(b, .hi, tmp) else null;
                if (!s.empty) try s.idRange(lo, hi);
            },
            .index => |*ix| try s.openIndex(ix, tmp),
            .hash => |*h| {
                const keep = s.built and s.built_gen == env.tx.txn.gen and !s.r.sel.correlated and !(s.src.kind == .query and s.src.kind.query.vol);
                if (!keep) try s.buildHash();
                s.r.tmp.reset();
                s.chain = Hash.end;
                var key: std.ArrayList(u8) = .empty;
                for (h.probe, h.affs, h.colls) |x, aff, coll| {
                    const v = try eval(env, x, f, tmp);
                    if (v == .null) return;
                    try codec.encodeKey(&key, tmp, try ev.comparable(v, aff, tmp), coll);
                }
                if (s.hash.map.get(key.items)) |e| s.chain = e.first;
            },
        }
    }

    fn idBuffer(s: *LoopRun, n: usize) Error![]i64 {
        _ = s.arena.reset(.retain_capacity);
        return s.arena.allocator().alloc(i64, n);
    }

    fn cur(s: *LoopRun) Error!*store.Cursor {
        if (s.cursor == null) s.cursor = try store.Cursor.create(s.r.env.gpa);
        return s.cursor.?;
    }

    // ---- key ranges -------------------------------------------------------------------

    /// Read the rows of the table with rowids in [lo, hi].
    fn idRange(s: *LoopRun, lo: ?i64, hi: ?i64) Error!void {
        const gpa = s.r.env.gpa;
        const id = s.src.kind.table.id;
        s.lo.clearRetainingCapacity();
        s.hi.clearRetainingCapacity();
        try s.lo.appendSlice(gpa, &store.tablePrefix(id));
        if (lo) |x| try s.lo.appendSlice(gpa, &codec.orderedInt(x));
        try s.hi.appendSlice(gpa, &store.tablePrefix(id));
        if (hi) |x| try s.hi.appendSlice(gpa, &codec.orderedInt(x));
        s.hi.shrinkRetainingCapacity(codec.successor(s.hi.items));
    }

    /// A rowid bound, rounded outwards: the condition itself is checked on each row.
    fn idBound(s: *LoopRun, b: plan.Bound, end: enum { lo, hi }, tmp: Allocator) Error!?i64 {
        const v = value.Affinity.numeric.apply(try eval(s.r.env, b.x, &s.r.frame, tmp), tmp) catch return error.OutOfMemory;
        switch (v) {
            .null => {
                s.empty = true;
                return null;
            },
            .int => |i| return i,
            .real => |r| return @import("num.zig").realToInt(if (end == .lo) @floor(r) else @ceil(r)),
            // Every number is below every text and blob.
            .text, .blob => {
                if (end == .lo) s.empty = true;
                return null;
            },
        }
    }

    fn openIndex(s: *LoopRun, ix: *const plan.IndexAccess, tmp: Allocator) Error!void {
        const env = s.r.env;
        const gpa = env.gpa;
        const f = &s.r.frame;
        var base: std.ArrayList(u8) = .empty;
        for (ix.eq, ix.index.cols[0..ix.eq.len]) |p, c| {
            const v = try eval(env, p.x, f, tmp);
            if (v == .null and !p.nulls) {
                s.empty = true;
                return;
            }
            try codec.encodeKey(&base, tmp, try ev.comparable(v, p.aff, tmp), c.coll);
        }
        s.keys = &.{};
        if (ix.in) |list| {
            const coll = ix.index.cols[ix.eq.len].coll;
            _ = s.arena.reset(.retain_capacity);
            const a = s.arena.allocator();
            var keys: std.ArrayList([]const u8) = .empty;
            for (list) |x| {
                const v = try eval(env, x, f, tmp);
                if (v == .null) continue;
                var k: std.ArrayList(u8) = .empty;
                try k.appendSlice(a, base.items);
                try codec.encodeKey(&k, a, try ev.comparable(v, ix.in_aff, tmp), coll);
                k.shrinkRetainingCapacity(@min(k.items.len, max_index_key));
                try keys.append(a, k.items);
            }
            std.mem.sortUnstable([]const u8, keys.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            var m: usize = 0;
            for (keys.items) |k| if (m == 0 or !std.mem.eql(u8, keys.items[m - 1], k)) {
                keys.items[m] = k;
                m += 1;
            };
            s.keys = keys.items[0..m];
            if (m == 0) s.empty = true else try s.nextKey();
            return;
        }
        const head = store.indexPrefix(ix.index.id);
        s.lo.clearRetainingCapacity();
        s.hi.clearRetainingCapacity();
        try s.lo.appendSlice(gpa, &head);
        try s.hi.appendSlice(gpa, &head);
        const coll = if (ix.eq.len < ix.index.cols.len) ix.index.cols[ix.eq.len].coll else .binary;
        inline for (.{ ix.lo, ix.hi }, .{ &s.lo, &s.hi }, .{ true, false }) |bound, out, low| {
            var k: std.ArrayList(u8) = .empty;
            try k.appendSlice(tmp, base.items);
            var above = !low; // the range ends after every key with this prefix
            if (bound) |b| {
                const v = try eval(env, b.x, f, tmp);
                if (v == .null) {
                    s.empty = true;
                    return;
                }
                try codec.encodeKey(&k, tmp, try ev.comparable(v, ix.range_aff, tmp), coll);
                above = b.inclusive != low;
                // A cut bound no longer tells its own neighbours apart: include them.
                if (k.items.len > max_index_key) above = !low;
            } else if (low and ix.hi != null) {
                try k.append(tmp, codec.KeyTag.null_ + 1); // NULL is below nothing
            }
            try out.appendSlice(gpa, k.items[0..@min(k.items.len, max_index_key)]);
            if (above) out.shrinkRetainingCapacity(codec.successor(out.items));
        }
    }

    /// IN: make the next listed key the range to read.
    fn nextKey(s: *LoopRun) Error!void {
        const gpa = s.r.env.gpa;
        const head = store.indexPrefix(s.l.access.index.index.id);
        const k = s.keys[s.at];
        s.at += 1;
        s.lo.clearRetainingCapacity();
        s.hi.clearRetainingCapacity();
        try s.lo.appendSlice(gpa, &head);
        try s.lo.appendSlice(gpa, k);
        try s.hi.appendSlice(gpa, s.lo.items);
        s.hi.shrinkRetainingCapacity(codec.successor(s.hi.items));
        s.started = false;
    }

    /// The next entry of [lo, hi), in either direction.
    fn entry(s: *LoopRun, reverse: bool) Error!?@import("zig_db").Entry {
        const c = try s.cur();
        const tx = s.r.env.tx;
        const first = !s.started;
        s.started = true;
        const e = (if (reverse)
            (if (first) try c.seekBefore(tx, s.hi.items) else try c.prev())
        else
            (if (first) try c.seek(tx, s.lo.items) else try c.next())) orelse return null;
        const inside = if (reverse) !std.mem.lessThan(u8, e.key, s.lo.items) else std.mem.lessThan(u8, e.key, s.hi.items);
        return if (inside) e else null;
    }

    fn scanRow(s: *LoopRun, reverse: bool) Error!bool {
        const e = (try s.entry(reverse)) orelse return false;
        if (e.key.len != store.row_key_len) return error.Corrupt;
        try s.decode(e.value, codec.readOrderedInt(e.key[5..13]));
        return true;
    }

    fn decode(s: *LoopRun, bytes: []const u8, rowid: i64) Error!void {
        codec.decodeRecord(bytes, s.row[0..s.src.needed]) catch return s.r.env.diag.fail(error.Corrupt, "database disk image is malformed", .{});
        s.row[s.src.ncols] = .{ .int = rowid };
    }

    fn fetch(s: *LoopRun, rowid: i64) Error!bool {
        const env = s.r.env;
        const key = store.rowKey(s.src.kind.table.id, rowid);
        const bytes = (try env.tx.get(&key)) orelse return false;
        s.buf.clearRetainingCapacity();
        try s.buf.appendSlice(env.gpa, bytes);
        try s.decode(s.buf.items, rowid);
        return true;
    }

    // ---- rows made in advance ---------------------------------------------------------

    /// The rows of a FROM subquery or of the catalog, computed once unless they depend on
    /// an enclosing row.
    fn materialize(s: *LoopRun) Error!void {
        const env = s.r.env;
        const again = s.src.kind == .query and s.src.kind.query.correlated;
        if (s.built and !again) return;
        _ = s.arena.reset(.retain_capacity);
        const a = s.arena.allocator();
        var rows: std.ArrayList([]const Value) = .empty;
        switch (s.src.kind) {
            .query => |q| {
                const run = try queryRun(env, q);
                try run.open(s.r.frame.parent);
                while (try run.next()) |row| {
                    const own = try dupeRow(a, row);
                    // A column that is REAL by its first part is REAL in every part.
                    if (q.cores.len > 1) for (own, q.affs) |*v, aff| if (aff == .real and v.* == .int) {
                        const i = v.int; // read it before the union changes its tag
                        v.* = .{ .real = @floatFromInt(i) };
                    };
                    try rows.append(a, own);
                }
            },
            .catalog => for (env.sch.entries) |e| {
                const row = try a.alloc(Value, 5);
                row[0] = .{ .text = e.kind };
                row[1] = .{ .text = e.name };
                row[2] = .{ .text = e.table };
                row[3] = .{ .int = if (std.mem.eql(u8, e.kind, "view")) 0 else e.id };
                row[4] = if (e.sql) |q| .{ .text = q } else .null;
                try rows.append(a, row);
            },
            .table => unreachable,
        }
        s.rows = rows.items;
        s.built = true;
        s.built_gen = env.tx.txn.gen;
    }

    fn buildHash(s: *LoopRun) Error!void {
        const env = s.r.env;
        const h = &s.l.access.hash;
        const f = &s.r.frame;
        s.hash = .{};
        if (s.src.kind == .table) {
            _ = s.arena.reset(.retain_capacity);
            try s.idRange(null, null);
            s.started = false;
        } else {
            s.built = false;
            try s.materialize();
        }
        const a = s.arena.allocator();
        var i: usize = 0;
        build: while (true) : (i += 1) {
            try env.tick();
            if (s.src.kind == .table) {
                if (!try s.scanRow(false)) break;
            } else {
                if (i >= s.rows.len) break;
                @memcpy(s.row[0..s.src.ncols], s.rows[i]);
            }
            s.r.tmp.reset();
            const tmp = s.r.tmp.allocator();
            for (s.l.build) |x| if (!try ev.holds(env, x, f, tmp)) continue :build;
            var key: std.ArrayList(u8) = .empty;
            for (h.own, h.affs, h.colls) |x, aff, coll| {
                const v = try eval(env, x, f, tmp);
                if (v == .null) continue :build;
                try codec.encodeKey(&key, tmp, try ev.comparable(v, aff, tmp), coll);
            }
            const n: u32 = std.math.cast(u32, s.hash.rows.items.len) orelse return error.Limit;
            // Columns past `needed` are never read.
            const kept = try a.alloc(Value, s.row.len);
            @memset(kept, .null);
            for (s.row[0..s.src.needed], kept[0..s.src.needed]) |v, *o| o.* = try v.dupe(a);
            kept[s.src.ncols] = s.row[s.src.ncols];
            try s.hash.rows.append(a, kept);
            try s.hash.next.append(a, Hash.end);
            const g = try s.hash.map.getOrPut(a, key.items);
            if (g.found_existing) {
                s.hash.next.items[g.value_ptr.last] = n;
                g.value_ptr.last = n;
            } else {
                g.key_ptr.* = try a.dupe(u8, key.items);
                g.value_ptr.* = .{ .first = n, .last = n };
            }
        }
        s.built = true;
        s.built_gen = env.tx.txn.gen;
    }

    // ---- stepping ---------------------------------------------------------------------

    /// The next row the access path yields, conditions not yet checked.
    fn advance(s: *LoopRun) Error!bool {
        if (s.empty) return false;
        if (s.l.access == .hash) {
            if (s.chain == Hash.end) return false;
            @memcpy(s.row, s.hash.rows.items[s.chain]);
            s.chain = s.hash.next.items[s.chain];
            return true;
        }
        if (s.src.kind != .table) {
            if (s.at >= s.rows.len) return false;
            @memcpy(s.row[0..s.src.ncols], s.rows[s.at]);
            s.at += 1;
            return true;
        }
        switch (s.l.access) {
            .scan => |x| return s.scanRow(x.reverse),
            .rowid_range => |x| return s.scanRow(x.reverse),
            .rowid_eq, .rowid_in => {
                while (s.at < s.ids.len) {
                    s.at += 1;
                    if (try s.fetch(s.ids[s.at - 1])) return true;
                }
                return false;
            },
            .index => |*ix| while (true) {
                const e = (try s.entry(ix.reverse)) orelse {
                    if (s.at >= s.keys.len) return false; // none without IN
                    try s.nextKey();
                    continue;
                };
                if (e.key.len < store.row_key_len) return error.Corrupt;
                const id = codec.readOrderedInt(e.key[e.key.len - 8 ..][0..8]);
                if (!try s.fetch(id)) return s.r.env.diag.fail(error.Corrupt, "index {s} has an entry without a row", .{ix.index.name});
                return true;
            },
            .hash => unreachable,
        }
    }

    fn all(s: *LoopRun, conds: []*plan.X) Error!bool {
        for (conds) |x| {
            s.r.tmp.reset();
            if (!try ev.holds(s.r.env, x, &s.r.frame, s.r.tmp.allocator())) return false;
        }
        return true;
    }

    /// Move to the next row that satisfies this table's conditions.
    fn step(s: *LoopRun) Error!bool {
        while (!s.padded) {
            try s.r.env.tick();
            if (try s.advance()) {
                if (!try s.all(s.l.on)) continue;
                s.matched = true;
            } else {
                if (!s.l.left or s.matched) return false;
                s.padded = true;
                @memset(s.row, .null);
            }
            if (try s.all(s.l.where)) return true;
        }
        return false;
    }
};
