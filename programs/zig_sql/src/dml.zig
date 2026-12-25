//! INSERT, UPDATE and DELETE: rows, their index entries, and every constraint.
//!
//! NOT NULL, CHECK and uniqueness are decided before a row is written. Foreign keys are
//! decided when the statement ends (deferred ones when the transaction does): a change that
//! may have broken one leaves a `Suspect`, and only those are looked at again.

const std = @import("std");
const zdb = @import("zig_db");
const ast = @import("ast.zig");
const plan = @import("plan.zig");
const value = @import("value.zig");
const codec = @import("codec.zig");
const common = @import("common.zig");
const store = @import("store.zig");
const schema = @import("schema.zig");
const ev = @import("eval.zig");
const exec = @import("exec.zig");
const memory = @import("memory.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const Value = value.Value;
const eqlName = common.eqlName;

/// A foreign key that may be broken: a child row without a parent, or a parent key that went
/// away while children had it.
pub const Suspect = struct {
    /// The child table and which of its foreign keys.
    table: u32,
    fk: u32,
    what: union(enum) { child: i64, parent: []Value },

    pub fn free(s: Suspect, a: Allocator) void {
        if (s.what != .parent) return;
        for (s.what.parent) |v| switch (v) {
            .text, .blob => |b| a.free(b),
            else => {},
        };
        a.free(s.what.parent);
    }
};

pub const Suspects = struct {
    a: Allocator,
    list: std.ArrayList(Suspect) = .empty,

    pub fn clear(s: *Suspects) void {
        for (s.list.items) |x| x.free(s.a);
        s.list.clearRetainingCapacity();
    }

    pub fn deinit(s: *Suspects) void {
        s.clear();
        s.list.deinit(s.a);
        s.list = .empty;
    }

    fn add(s: *Suspects, table: u32, fk: u32, what: @FieldType(Suspect, "what")) Error!void {
        var own = what;
        if (what == .parent) {
            const vals = try s.a.alloc(Value, what.parent.len);
            @memset(vals, .null);
            errdefer (Suspect{ .table = 0, .fk = 0, .what = .{ .parent = vals } }).free(s.a);
            for (what.parent, vals) |v, *o| o.* = try v.dupe(s.a);
            own = .{ .parent = vals };
            try s.list.append(s.a, .{ .table = table, .fk = fk, .what = own });
        } else try s.list.append(s.a, .{ .table = table, .fk = fk, .what = own });
    }
};

/// What to do with the changes made before a constraint failed.
pub const OnError = enum { abort, fail, rollback };

pub const Writer = struct {
    env: *ev.Env,
    tx: *store.Tx,
    sch: *const schema.Schema,
    diag: *common.Diag,
    enforce_fks: bool,
    /// Checked when the statement ends, and when the transaction ends.
    now: Suspects,
    later: *Suspects,
    on_error: OnError = .abort,
    /// Rows written by the statement itself, cascades not counted.
    changed: i64 = 0,
    /// The highest rowid given to a row of an AUTOINCREMENT table, stored or not.
    tried: i64 = 0,
    cascaded: i64 = 0,
    depth: u32 = 0,
    cursor: *store.Cursor,
    /// Values made for one row.
    tmp: memory.Scratch,
    /// An index got its first cut key: the catalog must be read again.
    schema_changed: bool = false,
    cut: bool = false,

    pub fn init(env: *ev.Env, enforce_fks: bool, later: *Suspects) Error!Writer {
        return .{
            .env = env,
            .tx = env.tx,
            .sch = env.sch,
            .diag = env.diag,
            .enforce_fks = enforce_fks,
            .now = .{ .a = env.gpa },
            .later = later,
            .cursor = try store.Cursor.create(env.gpa),
            .tmp = .init(env.gpa),
        };
    }

    pub fn deinit(w: *Writer) void {
        w.now.deinit();
        w.cursor.destroy(w.env.gpa);
        w.tmp.deinit();
    }

    fn corrupt(w: *Writer) Error {
        return w.diag.fail(error.Corrupt, "database disk image is malformed", .{});
    }

    // ---- statements -------------------------------------------------------------------

    pub fn insert(w: *Writer, p: *const plan.Insert) Error!void {
        const env = w.env;
        const t = p.table;
        const vals = try env.a.alloc(Value, t.cols.len + 1);
        const q = p.source orelse {
            w.tmp.reset();
            try w.insertOne(p, vals, null);
            return w.keepTried(t);
        };
        const run = try exec.queryRun(env, q);
        try run.open(null);
        if (run.rows != null) {
            while (try run.next()) |row| {
                w.tmp.reset();
                try w.insertOne(p, vals, row);
            }
            return w.keepTried(t);
        }
        // The SELECT may read what is about to be written: finish it first.
        var rows: std.ArrayList([]const Value) = .empty;
        while (try run.next()) |row| {
            const own = try env.a.alloc(Value, row.len);
            for (row, own) |v, *o| o.* = try v.dupe(env.a);
            try rows.append(env.a, own);
        }
        for (rows.items) |row| {
            w.tmp.reset();
            try w.insertOne(p, vals, row);
        }
        try w.keepTried(t);
    }

    /// AUTOINCREMENT does not give out again the rowids of rows that were skipped either.
    fn keepTried(w: *Writer, t: *const schema.Table) Error!void {
        if (t.autoincrement) try w.raiseMark(t, w.tried);
    }

    fn raiseMark(w: *Writer, t: *const schema.Table, id: i64) Error!void {
        const k = store.objectSetting('a', t.id);
        const high: i64 = @bitCast((try w.tx.getInt(&k)) orelse 0);
        if (id > high) try w.tx.putInt(&k, @bitCast(id));
    }

    fn insertOne(w: *Writer, p: *const plan.Insert, vals: []Value, row: ?[]const Value) Error!void {
        const t = p.table;
        const tmp = w.tmp.allocator();
        const n = t.cols.len;
        try w.env.tick();
        for (t.cols, p.from, p.defaults, vals[0..n]) |c, from, def, *v| {
            const raw: Value = if (from != null and row != null) row.?[from.?] else if (def) |x| try w.constant(x, tmp) else .null;
            v.* = try c.aff.apply(raw, tmp);
        }
        var id: ?i64 = null;
        if (t.rowid_col) |c| {
            if (vals[c] == .null and p.rowid_from != null) vals[c] = row.?[p.rowid_from.?];
            id = try w.rowidFrom(vals[c]);
        } else if (p.rowid_from) |c| id = try w.rowidFrom(row.?[c]);
        const rowid = id orelse try w.nextRowid(t);
        w.setRowid(t, vals, rowid);
        if (t.autoincrement) w.tried = @max(w.tried, rowid);

        if (!try w.checkRow(t, vals, p.checks, p.defaults, p.conflict)) return;
        const verdict = try w.unique(t, vals, null, p.conflict, if (p.upsert) |*u| u else null);
        switch (verdict) {
            .skip => return,
            .update => |old| return w.upsert(p, vals, old),
            .ok => {},
        }
        try w.writeNew(t, vals);
        w.env.counters.last_rowid = vals[n].int;
        w.changed += 1;
    }

    fn constant(w: *Writer, x: *plan.X, tmp: Allocator) Error!Value {
        var f: ev.Frame = .{ .parent = null, .rows = &.{} };
        return ev.eval(w.env, x, &f, tmp);
    }

    fn rowidFrom(w: *Writer, v: Value) Error!?i64 {
        if (v == .null) return null;
        return ev.asRowid(v) orelse w.diag.fail(error.Mismatch, "datatype mismatch", .{});
    }

    fn setRowid(_: *Writer, t: *const schema.Table, vals: []Value, id: i64) void {
        vals[t.cols.len] = .{ .int = id };
        if (t.rowid_col) |c| vals[c] = .{ .int = id };
    }

    fn nextRowid(w: *Writer, t: *const schema.Table) Error!i64 {
        const last = try w.tx.lastKey(w.cursor, &store.tablePrefix(t.id));
        var max: ?i64 = null;
        if (last) |k| {
            if (k.len != store.row_key_len) return w.corrupt();
            max = codec.readOrderedInt(k[5..13]);
        }
        if (t.autoincrement) if (try w.tx.getInt(&store.objectSetting('a', t.id))) |s| {
            max = @max(max orelse 0, @as(i64, @bitCast(s)));
        };
        if (t.autoincrement and w.tried > 0) max = @max(max orelse 0, w.tried);
        if (max == std.math.maxInt(i64)) {
            // The end is taken: SQLite looks for a free one at random, and so do we.
            if (!t.autoincrement) for (0..100) |_| {
                const id = w.env.random.intRangeAtMost(i64, 1, std.math.maxInt(i64) / 2);
                if (!try w.rowExists(t, id)) return id;
            };
            return w.diag.fail(error.NoSpace, "no rowid left in table {s}", .{t.name});
        }
        return if (max) |m| m + 1 else 1;
    }

    fn upsert(w: *Writer, p: *const plan.Insert, new: []Value, old_id: i64) Error!void {
        const u = &p.upsert.?;
        const t = p.table;
        const tmp = w.tmp.allocator();
        const old = (try w.readRow(t, old_id, tmp)) orelse return w.corrupt();
        var rows = [_][]const Value{ old, new };
        var f: ev.Frame = .{ .parent = null, .rows = &rows };
        if (u.where) |x| if (!try ev.holds(w.env, x, &f, tmp)) return;
        try w.updateOne(t, old, u.set.?, p.checks, p.defaults, .abort, &f);
    }

    pub fn update(w: *Writer, p: *const plan.Update) Error!void {
        const ids = try w.rowids(p.query);
        for (ids) |id| {
            w.tmp.reset();
            const tmp = w.tmp.allocator();
            // A REPLACE or a cascade may have removed it meanwhile.
            const old = (try w.readRow(p.table, id, tmp)) orelse continue;
            var rows = [_][]const Value{old};
            var f: ev.Frame = .{ .parent = null, .rows = &rows };
            try w.updateOne(p.table, old, p.set, p.checks, p.defaults, p.conflict, &f);
        }
    }

    fn updateOne(w: *Writer, t: *schema.Table, old: []const Value, set: []const plan.Assignment, checks: []const plan.Check, defaults: ?[]?*plan.X, conflict: ?ast.Conflict, f: *ev.Frame) Error!void {
        const tmp = w.tmp.allocator();
        const n = t.cols.len;
        try w.env.tick();
        const new = try tmp.dupe(Value, old);
        var id = old[n].int;
        for (set) |s| {
            const v = try ev.eval(w.env, s.x, f, tmp);
            if (s.col == n or t.rowid_col == s.col) {
                id = (try w.rowidFrom(v)) orelse return w.diag.fail(error.Mismatch, "datatype mismatch", .{});
            } else new[s.col] = try t.cols[s.col].aff.apply(v, tmp);
        }
        w.setRowid(t, new, id);
        if (!try w.checkRow(t, new, checks, defaults, conflict)) return;
        if (try w.unique(t, new, old[n].int, conflict, null) == .skip) return;
        try w.replaceRow(t, old, new);
        w.changed += 1;
    }

    pub fn delete(w: *Writer, p: *const plan.Delete) Error!void {
        for (try w.rowids(p.query)) |id| {
            w.tmp.reset();
            try w.env.tick();
            const old = (try w.readRow(p.table, id, w.tmp.allocator())) orelse continue;
            try w.deleteRow(p.table, old);
            w.changed += 1;
        }
    }

    /// All matching rowids first, so that the change cannot feed on itself.
    fn rowids(w: *Writer, q: *const plan.Query) Error![]i64 {
        const run = try exec.queryRun(w.env, q);
        try run.open(null);
        var ids: std.ArrayList(i64) = .empty;
        while (try run.next()) |row| try ids.append(w.env.a, row[0].int);
        return ids.items;
    }

    /// The end of the statement: every foreign key it may have broken must hold again.
    pub fn finish(w: *Writer) Error!void {
        try w.verify(&w.now);
    }

    // ---- constraints ------------------------------------------------------------------

    fn violated(w: *Writer, action: ast.Conflict, comptime fmt: []const u8, args: anytype) Error {
        w.on_error = switch (action) {
            .fail => .fail,
            .rollback => .rollback,
            else => .abort,
        };
        return w.diag.fail(error.Constraint, fmt, args);
    }

    /// NOT NULL and CHECK. False: the row is to be skipped.
    fn checkRow(w: *Writer, t: *const schema.Table, vals: []Value, checks: []const plan.Check, defaults: ?[]?*plan.X, given: ?ast.Conflict) Error!bool {
        const tmp = w.tmp.allocator();
        for (t.cols, 0..) |c, i| {
            const own = c.not_null orelse continue;
            if (vals[i] != .null) continue;
            var action = given orelse own;
            if (action == .replace) {
                if (defaults) |d| if (d[i]) |x| {
                    vals[i] = try c.aff.apply(try w.constant(x, tmp), tmp);
                    if (vals[i] != .null) continue;
                };
                action = .abort;
            }
            if (action == .ignore) return false;
            return w.violated(action, "NOT NULL constraint failed: {s}.{s}", .{ t.name, c.name });
        }
        if (checks.len == 0) return true;
        var rows = [_][]const Value{vals};
        var f: ev.Frame = .{ .parent = null, .rows = &rows };
        for (checks) |c| {
            if ((try ev.eval(w.env, c.x, &f, tmp)).truth() != false) continue;
            const action = given orelse .abort;
            if (action == .ignore) return false;
            return w.violated(if (action == .replace) .abort else action, "CHECK constraint failed: {s}", .{c.name});
        }
        return true;
    }

    const Verdict = union(enum) { ok, skip, update: i64 };

    /// Primary key and UNIQUE. `self`: the rowid of the row being updated.
    fn unique(w: *Writer, t: *schema.Table, vals: []Value, self: ?i64, given: ?ast.Conflict, up: ?*const plan.Upsert) Error!Verdict {
        const n = t.cols.len;
        // The key an ON CONFLICT names decides before any other.
        if (up) |u| {
            const clash: ?i64 = switch (u.target) {
                .any => null,
                .rowid => if (try w.rowExists(t, vals[n].int)) vals[n].int else null,
                .index => |ix| try w.findEqual(ix, vals, self),
            };
            if (clash) |id| return if (u.set == null) .skip else .{ .update = id };
        }
        // Rules that refuse go first, so that REPLACE deletes nothing in vain.
        for ([_]bool{ false, true }) |replacing| {
            const id = vals[n].int;
            if (self != id) {
                const action = given orelse t.rowid_conflict orelse .abort;
                if ((action == .replace) == replacing and try w.rowExists(t, id)) {
                    if (up) |u| if (u.target == .any) return if (u.set == null) .skip else .{ .update = id };
                    if (action == .ignore) return .skip;
                    if (!replacing) {
                        const name = if (t.rowid_col) |c| t.cols[c].name else "rowid";
                        return w.violated(action, "UNIQUE constraint failed: {s}.{s}", .{ t.name, name });
                    }
                    try w.evict(t, id);
                }
            }
            for (t.indexes) |ix| {
                if (!ix.unique) continue;
                const action = given orelse ix.conflict orelse .abort;
                if ((action == .replace) != replacing) continue;
                const other = (try w.findEqual(ix, vals, self)) orelse continue;
                if (up) |u| if (u.target == .any)
                    return if (u.set == null) .skip else .{ .update = other };
                if (action == .ignore) return .skip;
                if (!replacing) return w.uniqueFailed(ix, action);
                try w.evict(t, other);
            }
        }
        return .ok;
    }

    fn uniqueFailed(w: *Writer, ix: *const schema.Index, action: ast.Conflict) Error {
        var buf: [400]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        for (ix.cols, 0..) |c, i| out.print("{s}{s}.{s}", .{ if (i > 0) ", " else "", ix.table.name, ix.table.cols[c.col].name }) catch break;
        return w.violated(action, "UNIQUE constraint failed: {s}", .{buf[0..out.end]});
    }

    fn evict(w: *Writer, t: *schema.Table, id: i64) Error!void {
        const old = (try w.readRow(t, id, w.tmp.allocator())) orelse return;
        try w.deleteRow(t, old);
    }

    fn rowExists(w: *Writer, t: *const schema.Table, id: i64) Error!bool {
        return (try w.tx.get(&store.rowKey(t.id, id))) != null;
    }

    /// Another row with the same values in a unique index (rows with a NULL never clash).
    fn findEqual(w: *Writer, ix: *const schema.Index, vals: []const Value, self: ?i64) Error!?i64 {
        for (ix.cols) |c| if (vals[c.col] == .null) return null;
        const tmp = w.tmp.allocator();
        var key: std.ArrayList(u8) = .empty;
        const cut = try indexPrefix(&key, tmp, ix, vals);
        var e = try w.cursor.seek(w.tx, key.items);
        while (e) |kv| : (e = try w.cursor.next()) {
            if (!std.mem.startsWith(u8, kv.key, key.items)) return null;
            if (kv.key.len < key.items.len + 8) return w.corrupt();
            const id = codec.readOrderedInt(kv.key[kv.key.len - 8 ..][0..8]);
            if (id == self) continue;
            if (cut) {
                const row = (try w.readRow(ix.table, id, tmp)) orelse return w.corrupt();
                const equal = for (ix.cols) |c| {
                    if (value.order(row[c.col], vals[c.col], c.coll) != .eq) break false;
                } else true;
                if (!equal) continue;
            }
            return id;
        }
        return null;
    }

    pub fn hasDuplicate(w: *Writer, ix: *const schema.Index, row: []const Value) Error!bool {
        return (try w.findEqual(ix, row, row[ix.table.cols.len].int)) != null;
    }

    /// CREATE UNIQUE INDEX over rows that are there already.
    pub fn refuseDuplicate(w: *Writer, ix: *const schema.Index, row: []const Value) Error!void {
        if (try w.hasDuplicate(ix, row)) return w.uniqueFailed(ix, .abort);
    }

    // ---- rows and entries -------------------------------------------------------------

    /// The key of an index entry without its rowid. True: it was cut to fit.
    fn indexPrefix(key: *std.ArrayList(u8), a: Allocator, ix: *const schema.Index, vals: []const Value) Error!bool {
        try key.appendSlice(a, &store.indexPrefix(ix.id));
        const head = key.items.len;
        for (ix.cols) |c| {
            try codec.encodeKey(key, a, vals[c.col], c.coll);
            if (key.items.len - head > exec.max_index_key) {
                key.shrinkRetainingCapacity(head + exec.max_index_key);
                return true;
            }
        }
        return false;
    }

    pub fn addEntry(w: *Writer, ix: *const schema.Index, vals: []const Value) Error!void {
        var buf: [zdb.max_key]u8 = undefined;
        const key = try w.entryKey(&buf, ix, vals);
        try w.markCut(ix);
        try w.tx.put(key, "");
    }

    /// Note when an index gets its first cut key: the one `entryKey` just made.
    fn markCut(w: *Writer, ix: *const schema.Index) Error!void {
        if (ix.long_keys or !w.cut) return;
        const flag = store.objectSetting('k', ix.id);
        if (try w.tx.get(&flag) != null) return;
        try w.tx.put(&flag, "");
        w.schema_changed = true;
    }

    /// The whole key of a row's entry; `cut` tells whether it had to be cut to fit.
    pub fn entryKey(w: *Writer, buf: *[zdb.max_key]u8, ix: *const schema.Index, vals: []const Value) Error![]const u8 {
        const tmp = w.tmp.allocator();
        var key: std.ArrayList(u8) = .empty;
        w.cut = try indexPrefix(&key, tmp, ix, vals);
        const n = key.items.len;
        @memcpy(buf[0..n], key.items);
        buf[n..][0..8].* = codec.orderedInt(vals[ix.table.cols.len].int);
        return buf[0 .. n + 8];
    }

    /// All columns of a row, then its rowid; null if there is no such row.
    pub fn readRow(w: *Writer, t: *const schema.Table, id: i64, a: Allocator) Error!?[]Value {
        const bytes = (try w.tx.get(&store.rowKey(t.id, id))) orelse return null;
        const row = try a.alloc(Value, t.cols.len + 1);
        codec.decodeRecord(try a.dupe(u8, bytes), row[0..t.cols.len]) catch return w.corrupt();
        w.setRowid(t, row, id);
        return row;
    }

    fn putRow(w: *Writer, t: *const schema.Table, vals: []const Value) Error!void {
        const n = t.cols.len;
        for (vals[0..n]) |v| switch (v) {
            .text, .blob => |b| if (b.len > w.env.limits.value_length) return w.diag.fail(error.TooBig, "string or blob too big", .{}),
            else => {},
        };
        const tmp = w.tmp.allocator();
        var rec: std.ArrayList(u8) = .empty;
        const stored = try tmp.dupe(Value, vals[0..n]);
        if (t.rowid_col) |c| stored[c] = .null; // the key has it
        try codec.encodeRecord(&rec, tmp, stored);
        try w.tx.put(&store.rowKey(t.id, vals[n].int), rec.items);
    }

    /// Store a checked new row.
    pub fn writeNew(w: *Writer, t: *schema.Table, vals: []const Value) Error!void {
        try w.putRow(t, vals);
        for (t.indexes) |ix| try w.addEntry(ix, vals);
        if (w.enforce_fks) for (t.fks, 0..) |*fk, i| try w.childChanged(fk, @intCast(i), vals);
    }

    pub fn deleteRow(w: *Writer, t: *schema.Table, old: []const Value) Error!void {
        try w.removeRow(t, old);
        if (w.enforce_fks) try w.parentGone(t, old, null);
    }

    fn removeRow(w: *Writer, t: *const schema.Table, old: []const Value) Error!void {
        var buf: [zdb.max_key]u8 = undefined;
        for (t.indexes) |ix| if (!try w.tx.delete(try w.entryKey(&buf, ix, old))) return w.corrupt();
        _ = try w.tx.delete(&store.rowKey(t.id, old[t.cols.len].int));
    }

    fn replaceRow(w: *Writer, t: *schema.Table, old: []const Value, new: []const Value) Error!void {
        const n = t.cols.len;
        const moved = old[n].int != new[n].int;
        var old_buf: [zdb.max_key]u8 = undefined;
        var new_buf: [zdb.max_key]u8 = undefined;
        if (moved) _ = try w.tx.delete(&store.rowKey(t.id, old[n].int));
        try w.putRow(t, new);
        for (t.indexes) |ix| {
            const was = try w.entryKey(&old_buf, ix, old);
            const now = try w.entryKey(&new_buf, ix, new);
            if (std.mem.eql(u8, was, now)) continue;
            if (!try w.tx.delete(was)) return w.corrupt();
            try w.markCut(ix);
            try w.tx.put(now, "");
        }
        if (!w.enforce_fks) return;
        for (t.fks, 0..) |*fk, i| {
            const changed = moved or for (fk.cols) |c| {
                if (!same(old[c], new[c])) break true;
            } else false;
            if (changed) try w.childChanged(fk, @intCast(i), new);
        }
        try w.parentGone(t, old, new);
    }

    fn same(x: Value, y: Value) bool {
        return std.meta.activeTag(x) == std.meta.activeTag(y) and value.order(x, y, .binary) == .eq;
    }

    // ---- foreign keys -----------------------------------------------------------------

    const Parent = struct { table: *schema.Table, cols: []const u16, index: ?*schema.Index };

    /// The parent table and the unique key a foreign key refers to.
    fn parentOf(w: *Writer, fk: *const schema.ForeignKey) Error!Parent {
        const t = w.sch.table(fk.parent) orelse return w.diag.fail(error.Sql, "no such table: main.{s}", .{fk.parent});
        const tmp = w.env.a;
        const cols = try tmp.alloc(u16, fk.cols.len);
        const mismatch = "foreign key mismatch - \"{s}\" referencing \"{s}\"";
        if (fk.parent_cols.len == 0) {
            var found: usize = 0;
            for (t.cols, 0..) |c, i| if (c.pk > 0) {
                if (c.pk <= cols.len) cols[c.pk - 1] = @intCast(i);
                found += 1;
            };
            if (found != cols.len) return w.diag.fail(error.Sql, mismatch, .{ fk.child.name, fk.parent });
        } else for (fk.parent_cols, cols) |name, *c| {
            c.* = t.column(name) orelse return w.diag.fail(error.Sql, mismatch, .{ fk.child.name, fk.parent });
        }
        if (cols.len == 1 and t.rowid_col == cols[0]) return .{ .table = t, .cols = cols, .index = null };
        next: for (t.indexes) |ix| {
            if (!ix.unique or ix.cols.len != cols.len) continue;
            for (ix.cols) |c| if (std.mem.findScalar(u16, cols, c.col) == null or c.coll != t.cols[c.col].coll) continue :next;
            return .{ .table = t, .cols = cols, .index = ix };
        }
        return w.diag.fail(error.Sql, mismatch, .{ fk.child.name, fk.parent });
    }

    fn keyOf(cols: []const u16, row: []const Value, a: Allocator) Error!?[]Value {
        const key = try a.alloc(Value, cols.len);
        for (cols, key) |c, *k| {
            if (row[c] == .null) return null;
            k.* = row[c];
        }
        return key;
    }

    fn parentExists(w: *Writer, p: *const Parent, key: []const Value) Error!bool {
        const tmp = w.tmp.allocator();
        const vals = try tmp.alloc(Value, p.table.cols.len + 1);
        @memset(vals, .null);
        for (p.cols, key) |c, v| vals[c] = try p.table.cols[c].aff.apply(v, tmp);
        const ix = p.index orelse return if (ev.asRowid(key[0])) |id| w.rowExists(p.table, id) else false;
        return (try w.findEqual(ix, vals, null)) != null;
    }

    /// A child row was written: note it if its parent is not there (yet).
    fn childChanged(w: *Writer, fk: *const schema.ForeignKey, n: u32, row: []const Value) Error!void {
        const p = try w.parentOf(fk);
        const key = (try keyOf(fk.cols, row, w.tmp.allocator())) orelse return;
        if (try w.parentExists(&p, key)) return;
        const list = if (fk.deferred) w.later else &w.now;
        try list.add(fk.child.id, n, .{ .child = row[fk.child.cols.len].int });
    }

    /// Rowids of the child rows that hold `key`.
    fn children(w: *Writer, fk: *const schema.ForeignKey, p: *const Parent, key: []const Value, a: Allocator, first_only: bool) Error![]i64 {
        const t = fk.child;
        var ids: std.ArrayList(i64) = .empty;
        const tmp = w.tmp.allocator();
        const want = try tmp.alloc(Value, key.len);
        for (fk.cols, key, want) |c, v, *o| o.* = try t.cols[c].aff.apply(v, tmp);

        const c = try store.Cursor.create(w.env.gpa);
        defer c.destroy(w.env.gpa);
        const index: ?*schema.Index = next: for (t.indexes) |ix| {
            if (ix.cols.len < fk.cols.len) continue;
            for (ix.cols[0..fk.cols.len], fk.cols, p.cols) |ic, fc, pc| {
                const parent = p.table.cols[pc];
                // Elsewhere children may hold the key in a form the index sorts apart.
                const alike = t.cols[fc].aff == parent.aff or (t.cols[fc].aff.isNumeric() and parent.aff.isNumeric());
                if (ic.col != fc or ic.coll != parent.coll or !alike) continue :next;
            }
            break ix;
        } else null;
        var from: std.ArrayList(u8) = .empty;
        if (index) |ix| {
            try from.appendSlice(tmp, &store.indexPrefix(ix.id));
            for (ix.cols[0..want.len], want) |ic, v| try codec.encodeKey(&from, tmp, v, ic.coll);
            from.shrinkRetainingCapacity(@min(from.items.len, 5 + exec.max_index_key));
        } else try from.appendSlice(tmp, &store.tablePrefix(t.id));
        const row = try tmp.alloc(Value, t.cols.len + 1);
        var e = try c.seek(w.tx, from.items);
        while (e) |kv| : (e = try c.next()) {
            if (!std.mem.startsWith(u8, kv.key, from.items)) break;
            try w.env.tick();
            if (if (index == null) kv.key.len != store.row_key_len else kv.key.len < store.row_key_len) return w.corrupt();
            const id = codec.readOrderedInt(kv.key[kv.key.len - 8 ..][0..8]);
            const bytes = if (index == null) kv.value else (try w.tx.get(&store.rowKey(t.id, id))) orelse return w.corrupt();
            codec.decodeRecord(bytes, row[0..t.cols.len]) catch return w.corrupt();
            w.setRowid(t, row, id);
            // As when the child was stored: its value under the parent column's affinity.
            const hit = for (fk.cols, p.cols, key) |fc, pc, v| {
                const parent = p.table.cols[pc];
                if (value.order(try parent.aff.apply(row[fc], tmp), v, parent.coll) != .eq) break false;
            } else true;
            if (!hit) continue;
            try ids.append(a, id);
            if (first_only) break;
        }
        return ids.items;
    }

    /// A row was deleted (`new` null) or changed: act on the children that had its key.
    fn parentGone(w: *Writer, t: *schema.Table, old: []const Value, new: ?[]const Value) Error!void {
        // Last defined first, as in SQLite: a RESTRICT may stand before or after a CASCADE.
        var at = w.sch.fks.len;
        while (at > 0) {
            at -= 1;
            const fk = w.sch.fks[at];
            if (!eqlName(fk.parent, t.name)) continue;
            const p = try w.parentOf(fk);
            // Work for one key must outlive the scratch of the rows it cascades to.
            var arena = std.heap.ArenaAllocator.init(w.env.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const key = (try keyOf(p.cols, old, a)) orelse continue;
            if (new) |row| {
                const kept = for (p.cols) |c| {
                    if (!same(old[c], row[c])) break false;
                } else true;
                if (kept) continue;
            }
            const action = if (new == null) fk.on_delete else fk.on_update;
            const kids = try w.children(fk, &p, key, a, action == .no_action or action == .restrict);
            if (kids.len == 0) continue;
            const n: u32 = for (fk.child.fks, 0..) |*f, i| {
                if (f == fk) break @intCast(i);
            } else unreachable;
            switch (action) {
                .restrict => return w.violated(.abort, "FOREIGN KEY constraint failed", .{}),
                .no_action => try (if (fk.deferred) w.later else &w.now).add(fk.child.id, n, .{ .parent = key }),
                .cascade, .set_null, .set_default => {
                    w.depth += 1;
                    defer w.depth -= 1;
                    if (w.depth > w.env.limits.cascade_depth) return w.diag.fail(error.Limit, "foreign key actions nested too deeply", .{});
                    for (kids) |id| {
                        const row = (try w.readRow(fk.child, id, a)) orelse continue;
                        w.cascaded += 1;
                        if (action == .cascade and new == null) {
                            try w.deleteRow(fk.child, row);
                            continue;
                        }
                        const next = try a.dupe(Value, row);
                        for (fk.cols, p.cols) |fc, pc| {
                            const col = &fk.child.cols[fc];
                            next[fc] = switch (action) {
                                .cascade => try col.aff.apply(new.?[pc], a),
                                .set_default => try col.aff.apply(try w.defaultOf(col, a), a),
                                else => .null,
                            };
                        }
                        try w.cascadeUpdate(fk.child, row, next);
                        // Also when the value is the one it had, and its parent the one that goes.
                        try (if (fk.deferred) w.later else &w.now).add(fk.child.id, n, .{ .child = next[fk.child.cols.len].int });
                    }
                },
            }
        }
    }

    fn defaultOf(w: *Writer, col: *const schema.Column, a: Allocator) Error!Value {
        const e = col.default orelse return .null;
        var b = w.binder(a);
        return w.constant(try b.constant(e), a);
    }

    fn binder(w: *Writer, a: Allocator) @import("bind.zig").Binder {
        return .{ .a = a, .sch = w.sch, .limits = w.env.limits, .diag = w.diag, .stats = .{}, .sql = "" };
    }

    fn cascadeUpdate(w: *Writer, t: *schema.Table, old: []const Value, next: []Value) Error!void {
        if (t.rowid_col) |c| {
            const id = (try w.rowidFrom(next[c])) orelse return w.diag.fail(error.Mismatch, "datatype mismatch", .{});
            w.setRowid(t, next, id);
        }
        var arena = std.heap.ArenaAllocator.init(w.env.gpa);
        defer arena.deinit();
        var b = w.binder(arena.allocator());
        const checks = try b.checksOf(t);
        _ = try w.checkRow(t, next, checks, null, .abort);
        _ = try w.unique(t, next, old[t.cols.len].int, .abort, null);
        try w.replaceRow(t, old, next);
    }

    /// Look again at every suspect; the first that still is broken fails the statement.
    pub fn verify(w: *Writer, list: *Suspects) Error!void {
        for (list.list.items) |s| {
            w.tmp.reset();
            const tmp = w.tmp.allocator();
            // The table may have been dropped since.
            const fk = for (w.sch.fks) |f| {
                if (f.child.id == s.table and s.fk < f.child.fks.len) break &f.child.fks[s.fk];
            } else continue;
            const p = try w.parentOf(fk);
            const key = switch (s.what) {
                .child => |id| (try keyOf(fk.cols, (try w.readRow(fk.child, id, tmp)) orelse continue, tmp)) orelse continue,
                .parent => |k| k,
            };
            if (try w.parentExists(&p, key)) continue;
            if (s.what == .parent and (try w.children(fk, &p, key, tmp, true)).len == 0) continue;
            return w.violated(.abort, "FOREIGN KEY constraint failed", .{});
        }
        list.clear();
    }
};
