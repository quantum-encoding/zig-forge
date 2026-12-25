//! The Zig API and the planner: parameters, statements that outlive schema changes,
//! several connections, and which plan EXPLAIN shows.

const std = @import("std");
const sql = @import("root.zig");
const Bench = @import("sql_test.zig").Bench;
const T = std.testing;

test "api: parameters, reset, column names" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b)");
    const ins = (try b.c.prepare("INSERT INTO t VALUES(?1, :val)", null)).?;
    defer ins.deinit();
    try T.expectEqual(2, ins.paramCount());
    try T.expectEqual(2, ins.paramIndex(":val").?);
    for (0..10) |i| {
        try ins.bindValue(1, .{ .int = @intCast(i) });
        try ins.bindValue(2, if (i == 5) .{ .real = std.math.nan(f64) } else .{ .text = "it's; -- not SQL" });
        try T.expect(!try ins.step());
        ins.reset();
    }
    try T.expectEqual(9, b.c.lastInsertRowid());
    try T.expectError(error.Misuse, ins.bindValue(3, .null));
    const st = (try b.c.prepare("SELECT a AS x, b, a+1 FROM t WHERE a >= ? AND b IS NOT NULL", null)).?;
    defer st.deinit();
    try T.expectEqualStrings("x", st.columnName(0));
    try T.expectEqualStrings("a+1", st.columnName(2));
    try st.bindValue(1, .{ .text = "5" }); // converted by the column's affinity
    var n: usize = 0;
    while (try st.step()) n += 1;
    try T.expectEqual(4, n);
    try b.expect("DELETE FROM t WHERE a > 3; SELECT changes(), total_changes()", "6|16");
}

test "api: column names are known before the first step" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a)");
    for ([_]struct { []const u8, usize }{
        .{ "PRAGMA integrity_check", 1 }, .{ "PRAGMA table_info(t)", 6 }, .{ "PRAGMA foreign_keys", 1 }, .{ "PRAGMA foreign_keys = ON", 0 }, .{ "EXPLAIN SELECT * FROM t", 3 }, .{ "BEGIN", 0 },
    }) |x| {
        const st = (try b.c.prepare(x[0], null)).?;
        defer st.deinit();
        try T.expectEqual(x[1], st.columnCount());
        while (try st.step()) try T.expectEqual(x[1], st.values().len);
    }
}

test "api: a prepared statement survives schema changes" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a, b); INSERT INTO t VALUES(1, 2)");
    const st = (try b.c.prepare("SELECT * FROM t WHERE a = 1", null)).?;
    defer st.deinit();
    try T.expect(try st.step());
    try T.expectEqual(2, st.values().len);
    st.reset();
    try b.c.exec("CREATE INDEX i ON t(a); DROP INDEX i; DROP TABLE t; CREATE TABLE t(x, a, y); INSERT INTO t VALUES(7, 1, 9)");
    try T.expect(try st.step());
    try T.expectEqual(3, st.values().len);
    try T.expectEqual(9, st.values()[2].int);
    st.reset();
    try b.c.exec("DROP TABLE t");
    try T.expectError(error.Sql, st.step());
    try T.expectEqualStrings("no such table: t", b.c.errorMessage());
}

test "api: two connections: snapshots, busy writers, schema news" {
    var b = try Bench.init();
    defer b.deinit();
    const d = try sql.Connection.init(T.allocator, b.db, .{});
    defer d.close();
    try b.c.exec("CREATE TABLE t(a); INSERT INTO t VALUES(1),(2),(3)");
    const st = (try d.prepare("SELECT a FROM t", null)).?;
    defer st.deinit();
    try T.expect(try st.step());
    // The open SELECT keeps its snapshot; others do not see uncommitted rows.
    try b.c.exec("BEGIN; DELETE FROM t");
    try T.expectError(error.Busy, d.exec("INSERT INTO t VALUES(9)"));
    try T.expect(try st.step());
    try b.c.exec("COMMIT");
    try T.expect(try st.step());
    try T.expectEqual(3, st.values()[0].int);
    try T.expect(!try st.step());
    st.reset();
    try T.expect(!try st.step());
    // Reading first and writing after someone else committed must not lose their change.
    try d.exec("BEGIN; SELECT * FROM t");
    try b.c.exec("INSERT INTO t VALUES(5)");
    try T.expectError(error.Busy, d.exec("INSERT INTO t VALUES(6)"));
    try d.exec("ROLLBACK; INSERT INTO t VALUES(6)");
    try b.expect("SELECT * FROM t", "5\n6");
    try d.exec("CREATE TABLE fresh(x); INSERT INTO fresh VALUES('seen')");
    try b.expect("SELECT * FROM fresh", "seen");
}

