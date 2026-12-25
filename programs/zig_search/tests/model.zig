//! An index that has lived through many changes answers like one made at once, and leaving out
//! documents that cannot be among the best never changes the answer.
const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");
const common = @import("common.zig");
const a = std.testing.allocator;

const Row = struct { key: []const u8, score: f64 };

fn rows(arena: std.mem.Allocator, ix: *const zs.Index, txn: *zdb.Txn, q: []const u8, options: zs.Options, k: usize) ![]Row {
    const hits = try arena.alloc(zs.Hit, k);
    const n = try zs.find(ix, txn, a, q, options, hits);
    const out = try arena.alloc(Row, n);
    for (hits[0..n], out) |h, *o| o.* = .{ .key = try arena.dupe(u8, try ix.keyOf(txn, h.doc)), .score = h.score };
    return out;
}

fn byKey(_: void, x: Row, y: Row) bool {
    return std.mem.order(u8, x.key, y.key) == .lt;
}

test "model: changes leave what a new index would hold" {
    for (0..12) |seed| try life(seed, if (seed % 3 == 0) 4000 else 300);
}

fn life(seed: u64, keys: u32) !void {
    errdefer std.debug.print("seed {d}\n", .{seed});
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var model: std.StringArrayHashMapUnmanaged([2][]const u8) = .empty;
    const config: zs.Config = .{ .fields = &.{ "title", "body" } };
    const vocabulary: u32 = if (seed % 2 == 0) 50 else 5000;
    for (0..14) |round| {
        var txn = try db.beginWrite();
        errdefer txn.abort();
        const ix = try zs.Index.create(&txn, "x", config);
        var w = try zs.Writer.init(ix, &txn, a, .{ .memory = if (rnd.boolean()) 20_000 else 1 << 26 });
        defer w.deinit();
        // Rounds that grow, that churn, and that delete nearly everything.
        const deletes: u8 = if (round % 5 == 4) 90 else if (round % 2 == 0) 5 else 50;
        for (0..rnd.uintLessThan(usize, keys) + 1) |_| {
            const key = try std.fmt.allocPrint(arena, "k{d}", .{rnd.uintLessThan(u32, keys)});
            if (rnd.uintLessThan(u8, 100) < deletes) {
                try std.testing.expectEqual(model.swapRemove(key), try w.delete(key));
            } else {
                const f = [2][]const u8{ try common.text(rnd, arena, rnd.uintLessThan(usize, 4), vocabulary), try common.text(rnd, arena, rnd.uintLessThan(usize, 25), vocabulary) };
                _ = try w.put(key, &f);
                try model.put(arena, key, f);
            }
        }
        try w.finish();
        const rep = try zs.check(&ix, &txn, a);
        try std.testing.expectEqual(model.count(), rep.docs);
        // Not left in crumbs: blocks are far fewer than documents when terms are common.
        try txn.commit();
    }

    var fresh_mem = zdb.MemStorage.init(a);
    defer fresh_mem.deinit();
    const fresh_db = try zdb.Db.open(a, fresh_mem.storage(), .{});
    defer fresh_db.close();
    var fresh = try fresh_db.beginWrite();
    defer fresh.abort();
    const new = try zs.Index.create(&fresh, "x", config);
    var w = try zs.Writer.init(new, &fresh, a, .{});
    defer w.deinit();
    for (model.keys(), model.values()) |k, *v| _ = try w.put(k, v);
    try w.finish();

    var txn = try db.beginRead();
    defer txn.end();
    const ix = (try zs.Index.open(&txn, "x")).?;
    for (0..60) |_| {
        const q = try common.randomQuery(rnd, arena, vocabulary);
        errdefer std.debug.print("query: {s}\n", .{q});
        const all = model.count() + 1;
        const x = try rows(arena, &ix, &txn, q, .{}, all);
        const y = try rows(arena, &new, &fresh, q, .{}, all);
        std.sort.pdq(Row, x, {}, byKey);
        std.sort.pdq(Row, y, {}, byKey);
        try std.testing.expectEqual(y.len, x.len);
        for (x, y) |p, r| {
            try std.testing.expectEqualStrings(r.key, p.key);
            try std.testing.expectApproxEqRel(r.score, p.score, 1e-12);
        }
        try pruned(arena, &ix, &txn, q);
    }
}

fn pruned(arena: std.mem.Allocator, ix: *const zs.Index, txn: *zdb.Txn, q: []const u8) !void {
    for ([_]usize{ 1, 3, 10, 100 }) |k| for ([_]zs.Options{ .{}, .{ .k1 = 0.4, .b = 1 }, .{ .weights = &.{ 3, 0.5 }, .default = .all } }) |o| {
        var e = o;
        e.exhaustive = true;
        const x = try rows(arena, ix, txn, q, o, k);
        const y = try rows(arena, ix, txn, q, e, k);
        try std.testing.expectEqual(y.len, x.len);
        for (x, y) |p, r| {
            try std.testing.expectEqualStrings(r.key, p.key);
            try std.testing.expectEqual(r.score, p.score);
        }
    };
}

test "model: one good match behind thousands alike" {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    const ix = try zs.Index.create(&txn, "x", .{});
    var w = try zs.Writer.init(ix, &txn, a, .{});
    defer w.deinit();
    // Beyond the first window, where bounds count.
    for (0..6000) |i| {
        var kb: [8]u8 = undefined;
        _ = try w.put(try std.fmt.bufPrint(&kb, "{d}", .{i}), &.{switch (i) {
            5500 => "co di",
            // Better than the rest: from here on they can be left out.
            10 => "co di fu ga",
            else => "co di fu ga ke lo mi no pa re su ta vi zo",
        }});
    }
    try w.finish();
    for ([_][]const u8{ "co", "\"co di\"", "c*", "co di", "+co +di", "\"co di\" d*", "+\"co di\" +d*" }) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        var hits: [5]zs.Hit = undefined;
        try std.testing.expectEqual(5, try zs.find(&ix, &txn, a, q, .{}, &hits));
        for (hits, [_]u32{ 5500, 10, 0, 1, 2 }) |h, doc| try std.testing.expectEqual(doc, h.doc);
        try std.testing.expect(hits[0].score > hits[1].score and hits[2].score == hits[4].score);
        try std.testing.expectEqual(1, try zs.find(&ix, &txn, a, q, .{}, hits[0..1]));
        try std.testing.expectEqual(5500, hits[0].doc);
    }
}
