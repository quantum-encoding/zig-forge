//! Vectors against a plain calculation over the same numbers, the graph against the exact search,
//! and joined rankings against ranx.
const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");
const a = std.testing.allocator;

const Lives = struct {
    mem: zdb.MemStorage,
    db: *zdb.Db,
    model: std.AutoArrayHashMapUnmanaged(u32, []const f32) = .empty,
    arena: std.heap.ArenaAllocator,

    fn deinit(l: *Lives) void {
        l.db.close();
        l.mem.deinit();
        l.arena.deinit();
    }
};

fn random(rnd: std.Random, arena: std.mem.Allocator, dim: u32) ![]f32 {
    const x = try arena.alloc(f32, dim);
    // Around a few centres, of very different lengths.
    var centre = std.Random.DefaultPrng.init(rnd.uintLessThan(u64, 20));
    const long = 0.05 + rnd.float(f32);
    var sum: f32 = 0;
    for (x) |*c| {
        c.* = centre.random().floatNorm(f32) + 0.5 * rnd.floatNorm(f32);
        sum += c.* * c.*;
    }
    for (x) |*c| c.* *= long / @sqrt(sum);
    return x;
}

/// Adds, replaces and deletes documents, with and without vectors, then compares.
fn live(l: *Lives, config: zs.vectors.Config, graph: enum { none, early, late }, seed: u64) !void {
    l.mem = zdb.MemStorage.init(a);
    l.db = try zdb.Db.open(a, l.mem.storage(), .{});
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const arena = l.arena.allocator();
    var txn = try l.db.beginWrite();
    defer txn.abort();
    const ix = try zs.Index.create(&txn, "x", .{});
    const v = try zs.Vectors.create(&ix, &txn, config);
    if (graph == .early) try v.enableGraph(&txn, .{});
    for (0..4) |_| {
        var w = try zs.Writer.init(ix, &txn, a, .{});
        defer w.deinit();
        for (0..500) |_| {
            var kb: [8]u8 = undefined;
            const key = try std.fmt.bufPrint(&kb, "{d}", .{rnd.uintLessThan(u32, 900)});
            const old = try ix.find(&txn, key);
            switch (rnd.uintLessThan(u8, 10)) {
                0 => {
                    try std.testing.expectEqual(old != null, try w.delete(key));
                    if (old) |d| _ = l.model.swapRemove(d);
                },
                1 => {
                    try std.testing.expectEqual(old != null, try w.setVector(key, null));
                    if (old) |d| _ = l.model.swapRemove(d);
                },
                // A new text takes the vector with it.
                2 => _ = l.model.swapRemove(try w.put(key, &.{"co di"})),
                else => {
                    const d = try w.put(key, &.{if (rnd.boolean()) "co" else "di"});
                    const x = try random(rnd, arena, config.dim);
                    try std.testing.expect(try w.setVector(key, x));
                    try l.model.put(arena, d, x);
                },
            }
        }
        try w.finish();
        try std.testing.expectEqual(l.model.count(), (try zs.check(&ix, &txn, a)).vectors);
    }
    if (graph == .late) try v.enableGraph(&txn, .{});

    const Row = struct { doc: u32, score: f64 };
    var found: usize = 0;
    const queries = 40;
    for (0..queries) |_| {
        const q = try random(rnd, arena, config.dim);
        const rows = try arena.alloc(Row, l.model.count());
        for (rows, l.model.keys(), l.model.values()) |*r, doc, x| {
            var dot: f64 = 0;
            var xx: f64 = 0;
            var qq: f64 = 0;
            for (x, q) |c, d| {
                dot += @as(f64, c) * d;
                xx += @as(f64, c) * c;
                qq += @as(f64, d) * d;
            }
            r.* = .{ .doc = doc, .score = if (config.metric == .dot) dot else dot / @sqrt(xx * qq) };
        }
        std.sort.pdq(Row, rows, {}, struct {
            fn less(_: void, x: Row, y: Row) bool {
                return x.score > y.score;
            }
        }.less);
        var hits: [10]zs.Hit = undefined;
        try std.testing.expectEqual(hits.len, try v.top(&txn, a, q, .{ .exact = true }, &hits));
        const near: f64 = if (config.kind == .i8) 0.02 else 1e-6;
        for (hits, rows[0..hits.len]) |h, r| try std.testing.expectApproxEqAbs(r.score, h.score, near);
        if (config.kind == .f32) for (hits, rows[0..hits.len]) |h, r| try std.testing.expectEqual(r.doc, h.doc);
        if (graph == .none) continue;
        var some: [10]zs.Hit = undefined;
        try std.testing.expectEqual(some.len, try v.top(&txn, a, q, .{}, &some));
        for (some, 0..) |s, i| {
            if (i > 0) try std.testing.expect(some[i - 1].score >= s.score);
            for (hits) |h| if (h.doc == s.doc) {
                try std.testing.expectApproxEqAbs(h.score, s.score, 1e-6);
                found += 1;
            };
        }
    }
    if (graph != .none) try std.testing.expect(found >= queries * 10 * 97 / 100);
}