test "api: a SELECT in progress and changes on the same connection" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY); INSERT INTO t VALUES(1),(2),(3); BEGIN; INSERT INTO t VALUES(4)");
    const st = (try b.c.prepare("SELECT a FROM t", null)).?;
    defer st.deinit();
    try T.expect(try st.step());
    try b.c.exec("DELETE FROM t WHERE a = 2");
    try T.expectError(error.Busy, b.c.exec("COMMIT"));
    try T.expect(try st.step());
    try T.expectEqual(3, st.values()[0].int);
    st.reset();
    try b.c.exec("COMMIT");
}

test "api: a file that is not ours is refused" {
    const zdb = sql.zig_db;
    var mem: zdb.MemStorage = .init(T.allocator);
    defer mem.deinit();
    const db = try zdb.Db.open(T.allocator, mem.storage(), .{});
    defer db.close();
    var w = try db.beginWrite();
    try w.put("user/1", "ada");
    try w.commit();
    const c = try sql.Connection.init(T.allocator, db, .{});
    defer c.close();
    try T.expectError(error.NotADatabase, c.exec("CREATE TABLE t(a)"));
    try T.expectError(error.NotADatabase, c.exec("SELECT 1"));
}

test "api: keys too long for the store are cut and still right" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT UNIQUE, c); CREATE INDEX i ON t(c, b)");
    // Same first 600 characters, different ends.
    for ([_][]const u8{ "z", "a", "m" }) |end| {
        const st = (try b.c.prepare("INSERT INTO t(b, c) VALUES(replace(hex(zeroblob(300)), '0', 'k') || ?1, 1)", null)).?;
        defer st.deinit();
        try st.bindValue(1, .{ .text = end });
        _ = try st.step();
    }
    const long = "replace(hex(zeroblob(300)), '0', 'k')";
    try b.expect("INSERT INTO t(b) VALUES(" ++ long ++ " || 'a')", "UNIQUE constraint failed: t.b");
    try b.expect("SELECT a FROM t WHERE b = " ++ long ++ " || 'm'", "3");
    try b.expect("SELECT a FROM t WHERE b > " ++ long ++ " || 'a' AND b < " ++ long ++ " || 'zz' ORDER BY b", "3\n1");
    try b.expect("SELECT a FROM t WHERE c = 1 ORDER BY b LIMIT 3", "2\n3\n1");
    try b.expect("DELETE FROM t WHERE a = 2; SELECT count(*) FROM t WHERE b >= " ++ long, "2");
    try b.expect("PRAGMA integrity_check", "ok");
}

fn plan(b: *Bench, q: []const u8, want: []const []const u8) !void {
    const text = try std.mem.concat(T.allocator, u8, &.{ "EXPLAIN QUERY PLAN ", q });
    defer T.allocator.free(text);
    const st = (b.c.prepare(text, null) catch |e| {
        std.debug.print("{s}: {s}\n", .{ q, b.c.errorMessage() });
        return e;
    }).?;
    defer st.deinit();
    for (want) |w| {
        try T.expect(try st.step());
        try T.expectEqualStrings(w, st.values()[2].text);
    }
    if (try st.step()) {
        std.debug.print("{s}: also {s}\n", .{ q, st.values()[2].text });
        return error.LongerPlan;
    }
}

