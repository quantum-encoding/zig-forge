//! Connections and prepared statements: the public API, transactions and savepoints, and
//! the statements that are run straight from their syntax tree (DDL, PRAGMA and the like).

const std = @import("std");
const zdb = @import("zig_db");
const ast = @import("ast.zig");
const parse = @import("parse.zig");
const bind = @import("bind.zig");
const plan = @import("plan.zig");
const value = @import("value.zig");
const codec = @import("codec.zig");
const common = @import("common.zig");
const store = @import("store.zig");
const schema = @import("schema.zig");
const optimize = @import("optimize.zig");
const ev = @import("eval.zig");
const exec = @import("exec.zig");
const dml = @import("dml.zig");
const explain = @import("explain.zig");
const check = @import("check.zig");
const memory = @import("memory.zig");
const Allocator = std.mem.Allocator;
const Error = common.Error;
const Value = value.Value;
const eqlName = common.eqlName;

pub const Options = struct {
    limits: common.Limits = .{},
    /// Seed for random() and randomblob(). They are not for secrets.
    seed: u64 = 0,
    /// FOREIGN KEY clauses are enforced (PRAGMA foreign_keys changes it).
    foreign_keys: bool = true,
    /// How long a write waits for another process's writer.
    busy_wait_ms: u32 = 0,
};

const Savepoint = struct { name: []u8, mark: usize };

