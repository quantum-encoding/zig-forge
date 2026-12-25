//! Tests from the audit of 2026-12-25 (AUDIT.md). Expected answers are those of sqlite3
//! 3.55.0 to the same statements, unless the test is about a damaged file.

const std = @import("std");
const sql = @import("root.zig");
const store = @import("store.zig");
const codec = @import("codec.zig");
const Bench = @import("sql_test.zig").Bench;
const T = std.testing;

test "audit: OR FAIL keeps rows only if their foreign keys hold" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE r(id INTEGER PRIMARY KEY); CREATE TABLE s(id INTEGER PRIMARY KEY, r REFERENCES r); INSERT INTO r VALUES(1)");
    try b.expect("INSERT OR FAIL INTO s VALUES(1, 99),(1, 98)", "FOREIGN KEY constraint failed");
    try b.expect("SELECT count(*), changes() FROM s", "0|0");
    try b.expect("BEGIN; INSERT INTO r VALUES(5); INSERT OR FAIL INTO s VALUES(1, 99),(1, 98)", "FOREIGN KEY constraint failed");
    try b.expect("SELECT count(*), (SELECT count(*) FROM r) FROM s", "0|2");
    try b.expect("INSERT OR FAIL INTO s VALUES(1, 5),(1, 98)", "UNIQUE constraint failed: s.id");
    try b.expect("SELECT count(*), changes() FROM s", "1|1");
    try b.expect("COMMIT; SELECT * FROM s", "1|5");
    try b.expect("PRAGMA integrity_check", "ok");
}

test "audit: changes() after a statement that failed" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a UNIQUE); INSERT INTO t VALUES(1),(2),(3)");
    try b.expect("INSERT INTO t VALUES(9),(1)", "UNIQUE constraint failed: t.a");
    try b.expect("SELECT changes(), total_changes()", "0|3");
}

test "audit: the key an upsert names decides first" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE p(id INTEGER PRIMARY KEY, k UNIQUE, v, w UNIQUE ON CONFLICT REPLACE); INSERT INTO p VALUES(2,'a',1,10),(3,'K5',1,11)");
    try b.expect("INSERT INTO p(id, k, v) VALUES (2, 'K5', 0) ON CONFLICT(k) DO NOTHING; SELECT count(*), sum(v) FROM p", "2|2");
    try b.expect("INSERT INTO p(id, k, v) VALUES (2, 'zz', 0) ON CONFLICT(k) DO NOTHING", "UNIQUE constraint failed: p.id");
    try b.expect("INSERT INTO p(id, k, v) VALUES (2, 'K5', 7) ON CONFLICT(k) DO UPDATE SET v = excluded.v; SELECT id, v FROM p", "2|1\n3|7");
    try b.expect("INSERT INTO p(id, k, v) VALUES (2, 'K5', 8) ON CONFLICT(id) DO UPDATE SET v = excluded.v; SELECT id, v FROM p", "2|8\n3|7");
    try b.expect("INSERT INTO p VALUES (9, 'q', 5, 11) ON CONFLICT(w) DO UPDATE SET v = 0; SELECT id, v FROM p", "2|8\n3|0");
}

test "audit: children whose column has another type than the parent's" {
    // Each pair of types, with and without an index: what the parent accepted, it finds.
    const types = [_][]const u8{ "TEXT", "INT", "REAL", "", "TEXT COLLATE NOCASE" };
    const values = [_][]const u8{ "3", "'3'", "3.0", "'3.0'", "'a'", "'A'" };
    var b = try Bench.init();
    defer b.deinit();
    var buf: [300]u8 = undefined;
    for (types) |parent| for (types) |child| for ([_]bool{ false, true }) |indexed| {
        try b.c.exec(try std.fmt.bufPrint(&buf, "CREATE TABLE p(k {s} UNIQUE); CREATE TABLE c(k {s} REFERENCES p(k) ON DELETE CASCADE); CREATE TABLE n(k {s} REFERENCES p(k))", .{ parent, child, child }));
        if (indexed) try b.c.exec("CREATE INDEX ci ON c(k); CREATE INDEX ni ON n(k)");
        for (values) |v| {
            try b.c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO p VALUES({s})", .{v}));
            for (values) |x| {
                if (b.c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO n VALUES({s})", .{x}))) |_| {
                    try T.expectError(error.Constraint, b.c.exec("DELETE FROM p"));
                    try b.c.exec("DELETE FROM n");
                } else |e| try T.expectEqual(error.Constraint, e);
                b.c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO c VALUES({s})", .{x})) catch |e| try T.expectEqual(error.Constraint, e);
            }
            try b.c.exec("DELETE FROM p");
            try b.expect("SELECT count(*) FROM c", "0");
        }
        try b.c.exec("DROP TABLE c; DROP TABLE n; DROP TABLE p");
    };
}