test "planner: the access path each condition gets" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, c INT, d); CREATE INDEX bc ON t(b, c); CREATE UNIQUE INDEX d1 ON t(d); CREATE TABLE u(x, y)");
    try b.c.exec("INSERT INTO t SELECT NULL, 'b', 1, NULL FROM (VALUES(1),(2),(3),(4),(5),(6)) p, (VALUES(1),(2),(3),(4),(5),(6)) q, (VALUES(1),(2),(3),(4),(5),(6)) r; INSERT INTO u SELECT a, a FROM t");
    try plan(&b, "SELECT * FROM t", &.{"SCAN t"});
    try plan(&b, "SELECT * FROM t WHERE a = 5", &.{"SEARCH t USING ROWID (rowid=?)"});
    try plan(&b, "SELECT * FROM t WHERE 5 < a AND a <= 9 ORDER BY a DESC", &.{"SEARCH t USING ROWID (rowid>? AND rowid<=?) BACKWARDS"});
    try plan(&b, "SELECT * FROM t WHERE b = 'x' AND c > 3", &.{"SEARCH t USING INDEX bc (b=? AND c>?)"});
    try plan(&b, "SELECT * FROM t WHERE b = 'x' ORDER BY c DESC, a DESC", &.{"SEARCH t USING INDEX bc (b=?) BACKWARDS"});
    try plan(&b, "SELECT * FROM t WHERE b IN ('x', 'y') ORDER BY c", &.{ "SEARCH t USING INDEX bc (b IN 2 VALUES)", "SORT FOR ORDER BY" });
    try plan(&b, "SELECT * FROM t WHERE d = 1 AND b = 'x'", &.{"SEARCH t USING INDEX d1 (d=?)"});
    try plan(&b, "SELECT * FROM t WHERE d IS NULL", &.{"SEARCH t USING INDEX d1 (d=?)"});
    try plan(&b, "SELECT * FROM t ORDER BY b LIMIT 3", &.{"SCAN t USING INDEX bc"});
    // Indexes that would answer another question: a number against a text column, a collation.
    try plan(&b, "SELECT * FROM t WHERE b = a", &.{"SCAN t"});
    try plan(&b, "SELECT * FROM t WHERE b = 'x' COLLATE NOCASE", &.{"SCAN t"});
    try plan(&b, "SELECT * FROM t WHERE c = 1", &.{"SCAN t"});
    // Joins: by rowid from the table without an index, and by hash when there is none at all.
    try plan(&b, "SELECT * FROM t JOIN u ON u.x = t.a WHERE u.y = 3", &.{ "SCAN u", "SEARCH t USING ROWID (rowid=?)" });
    try plan(&b, "SELECT * FROM u p JOIN u q ON p.x = q.y", &.{ "SCAN u AS p", "SEARCH u AS q USING HASH TABLE (1 KEY)" });
    try plan(&b, "SELECT * FROM u LEFT JOIN t ON t.a = u.x", &.{ "SCAN u", "SEARCH t USING ROWID (rowid=?) LEFT-JOIN" });
    try plan(&b, "SELECT (SELECT max(x) FROM u WHERE y = t.c) FROM t WHERE a = 1", &.{ "SEARCH t USING ROWID (rowid=?)", "CORRELATED SCALAR SUBQUERY", "SCAN u" });
}

test "api: opening a small foreign file leaves it alone" {
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(T.allocator, ".zig-cache/tmp/{s}/notes.txt", .{tmp.sub_path});
    defer T.allocator.free(path);
    for ([_]usize{ 1, 40, 4096, 8192 }) |n| {
        const text = try T.allocator.alloc(u8, n);
        defer T.allocator.free(text);
        @memset(text, 'x');
        try tmp.dir.writeFile(T.io, .{ .sub_path = "notes.txt", .data = text });
        try T.expectError(error.NotADatabase, sql.Connection.openPath(T.allocator, path, .{}, .{}));
        const after = try tmp.dir.readFileAlloc(T.io, "notes.txt", T.allocator, .unlimited);
        defer T.allocator.free(after);
        try T.expectEqualStrings(text, after);
    }
    // An empty file is a database about to be made.
    try tmp.dir.writeFile(T.io, .{ .sub_path = "notes.txt", .data = "" });
    const c = try sql.Connection.openPath(T.allocator, path, .{}, .{});
    defer c.close();
    try c.exec("CREATE TABLE t(a)");
}
