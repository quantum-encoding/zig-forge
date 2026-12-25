//! The catalog: tables, indexes and views as the engine uses them, built from the CREATE
//! statements stored in the database file. A `Schema` is immutable and counted, so a
//! prepared statement keeps the one it was compiled against alive.

const std = @import("std");
const ast = @import("ast.zig");
const parse = @import("parse.zig");
const value = @import("value.zig");
const codec = @import("codec.zig");
const common = @import("common.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const eqlName = common.eqlName;

pub const Column = struct {
    name: []const u8,
    type_name: []const u8,
    aff: value.Affinity,
    coll: value.Collation,
    not_null: ?ast.Conflict = null,
    default: ?*ast.Expr = null,
    /// 1-based place in the primary key, 0 outside it.
    pk: u16 = 0,
};

pub const IndexColumn = struct { col: u16, coll: value.Collation };

pub const Index = struct {
    id: u32 = 0,
    name: []const u8,
    table: *Table,
    cols: []IndexColumn,
    unique: bool,
    /// The clause that created it said ON CONFLICT ...
    conflict: ?ast.Conflict = null,
    primary: bool = false,
    /// Made for a PRIMARY KEY or UNIQUE clause: the n-th of its table, 0 for CREATE INDEX.
    auto: u32 = 0,
    /// Some entry's key was cut to fit, so entries are not in exact value order.
    long_keys: bool = false,
};

pub const ForeignKey = struct {
    child: *Table,
    cols: []u16,
    parent: []const u8,
    parent_cols: [][]const u8,
    on_delete: ast.FkAction,
    on_update: ast.FkAction,
    deferred: bool,
};

pub const Table = struct {
    id: u32 = 0,
    name: []const u8,
    cols: []Column,
    /// The INTEGER PRIMARY KEY column, another name for the rowid.
    rowid_col: ?u16 = null,
    rowid_conflict: ?ast.Conflict = null,
    autoincrement: bool = false,
    without_rowid: bool = false,
    /// Constraint indexes first, then CREATE INDEX ones, by id.
    indexes: []*Index = &.{},
    checks: []ast.Check = &.{},
    fks: []ForeignKey = &.{},

    pub fn column(t: *const Table, name: []const u8) ?u16 {
        for (t.cols, 0..) |c, i| if (eqlName(c.name, name)) return @intCast(i);
        return null;
    }

    pub fn isRowidName(t: *const Table, name: []const u8) bool {
        if (t.without_rowid) return false;
        return eqlName(name, "rowid") or eqlName(name, "_rowid_") or eqlName(name, "oid");
    }
};

pub const View = struct {
    id: u32 = 0,
    name: []const u8,
    columns: ?[][]const u8,
    select: *ast.Select,
    /// Text its spans refer to.
    sql: []const u8,
};

pub const Entry = struct {
    id: u32,
    kind: []const u8,
    name: []const u8,
    table: []const u8,
    sql: ?[]const u8,
};

const Names = std.HashMapUnmanaged([]const u8, Object, NameContext, 80);
const NameContext = struct {
    pub fn hash(_: NameContext, s: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        for (s) |c| h.update(&.{std.ascii.toLower(c)});
        return h.final();
    }
    pub fn eql(_: NameContext, x: []const u8, y: []const u8) bool {
        return eqlName(x, y);
    }
};

pub const Object = union(enum) { table: *Table, index: *Index, view: *View };

pub const Schema = struct {
    a: Allocator,
    arena: std.heap.ArenaAllocator,
    refs: u32 = 1,
    /// The stored counter that every schema change raises.
    cookie: u64 = 0,
    names: Names = .empty,
    entries: []Entry = &.{},
    fks: []*const ForeignKey = &.{},

    pub fn retain(s: *Schema) *Schema {
        s.refs += 1;
        return s;
    }

    pub fn release(s: *Schema) void {
        s.refs -= 1;
        if (s.refs > 0) return;
        const a = s.a;
        s.arena.deinit();
        a.destroy(s);
    }

    pub fn find(s: *const Schema, name: []const u8) ?Object {
        return s.names.get(name);
    }

    pub fn table(s: *const Schema, name: []const u8) ?*Table {
        const o = s.find(name) orelse return null;
        return if (o == .table) o.table else null;
    }

    /// Read the whole catalog. Damage of any kind is `error.Corrupt`.
    pub fn load(a: Allocator, tx: *store.Tx, limits: *const common.Limits, diag: *common.Diag) Error!*Schema {
        const s = try a.create(Schema);
        s.* = .{ .a = a, .arena = .init(a) };
        errdefer s.release();
        const c = try store.Cursor.create(a);
        defer c.destroy(a);
        s.build(tx, c, limits, diag) catch |e| switch (e) {
            error.OutOfMemory, error.Io => return e,
            else => {
                var why: [256]u8 = undefined;
                const n = @min(diag.len, why.len);
                @memcpy(why[0..n], diag.buf[0..n]);
                return diag.fail(error.Corrupt, "malformed database schema: {s}", .{why[0..n]});
            },
        };
        return s;
    }

    fn build(s: *Schema, tx: *store.Tx, c: *store.Cursor, limits: *const common.Limits, diag: *common.Diag) Error!void {
        const a = s.arena.allocator();
        s.cookie = (try tx.getInt(store.key_cookie)) orelse 0;
        var entries: std.ArrayList(Entry) = .empty;
        var indexes: std.ArrayList(*Index) = .empty;
        var fks: std.ArrayList(*const ForeignKey) = .empty;
        var e = try c.seek(tx, "C");
        while (e) |kv| : (e = try c.next()) {
            if (kv.key[0] != 'C') break;
            if (kv.key.len != 5) return error.Corrupt;
            const id = std.mem.readInt(u32, kv.key[1..5], .big);
            var row: [5]value.Value = undefined;
            codec.decodeRecord(try a.dupe(u8, kv.value), &row) catch return error.Corrupt;
            for (row[0..3]) |v| if (v != .text) return error.Corrupt;
            const ent: Entry = .{ .id = id, .kind = row[0].text, .name = row[1].text, .table = row[2].text, .sql = if (row[3] == .text) row[3].text else null };
            try entries.append(a, ent);
            if (std.mem.eql(u8, ent.kind, "index")) {
                try indexes.append(a, try s.loadIndex(ent, row[4].asInt(), limits, diag));
                continue;
            }
            const sql = ent.sql orelse return error.Corrupt;
            const stmt = (try parse.parseStatement(a, sql, limits, diag)).stmt orelse return error.Corrupt;
            switch (stmt.*) {
                .create_table => |ct| {
                    const t = try buildTable(a, ct, limits, diag);
                    t.id = id;
                    t.name = ent.name;
                    // Constraint indexes come with ids of their own, stored after the table.
                    for (t.fks) |*fk| try fks.append(a, fk);
                    try s.add(ent.name, .{ .table = t });
                },
                .create_view => |cv| {
                    const v = try a.create(View);
                    v.* = .{ .id = id, .name = ent.name, .columns = cv.columns, .select = cv.select, .sql = sql };
                    try s.add(ent.name, .{ .view = v });
                },
                else => return error.Corrupt,
            }
        }
        for (indexes.items) |ix| {
            var flag = store.objectSetting('k', ix.id);
            ix.long_keys = (try tx.get(&flag)) != null;
        }
        // Every constraint index must have been found in the catalog.
        var it = s.names.valueIterator();
        while (it.next()) |o| if (o.* == .table) for (o.table.indexes) |ix| if (ix.id == 0) return error.Corrupt;
        s.entries = entries.items;
        s.fks = fks.items;
    }

    fn loadIndex(s: *Schema, ent: Entry, ordinal: i64, limits: *const common.Limits, diag: *common.Diag) Error!*Index {
        const a = s.arena.allocator();
        const t = s.table(ent.table) orelse return error.Corrupt;
        if (ent.sql) |sql| {
            const stmt = (try parse.parseStatement(a, sql, limits, diag)).stmt orelse return error.Corrupt;
            if (stmt.* != .create_index) return error.Corrupt;
            const ix = try buildIndex(a, stmt.create_index, t, diag);
            ix.id = ent.id;
            ix.name = ent.name;
            const list = try a.alloc(*Index, t.indexes.len + 1);
            @memcpy(list[0..t.indexes.len], t.indexes);
            list[t.indexes.len] = ix;
            t.indexes = list;
            try s.add(ent.name, .{ .index = ix });
            return ix;
        }
        for (t.indexes) |ix| if (ix.auto == ordinal and ix.auto > 0 and ix.id == 0) {
            ix.id = ent.id;
            ix.name = ent.name;
            try s.add(ent.name, .{ .index = ix });
            return ix;
        };
        return error.Corrupt;
    }

    fn add(s: *Schema, name: []const u8, o: Object) Error!void {
        const g = try s.names.getOrPut(s.arena.allocator(), name);
        if (g.found_existing) return error.Corrupt;
        g.value_ptr.* = o;
    }
};

fn collation(name: ?[]const u8, diag: *common.Diag) Error!value.Collation {
    const n = name orelse return .binary;
    return value.Collation.named(n) orelse diag.fail(error.Sql, "no such collation sequence: {s}", .{n});
}

/// Check a CREATE TABLE and turn it into a table, its constraint indexes included (ids and
/// index names are filled in by the caller).
pub fn buildTable(a: Allocator, ct: *const ast.CreateTable, limits: *const common.Limits, diag: *common.Diag) Error!*Table {
    const t = try a.create(Table);
    const cols = try a.alloc(Column, ct.columns.len);
    t.* = .{ .name = ct.name, .cols = cols, .checks = ct.checks, .without_rowid = ct.without_rowid };
    if (cols.len > limits.columns) return diag.fail(error.Limit, "too many columns on {s}", .{ct.name});
    var pk: ?ast.KeyConstraint = ct.primary_key;
    var pk_col: ?usize = null;
    for (ct.columns, cols, 0..) |def, *c, i| {
        for (cols[0..i]) |prev| if (eqlName(prev.name, def.name)) return diag.fail(error.Sql, "duplicate column name: {s}", .{def.name});
        c.* = .{
            .name = def.name,
            .type_name = def.type_name,
            .aff = value.Affinity.ofType(def.type_name),
            .coll = try collation(def.collation, diag),
            .default = def.default,
        };
        if (def.not_null) |nn| c.not_null = nn.conflict orelse .abort;
        if (def.primary_key) |cpk| {
            if (pk != null) return diag.fail(error.Sql, "table \"{s}\" has more than one primary key", .{ct.name});
            const one = try a.alloc(ast.IndexedColumn, 1);
            one[0] = .{ .name = def.name, .desc = cpk.desc };
            pk = .{ .columns = one, .conflict = cpk.conflict };
            pk_col = i;
            t.autoincrement = cpk.autoincrement;
        }
    }
    if (pk) |key| {
        if (key.columns.len == 1 and !ct.without_rowid) {
            const i = t.column(key.columns[0].name) orelse return diag.fail(error.Sql, "no such column: {s}", .{key.columns[0].name});
            // "INTEGER PRIMARY KEY DESC" on the column itself is an ordinary key, as in SQLite.
            if (eqlName(cols[i].type_name, "INTEGER") and !(pk_col != null and key.columns[0].desc)) {
                t.rowid_col = i;
                t.rowid_conflict = key.conflict;
                cols[i].pk = 1;
            }
        }
    } else if (ct.without_rowid) return diag.fail(error.Sql, "PRIMARY KEY missing on table {s}", .{ct.name});
    if (t.autoincrement and t.rowid_col == null) return diag.fail(error.Sql, "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY", .{});

    var ixs: std.ArrayList(*Index) = .empty;
    if (pk_col == null) {
        for (ct.columns) |def| if (def.unique) |u| try addAuto(a, &ixs, t, try oneColumn(a, def.name), u.conflict, false, diag);
        if (ct.primary_key != null and t.rowid_col == null) try addAuto(a, &ixs, t, pk.?.columns, pk.?.conflict, true, diag);
    } else for (ct.columns, 0..) |def, i| {
        if (i == pk_col.? and t.rowid_col == null) try addAuto(a, &ixs, t, pk.?.columns, pk.?.conflict, true, diag);
        if (def.unique) |u| try addAuto(a, &ixs, t, try oneColumn(a, def.name), u.conflict, false, diag);
    }
    for (ct.uniques) |u| try addAuto(a, &ixs, t, u.columns, u.conflict, false, diag);
    t.indexes = ixs.items;
    if (pk != null and t.rowid_col == null) {
        for (pk.?.columns, 1..) |c, n| {
            const i = t.column(c.name).?;
            if (cols[i].pk == 0) cols[i].pk = @intCast(n);
            if (ct.without_rowid and cols[i].not_null == null) cols[i].not_null = .abort;
        }
    }

    t.fks = try a.alloc(ForeignKey, ct.foreign_keys.len);
    for (ct.foreign_keys, t.fks) |f, *out| {
        const own = try a.alloc(u16, f.columns.len);
        for (f.columns, own) |n, *o| o.* = t.column(n) orelse return diag.fail(error.Sql, "unknown column \"{s}\" in foreign key definition", .{n});
        if (f.parent_columns.len != 0 and f.parent_columns.len != own.len)
            return diag.fail(error.Sql, "number of columns in foreign key does not match the number of columns in the referenced table", .{});
        out.* = .{ .child = t, .cols = own, .parent = f.parent, .parent_cols = f.parent_columns, .on_delete = f.on_delete, .on_update = f.on_update, .deferred = f.deferred };
    }
    return t;
}

fn oneColumn(a: Allocator, name: []const u8) Error![]ast.IndexedColumn {
    const c = try a.alloc(ast.IndexedColumn, 1);
    c[0] = .{ .name = name };
    return c;
}

fn addAuto(a: Allocator, ixs: *std.ArrayList(*Index), t: *Table, columns: []const ast.IndexedColumn, conflict: ?ast.Conflict, primary: bool, diag: *common.Diag) Error!void {
    const cols = try indexColumns(a, columns, t, diag);
    if (!primary and cols.len == 1 and t.rowid_col == cols[0].col) return; // the rowid is unique already
    outer: for (ixs.items) |have| {
        if (have.cols.len != cols.len) continue;
        for (have.cols, cols) |x, y| if (x.col != y.col or x.coll != y.coll) continue :outer;
        // The same key twice makes one index.
        have.primary = have.primary or primary;
        if (have.conflict == null) have.conflict = conflict;
        return;
    }
    const ix = try a.create(Index);
    ix.* = .{ .name = "", .table = t, .cols = cols, .unique = true, .conflict = conflict, .primary = primary, .auto = @intCast(ixs.items.len + 1) };
    try ixs.append(a, ix);
}

fn indexColumns(a: Allocator, columns: []const ast.IndexedColumn, t: *Table, diag: *common.Diag) Error![]IndexColumn {
    const cols = try a.alloc(IndexColumn, columns.len);
    for (columns, cols) |c, *o| {
        const i = t.column(c.name) orelse return diag.fail(error.Sql, "no such column: {s}", .{c.name});
        o.* = .{ .col = i, .coll = if (c.collation == null) t.cols[i].coll else try collation(c.collation, diag) };
    }
    return cols;
}

pub fn buildIndex(a: Allocator, ci: *const ast.CreateIndex, t: *Table, diag: *common.Diag) Error!*Index {
    const ix = try a.create(Index);
    ix.* = .{ .name = ci.name, .table = t, .cols = try indexColumns(a, ci.columns, t, diag), .unique = ci.unique };
    return ix;
}