test "audit: SET DEFAULT to the parent that goes; RESTRICT before CASCADE" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE p(id INTEGER PRIMARY KEY, k UNIQUE); CREATE TABLE c(p DEFAULT 1 REFERENCES p ON DELETE SET DEFAULT ON UPDATE SET DEFAULT); INSERT INTO p VALUES(1, 1),(2, 2); INSERT INTO c VALUES(1),(2)");
    try b.expect("DELETE FROM p WHERE id = 1", "FOREIGN KEY constraint failed");
    try b.expect("UPDATE p SET id = 5 WHERE id = 1", "FOREIGN KEY constraint failed");
    try b.expect("DELETE FROM p", "FOREIGN KEY constraint failed");
    try b.expect("DELETE FROM p WHERE id = 2; SELECT * FROM c", "1\n1");
    try b.c.exec("CREATE TABLE e(p REFERENCES p ON DELETE CASCADE, k REFERENCES p(k) ON DELETE RESTRICT); CREATE TABLE f(k REFERENCES p(k) ON DELETE RESTRICT, p REFERENCES p ON DELETE CASCADE); INSERT INTO p VALUES(7, 7),(8, 8); INSERT INTO e VALUES(7, 7); INSERT INTO f VALUES(8, 8)");
    try b.expect("DELETE FROM p WHERE id = 7", "FOREIGN KEY constraint failed");
    try b.expect("DELETE FROM p WHERE id = 8; SELECT count(*) FROM f", "0");
}

test "audit: integrity_check reports a lost long-key mark" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a); CREATE INDEX i ON t(a); INSERT INTO t VALUES(hex(zeroblob(2000)))");
    try b.expect("PRAGMA integrity_check", "ok");
    var gone: usize = 0;
    var w = try b.db.beginWrite();
    for (0..9) |id| {
        if (try w.delete(&store.objectSetting('k', @intCast(id)))) gone += 1;
    }
    try w.commit();
    try T.expectEqual(1, gone);
    const c = try @import("root.zig").Connection.init(T.allocator, b.db, .{});
    defer c.close();
    const st = (try c.prepare("PRAGMA integrity_check", null)).?;
    defer st.deinit();
    try T.expect(try st.step());
    try T.expectEqualStrings("index i lacks the mark for long keys", st.values()[0].text);
}

test "audit: a row that IGNORE refuses has not replaced another" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(id INTEGER PRIMARY KEY ON CONFLICT REPLACE, k UNIQUE ON CONFLICT IGNORE, v); INSERT INTO t VALUES(1, 'a', 1),(2, 'b', 2)");
    try b.expect("INSERT INTO t VALUES(1, 'b', 9); SELECT changes(), count(*), sum(v) FROM t", "0|2|3");
    try b.c.exec("CREATE TABLE u(k UNIQUE ON CONFLICT REPLACE, n UNIQUE ON CONFLICT IGNORE); INSERT INTO u VALUES(1, 1),(2, 2)");
    try b.expect("INSERT INTO u VALUES(1, 2); SELECT * FROM u ORDER BY k", "1|1\n2|2");
}

