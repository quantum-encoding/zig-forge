//! Approximate vector search against the exact scan: recall at stated parameters, equal
//! scores, removal, crash recovery and hostile records.

const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const vector = @import("vector.zig");
const Index = vector.Index;
const Hit = vector.Hit;
const MemStorage = @import("storage.zig").MemStorage;
const SimBlockDevice = @import("sim.zig").SimBlockDevice;

const dim = 32;

/// Points around `centres` random directions, so near neighbours mean something.
const Data = struct {
    r: std.Random,
    centres: [40][dim]f32,

    fn init(r: std.Random) Data {
        var d: Data = .{ .r = r, .centres = undefined };
        for (&d.centres) |*c| for (c) |*x| {
            x.* = r.floatNorm(f32);
        };
        return d;
    }

    fn next(d: *Data) [dim]f32 {
        var v = d.centres[d.r.uintLessThan(usize, d.centres.len)];
        for (&v) |*x| x.* += 0.6 * d.r.floatNorm(f32);
        return v;
    }
};

/// Share of the exact top 10 that `searchAnn` returns, over `queries` fresh points.
fn recall(ix: *const Index, t: *db_mod.Txn, d: *Data, ef: u32, queries: usize) !f64 {
    var hit: usize = 0;
    var total: usize = 0;
    for (0..queries) |_| {
        const q = d.next();
        var want: [10]Hit = undefined;
        var got: [10]Hit = undefined;
        const n = try ix.search(t, &q, .cosine, &want);
        const m = try ix.searchAnn(t, &q, ef, &got);
        for (got[0..m], 0..) |g, i| {
            if (i > 0) try std.testing.expect(got[i - 1].score >= g.score);
            for (want[0..n]) |w| if (w.id == g.id) {
                hit += 1;
                // The same vector scores the same either way.
                try std.testing.expectApproxEqAbs(w.score, g.score, 1e-5);
            };
        }
        total += n;
    }
    return @as(f64, @floatFromInt(hit)) / @as(f64, @floatFromInt(total));
}

test "ann: recall@10 over 3000 clustered vectors, built at once and one by one" {
    const a = std.testing.allocator;
    for ([_]vector.Kind{ .f32, .i8 }) |kind| {
        var mem = MemStorage.init(a);
        defer mem.deinit();
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        var prng = std.Random.DefaultPrng.init(17);
        var d = Data.init(prng.random());
        var w = try db.beginWrite();
        const ix = try Index.create(&w, "v", dim, kind);
        for (0..2000) |id| try ix.add(&w, id, &d.next());
        try ix.enableAnn(&w, .{});
        for (2000..3000) |id| try ix.add(&w, id, &d.next());
        try w.commit();

        var r = try db.beginRead();
        defer r.end();
        const s = try ix.checkAnn(&r);
        try std.testing.expectEqual(@as(u64, 3000), s.nodes);
        try std.testing.expectEqual(@as(u64, 0), s.dangling);
        try std.testing.expect(s.reachable >= 2990);
        try std.testing.expect(try recall(&ix, &r, &d, 100, 60) >= 0.97);
    }
}

test "ann: removing and replacing two thirds keeps the graph sound and recall high" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    var prng = std.Random.DefaultPrng.init(23);
    var d = Data.init(prng.random());
    var w = try db.beginWrite();
    const ix = try Index.create(&w, "v", dim, .f32);
    try ix.enableAnn(&w, .{ .m = 12, .ef_construction = 80 });
    for (0..1500) |id| try ix.add(&w, id, &d.next());
    for (0..1500) |id| switch (id % 3) {
        0 => try std.testing.expect(try ix.remove(&w, id)),
        1 => try ix.add(&w, id, &d.next()),
        else => {},
    };
    try w.commit();
    var r = try db.beginRead();
    defer r.end();
    const s = try ix.checkAnn(&r);
    try std.testing.expectEqual(@as(u64, 1000), s.nodes);
    try std.testing.expect(s.reachable >= 990);
    // Most links to the removed vectors went with them.
    try std.testing.expect(s.dangling * 5 < s.links);
    try std.testing.expect(try recall(&ix, &r, &d, 100, 60) >= 0.95);
}

test "ann: removal takes the links to the removed vectors with it" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    var prng = std.Random.DefaultPrng.init(29);
    var d = Data.init(prng.random());
    var w = try db.beginWrite();
    defer w.abort();
    const ix = try Index.create(&w, "v", dim, .f32);
    try ix.enableAnn(&w, .{ .m = 12, .ef_construction = 80 });
    for (0..1200) |id| try ix.add(&w, id, &d.next());
    for (0..600) |i| try std.testing.expect(try ix.remove(&w, 2 * i));
    const s = try ix.checkAnn(&w);
    try std.testing.expectEqual(@as(u64, 600), s.nodes);
    try std.testing.expect(s.reachable >= 594);
    // Under 1% here: only links the removed vectors did not return. Half, if none went.
    try std.testing.expect(s.dangling * 20 < s.links);
    try std.testing.expect(try recall(&ix, &w, &d, 60, 80) >= 0.95);
}

