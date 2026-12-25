//! SQLite FTS5's answers (tools/fts5_goldens.py) to the same queries over the same documents.
const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");
const a = std.testing.allocator;
const goldens = @embedFile("fts5.txt");

test "oracle: matches and scores are those of SQLite FTS5" {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    const one = try zs.Index.create(&txn, "one", .{ .fields = &.{"a"} });
    const two = try zs.Index.create(&txn, "two", .{ .fields = &.{ "a", "b" } });
    var w1 = try zs.Writer.init(one, &txn, a, .{});
    defer w1.deinit();
    var w2 = try zs.Writer.init(two, &txn, a, .{});
    defer w2.deinit();
    var docs: u32 = 0;
    var scored: usize = 0;
    var matched: usize = 0;
    var hits: [4096]zs.Hit = undefined;
    var lines = std.mem.splitScalar(u8, goldens, '\n');
    var finished = false;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == 'V') continue;
        var f = std.mem.splitScalar(u8, line[2..], '\t');
        if (line[0] == 'D') {
            const x = f.next().?;
            const y = f.next().?;
            var key: [8]u8 = undefined;
            const k = try std.fmt.bufPrint(&key, "{d}", .{docs});
            try std.testing.expectEqual(docs, try w1.put(k, &.{x}));
            try std.testing.expectEqual(docs, try w2.put(k, &.{ x, y }));
            docs += 1;
            continue;
        }
        if (!finished) {
            try w1.finish();
            try w2.finish();
            finished = true;
        }
        const q = f.next().?;
        const want = try std.fmt.parseInt(usize, f.next().?, 10);
        errdefer std.debug.print("query: {s}\n", .{q});
        const with_scores = line[0] == 'S';
        const n = try zs.find(if (with_scores) &one else &two, &txn, a, q, .{ .idf = .fts5 }, &hits);
        try std.testing.expectEqual(want, n);
        std.sort.pdq(zs.Hit, hits[0..n], {}, struct {
            fn less(_: void, x: zs.Hit, y: zs.Hit) bool {
                return x.doc < y.doc;
            }
        }.less);
        var rows = std.mem.tokenizeScalar(u8, f.next().?, ' ');
        for (hits[0..n]) |h| {
            var row = std.mem.splitScalar(u8, rows.next().?, ':');
            try std.testing.expectEqual(try std.fmt.parseInt(u32, row.next().?, 10), h.doc);
            if (with_scores) try std.testing.expectApproxEqRel(try std.fmt.parseFloat(f64, row.next().?), h.score, 1e-7);
        }
        if (with_scores) scored += 1 else matched += 1;
    }
    try std.testing.expect(docs >= 200 and scored >= 300 and matched >= 300);
}
