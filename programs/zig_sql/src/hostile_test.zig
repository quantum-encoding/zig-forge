//! Input meant to do harm: statement soup against a live database, catalogs and rows that
//! were tampered with below the SQL layer, limits, and memory that runs out.

const std = @import("std");
const sql = @import("root.zig");
const zdb = @import("zig_db");
const store = @import("store.zig");
const Bench = @import("sql_test.zig").Bench;
const options = @import("test_options");
const T = std.testing;

const words = [_][]const u8{
    "select ",       "from ",           "t ",                   "u ",         "a ",                    "b ",             "c ",                    "1 ",           "'x' ",   "null ",           "( ",         ") ",       ", ",
    "where ",        "and ",            "or ",                  "not ",       "in ",                   "* ",             ". ",                    "= ",           "< ",     "join ",           "left join ", "on ",      "group by ",
    "having ",       "order by ",       "limit ",               "union ",     "except ",               "count(*) ",      "sum(a) ",               "max(b) ",      "abs( ",  "substr( ",        "exists ( ",  "case ",    "when ",
    "then ",         "end ",            "insert into t ",       "values ",    "update t set ",         "delete from t ", "distinct ",             "is ",          "like ",  "between ",        "cast( ",     "as ",      "text ",
    "? ",            "-1 ",             "9223372036854775807 ", "1e308 ",     "|| ",                   "+ ",             "/ ",                    "% ",           "<< ",    "collate nocase ", "begin; ",    "commit; ", "rollback; ",
    "savepoint s; ", "rollback to s; ", "; ",                   "zeroblob( ", "create table u(a, b) ", "drop table u ",  "create index i on t( ", "with q as ( ", "rowid ", "replace ",        "coalesce( ", "x'00' ",   "as v ",
    "t.a ",          "v.b ",
};

/// `n` random statements; the engine may refuse them, never crash, and must stay sound.
pub fn soup(b: *Bench, seed: u64, n: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const starts = [_][]const u8{ "", "select ", "select a from t where ", "select * from t left join u on ", "insert into t values ( ", "update t set a = ", "select ( select ", "explain select * from t where " };
    for (0..n) |_| {
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(T.allocator);
        try s.appendSlice(T.allocator, starts[rnd.uintLessThan(usize, starts.len)]);
        for (0..rnd.uintLessThan(usize, 14) + 1) |_| try s.appendSlice(T.allocator, words[rnd.uintLessThan(usize, words.len)]);
        b.c.exec(s.items) catch |e| if (e == error.Corrupt or e == error.OutOfMemory) {
            std.debug.print("{t}: {s}\n", .{ e, s.items });
            return e;
        };
    }
    if (b.c.inTransaction()) try b.c.exec("ROLLBACK");
    try b.expect("PRAGMA integrity_check", "ok");
}

test "hostile: random statements" {
    for (options.seed..options.seed + if (options.soak) 200 else 4) |seed| {
        var b = try Bench.init();
        defer b.deinit();
        try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, c UNIQUE); CREATE TABLE u(a, b); CREATE INDEX tb ON t(b); INSERT INTO t VALUES(1,'x',2),(2,'y',NULL),(3,NULL,x'00'); INSERT INTO u VALUES(1,2),(NULL,'x')");
        try soup(&b, seed, 1500);
    }
}

test "hostile: tampered rows, entries and catalogs give errors, not crashes" {
    const queries = [_][]const u8{
        "SELECT * FROM t",               "SELECT * FROM t WHERE b = 'x'",           "SELECT * FROM t WHERE a > 0 ORDER BY b LIMIT 2", "INSERT INTO t(b) VALUES('new')",
        "UPDATE t SET b = b || 'z'",     "DELETE FROM t WHERE c IS NULL",           "PRAGMA integrity_check",                         "SELECT * FROM sqlite_schema",
        "CREATE INDEX extra ON t(c, b)", "SELECT count(*) FROM t JOIN v USING (a)", "REINDEX",                                        "DROP TABLE t",
    };
    var prng = std.Random.DefaultPrng.init(options.seed);
    const rnd = prng.random();
    for (0..if (options.soak) 20000 else 250) |_| {
        var b = try Bench.init();
        defer b.deinit();
        try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, c UNIQUE CHECK (c <> 7)); CREATE INDEX tb ON t(b); CREATE VIEW v AS SELECT a, b FROM t; INSERT INTO t VALUES(1,'x',2),(2,'y',NULL),(3,NULL,x'00')");
        for (0..rnd.uintLessThan(usize, 3) + 1) |_| {
            var w = try b.db.beginWrite();
            defer w.abort();
            // Pick one entry and change its key or value, or remove it.
            var keys: std.ArrayList([]u8) = .empty;
            defer {
                for (keys.items) |k| T.allocator.free(k);
                keys.deinit(T.allocator);
            }
            {
                var c = w.cursor();
                defer c.deinit();
                var e = try c.first();
                while (e) |kv| : (e = try c.next()) try keys.append(T.allocator, try T.allocator.dupe(u8, kv.key));
            }
            const key = keys.items[rnd.uintLessThan(usize, keys.items.len)];
            const val = try T.allocator.dupe(u8, (try w.get(key)).?);
            defer T.allocator.free(val);
            switch (rnd.uintLessThan(u8, 5)) {
                0 => _ = try w.delete(key),
                1 => if (val.len > 0) try w.put(key, val[0..rnd.uintLessThan(usize, val.len)]),
                2 => {
                    _ = try w.delete(key);
                    key[rnd.uintLessThan(usize, key.len)] = rnd.int(u8);
                    try w.put(key, val);
                },
                else => if (val.len > 0) {
                    val[rnd.uintLessThan(usize, val.len)] = rnd.int(u8);
                    try w.put(key, val);
                },
            }
            try w.commit();
        }
        // A fresh session: nothing may come from a cached catalog.
        const c = try sql.Connection.init(T.allocator, b.db, .{});
        defer c.close();
        for (queries) |q| c.exec(q) catch |e| try T.expect(e != error.OutOfMemory);
    }
}

