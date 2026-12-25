//! Two fuzzers from the audit of 2026-12-25: real statements cut up and put together again,
//! and databases with every feature in them whose records were altered below the SQL layer.
//! Nothing may crash, leak, or report damage that no one did.

const std = @import("std");
const sql = @import("root.zig");
const zdb = @import("zig_db");
const Bench = @import("sql_test.zig").Bench;
const options = @import("test_options");
const T = std.testing;

const sources = [_][]const u8{
    @embedFile("testdata/scripts/constraints.sql"),
    @embedFile("testdata/scripts/foreign_keys.sql"),
    @embedFile("testdata/scripts/queries.sql"),
    @embedFile("testdata/scripts/transactions.sql"),
    @embedFile("testdata/scripts/values.sql"),
};

const odd = [_][]const u8{ "NULL", "-9223372036854775808", "9223372036854775807", "1e999", "''", "x''", "zeroblob(3)", "0", "-1", "(SELECT 1)", "*", "(", ")", ",", "'\xff\x00\xc3'", "?", "?9", ":a", "rowid", "t.*", "\x00", "''''", "0x", "1.", ".5e", "--", "/*", "\"", "[", "`", "COLLATE NOCASE", "NOT", "LIMIT -1", "OFFSET 9e9" };

/// Cut at token borders, so that most of what comes out gets past the tokenizer.
fn pieces(a: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const from = i;
        const c = text[i];
        i += 1;
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or text[i] == '.')) i += 1;
        } else if (c == '\'') {
            while (i < text.len and text[i] != '\'') i += 1;
            i = @min(i + 1, text.len);
        } else if (std.ascii.isWhitespace(c)) continue;
        try out.append(a, text[from..i]);
    }
    return out.items;
}

test "audit fuzz: statements cut up and put together" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([][]const u8) = .empty;
    for (sources) |s| {
        var it = std.mem.splitScalar(u8, s, '\n');
        while (it.next()) |l| if (l.len > 0) try lines.append(a, try pieces(a, l));
    }
    for (options.seed..options.seed + @as(u64, if (options.soak) 300 else 3)) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var b = try Bench.init();
        defer b.deinit();
        b.c.limits.memory = 32 << 20;
        b.c.limits.value_length = 1 << 20;
        // A statement may join everything with everything: the caller's own stop.
        var stop: Stop = .{ .c = b.c };
        const th = try std.Thread.spawn(.{}, Stop.run, .{&stop});
        defer {
            stop.end.store(true, .monotonic);
            th.join();
        }
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(T.allocator);
        for (0..1500) |n| {
            s.clearRetainingCapacity();
            const x = lines.items[r.uintLessThan(usize, lines.items.len)];
            const y = lines.items[r.uintLessThan(usize, lines.items.len)];
            const whole = n % 4 == 0;
            const cut = if (whole) x.len else r.uintAtMost(usize, x.len);
            for (x[0..cut]) |w| try add(&s, r, w, whole);
            if (!whole) for (y[r.uintAtMost(usize, y.len)..]) |w| try add(&s, r, w, false);
            b.c.exec(s.items) catch |e| if (e == error.Corrupt or e == error.Io) {
                std.debug.print("{t} {s}: {s}\n", .{ e, b.c.errorMessage(), s.items });
                return e;
            };
            stop.ticks.store(0, .monotonic);
            b.c.interrupt.store(false, .monotonic);
        }
        if (b.c.inTransaction()) try b.c.exec("ROLLBACK");
        stop.end.store(true, .monotonic);
        b.c.interrupt.store(false, .monotonic);
        try b.expect("PRAGMA integrity_check", "ok");
    }
}

const Stop = struct {
    c: *sql.Connection,
    ticks: std.atomic.Value(u32) = .init(0),
    end: std.atomic.Value(bool) = .init(false),

    fn run(s: *Stop) void {
        while (!s.end.load(.monotonic)) {
            if (s.ticks.fetchAdd(1, .monotonic) > 100) s.c.interrupt.store(true, .monotonic);
            T.io.sleep(.fromMilliseconds(1), .awake) catch return;
        }
    }
};

fn add(s: *std.ArrayList(u8), r: std.Random, w: []const u8, whole: bool) !void {
    const k = if (whole) 99 else r.uintLessThan(u32, 40);
    if (k == 0) return;
    try s.appendSlice(T.allocator, if (k == 1) odd[r.uintLessThan(usize, odd.len)] else w);
    if (k == 2) try s.appendSlice(T.allocator, w);
    try s.append(T.allocator, ' ');
}