/// One session on a database. Not for use by two threads at once; open one per thread.
pub const Connection = struct {
    a: Allocator,
    db: *zdb.Db,
    owns_db: bool,
    limits: common.Limits,
    busy_wait_ms: u32,
    diag: common.Diag = .{},
    prng: std.Random.DefaultPrng,
    foreign_keys: bool,
    /// Set from any thread to stop the running statement; clear it before the next.
    interrupt: std.atomic.Value(bool) = .init(false),
    counters: ev.Counters = .{},

    sch: ?*schema.Schema = null,
    /// The transaction in progress opened by BEGIN or SAVEPOINT; null before its first use.
    tx: ?*store.Tx = null,
    explicit: bool = false,
    /// SAVEPOINT opened the transaction, so releasing the last one commits.
    by_savepoint: bool = false,
    savepoints: std.ArrayList(Savepoint) = .empty,
    /// Deferred foreign keys to check at COMMIT.
    suspects: dml.Suspects,
    /// The open transaction changed the schema.
    schema_dirty: bool = false,

    /// A session over an open zig_db database, which must outlive it.
    pub fn init(a: Allocator, db: *zdb.Db, opts: Options) Error!*Connection {
        const c = try a.create(Connection);
        c.* = .{
            .a = a,
            .db = db,
            .owns_db = false,
            .limits = opts.limits,
            .busy_wait_ms = opts.busy_wait_ms,
            .prng = .init(opts.seed),
            .foreign_keys = opts.foreign_keys,
            .suspects = .{ .a = a },
        };
        return c;
    }

    /// Open or create the database file at `path`.
    pub fn openPath(a: Allocator, path: []const u8, db_opts: zdb.Options, opts: Options) Error!*Connection {
        const db = zdb.Db.openPath(a, path, db_opts) catch |e| return store.mapError(e);
        errdefer db.close();
        const c = try init(a, db, opts);
        c.owns_db = true;
        return c;
    }

    /// Every statement must be deinitialised first. An open transaction is rolled back.
    pub fn close(c: *Connection) void {
        c.endTransaction();
        c.dropSchema();
        c.savepoints.deinit(c.a);
        c.suspects.deinit();
        if (c.owns_db) c.db.close();
        c.a.destroy(c);
    }

    pub fn errorMessage(c: *const Connection) []const u8 {
        return c.diag.message();
    }

    pub fn inTransaction(c: *const Connection) bool {
        return c.explicit;
    }

    /// Rows changed by the last INSERT, UPDATE or DELETE.
    pub fn changes(c: *const Connection) i64 {
        return c.counters.changes;
    }

    pub fn lastInsertRowid(c: *const Connection) i64 {
        return c.counters.last_rowid;
    }

    /// Compile the first statement of `sql`. Null when only blanks are left. `end`, if
    /// given, is set to where the next statement starts.
    pub fn prepare(c: *Connection, sql: []const u8, end: ?*usize) Error!?*Statement {
        c.diag.clear();
        const st = try c.a.create(Statement);
        st.* = .{ .c = c, .arena = .init(c.a), .budget = .{ .child = c.a, .limit = c.limits.memory }, .planned = .init(c.a), .sql = "" };
        errdefer st.deinit();
        const r = parse.parseStatement(st.arena.allocator(), sql, &c.limits, &c.diag) catch |e| return c.explainError(e);
        if (end) |p| p.* = r.end;
        const stmt = r.stmt orelse {
            st.deinit();
            return null;
        };
        // Spans index the text from its start; keep a copy, the caller's may go away.
        st.sql = try st.arena.allocator().dupe(u8, sql[0..@min(r.end, sql.len)]);
        try st.compile(stmt, r);
        return st;
    }

    /// Run every statement in `sql`, discarding rows.
    pub fn exec(c: *Connection, sql: []const u8) Error!void {
        var rest = sql;
        while (rest.len > 0) {
            var end: usize = 0;
            const st = (try c.prepare(rest, &end)) orelse return;
            defer st.deinit();
            while (try st.step()) {}
            rest = rest[end..];
        }
    }

    /// Give an error without a message of its own a standard one.
    fn explainError(c: *Connection, e: Error) Error {
        if (c.diag.len > 0) return e;
        return c.diag.fail(e, "{s}", .{switch (e) {
            error.Sql => "SQL logic error",
            error.Unsupported => "not supported",
            error.Constraint => "constraint failed",
            error.Mismatch => "datatype mismatch",
            error.TooBig => "string or blob too big",
            error.Limit => "a limit was exceeded",
            error.Interrupted => "interrupted",
            error.Busy => "database is locked",
            error.ReadOnly => "attempt to write a readonly database",
            error.Corrupt => "database disk image is malformed",
            error.NotADatabase => "file is not a database",
            error.Io => "disk I/O error",
            error.NoSpace => "database or disk is full",
            error.OutOfMemory => "out of memory",
            error.Misuse => "bad parameter or other API misuse",
        }});
    }

    // ---- transactions -----------------------------------------------------------------

    fn dropSchema(c: *Connection) void {
        if (c.sch) |s| s.release();
        c.sch = null;
    }

    /// The catalog as `tx` sees it.
    fn schemaFor(c: *Connection, tx: *store.Tx) Error!*schema.Schema {
        const cookie = (try tx.getInt(store.key_cookie)) orelse 0;
        if (c.sch) |s| if (s.cookie == cookie) return s;
        const format = try tx.get(store.key_format);
        if (format) |f| {
            if (!std.mem.eql(u8, f, store.format_text)) return c.diag.fail(error.NotADatabase, "file was written by another version of zig_sql", .{});
        } else {
            const cur = try store.Cursor.create(c.a);
            defer cur.destroy(c.a);
            if (try cur.seek(tx, "") != null) return c.diag.fail(error.NotADatabase, "file is a zig_db database that holds no SQL tables", .{});
        }
        const fresh = try schema.Schema.load(c.a, tx, &c.limits, &c.diag);
        c.dropSchema();
        c.sch = fresh;
        return fresh;
    }

    /// The transaction a statement runs in, held once for it. Outside BEGIN it is the
    /// statement's own.
    fn acquire(c: *Connection, writes: bool) Error!*store.Tx {
        if (!c.explicit) return if (writes) store.Tx.beginWrite(c.a, c.db, &c.limits, c.busy_wait_ms) else store.Tx.beginRead(c.a, c.db, &c.limits);
        const have = c.tx orelse {
            c.tx = if (writes) try store.Tx.beginWrite(c.a, c.db, &c.limits, c.busy_wait_ms) else try store.Tx.beginRead(c.a, c.db, &c.limits);
            c.tx.?.logging = writes;
            return c.tx.?.retain();
        };
        if (writes and !have.writable) {
            const w = try store.Tx.beginWrite(c.a, c.db, &c.limits, c.busy_wait_ms);
            // Writing on top of a commit this transaction has not seen would lose it.
            if (w.txn.id != have.txn.id + 1) {
                w.release();
                return c.diag.fail(error.Busy, "database was changed since this transaction began to read", .{});
            }
            w.logging = true;
            c.tx = w;
            have.release();
        }
        return c.tx.?.retain();
    }

    /// Leave the explicit transaction, discarding what was not committed.
    fn endTransaction(c: *Connection) void {
        if (c.tx) |t| t.release();
        c.tx = null;
        c.explicit = false;
        c.by_savepoint = false;
        c.dropSavepoints(0);
        c.suspects.clear();
        if (c.schema_dirty) c.dropSchema();
        c.schema_dirty = false;
    }

    fn dropSavepoints(c: *Connection, from: usize) void {
        while (c.savepoints.items.len > from) c.a.free(c.savepoints.pop().?.name);
    }

    fn idle(c: *Connection, what: []const u8) Error!void {
        if (c.tx) |t| if (t.refs > 1) return c.diag.fail(error.Busy, "cannot {s} transaction - SQL statements in progress", .{what});
    }

    fn commit(c: *Connection) Error!void {
        if (!c.explicit) return c.diag.fail(error.Sql, "cannot commit - no transaction is active", .{});
        try c.idle("commit");
        if (c.tx) |t| if (t.writable) {
            if (c.suspects.list.items.len > 0) try c.checkDeferred(t);
            t.commit() catch |e| {
                c.endTransaction();
                return e;
            };
            c.schema_dirty = false;
        };
        c.endTransaction();
    }

    fn rollback(c: *Connection) Error!void {
        if (!c.explicit) return c.diag.fail(error.Sql, "cannot rollback - no transaction is active", .{});
        try c.idle("rollback");
        c.endTransaction();
    }

    fn checkDeferred(c: *Connection, tx: *store.Tx) Error!void {
        var arena = std.heap.ArenaAllocator.init(c.a);
        defer arena.deinit();
        const sch = try c.schemaFor(tx);
        var env = c.environment(arena.allocator(), c.a, tx, sch, &.{});
        var w = try dml.Writer.init(&env, true, &c.suspects);
        defer w.deinit();
        try w.verify(&c.suspects);
    }

    fn environment(c: *Connection, a: Allocator, gpa: Allocator, tx: *store.Tx, sch: *const schema.Schema, params: []const Value) ev.Env {
        return .{
            .a = a,
            .gpa = gpa,
            .tx = tx,
            .sch = sch,
            .limits = &c.limits,
            .diag = &c.diag,
            .params = params,
            .counters = &c.counters,
            .random = c.prng.random(),
            .interrupt = &c.interrupt,
            .queries = &.{},
            .selects = &.{},
        };
    }

    fn findSavepoint(c: *Connection, name: []const u8) Error!usize {
        var i = c.savepoints.items.len;
        while (i > 0) {
            i -= 1;
            if (eqlName(c.savepoints.items[i].name, name)) return i;
        }
        return c.diag.fail(error.Sql, "no such savepoint: {s}", .{name});
    }

    fn dropSchemaIf(c: *Connection, changed: bool) void {
        if (changed or c.schema_dirty) c.dropSchema();
    }

    fn undoMark(c: *const Connection) usize {
        return if (c.tx) |t| t.undo.items.len else 0;
    }
};

