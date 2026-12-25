//! Anchor: statements with the answers the sqlite3 program (3.55.0) gave to them, recorded
//! by tools/golden.py (hand-written scripts) and tools/diff.py (generated ones). Rows, value
//! types and which statements fail must all be the same.

const std = @import("std");
const sql = @import("root.zig");
const Bench = @import("sql_test.zig").Bench;
const T = std.testing;

fn render(a: std.mem.Allocator, st: *sql.Statement, rows: *std.ArrayList([]const u8)) !void {
    while (try st.step()) {
        var line: std.ArrayList(u8) = .empty;
        for (st.values(), 0..) |v, i| {
            if (i > 0) try line.append(a, ',');
            if (v == .blob) {
                try line.appendSlice(a, try std.fmt.allocPrint(a, "x'{x}'", .{v.blob}));
            } else try sql.appendQuoted(&line, a, v);
        }
        if (line.items.len > 0) try rows.append(a, line.items);
    }
}

fn less(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Replay `text`; every statement counts. Returns how many there were.
fn replay(text: []const u8) !usize {
    var b = try Bench.init();
    defer b.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    var wrong: usize = 0;
    while (lines.next()) |head| {
        if (head.len == 0) continue;
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var want: std.ArrayList([]const u8) = .empty;
        while (lines.next()) |l| {
            if (l.len == 0) break;
            try want.append(a, l);
        }
        const q = head[2..];
        if (std.mem.startsWith(u8, q, "NEW DATABASE")) {
            b.deinit();
            b = try Bench.init();
            continue;
        }
        var got: std.ArrayList([]const u8) = .empty;
        if (b.c.prepare(q, null)) |maybe| {
            const st = maybe.?;
            defer st.deinit();
            render(a, st, &got) catch |e| {
                if (e == error.OutOfMemory) return e;
                got.clearRetainingCapacity();
                try got.append(a, "ERROR");
            };
        } else |_| try got.append(a, "ERROR");
        if (head[0] == 'U') std.mem.sortUnstable([]const u8, got.items, {}, less);
        n += 1;
        const x = try std.mem.join(a, "\n", want.items);
        const y = try std.mem.join(a, "\n", got.items);
        if (!std.mem.eql(u8, x, y)) {
            wrong += 1;
            std.debug.print("{s}\nsqlite3:\n{s}\nzig_sql ({s}):\n{s}\n\n", .{ q, x, b.c.errorMessage(), y });
        }
    }
    if (wrong > 0) {
        std.debug.print("{d} of {d} statements differ\n", .{ wrong, n });
        return error.Differs;
    }
    return n;
}

test "golden: foreign keys" {
    try T.expectEqual(85, try replay(@embedFile("testdata/golden/foreign_keys.txt")));
}
test "golden: constraints, conflicts, upsert" {
    try T.expectEqual(86, try replay(@embedFile("testdata/golden/constraints.txt")));
}
test "golden: transactions and savepoints" {
    try T.expectEqual(63, try replay(@embedFile("testdata/golden/transactions.txt")));
}
test "golden: queries" {
    try T.expectEqual(108, try replay(@embedFile("testdata/golden/queries.txt")));
}
test "golden: values, operators, functions" {
    try T.expectEqual(55, try replay(@embedFile("testdata/golden/values.txt")));
}
test "golden: generated statements" {
    try T.expectEqual(generated, try replay(@embedFile("testdata/golden/generated.txt")));
}
const generated = 814;
