const std = @import("std");
const sql = @import("root.zig");
const zdb = @import("zig_db");
const T = std.testing;

/// A database in memory for one test.
pub const Bench = struct {
    mem: *zdb.MemStorage,
    db: *zdb.Db,
    c: *sql.Connection,

    pub fn init() !Bench {
        const mem = try T.allocator.create(zdb.MemStorage);
        mem.* = .init(T.allocator);
        const db = try zdb.Db.open(T.allocator, mem.storage(), .{});
        return .{ .mem = mem, .db = db, .c = try sql.Connection.init(T.allocator, db, .{}) };
    }

    pub fn deinit(b: *Bench) void {
        b.c.close();
        b.db.close();
        b.mem.deinit();
        T.allocator.destroy(b.mem);
    }

    /// Run `text`; rows of the last statement come back as "a|b\n", errors as their message.
    pub fn run(b: *Bench, a: std.mem.Allocator, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var rest = text;
        while (rest.len > 0) {
            out.clearRetainingCapacity();
            var end: usize = 0;
            const st = (b.c.prepare(rest, &end) catch return a.dupe(u8, b.c.errorMessage())) orelse break;
            defer st.deinit();
            while (st.step() catch return a.dupe(u8, b.c.errorMessage())) for (st.values(), 0..) |v, i| {
                if (i > 0) try out.append(a, '|');
                try out.appendSlice(a, (try v.asText(a)) orelse "");
                if (i + 1 == st.values().len) try out.append(a, '\n');
            };
            rest = rest[end..];
        }
        return out.items;
    }

    pub fn expect(b: *Bench, text: []const u8, want: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const got = try b.run(arena.allocator(), text);
        T.expectEqualStrings(want, std.mem.trimEnd(u8, got, "\n")) catch |e| {
            std.debug.print("SQL: {s}\n", .{text});
            return e;
        };
    }
};

test "a table, rows, a query" {
    var b = try Bench.init();
    defer b.deinit();
    try b.expect("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT UNIQUE, c); INSERT INTO t(b, c) VALUES('x', 1.5), ('y', NULL), ('z', x'41')", "");
    try b.expect("SELECT * FROM t ORDER BY a DESC", "3|z|A\n2|y|\n1|x|1.5");
    try b.expect("SELECT count(*), sum(a), max(b), group_concat(b, '-') FROM t WHERE a < 3", "2|3|y|x-y");
    try b.expect("INSERT INTO t(b) VALUES('x')", "UNIQUE constraint failed: t.b");
    try b.expect("SELECT u.b, v.b FROM t u JOIN t v ON u.a = v.a + 1 WHERE v.b = 'x'", "y|x");
    try b.expect("UPDATE t SET b = b || '!' WHERE a IN (1, 2); SELECT b FROM t", "x!\ny!\nz");
    try b.expect("DELETE FROM t WHERE b = 'x!'; SELECT a FROM t", "2\n3");
    try b.expect("PRAGMA integrity_check", "ok");
}