test "hostile: limits hold" {
    var b = try Bench.init();
    defer b.deinit();
    b.c.limits.memory = 4 << 20;
    b.c.limits.value_length = 1 << 18;
    try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b)");
    try T.expectError(error.TooBig, b.c.exec("SELECT zeroblob(262145)"));
    try T.expectError(error.TooBig, b.c.exec("SELECT replace(hex(zeroblob(130000)), '0', 'abcdef')"));
    try T.expectError(error.Limit, b.c.exec("WITH d AS (VALUES(1),(2),(3),(4),(5),(6),(7),(8)) SELECT * FROM d a, d b, d c, d e, d f, d g, d h ORDER BY 1, 2, 3"));
    // Views that double themselves are stopped before they are expanded.
    try b.c.exec("CREATE VIEW v0 AS SELECT 1 AS x");
    var buf: [100]u8 = undefined;
    for (1..30) |i| try b.c.exec(try std.fmt.bufPrint(&buf, "CREATE VIEW v{d} AS SELECT p.x FROM v{d} p, v{d} q", .{ i, i - 1, i - 1 }));
    b.c.limits.nodes = 100_000;
    try T.expectError(error.Limit, b.c.exec("SELECT * FROM v29"));
    // A view on itself is caught by the nesting limit.
    try b.c.exec("CREATE VIEW loop1 AS SELECT * FROM loop2");
    try b.c.exec("CREATE VIEW loop2 AS SELECT * FROM loop1");
    try T.expectError(error.Limit, b.c.exec("SELECT * FROM loop1"));
    // The interrupt flag stops an endless join.
    b.c.interrupt.store(true, .monotonic);
    try T.expectError(error.Interrupted, b.c.exec("WITH d AS (VALUES(1),(2),(3),(4),(5),(6),(7),(8)) SELECT count(*) FROM d a, d b, d c, d e, d f, d g, d h, d i, d j, d k"));
    b.c.interrupt.store(false, .monotonic);
    try b.expect("SELECT count(*) FROM t", "0");
}

test "hostile: running out of memory anywhere leaks nothing and keeps the database whole" {
    var fail_at: usize = 0;
    var finished = false;
    while (!finished) : (fail_at += 1 + fail_at / 60) {
        var mem: zdb.MemStorage = .init(T.allocator);
        defer mem.deinit();
        {
            const db = try zdb.Db.open(T.allocator, mem.storage(), .{});
            defer db.close();
            const c = try sql.Connection.init(T.allocator, db, .{});
            defer c.close();
            try c.exec("CREATE TABLE p(a INTEGER PRIMARY KEY, b TEXT UNIQUE); CREATE TABLE c(p INT REFERENCES p ON DELETE CASCADE, x); INSERT INTO p VALUES(1,'one'),(2,'two'); INSERT INTO c VALUES(1,'c1'),(2,'c2')");
        }
        var failing = T.FailingAllocator.init(T.allocator, .{ .fail_index = fail_at });
        finished = if (work(failing.allocator(), mem.storage())) true else |e| switch (e) {
            // Out of memory inside the store may surface as an I/O or poison error.
            error.OutOfMemory, error.Limit, error.Io, error.NoSpace, error.Misuse => false,
            else => return e,
        };
        const db = try zdb.Db.open(T.allocator, mem.storage(), .{});
        defer db.close();
        const c = try sql.Connection.init(T.allocator, db, .{});
        defer c.close();
        const st = (try c.prepare("PRAGMA integrity_check", null)).?;
        defer st.deinit();
        _ = try st.step();
        try T.expectEqualStrings("ok", st.values()[0].text);
    }
}

fn work(a: std.mem.Allocator, s: zdb.Storage) !void {
    const db = try zdb.Db.open(a, s, .{ .cache_pages = 16 });
    defer db.close();
    const c = try sql.Connection.init(a, db, .{});
    defer c.close();
    try c.exec("INSERT INTO p VALUES(3,'three'); BEGIN; SAVEPOINT s; UPDATE p SET b = b || '!'; DELETE FROM p WHERE a = 1; ROLLBACK TO s; INSERT OR REPLACE INTO p VALUES(2,'deux'); COMMIT");
    try c.exec("SELECT p.b, count(*), group_concat(x) FROM p LEFT JOIN c ON c.p = p.a WHERE a IN (SELECT a FROM p) GROUP BY 1 ORDER BY 2 DESC; CREATE INDEX i ON c(x); EXPLAIN SELECT * FROM c ORDER BY x");
}