test "audit: cascades and the undo log stop at their limits" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE r(id INTEGER PRIMARY KEY, up REFERENCES r ON DELETE CASCADE); INSERT INTO r VALUES(0, NULL)");
    var buf: [100]u8 = undefined;
    for (1..80) |i| try b.c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO r VALUES({d}, {d})", .{ i, i - 1 }));
    try T.expectError(error.Limit, b.c.exec("DELETE FROM r WHERE id = 0"));
    try b.expect("SELECT count(*) FROM r", "80");
    try b.c.exec("DELETE FROM r WHERE id = 40");
    try b.expect("SELECT count(*) FROM r", "40");

    b.c.limits.memory = 8 << 20;
    try b.c.exec("CREATE TABLE t(a); INSERT INTO t VALUES(zeroblob(900000)); BEGIN; SAVEPOINT s");
    const got = for (0..20) |i| {
        b.c.exec(try std.fmt.bufPrint(&buf, "UPDATE t SET a = zeroblob({d})", .{900001 + i})) catch |e| break e;
    } else error.NoLimit;
    try T.expectEqual(error.Limit, got);
    try b.expect("ROLLBACK; SELECT length(a) FROM t; PRAGMA integrity_check", "ok");
}

test "audit: an UPDATE makes an index's first long key" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, a); CREATE INDEX i ON t(a); INSERT INTO t VALUES(1, 'x'),(2, 'y')");
    try b.expect("UPDATE t SET a = hex(zeroblob(2000)) || CASE id WHEN 1 THEN 'b' ELSE 'a' END; SELECT id FROM t ORDER BY a", "2\n1");
    try b.expect("PRAGMA integrity_check", "ok");
}

test "audit: a negative OFFSET skips nothing" {
    var b = try Bench.init();
    defer b.deinit();
    try b.expect("SELECT * FROM (VALUES(1),(2)) LIMIT 5 OFFSET -1", "1\n2");
    try b.expect("SELECT * FROM (VALUES(1),(2)) LIMIT -5 OFFSET 1", "2");
}

test "audit: a record's column count is one 64-bit number and not too low" {
    var row: [2]@import("value.zig").Value = undefined;
    try codec.decodeRecord(&.{ 2, 6, 7 }, &row);
    try T.expectError(error.Corrupt, codec.decodeRecord(&.{ 1, 6, 7 }, &row));
    // 2 in nine more bytes than it needs; then one bit, and one byte, too many.
    const long = [_]u8{ 0x82, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 };
    try codec.decodeRecord(&(long ++ [_]u8{ 0, 6, 7 }), &row);
    try codec.decodeRecord(&(long ++ [_]u8{ 1, 6, 7 }), &row);
    try T.expectError(error.Corrupt, codec.decodeRecord(&(long ++ [_]u8{ 2, 6, 7 }), &row));
    try T.expectError(error.Corrupt, codec.decodeRecord(&(long ++ [_]u8{ 0x80, 0, 6, 7 }), &row));
}

test "audit: a stored NaN is damage" {
    var row: [1]@import("value.zig").Value = undefined;
    try codec.decodeRecord(&.{ 1, 5, 0, 0, 0, 0, 0, 0, 0xf0, 0x7f }, &row);
    try T.expectError(error.Corrupt, codec.decodeRecord(&.{ 1, 5, 0, 0, 0, 0, 0, 0, 0xf8, 0x7f }, &row));
}