const setup =
    \\CREATE TABLE p(id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT UNIQUE COLLATE NOCASE, v REAL DEFAULT 2.5, CHECK (v <> 7));
    \\CREATE TABLE c(x PRIMARY KEY, p INT REFERENCES p ON DELETE CASCADE ON UPDATE CASCADE, k REFERENCES p(k) ON DELETE SET NULL) WITHOUT ROWID;
    \\CREATE TABLE s(n INT UNIQUE, up REFERENCES s(n) ON DELETE CASCADE);
    \\CREATE INDEX cp ON c(p, x DESC); CREATE INDEX pv ON p(v); CREATE VIEW w(a, b) AS SELECT p.id, count(*) FROM p LEFT JOIN c ON c.p = p.id GROUP BY 1;
    \\INSERT INTO p(k, v) VALUES('one', 1), ('two', NULL), ('three', 3), (hex(zeroblob(300)), 4), (hex(zeroblob(300)) || 'x', 5);
    \\INSERT INTO c VALUES('a', 1, 'one'), ('b', 1, 'TWO'), (x'00ff', 4, NULL), (5, 5, NULL); INSERT INTO s VALUES(1, NULL), (2, 1), (3, 2), (4, 3);
;

const uses = [_][]const u8{
    "SELECT * FROM p ORDER BY k",                         "SELECT * FROM p WHERE k = 'TWO' OR v BETWEEN 1 AND 4 ORDER BY v",   "SELECT * FROM c JOIN p ON c.p = p.id WHERE p.v > 0", "SELECT * FROM w",
    "SELECT count(*), max(id), min(v) FROM p",            "INSERT INTO p(k) VALUES('new') ON CONFLICT(k) DO UPDATE SET v = 1", "INSERT OR REPLACE INTO p VALUES(1, 'THREE', 9)",     "UPDATE p SET id = id + 100 WHERE id < 3",
    "UPDATE c SET x = x || 'y'",                          "DELETE FROM s WHERE n = 1",                                         "DELETE FROM p WHERE id > 100",                       "PRAGMA integrity_check",
    "SELECT * FROM sqlite_schema",                        "CREATE TABLE z(a UNIQUE, b)",                                       "INSERT INTO z SELECT k, v FROM p",                   "REINDEX",
    "BEGIN; DELETE FROM p; DELETE FROM c; ROLLBACK",      "CREATE INDEX zz ON c(k)",                                           "DROP TABLE c",                                       "DROP TABLE p",
    "SELECT * FROM p WHERE k LIKE '0%' ORDER BY id DESC", "VACUUM",
};

test "audit fuzz: altered records under every feature" {
    var prng = std.Random.DefaultPrng.init(options.seed +% 77);
    const r = prng.random();
    for (0..if (options.soak) 40000 else 400) |_| {
        var b = try Bench.init();
        defer b.deinit();
        try b.c.exec(setup);
        {
            var arena = std.heap.ArenaAllocator.init(T.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const Pair = struct { k: []u8, v: []u8 };
            var all: std.ArrayList(Pair) = .empty;
            var w = try b.db.beginWrite();
            defer w.abort();
            {
                var c = w.cursor();
                defer c.deinit();
                var e = try c.first();
                while (e) |kv| : (e = try c.next()) try all.append(a, .{ .k = try a.dupe(u8, kv.key), .v = try a.dupe(u8, kv.value) });
            }
            for (0..1 + r.uintLessThan(usize, 3)) |_| {
                const x = all.items[r.uintLessThan(usize, all.items.len)];
                const y = all.items[r.uintLessThan(usize, all.items.len)];
                switch (r.uintLessThan(u32, 9)) {
                    0 => _ = try w.delete(x.k),
                    1 => try w.put(x.k, y.v),
                    2 => try w.put(x.k[0 .. 1 + r.uintLessThan(usize, x.k.len)], x.v),
                    3 => try w.put(try std.mem.concat(a, u8, &.{ x.k[0..@min(x.k.len, 5)], y.k[@min(y.k.len, 5)..] }), y.v),
                    4 => try w.put(x.k, x.v[0..r.uintAtMost(usize, x.v.len)]),
                    5 => try w.put(try std.mem.concat(a, u8, &.{ x.k[0..@min(x.k.len, 400)], &.{ r.int(u8), r.int(u8) } }), x.v),
                    6 => try w.put(x.k, try std.mem.concat(a, u8, &.{ x.v, y.v })),
                    else => if (x.v.len > 0) {
                        x.v[r.uintLessThan(usize, x.v.len)] = switch (r.uintLessThan(u32, 4)) {
                            0 => 0,
                            1 => 0xff,
                            2 => 0x80,
                            else => r.int(u8),
                        };
                        try w.put(x.k, x.v);
                    },
                }
            }
            try w.commit();
        }
        const c = sql.Connection.init(T.allocator, b.db, .{ .limits = .{ .memory = 64 << 20 } }) catch |e| switch (e) {
            error.Corrupt, error.NotADatabase => continue,
            else => return e,
        };
        defer c.close();
        for (0..14) |_| {
            const text = uses[r.uintLessThan(usize, uses.len)];
            c.exec(text) catch |e| switch (e) {
                error.Corrupt, error.NotADatabase, error.Sql, error.Constraint, error.Mismatch, error.NoSpace, error.Limit, error.TooBig => {},
                else => {
                    std.debug.print("{t} {s}: {s}\n", .{ e, c.errorMessage(), text });
                    return e;
                },
            };
            if (c.inTransaction()) try c.exec("ROLLBACK");
        }
    }
}