/// A compiled statement. Bind its parameters, `step` until it returns false, `reset` to run
/// it again. It recompiles itself when the schema changed.
pub const Statement = struct {
    c: *Connection,
    /// Syntax tree and source text.
    arena: std.heap.ArenaAllocator,
    planned: std.heap.ArenaAllocator,
    budget: memory.Budget,
    /// The bytes behind each parameter.
    bound: [][]u8 = &.{},
    sql: []const u8,
    ast: *ast.Statement = undefined,
    plan: plan.Plan = undefined,
    /// The catalog the plan was made for.
    sch: ?*schema.Schema = null,
    params: []Value = &.{},
    param_names: []const ?[]const u8 = &.{},
    ids: u32 = 0,
    names: []const []const u8 = &.{},

    running: bool = false,
    done: bool = false,
    run: std.heap.ArenaAllocator = undefined,
    env: ev.Env = undefined,
    row: []const Value = &.{},
    /// Rows of statements that compute them all at once (PRAGMA, EXPLAIN).
    listed: []const []const Value = &.{},
    listed_at: usize = 0,

    pub fn deinit(st: *Statement) void {
        st.reset();
        if (st.sch) |s| s.release();
        st.freeBound();
        st.planned.deinit();
        st.arena.deinit();
        st.c.a.destroy(st);
    }

    fn freeBound(st: *Statement) void {
        for (st.bound) |*b| {
            st.c.a.free(b.*);
            b.* = &.{};
        }
    }

    fn compile(st: *Statement, stmt: *ast.Statement, r: parse.Result) Error!void {
        st.ast = stmt;
        st.param_names = r.param_names;
        st.params = try st.arena.allocator().alloc(Value, r.params);
        @memset(st.params, .null);
        const bound = try st.arena.allocator().alloc([]u8, r.params);
        @memset(bound, &.{});
        st.bound = bound;
        const c = st.c;
        if (!needsSchema(stmt)) {
            st.plan = .{ .other = stmt };
            if (stmt.* == .pragma) st.names = pragmaColumns(stmt.pragma);
            return;
        }
        const tx = c.acquire(false) catch |e| return c.explainError(e);
        defer tx.release();
        st.bindPlan(tx) catch |e| return c.explainError(e);
    }

    /// Statements whose plan depends on the catalog.
    fn needsSchema(s: *const ast.Statement) bool {
        return switch (s.*) {
            .select, .insert, .update, .delete => true,
            .explain => |inner| needsSchema(inner),
            else => false,
        };
    }

    fn bindPlan(st: *Statement, tx: *store.Tx) Error!void {
        const c = st.c;
        const sch = try c.schemaFor(tx);
        const target = if (st.ast.* == .explain) st.ast.explain else st.ast;
        const cur = try store.Cursor.create(c.a);
        defer cur.destroy(c.a);
        var size: Sizes = .{ .tx = tx, .cur = cur };
        // A plan has memory of its own, given back when the next one takes its place.
        var arena = std.heap.ArenaAllocator.init(c.a);
        errdefer arena.deinit();
        var b: bind.Binder = .{
            .a = arena.allocator(),
            .sch = sch,
            .limits = &c.limits,
            .diag = &c.diag,
            .stats = .{ .ctx = &size, .rowsFn = Sizes.rows },
            .sql = st.sql,
        };
        const p = try b.statement(target);
        const rows = if (st.ast.* == .explain) try explain.rows(b.a, &p) else null;
        std.mem.swap(std.heap.ArenaAllocator, &arena, &st.planned);
        arena.deinit();
        const kept = sch.retain();
        if (st.sch) |old| old.release();
        st.sch = kept;
        st.ids = b.next_id;
        st.names = &.{};
        st.plan = p;
        if (rows) |r| {
            st.plan = .{ .explain = r };
            st.names = &.{ "id", "parent", "detail" };
        } else if (p == .query) st.names = p.query.names;
    }

    pub fn paramCount(st: *const Statement) usize {
        return st.params.len;
    }

    /// The number (from 1) of a named parameter, its prefix included.
    pub fn paramIndex(st: *const Statement, name: []const u8) ?usize {
        for (st.param_names, 1..) |n, i| if (n) |x| if (std.mem.eql(u8, x, name)) return i;
        return null;
    }

    /// Set parameter `n`, counted from 1; the bytes are copied. A NaN becomes NULL.
    pub fn bindValue(st: *Statement, n: usize, v: Value) Error!void {
        if (st.running) return st.c.diag.fail(error.Misuse, "reset the statement before binding", .{});
        if (n < 1 or n > st.params.len) return st.c.diag.fail(error.Misuse, "no parameter {d}", .{n});
        const own = &st.bound[n - 1];
        st.params[n - 1] = switch (v) {
            .real => |r| Value.fromReal(r),
            .text => |t| .{ .text = try st.copyParam(own, t) },
            .blob => |b| .{ .blob = try st.copyParam(own, b) },
            else => v,
        };
    }

    /// Copy the bytes of a parameter; those it had before are given up.
    fn copyParam(st: *Statement, to: *[]u8, bytes: []const u8) Error![]const u8 {
        const new = try st.c.a.dupe(u8, bytes);
        st.c.a.free(to.*);
        to.* = new;
        return new;
    }

    /// All parameters are NULL again.
    pub fn clearBindings(st: *Statement) void {
        if (st.running) st.reset();
        @memset(st.params, .null);
        st.freeBound();
    }

    pub fn columnCount(st: *const Statement) usize {
        return st.names.len;
    }

    pub fn columnName(st: *const Statement, i: usize) []const u8 {
        return st.names[i];
    }

    /// The current row; valid until the next `step`, `reset` or `deinit`.
    pub fn values(st: *const Statement) []const Value {
        return st.row;
    }

    /// Whether running it may change the database.
    pub fn isWrite(st: *const Statement) bool {
        return switch (st.ast.*) {
            .insert, .update, .delete, .create_table, .create_index, .create_view, .drop, .reindex, .vacuum => true,
            else => false,
        };
    }

    /// Run up to the next row: true if there is one, false when the statement is finished.
    pub fn step(st: *Statement) Error!bool {
        if (st.done) return false;
        st.row = &.{};
        return st.advance() catch |e| {
            const err = if (e == error.OutOfMemory and st.budget.used * 2 > st.budget.limit) st.c.diag.fail(error.Limit, "statement needs more memory than its limit of {d} bytes", .{st.budget.limit}) else st.c.explainError(e);
            st.reset();
            st.done = true;
            return err;
        };
    }

    fn advance(st: *Statement) Error!bool {
        if (!st.running) {
            st.c.diag.clear();
            try st.start();
            if (st.done) return false;
        }
        if (st.plan == .query) {
            if (try st.env.queries[st.plan.query.id].?.next()) |row| {
                st.row = row;
                return true;
            }
        } else if (st.listed_at < st.listed.len) {
            st.row = st.listed[st.listed_at];
            st.listed_at += 1;
            return true;
        }
        st.reset();
        st.done = true;
        return false;
    }

    /// Stop, and be ready to run again. Bindings stay.
    pub fn reset(st: *Statement) void {
        st.done = false;
        st.row = &.{};
        st.listed = &.{};
        st.listed_at = 0;
        if (!st.running) return;
        st.running = false;
        exec.closeAll(&st.env);
        st.env.tx.release();
        st.run.deinit();
    }

    fn start(st: *Statement) Error!void {
        const c = st.c;
        switch (st.plan) {
            .query => {
                try st.enter(false);
                const r = try exec.queryRun(&st.env, st.plan.query);
                try r.open(null);
            },
            .explain => {
                try st.enter(false);
                const list = st.plan.explain;
                const rows = try st.env.a.alloc([]const Value, list.len);
                for (list, rows) |e, *o| o.* = try st.env.a.dupe(Value, &.{ .{ .int = e.id }, .{ .int = e.parent }, .{ .text = e.detail } });
                st.listed = rows;
            },
            .insert, .update, .delete => try st.write(changeRows),
            .other => |s| switch (s.*) {
                .begin => |k| {
                    if (c.explicit) return c.diag.fail(error.Sql, "cannot start a transaction within a transaction", .{});
                    c.explicit = true;
                    if (k == .immediate) {
                        const tx = c.acquire(true) catch |e| {
                            c.endTransaction();
                            return e;
                        };
                        tx.release();
                    }
                    st.done = true;
                },
                .commit => {
                    try c.commit();
                    st.done = true;
                },
                .rollback => {
                    try c.rollback();
                    st.done = true;
                },
                .savepoint => |name| {
                    if (!c.explicit) {
                        c.explicit = true;
                        c.by_savepoint = true;
                    }
                    const own = try c.a.dupe(u8, name);
                    errdefer c.a.free(own);
                    try c.savepoints.append(c.a, .{ .name = own, .mark = c.undoMark() });
                    st.done = true;
                },
                .release => |name| {
                    const i = try c.findSavepoint(name);
                    if (i == 0 and c.by_savepoint) {
                        try c.commit();
                    } else {
                        c.dropSavepoints(i);
                        if (i == 0) if (c.tx) |t| t.dropUndo(0);
                    }
                    st.done = true;
                },
                .rollback_to => |name| {
                    const i = try c.findSavepoint(name);
                    try c.idle("rollback");
                    if (c.tx) |t| if (t.writable) t.rollbackTo(c.savepoints.items[i].mark) catch |e| {
                        c.endTransaction();
                        return e;
                    };
                    c.dropSavepoints(i + 1);
                    if (c.schema_dirty) c.dropSchema();
                    st.done = true;
                },
                .vacuum => {
                    if (c.explicit) return c.diag.fail(error.Sql, "cannot VACUUM from within a transaction", .{});
                    _ = c.db.compact(.{}) catch |e| return store.mapError(e);
                    st.done = true;
                },
                .analyze => st.done = true,
                .pragma => |p| try st.pragma(p),
                else => try st.write(changeSchema),
            },
        }
    }

    /// Hold a transaction and set up the running state; recompile if the catalog moved on.
    fn enter(st: *Statement, writes: bool) Error!void {
        const c = st.c;
        const tx = try c.acquire(writes);
        errdefer tx.release();
        const sch = try c.schemaFor(tx);
        if (st.sch != null and st.sch != sch) try st.bindPlan(tx);
        st.run = .init(st.budget.allocator());
        errdefer st.run.deinit();
        const a = st.run.allocator();
        st.env = c.environment(a, st.budget.allocator(), tx, sch, st.params);
        st.env.queries = try a.alloc(?*exec.QueryRun, st.ids);
        @memset(st.env.queries, null);
        st.env.selects = try a.alloc(?*exec.SelectRun, st.ids);
        @memset(st.env.selects, null);
        st.running = true;
    }

    /// Run a change to completion: all of it or, after an error, none (OR FAIL aside).
    fn write(st: *Statement, body: *const fn (*Statement, *dml.Writer) Error!void) Error!void {
        const c = st.c;
        const own = !c.explicit;
        try st.enter(true);
        const tx = st.env.tx;
        const mark = tx.undo.items.len;
        // Unfinished SELECTs hold this transaction too; they simply go on.
        var w = try dml.Writer.init(&st.env, c.foreign_keys, &c.suspects);
        defer w.deinit();
        var settled = false;
        errdefer switch (st.plan) {
            .insert, .update, .delete => if (!settled) {
                c.counters.changes = 0;
            },
            else => {},
        };
        body(st, &w) catch |e| {
            // The message must outlive the clean-up.
            var keep = c.diag;
            defer c.diag = keep;
            // The rows before the failure stay, if their foreign keys hold: those are due at
            // the end of the statement, and FAIL does not excuse them.
            if (e == error.Constraint and w.on_error == .fail) {
                w.finish() catch |late| {
                    keep = c.diag;
                    if (!own) exec.closeAll(&st.env);
                    st.undo(&w, own, mark);
                    return late;
                };
                try st.settle(&w, own, mark);
                settled = true;
                return e;
            }
            if (own) {
                c.suspects.clear();
                c.dropSchemaIf(w.schema_changed);
            } else {
                exec.closeAll(&st.env);
                const undone = if (e == error.Constraint and w.on_error == .rollback) error.Io else tx.rollbackTo(mark);
                c.dropSchemaIf(w.schema_changed);
                // Without a clean undo only giving up the whole transaction is safe.
                undone catch {
                    w.cursor.close();
                    st.reset();
                    c.endTransaction();
                };
            }
            return e;
        };
        w.finish() catch |e| {
            const keep = c.diag;
            defer c.diag = keep;
            st.undo(&w, own, mark);
            return e;
        };
        try st.settle(&w, own, mark);
    }

    fn undo(st: *Statement, w: *dml.Writer, own: bool, mark: usize) void {
        const c = st.c;
        c.dropSchemaIf(w.schema_changed);
        if (own) c.suspects.clear() else st.env.tx.rollbackTo(mark) catch {
            w.cursor.close();
            st.reset();
            c.endTransaction();
        };
    }

    fn settle(st: *Statement, w: *dml.Writer, own: bool, mark: usize) Error!void {
        const c = st.c;
        const tx = st.env.tx;
        if (w.schema_changed) try st.touchSchema();
        if (own) {
            errdefer c.suspects.clear();
            errdefer c.dropSchemaIf(w.schema_changed);
            if (c.suspects.list.items.len > 0) try w.verify(&c.suspects);
            exec.closeAll(&st.env);
            w.cursor.close();
            try tx.commit();
        } else {
            if (w.schema_changed) c.schema_dirty = true;
            if (c.savepoints.items.len == 0) tx.dropUndo(mark);
        }
        switch (st.plan) {
            .insert, .update, .delete => {
                c.counters.changes = w.changed;
                c.counters.total += w.changed + w.cascaded;
            },
            else => {},
        }
    }

    /// Make every connection read the catalog again.
    fn touchSchema(st: *Statement) Error!void {
        const tx = st.env.tx;
        try tx.putInt(store.key_cookie, ((try tx.getInt(store.key_cookie)) orelse 0) +% 1);
    }

    fn changeRows(st: *Statement, w: *dml.Writer) Error!void {
        switch (st.plan) {
            .insert => |p| try w.insert(p),
            .update => |p| try w.update(p),
            .delete => |p| try w.delete(p),
            else => unreachable,
        }
    }

    // ---- schema changes ---------------------------------------------------------------

    fn changeSchema(st: *Statement, w: *dml.Writer) Error!void {
        const tx = w.tx;
        switch (st.ast.*) {
            .reindex => |name| return st.reindex(w, name),
            else => {},
        }
        if (try tx.get(store.key_format) == null) try tx.put(store.key_format, store.format_text);
        switch (st.ast.*) {
            .create_table => |ct| try st.createTable(w, ct),
            .create_index => |ci| try st.createIndex(w, ci),
            .create_view => |cv| try st.createView(w, cv),
            .drop => |d| try st.drop(w, d.kind, d.name, d.if_exists),
            else => unreachable,
        }
    }

    fn newObjectId(st: *Statement) Error!u32 {
        const tx = st.env.tx;
        const id = std.math.cast(u32, (try tx.getInt(store.key_next_id)) orelse 1) orelse return error.Limit;
        // A damaged counter must not put two objects in one place.
        const cur = try store.Cursor.create(st.env.gpa);
        defer cur.destroy(st.env.gpa);
        if (try tx.get(&store.catalogKey(id)) != null or try tx.lastKey(cur, &store.tablePrefix(id)) != null or try tx.lastKey(cur, &store.indexPrefix(id)) != null)
            return st.c.diag.fail(error.Corrupt, "object {d} exists already", .{id});
        try tx.putInt(store.key_next_id, @as(u64, id) + 1);
        return id;
    }

    fn catalogPut(st: *Statement, id: u32, kind: []const u8, name: []const u8, table: []const u8, sql: ?[]const u8, ordinal: u32) Error!void {
        var rec: std.ArrayList(u8) = .empty;
        try codec.encodeRecord(&rec, st.env.a, &.{
            .{ .text = kind },
            .{ .text = name },
            .{ .text = table },
            if (sql) |s| .{ .text = s } else .null,
            .{ .int = ordinal },
        });
        try st.env.tx.put(&store.catalogKey(id), rec.items);
    }

    /// The statement as the catalog keeps it: "CREATE TABLE " and the text from the name on.
    fn storedSql(st: *Statement, head: []const u8, from: u32) Error![]const u8 {
        const text = std.mem.trimEnd(u8, st.sql[from..], " \t\r\n;");
        return std.mem.concat(st.env.a, u8, &.{ head, text });
    }

    /// True: it exists and the statement has nothing to do.
    fn nameTaken(st: *Statement, name: []const u8, kind: []const u8, quiet: bool) Error!bool {
        const c = st.c;
        if (std.ascii.startsWithIgnoreCase(name, "sqlite_") or std.ascii.startsWithIgnoreCase(name, "zigsql_"))
            return c.diag.fail(error.Sql, "object name reserved for internal use: {s}", .{name});
        const o = st.env.sch.find(name) orelse return false;
        const same = std.mem.eql(u8, kind, "index") == (o == .index);
        if (quiet and same) return true;
        return switch (o) {
            .index => c.diag.fail(error.Sql, "there is already an index named {s}", .{name}),
            .table => c.diag.fail(error.Sql, "{s} {s} already exists", .{ if (same) "table" else "there is already a table named", name }),
            .view => c.diag.fail(error.Sql, "view {s} already exists", .{name}),
        };
    }

    fn createTable(st: *Statement, w: *dml.Writer, given: *ast.CreateTable) Error!void {
        const c = st.c;
        const a = st.env.a;
        if (try st.nameTaken(given.name, "table", given.if_not_exists)) return;
        var ct = given;
        var sql = try st.storedSql("CREATE TABLE ", given.name_at);
        var b = st.binder(a);
        var rows: ?*plan.Query = null;
        if (given.as_select) |s| {
            const q = try b.query(s, null);
            rows = q;
            sql = try tableSqlFor(a, given.name, q);
            ct = (try parse.parseStatement(a, sql, &c.limits, &c.diag)).stmt.?.create_table;
        }
        const t = try schema.buildTable(a, ct, &c.limits, &c.diag);
        try b.checkTable(t);
        t.id = try st.newObjectId();
        try st.catalogPut(t.id, "table", ct.name, ct.name, sql, 0);
        for (t.indexes) |ix| {
            ix.id = try st.newObjectId();
            const name = try std.fmt.allocPrint(a, "sqlite_autoindex_{s}_{d}", .{ ct.name, ix.auto });
            try st.catalogPut(ix.id, "index", name, ct.name, null, ix.auto);
        }
        w.schema_changed = true;
        const q = rows orelse return;
        // The plan of the SELECT has ids of its own.
        st.env.queries = try a.alloc(?*exec.QueryRun, b.next_id);
        @memset(st.env.queries, null);
        st.env.selects = try a.alloc(?*exec.SelectRun, b.next_id);
        @memset(st.env.selects, null);
        const from = try a.alloc(?u16, t.cols.len);
        for (from, 0..) |*f, i| f.* = @intCast(i);
        const none = try a.alloc(?*plan.X, t.cols.len);
        @memset(none, null);
        try w.insert(&.{ .table = t, .source = q, .from = from, .rowid_from = null, .defaults = none, .checks = &.{}, .conflict = null, .upsert = null });
    }

    fn binder(st: *Statement, a: Allocator) bind.Binder {
        return .{ .a = a, .sch = st.env.sch, .limits = &st.c.limits, .diag = &st.c.diag, .stats = .{}, .sql = st.sql };
    }

    fn tableSqlFor(a: Allocator, name: []const u8, q: *const plan.Query) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "CREATE TABLE ");
        try quoteName(&out, a, name);
        for (q.names, q.affs, 0..) |n, aff, i| {
            try out.append(a, if (i == 0) '(' else ',');
            // Columns that share a name get a number.
            var unique = n;
            var k: usize = 1;
            retry: while (true) {
                for (q.names[0..i]) |p| if (eqlName(p, unique)) {
                    unique = try std.fmt.allocPrint(a, "{s}:{d}", .{ n, k });
                    k += 1;
                    if (k > i + 1) break :retry;
                    continue :retry;
                };
                break;
            }
            q.names[i] = unique;
            try quoteName(&out, a, unique);
            try out.appendSlice(a, switch (aff) {
                .none, .blob => "",
                .text => " TEXT",
                .numeric => " NUM",
                .integer => " INT",
                .real => " REAL",
            });
        }
        try out.append(a, ')');
        return out.items;
    }

    fn quoteName(out: *std.ArrayList(u8), a: Allocator, name: []const u8) Error!void {
        try out.append(a, '"');
        for (name) |ch| {
            if (ch == '"') try out.append(a, '"');
            try out.append(a, ch);
        }
        try out.append(a, '"');
    }

    fn createIndex(st: *Statement, w: *dml.Writer, ci: *ast.CreateIndex) Error!void {
        const c = st.c;
        const a = st.env.a;
        if (try st.nameTaken(ci.name, "index", ci.if_not_exists)) return;
        const o = st.env.sch.find(ci.table) orelse return c.diag.fail(error.Sql, "no such table: main.{s}", .{ci.table});
        if (o == .view) return c.diag.fail(error.Sql, "views may not be indexed", .{});
        if (o != .table) return c.diag.fail(error.Sql, "no such table: main.{s}", .{ci.table});
        const ix = try schema.buildIndex(a, ci, o.table, &c.diag);
        ix.id = try st.newObjectId();
        const sql = try st.storedSql(if (ci.unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ", ci.name_at);
        try st.catalogPut(ix.id, "index", ci.name, o.table.name, sql, 0);
        w.schema_changed = true;
        try st.fillIndex(w, ix);
    }

    fn fillIndex(st: *Statement, w: *dml.Writer, ix: *schema.Index) Error!void {
        const cur = try store.Cursor.create(st.env.gpa);
        defer cur.destroy(st.env.gpa);
        const prefix = store.tablePrefix(ix.table.id);
        var e = try cur.seek(w.tx, &prefix);
        while (e) |kv| : (e = try cur.next()) {
            if (!std.mem.startsWith(u8, kv.key, &prefix)) break;
            if (kv.key.len != store.row_key_len) return error.Corrupt;
            try st.env.tick();
            w.tmp.reset();
            const row = (try w.readRow(ix.table, codec.readOrderedInt(kv.key[5..13]), w.tmp.allocator())) orelse return error.Corrupt;
            if (ix.unique) try w.refuseDuplicate(ix, row);
            try w.addEntry(ix, row);
        }
    }

    /// The indexes of a table, one index, every index under a collation, or all.
    fn reindex(st: *Statement, w: *dml.Writer, name: ?[]const u8) Error!void {
        const coll = if (name) |n| value.Collation.named(n) else null;
        if (name) |n| if (coll == null) {
            const o = st.env.sch.find(n);
            if (o == null or o.? == .view) return st.c.diag.fail(error.Sql, "unable to identify the object to be reindexed", .{});
        };
        for (st.env.sch.entries) |e| {
            const o = st.env.sch.find(e.name) orelse continue;
            if (o != .index) continue;
            if (coll) |c| {
                const uses = for (o.index.cols) |ic| {
                    if (ic.coll == c) break true;
                } else false;
                if (!uses) continue;
            } else if (name) |n| if (!eqlName(n, e.name) and !eqlName(n, e.table)) continue;
            try w.tx.deletePrefix(w.cursor, &store.indexPrefix(o.index.id));
            try st.fillIndex(w, o.index);
        }
    }

    fn createView(st: *Statement, w: *dml.Writer, cv: *ast.CreateView) Error!void {
        if (try st.nameTaken(cv.name, "view", cv.if_not_exists)) return;
        const c = st.c;
        if (st.params.len > 0) return c.diag.fail(error.Sql, "parameters are not allowed in views", .{});
        try st.catalogPut(try st.newObjectId(), "view", cv.name, cv.name, try st.storedSql("CREATE VIEW ", cv.name_at), 0);
        w.schema_changed = true;
    }

    fn drop(st: *Statement, w: *dml.Writer, kind: ast.ObjectKind, name: []const u8, quiet: bool) Error!void {
        const c = st.c;
        const sch = st.env.sch;
        const found = sch.find(name);
        const o = found orelse {
            if (quiet) return;
            return c.diag.fail(error.Sql, "no such {s}: {s}", .{ @tagName(kind), name });
        };
        if (std.meta.activeTag(o) != @as(std.meta.Tag(schema.Object), switch (kind) {
            .table => .table,
            .index => .index,
            .view => .view,
        })) {
            if (o == .view and kind == .table) return c.diag.fail(error.Sql, "use DROP VIEW to delete view {s}", .{name});
            if (o == .table and kind == .view) return c.diag.fail(error.Sql, "use DROP TABLE to delete table {s}", .{name});
            if (quiet) return;
            return c.diag.fail(error.Sql, "no such {s}: {s}", .{ @tagName(kind), name });
        }
        switch (o) {
            .view => |v| _ = try w.tx.delete(&store.catalogKey(v.id)),
            .index => |ix| {
                if (ix.auto > 0) return c.diag.fail(error.Sql, "index associated with UNIQUE or PRIMARY KEY constraint cannot be dropped", .{});
                try st.dropIndex(w, ix);
            },
            .table => |t| {
                // Rows others refer to go one by one, with the actions of a DELETE.
                if (c.foreign_keys) for (sch.fks) |fk| if (eqlName(fk.parent, t.name) and fk.child != t) {
                    try st.emptyTable(w, t);
                    break;
                };
                try w.tx.deletePrefix(w.cursor, &store.tablePrefix(t.id));
                for (t.indexes) |ix| try st.dropIndex(w, ix);
                _ = try w.tx.delete(&store.objectSetting('a', t.id));
                _ = try w.tx.delete(&store.catalogKey(t.id));
            },
        }
        w.schema_changed = true;
    }

    fn emptyTable(st: *Statement, w: *dml.Writer, t: *schema.Table) Error!void {
        const prefix = store.tablePrefix(t.id);
        while (try w.cursor.seek(w.tx, &prefix)) |e| {
            if (!std.mem.startsWith(u8, e.key, &prefix)) break;
            if (e.key.len != store.row_key_len) return error.Corrupt;
            try st.env.tick();
            w.tmp.reset();
            const row = (try w.readRow(t, codec.readOrderedInt(e.key[5..13]), w.tmp.allocator())) orelse return error.Corrupt;
            try w.deleteRow(t, row);
        }
        try w.finish();
    }

    fn dropIndex(_: *Statement, w: *dml.Writer, ix: *const schema.Index) Error!void {
        try w.tx.deletePrefix(w.cursor, &store.indexPrefix(ix.id));
        _ = try w.tx.delete(&store.objectSetting('k', ix.id));
        _ = try w.tx.delete(&store.catalogKey(ix.id));
    }

    // ---- PRAGMA -----------------------------------------------------------------------

    fn pragmaColumns(p: ast.Pragma) []const []const u8 {
        if (eqlName(p.name, "foreign_keys") and p.arg == null) return &.{"foreign_keys"};
        if (eqlName(p.name, "table_info")) return &.{ "cid", "name", "type", "notnull", "dflt_value", "pk" };
        if (eqlName(p.name, "integrity_check") or eqlName(p.name, "quick_check")) return &.{"integrity_check"};
        return &.{};
    }

    /// The few pragmas there are; an unknown one does nothing, as in SQLite.
    fn pragma(st: *Statement, p: ast.Pragma) Error!void {
        const c = st.c;
        if (eqlName(p.name, "foreign_keys")) {
            if (p.arg) |arg| {
                // Changing it inside a transaction is a no-op in SQLite too.
                if (!c.explicit) c.foreign_keys = truthy(arg);
                st.done = true;
                return;
            }
            try st.enter(false);
            return st.setRows(&.{&.{Value.fromBool(c.foreign_keys)}});
        }
        if (eqlName(p.name, "table_info")) {
            try st.enter(false);
            const t = st.env.sch.table(p.arg orelse "") orelse return;
            const a = st.env.a;
            const rows = try a.alloc([]const Value, t.cols.len);
            for (t.cols, rows, 0..) |col, *o, i| o.* = try a.dupe(Value, &.{
                .{ .int = @intCast(i) },
                .{ .text = col.name },
                .{ .text = col.type_name },
                Value.fromBool(col.not_null != null),
                if (col.default) |_| .{ .text = "(expression)" } else .null,
                .{ .int = col.pk },
            });
            st.listed = rows;
            return;
        }
        if (eqlName(p.name, "integrity_check") or eqlName(p.name, "quick_check")) {
            try st.enter(false);
            const problems = try check.database(&st.env);
            const rows = try st.env.a.alloc([]const Value, @max(problems.len, 1));
            rows[0] = &.{.{ .text = "ok" }};
            for (problems, 0..) |text, i| rows[i] = try st.env.a.dupe(Value, &.{.{ .text = text }});
            st.listed = rows;
            return;
        }
        st.done = true;
    }

    fn setRows(st: *Statement, rows: []const []const Value) Error!void {
        const out = try st.env.a.alloc([]const Value, rows.len);
        for (rows, out) |r, *o| o.* = try st.env.a.dupe(Value, r);
        st.listed = out;
    }

    fn truthy(arg: []const u8) bool {
        inline for (.{ "on", "yes", "true" }) |w| if (eqlName(arg, w)) return true;
        return (std.fmt.parseInt(i64, arg, 10) catch 0) != 0;
    }
};

/// Row counts for the planner: the span of rowids, which two seeks give.
const Sizes = struct {
    tx: *store.Tx,
    cur: *store.Cursor,

    fn rows(ctx: *anyopaque, t: *const schema.Table) f64 {
        const s: *Sizes = @ptrCast(@alignCast(ctx));
        return s.span(t) catch 1000; // only an estimate; a real fault shows when it is read
    }

    fn span(s: *Sizes, t: *const schema.Table) Error!f64 {
        const prefix = store.tablePrefix(t.id);
        const first = (try s.cur.seek(s.tx, &prefix)) orelse return 0;
        if (!std.mem.startsWith(u8, first.key, &prefix) or first.key.len != store.row_key_len) return 0;
        const lo = codec.readOrderedInt(first.key[5..13]);
        const last = (try s.tx.lastKey(s.cur, &prefix)) orelse return 0;
        if (last.len != store.row_key_len) return 0;
        const n = @as(f64, @floatFromInt(codec.readOrderedInt(last[5..13]))) - @as(f64, @floatFromInt(lo)) + 1;
        return @min(n, 1e7); // sparse rowids say little about the count
    }
};