test "audit: a catalog that contradicts itself is damage" {
    const Row = [5]@import("value.zig").Value;
    const table: Row = .{ .{ .text = "table" }, .{ .text = "x" }, .{ .text = "x" }, .{ .text = "CREATE TABLE x(a)" }, .null };
    const cases = [_]struct { id: u32, row: ?Row }{
        .{ .id = 90, .row = table }, // this one is well
        .{ .id = 90, .row = .{ .{ .int = 5 }, table[1], table[2], table[3], .null } },
        .{ .id = 90, .row = .{ table[0], .null, table[2], table[3], .null } },
        .{ .id = 90, .row = .{ table[0], table[1], .{ .blob = "x" }, table[3], .null } },
        .{ .id = 90, .row = .{ table[0], .{ .text = "t" }, .{ .text = "t" }, table[3], .null } },
        .{ .id = 90, .row = .{ table[0], table[1], table[2], .null, .null } },
        .{ .id = 90, .row = .{ table[0], table[1], table[2], .{ .text = "DELETE FROM t" }, .null } },
        .{ .id = 90, .row = .{ .{ .text = "index" }, table[1], .{ .text = "t" }, table[3], .null } },
        .{ .id = 90, .row = .{ .{ .text = "index" }, table[1], .{ .text = "t" }, .null, .{ .int = 1 } } },
        .{ .id = 90, .row = .{ .{ .text = "index" }, table[1], .{ .text = "none" }, .{ .text = "CREATE INDEX x ON t(a)" }, .null } },
        .{ .id = 0, .row = null }, // the entry of the constraint's index is gone
    };
    for (cases, 0..) |case, i| {
        var b = try Bench.init();
        defer b.deinit();
        try b.c.exec("CREATE TABLE t(a UNIQUE)");
        var w = try b.db.beginWrite();
        errdefer w.abort();
        if (case.row) |row| {
            var rec: std.ArrayList(u8) = .empty;
            defer rec.deinit(T.allocator);
            try codec.encodeRecord(&rec, T.allocator, &row);
            try w.put(&store.catalogKey(case.id), rec.items);
        } else {
            var last: [5]u8 = undefined;
            {
                var c = w.cursor();
                defer c.deinit();
                var e = try c.seek("C");
                while (e) |kv| : (e = try c.next()) if (kv.key[0] == 'C') {
                    last = kv.key[0..5].*;
                } else break;
            }
            try T.expect(try w.delete(&last));
        }
        try w.commit();
        const c = try sql.Connection.init(T.allocator, b.db, .{});
        defer c.close();
        const got = c.exec("SELECT * FROM t");
        if (i == 0) try got else try T.expectError(error.Corrupt, got);
    }
}

test "audit: a finished statement does nothing until it is reset" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a UNIQUE)");
    const st = (try b.c.prepare("INSERT INTO t VALUES(?1)", null)).?;
    defer st.deinit();
    for (0..3) |_| try T.expect(!try st.step());
    try b.expect("SELECT count(*) FROM t", "1");
    st.reset();
    try T.expect(!try st.step());
    try b.expect("SELECT count(*) FROM t", "2");
    st.reset();
    try st.bindValue(1, .{ .int = 1 });
    try T.expect(!try st.step());
    st.reset();
    try T.expectError(error.Constraint, st.step());
    try b.c.exec("DELETE FROM t");
    try T.expect(!try st.step());
    try b.expect("SELECT count(*) FROM t", "0");
}

test "audit: what integrity_check finds" {
    const What = enum { nothing, entry_gone, entry_extra, twice, null_value, unreadable };
    for (std.enums.values(What)) |what| {
        var b = try Bench.init();
        defer b.deinit();
        try b.c.exec("CREATE TABLE t(a UNIQUE NOT NULL); INSERT INTO t VALUES(5),(6)");
        var rows: [2][13]u8 = undefined;
        var entries: [2][64]u8 = undefined;
        var len: usize = 0;
        var w = try b.db.beginWrite();
        errdefer w.abort();
        {
            var c = w.cursor();
            defer c.deinit();
            var r: usize = 0;
            var n: usize = 0;
            var e = try c.first();
            while (e) |kv| : (e = try c.next()) switch (kv.key[0]) {
                'T' => {
                    rows[r] = kv.key[0..13].*;
                    r += 1;
                },
                'I' => {
                    len = kv.key.len;
                    @memcpy(entries[n][0..len], kv.key);
                    n += 1;
                },
                else => {},
            };
            try T.expectEqual(2, r);
            try T.expectEqual(2, n);
        }
        const want = switch (what) {
            .nothing => "ok",
            .entry_gone => blk: {
                try T.expect(try w.delete(entries[0][0..len]));
                break :blk "row 1 missing from index sqlite_autoindex_t_1\nwrong # of entries in index sqlite_autoindex_t_1";
            },
            .entry_extra => blk: {
                entries[0][len - 9] +%= 7;
                try w.put(entries[0][0..len], "");
                break :blk "wrong # of entries in index sqlite_autoindex_t_1";
            },
            .twice => blk: {
                // Row 2 gets the value of row 1, in the table and in the index.
                try w.put(&rows[1], &.{ 1, 1, 5 });
                try T.expect(try w.delete(entries[1][0..len]));
                @memcpy(entries[0][len - 8 .. len], rows[1][5..13]);
                try w.put(entries[0][0..len], "");
                break :blk "non-unique entry in index sqlite_autoindex_t_1\nnon-unique entry in index sqlite_autoindex_t_1";
            },
            .null_value => blk: {
                try w.put(&rows[1], &.{ 1, 0 });
                break :blk "NULL value in t.a\nrow 2 missing from index sqlite_autoindex_t_1";
            },
            .unreadable => blk: {
                try w.put(&rows[1], &.{ 1, 15 });
                break :blk "row 2 of table t cannot be read";
            },
        };
        try w.commit();
        try b.expect("PRAGMA integrity_check", want);
    }
}

