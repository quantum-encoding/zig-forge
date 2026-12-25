//! The deepest statements the limits allow, on a thread with the stack README.md asks for.

const std = @import("std");
const sql = @import("root.zig");
const Bench = @import("sql_test.zig").Bench;
const T = std.testing;

fn rep(s: *std.ArrayList(u8), piece: []const u8, n: usize) !void {
    for (0..n) |_| try s.appendSlice(T.allocator, piece);
}

/// It works or it is refused; what must not happen is a stack that runs out.
fn attempt(b: *Bench, name: []const u8, text: []const u8) !void {
    b.c.exec(text) catch |e| if (e != error.Limit) {
        std.debug.print("{s}: {t} {s}\n", .{ name, e, b.c.errorMessage() });
        return e;
    };
}

fn all() !void {
    var b = try Bench.init();
    defer b.deinit();
    try b.c.exec("CREATE TABLE t(a, b); INSERT INTO t VALUES(1, 2)");
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(T.allocator);
    inline for (.{ .{ "(", ")" }, .{ "- ", "" }, .{ "NOT ", "" }, .{ "abs(", ")" }, .{ "CASE WHEN 1 THEN ", " END" }, .{ "1 IN (", ")" }, .{ "a+(", ")" } }) |x| {
        s.clearRetainingCapacity();
        try s.appendSlice(T.allocator, "SELECT ");
        try rep(&s, x[0], 390);
        try s.appendSlice(T.allocator, "1");
        try rep(&s, x[1], 390);
        try s.appendSlice(T.allocator, " FROM t");
        try attempt(&b, x[0], s.items);
    }
    // High expressions at every level of nested SELECTs.
    for ([_]usize{ 10, 47 }) |levels| for ([_][]const u8{ "+a", "||a", " OR a=2", " AND a" }) |op| {
        s.clearRetainingCapacity();
        for (0..levels) |_| {
            try s.appendSlice(T.allocator, "SELECT (");
        }
        try s.appendSlice(T.allocator, "SELECT a FROM t");
        for (0..levels) |_| {
            try s.appendSlice(T.allocator, ")");
            try rep(&s, op, 990);
            try s.appendSlice(T.allocator, " FROM t");
        }
        try attempt(&b, op, s.items);
    };
    // The same through views.
    var buf: [100]u8 = undefined;
    try b.c.exec("CREATE VIEW v0 AS SELECT a FROM t");
    for (1..46) |i| {
        s.clearRetainingCapacity();
        try s.appendSlice(T.allocator, try std.fmt.bufPrint(&buf, "CREATE VIEW v{d} AS SELECT (SELECT a FROM v{d})", .{ i, i - 1 }));
        try rep(&s, "+a", 990);
        try s.appendSlice(T.allocator, " AS a FROM t");
        try b.c.exec(s.items);
    }
    try attempt(&b, "views", "SELECT * FROM v45");
    try attempt(&b, "views 20", "SELECT * FROM v20");
    s.clearRetainingCapacity();
    try s.appendSlice(T.allocator, "SELECT replace(hex(zeroblob(20000)),'0','a') LIKE '");
    try rep(&s, "%a", 20000);
    try s.appendSlice(T.allocator, "b'");
    try attempt(&b, "like", s.items);
    for ([_][]const u8{ "SELECT 1", "VALUES(1)" }) |c| {
        s.clearRetainingCapacity();
        for (0..500) |i| {
            if (i > 0) try s.appendSlice(T.allocator, " UNION ");
            try s.appendSlice(T.allocator, c);
        }
        try attempt(&b, "compound", s.items);
    }
    s.clearRetainingCapacity();
    for (0..64) |i| try s.appendSlice(T.allocator, try std.fmt.bufPrint(&buf, "{s}t t{d}", .{ if (i == 0) "SELECT count(*) FROM " else ", ", i }));
    try attempt(&b, "join", s.items);
    try b.c.exec("CREATE TABLE r(id INTEGER PRIMARY KEY, up REFERENCES r ON DELETE CASCADE); INSERT INTO r VALUES(0, NULL)");
    for (1..64) |i| try b.c.exec(try std.fmt.bufPrint(&buf, "INSERT INTO r VALUES({d}, {d})", .{ i, i - 1 }));
    try attempt(&b, "cascade", "DELETE FROM r WHERE id = 0");
}

var failed: ?anyerror = null;

fn wrapped() void {
    all() catch |e| {
        failed = e;
    };
}

test "stack: the deepest statements fit into 8 MiB, or 2 when optimised" {
    const mib: usize = if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) 8 else 2;
    const th = try std.Thread.spawn(.{ .stack_size = mib << 20 }, wrapped, .{});
    th.join();
    if (failed) |e| return e;
}