test "vectors: exact and by graph, cosine and dot product, through changes" {
    inline for (.{
        .{ zs.vectors.Config{ .dim = 24 }, .none },
        .{ zs.vectors.Config{ .dim = 24, .kind = .i8 }, .none },
        .{ zs.vectors.Config{ .dim = 24, .metric = .dot }, .none },
        .{ zs.vectors.Config{ .dim = 24, .metric = .dot, .kind = .i8 }, .none },
        .{ zs.vectors.Config{ .dim = 24 }, .early },
        .{ zs.vectors.Config{ .dim = 24, .metric = .dot, .max_norm = 1.1 }, .early },
        .{ zs.vectors.Config{ .dim = 24, .metric = .dot, .max_norm = 4 }, .late },
    }, 0..) |case, seed| {
        errdefer std.debug.print("case {d}\n", .{seed});
        var l: Lives = .{ .mem = undefined, .db = undefined, .arena = .init(a) };
        defer l.deinit();
        try live(&l, case[0], case[1], seed);
    }
}

test "vectors: what is refused" {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    const t = std.testing;
    const ix = try zs.Index.create(&txn, "x", .{});
    {
        var w = try zs.Writer.init(ix, &txn, a, .{});
        defer w.deinit();
        try t.expectError(error.NoVectors, w.setVector("k", &.{1}));
    }
    for ([_]zs.vectors.Config{ .{ .dim = 0 }, .{ .dim = 16384 }, .{ .dim = 2, .max_norm = 1 }, .{ .dim = 2, .metric = .dot, .max_norm = 0 }, .{ .dim = 2, .metric = .dot, .max_norm = std.math.nan(f32) }, .{ .dim = 2, .metric = .dot, .kind = .i8, .max_norm = 1 } }) |c|
        try t.expectError(error.InvalidVectorConfig, zs.Vectors.create(&ix, &txn, c));
    const v = try zs.Vectors.create(&ix, &txn, .{ .dim = 2, .metric = .dot, .max_norm = 1 });
    _ = try zs.Vectors.create(&ix, &txn, .{ .dim = 2, .metric = .dot, .max_norm = 1 });
    try t.expectError(error.ConfigMismatch, zs.Vectors.create(&ix, &txn, .{ .dim = 2 }));
    var w = try zs.Writer.init(ix, &txn, a, .{});
    defer w.deinit();
    _ = try w.put("k", &.{"co"});
    try t.expectError(error.VectorTooLong, w.setVector("k", &.{ 1, 0.1 }));
    try t.expectError(error.DimensionMismatch, w.setVector("k", &.{1}));
    try t.expectError(error.InvalidVector, w.setVector("k", &.{ std.math.nan(f32), 0 }));
    try t.expectError(error.InvalidVector, w.setVector("k", &.{ std.math.inf(f32), 0 }));
    // None of that has spoiled the transaction.
    try t.expect(try w.setVector("k", &.{ 0.6, 0.8 }));
    try t.expect(!try w.setVector("no such document", &.{ 0.6, 0.8 }));
    try w.finish();
    var out: [2]f32 = undefined;
    try t.expect(try v.get(&txn, a, 0, &out));
    try t.expectEqual([2]f32{ 0.6, 0.8 }, out);
    var hits: [3]zs.Hit = undefined;
    try t.expectError(error.InvalidVector, v.top(&txn, a, &.{ 1e30, 0 }, .{}, &hits));
    try t.expectError(error.DimensionMismatch, v.top(&txn, a, &.{0}, .{}, &hits));
    try t.expectEqual(1, try v.top(&txn, a, &.{ 0, 1 }, .{}, &hits));
    try t.expectApproxEqAbs(0.8, hits[0].score, 1e-7);

    const other = try zs.Index.create(&txn, "y", .{});
    const plain = try zs.Vectors.create(&other, &txn, .{ .dim = 2, .metric = .dot });
    try t.expectError(error.GraphUnsupported, plain.enableGraph(&txn, .{}));
}

fn ranking(arena: std.mem.Allocator, line: []const u8) ![]zs.Hit {
    var out: std.ArrayList(zs.Hit) = .empty;
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    while (it.next()) |x| {
        const colon = std.mem.indexOfScalar(u8, x, ':').?;
        try out.append(arena, .{ .doc = try std.fmt.parseInt(u32, x[0..colon], 10), .score = try std.fmt.parseFloat(f64, x[colon + 1 ..]) });
    }
    return out.items;
}

test "vectors: joined rankings are ranx's" {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines = std.mem.splitScalar(u8, @embedFile("fusion.txt"), '\n');
    var cases: usize = 0;
    while (lines.next()) |head| : (cases += 1) {
        if (head.len == 0) break;
        errdefer std.debug.print("case {d}\n", .{cases});
        var words = std.mem.splitScalar(u8, head, ' ');
        const ranks = std.mem.eql(u8, words.first(), "ranks");
        const o: zs.hybrid.Options = .{
            .fusion = if (ranks) .{ .ranks = .{} } else .scores,
            .text_weight = try std.fmt.parseFloat(f64, words.next().?),
            .vector_weight = try std.fmt.parseFloat(f64, words.next().?),
        };
        const x = try ranking(arena, lines.next().?);
        const y = try ranking(arena, lines.next().?);
        const want = try ranking(arena, lines.next().?);
        _ = lines.next();
        var out: [64]zs.hybrid.Hit = undefined;
        const n = try zs.hybrid.join(a, x, y, o, &out);
        try std.testing.expectEqual(want.len, n);
        for (want, out[0..n], 0..) |r, h, i| {
            try std.testing.expectApproxEqAbs(r.score, h.score, 1e-12);
            if (i > 0) try std.testing.expect(out[i - 1].score > h.score or (out[i - 1].score == h.score and out[i - 1].doc < h.doc));
            const same = for (want) |s| {
                if (s.doc == h.doc) break s.score;
            } else return error.TestUnexpectedResult;
            try std.testing.expectApproxEqAbs(same, h.score, 1e-12);
        }
    }
    try std.testing.expect(cases >= 50);
}