test "audit: an index entry too short to name a row" {
    for (1..8) |n| {
        var b = try Bench.init();
        defer b.deinit();
        try b.c.exec("CREATE TABLE t(a); CREATE INDEX i ON t(a)");
        var w = try b.db.beginWrite();
        errdefer w.abort();
        var id: u32 = 0;
        {
            var c = w.cursor();
            defer c.deinit();
            var e = try c.seek("C");
            while (e) |kv| : (e = try c.next()) if (kv.key[0] == 'C') {
                id = @max(id, std.mem.readInt(u32, kv.key[1..5], .big));
            };
        }
        const key = store.indexPrefix(id) ++ @as([8]u8, @splat(0xf0));
        try w.put(key[0 .. 5 + n], "");
        try w.commit();
        try T.expectError(error.Corrupt, b.c.exec("SELECT * FROM t WHERE a > -1"));
    }
}

test "audit: an index lookup that is empty for one outer row" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a, b); CREATE INDEX i ON t(a); INSERT INTO t VALUES(1, 1),(2, 2),(3, 3),(NULL, 4)");
    try b.c.exec("CREATE TABLE o(x, lo); INSERT INTO o VALUES(1, 0),(NULL, NULL),(2, 1),(9, 5); CREATE TABLE l(g, y); INSERT INTO l VALUES(1, 1),(1, 3),(2, 2)");
    try b.expect("SELECT o.x, (SELECT group_concat(b) FROM t WHERE t.a IN (SELECT y FROM l WHERE l.g = o.x)) FROM o", "1|1,3\n|\n2|2\n9|");
    try b.expect("SELECT o.x, (SELECT count(*) FROM t WHERE t.a > o.lo), (SELECT count(*) FROM t WHERE t.a < o.lo), (SELECT count(*) FROM t WHERE t.a = o.x) FROM o", "1|3|0|1\n|0|0|0\n2|2|0|1\n9|0|3|0");
}

test "audit: AUTOINCREMENT passes over the rowids of skipped rows" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE a(id INTEGER PRIMARY KEY AUTOINCREMENT, k UNIQUE); INSERT INTO a(k) VALUES('x')");
    try b.expect("INSERT OR IGNORE INTO a(k) VALUES('x'),('x'),('y'); SELECT max(id) FROM a", "4");
    try b.expect("INSERT OR IGNORE INTO a VALUES(50,'x'); INSERT INTO a(k) VALUES('w'); SELECT max(id) FROM a", "51");
    try b.expect("INSERT INTO a(k) VALUES('v'),('x')", "UNIQUE constraint failed: a.k");
    try b.expect("INSERT INTO a(k) VALUES('u'); SELECT max(id) FROM a", "52");
    // Only an INSERT that succeeds raises the counter.
    try b.expect("UPDATE a SET id = 90 WHERE k = 'u'; DELETE FROM a WHERE id = 90; INSERT INTO a(k) VALUES('t'); SELECT max(id) FROM a", "53");
    try b.expect("INSERT OR FAIL INTO a(k) VALUES('r'),('x')", "UNIQUE constraint failed: a.k");
    try b.expect("DELETE FROM a WHERE k = 'r'; INSERT INTO a(k) VALUES('s'); SELECT max(id) FROM a", "54");
}

test "audit: substr() of text ends at a NUL, of a blob it does not" {
    var b = try Bench.init();
    defer b.deinit();
    // The answers of sqlite3 3.55.0.
    try b.expect("SELECT hex(substr(char(0,65),-1)), hex(substr('ab'||char(0)||'cd',-9)), hex(substr('ab'||char(0)||'cd',2,3)), hex(substr('ab'||char(0)||'cd',-1,1))", "|6162|62|62");
    try b.expect("SELECT hex(substr(x'610062',-2)), hex(substr(x'610062',1,2))", "0062|6100");
    try b.expect("SELECT hex(trim(char(0,65,0),char(0))), hex(trim('aBa','a'||char(0)||'B')), hex(replace(char(0,65),char(0),'-')), hex(replace('a'||char(0)||'b','a'||char(0),'-'))", "004100|42|0041|2D62");
}