test "ann: down to nothing and up again; disable leaves only the vectors" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    var prng = std.Random.DefaultPrng.init(5);
    var d = Data.init(prng.random());
    var w = try db.beginWrite();
    defer w.abort();
    const ix = try Index.create(&w, "v", dim, .i8);
    var out: [3]Hit = undefined;
    const q = d.next();
    try std.testing.expectError(error.NoAnnIndex, ix.searchAnn(&w, &q, 10, &out));
    try ix.enableAnn(&w, .{});
    try ix.enableAnn(&w, .{});
    try std.testing.expectError(error.IndexMismatch, ix.enableAnn(&w, .{ .m = 8 }));
    try std.testing.expectEqual(@as(usize, 0), try ix.searchAnn(&w, &q, 10, &out));
    const plain = w.entryCountAll();
    for (0..2) |_| {
        for (0..120) |id| try ix.add(&w, id, &d.next());
        // Every removal order must leave an entry point while anything is left.
        for (0..120) |id| {
            try std.testing.expect(try ix.remove(&w, (id * 77) % 120));
            _ = try ix.checkAnn(&w);
        }
        try std.testing.expectEqual(plain, w.entryCountAll());
    }
    for (0..50) |id| try ix.add(&w, id, &d.next());
    // A zero vector is similar to nothing, and must not break anything.
    try ix.add(&w, 7, &(@as([dim]f32, @splat(0))));
    _ = try ix.checkAnn(&w);
    try ix.disableAnn(&w);
    try std.testing.expectEqual(plain + 50, w.entryCountAll());
    try std.testing.expect(try ix.annParams(&w) == null);
    try std.testing.expectEqual(@as(usize, 3), try ix.search(&w, &q, .cosine, &out));
}

test "ann: vectors and graph recover together after power loss" {
    const a = std.testing.allocator;
    var crashes: usize = 0;
    var seed: u64 = 0;
    while (seed < 12) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var d = Data.init(r);
        var dev = SimBlockDevice.init(a, seed);
        defer dev.deinit();
        // Which vector (by its generation) each id has in the last two states.
        var last: [40]u32 = @splat(0);
        var gen: u32 = 0;
        var round: usize = 0;
        while (round < 25) : (round += 1) {
            const db = try Db.open(a, dev.storage(), .{ .cache_pages = 16 });
            var closed = false;
            defer if (!closed) db.close();
            var w = try db.beginWrite();
            const ix = try Index.create(&w, "v", dim, .f32);
            try ix.enableAnn(&w, .{ .m = 4, .ef_construction = 16 });
            var next = last;
            for (0..1 + r.uintLessThan(usize, 12)) |_| {
                const id = r.uintLessThan(usize, next.len);
                if (r.uintLessThan(u8, 3) == 0) {
                    try std.testing.expectEqual(next[id] != 0, try ix.remove(&w, id));
                    next[id] = 0;
                } else {
                    gen += 1;
                    var v = d.next();
                    v[0] = @floatFromInt(gen);
                    try ix.add(&w, id, &v);
                    next[id] = gen;
                }
            }
            if (r.boolean()) dev.armPowerLoss(1 + r.uintLessThan(u64, 10));
            const ok = if (w.commit()) |_| true else |_| false;
            dev.disarm();
            closed = true;
            db.close();
            if (!ok) {
                crashes += 1;
                const image = try dev.crashImage(.random);
                defer a.free(image);
                dev.deinit();
                dev = try SimBlockDevice.initFromImage(a, seed * 100 + round, image);
            }
            const again = try Db.open(a, dev.storage(), .{ .cache_pages = 16 });
            defer again.close();
            var t = try again.beginRead();
            defer t.end();
            const rx = (try Index.open(&t, "v")) orelse {
                // Even the first commit was lost.
                for (last) |g| try std.testing.expectEqual(@as(u32, 0), g);
                continue;
            };
            _ = try rx.checkAnn(&t);
            var now: [40]u32 = @splat(0);
            for (&now, 0..) |*g, id| {
                var v: [dim]f32 = undefined;
                if (try rx.get(&t, id, &v)) g.* = @intFromFloat(v[0]);
            }
            const is_next = std.mem.eql(u32, &now, &next);
            try std.testing.expect(is_next or (!ok and std.mem.eql(u32, &now, &last)));
            last = now;
        }
    }
    try std.testing.expect(crashes > 20);
}

test "ann: hostile graph records end in an error or a bounded search" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(99);
    const r = prng.random();
    var d = Data.init(r);
    for (0..600) |round| {
        var mem = MemStorage.init(a);
        defer mem.deinit();
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        var w = try db.beginWrite();
        defer w.abort();
        const ix = try Index.create(&w, "v", dim, .f32);
        for (0..30) |id| try ix.add(&w, id, &d.next());
        try ix.enableAnn(&w, .{ .m = 3, .ef_construction = 10 });
        for (0..6) |_| {
            var kb: vector.KeyBuf = undefined;
            var buf: [400]u8 = undefined;
            const id = r.uintLessThan(u64, 30);
            const key = if (round % 3 == 0) vector.configKey(&kb, "v") else vector.nodeKey(&kb, "v", id);
            const old = (try w.getRaw(key)).?;
            const n = old.len;
            if (n <= 13) continue; // cut short before
            @memcpy(buf[0..n], old);
            // Never the index's shape: that is the exact index's own check.
            const from: usize = if (round % 3 == 0) 13 else 0;
            buf[from + r.uintLessThan(usize, n - from)] = r.int(u8);
            const cut = if (r.uintLessThan(u8, 5) == 0) from + r.uintLessThan(usize, n - from) else n;
            try w.putRaw(key, buf[0..cut]);
        }
        // A stored vector full of NaNs.
        if (round % 5 == 0) {
            const nan: [4 + 4 * dim]u8 = @splat(0xff);
            try w.putRaw(vector.vectorKey(&kb2, "v", 3), &nan);
        }
        var out: [10]Hit = undefined;
        const q = d.next();
        if (ix.searchAnn(&w, &q, 20, &out)) |n| {
            try std.testing.expect(n <= out.len);
        } else |e| try std.testing.expect(e == error.Corrupt or e == error.NoAnnIndex);
        if (ix.add(&w, 5, &q)) |_| {} else |e| try std.testing.expect(e == error.Corrupt or e == error.TxnFailed);
    }
}

var kb2: vector.KeyBuf = undefined;