test "audit: WITH in CREATE TABLE AS and CREATE VIEW; unhex reads up to a NUL" {
    var b = try Bench.init();
    defer b.deinit();
    try b.expect("CREATE TABLE c AS WITH m(x) AS (SELECT 5) SELECT x, x+1 AS y FROM m; SELECT * FROM c", "5|6");
    try b.expect("CREATE VIEW v AS WITH m(x) AS (SELECT y FROM c) SELECT * FROM m; SELECT * FROM v", "6");
    try b.expect("SELECT quote(unhex('41' || char(0) || 'zz')), quote(unhex(char(0), '8'))", "X'41'|X''");
    try b.expect("SELECT coalesce(sign('inf'), 'null'), sign('-1e5'), sign(' 7 '), coalesce(sign('7x'), 'null')", "null|-1|1|null");
}

test "audit: binding again and again, and new plans, hold no memory" {
    var counting = T.FailingAllocator.init(T.allocator, .{});
    var b = try Bench.init();
    defer b.deinit();
    const c = try sql.Connection.init(counting.allocator(), b.db, .{});
    defer c.close();
    try c.exec("CREATE TABLE t(a, b)");
    const st = (try c.prepare("SELECT a FROM t WHERE a = ?1 AND b = ?2", null)).?;
    defer st.deinit();
    const text: [1000]u8 = @splat('x');
    var held: usize = 0;
    for (0..400) |i| {
        try st.bindValue(1, .{ .text = &text });
        try st.bindValue(2, .{ .blob = &text });
        try T.expect(!try st.step());
        st.reset();
        if (i % 4 == 0) try c.exec(if (i % 8 == 0) "CREATE INDEX i ON t(a)" else "DROP INDEX i");
        const now = counting.allocated_bytes - counting.freed_bytes;
        if (i == 40) held = now;
        if (i > 40) try T.expect(now <= held + (64 << 10));
    }
}

test "audit: a rowid cut short under a foreign key" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE p(id INTEGER PRIMARY KEY); CREATE TABLE c(x REFERENCES p); INSERT INTO p VALUES(1); INSERT INTO c VALUES(1)");
    var keys: [2]u32 = undefined;
    {
        var r = try b.db.beginRead();
        defer r.end();
        var cur = r.cursor();
        defer cur.deinit();
        var n: usize = 0;
        var e = try cur.first();
        while (e) |kv| : (e = try cur.next()) if (kv.key[0] == 'T') {
            keys[n] = std.mem.readInt(u32, kv.key[1..5], .big);
            n += 1;
        };
        try T.expectEqual(2, n);
    }
    for ([_]usize{ 5, 6, 7, 12, 14 }) |len| {
        var w = try b.db.beginWrite();
        const key = store.tablePrefix(@max(keys[0], keys[1])) ++ @as([9]u8, @splat(1));
        try w.put(key[0..len], "x");
        try w.commit();
        try T.expectError(error.Corrupt, b.c.exec("DELETE FROM p"));
        w = try b.db.beginWrite();
        _ = try w.delete(key[0..len]);
        try w.commit();
    }
    try b.expect("DELETE FROM p", "FOREIGN KEY constraint failed");
}

test "audit: a damaged object counter does not mix two tables" {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a, b); CREATE INDEX i ON t(b); INSERT INTO t VALUES(1, 2)");
    for (1..3) |n| {
        var w = try b.db.beginWrite();
        var v: [8]u8 = undefined;
        std.mem.writeInt(u64, &v, n, .big);
        try T.expectEqual(8, (try w.get(store.key_next_id)).?.len);
        try w.put(store.key_next_id, &v);
        try w.commit();
        try T.expectError(error.Corrupt, b.c.exec("CREATE TABLE u(x)"));
    }
    try b.expect("SELECT * FROM t; PRAGMA integrity_check", "ok");
}
