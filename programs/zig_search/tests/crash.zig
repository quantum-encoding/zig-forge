//! Power is lost at every write of a commit in turn. What is on the medium afterwards is the
//! index before the commit or the one after it, whole.
const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");
const common = @import("common.zig");
const a = std.testing.allocator;

fn change(db: *zdb.Db, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var txn = try db.beginWrite();
    errdefer txn.abort();
    const ix = try zs.Index.create(&txn, "x", .{});
    const v = try zs.Vectors.create(&ix, &txn, .{ .dim = 3 });
    try v.enableGraph(&txn, .{ .m = 4, .ef_construction = 8 });
    var w = try zs.Writer.init(ix, &txn, a, .{ .memory = 4096 });
    defer w.deinit();
    for (0..40) |_| {
        var kb: [8]u8 = undefined;
        const key = try std.fmt.bufPrint(&kb, "{d}", .{rnd.uintLessThan(u32, 60)});
        if (rnd.uintLessThan(u8, 4) == 0) {
            _ = try w.delete(key);
            continue;
        }
        const t = try common.text(rnd, a, 30, 80);
        defer a.free(t);
        _ = try w.put(key, &.{t});
        _ = try w.setVector(key, &.{ rnd.float(f32), rnd.float(f32), rnd.float(f32) });
    }
    // Which change this was, to be found again.
    var tb: [32]u8 = undefined;
    _ = try w.put("marker", &.{try std.fmt.bufPrint(&tb, "marker state{d}", .{seed})});
    try w.finish();
    try txn.commit();
}

fn state(db: *zdb.Db, seed: u64) !bool {
    var txn = try db.beginRead();
    defer txn.end();
    const ix = (try zs.Index.open(&txn, "x")).?;
    _ = try zs.check(&ix, &txn, a);
    var tb: [32]u8 = undefined;
    var hits: [2]zs.Hit = undefined;
    const n = try zs.find(&ix, &txn, a, try std.fmt.bufPrint(&tb, "state{d}", .{seed}), .{}, &hits);
    if (n == 1) try std.testing.expectEqualStrings("marker", try ix.keyOf(&txn, hits[0].doc));
    return n == 1;
}

test "crash: a commit is there whole or not at all" {
    var image: []u8 = try a.alloc(u8, 0);
    defer a.free(image);
    var losses: usize = 0;
    var kept = [2]usize{ 0, 0 };
    for (0..25) |round| {
        for (1..200) |at| {
            var dev = try zdb.SimBlockDevice.initFromImage(a, round * 1000 + at, image);
            defer dev.deinit();
            {
                const db = try zdb.Db.open(a, dev.storage(), .{});
                defer db.close();
                dev.armPowerLoss(at);
                if (change(db, round)) |_| {
                    // Later than the last write: on with the next change from here.
                    dev.disarm();
                    const next = try a.dupe(u8, dev.durable.items);
                    a.free(image);
                    image = next;
                    break;
                } else |e| if (e != error.Io) return e;
            }
            losses += 1;
            const after = try dev.crashImage(if (at % 4 == 0) .keep_all else .random);
            defer a.free(after);
            var again = try zdb.SimBlockDevice.initFromImage(a, at, after);
            defer again.deinit();
            const db = try zdb.Db.open(a, again.storage(), .{});
            defer db.close();
            if (round == 0) {
                var txn = try db.beginRead();
                defer txn.end();
                if ((try zs.Index.open(&txn, "x")) == null) continue;
            }
            const new = try state(db, round);
            kept[@intFromBool(new)] += 1;
            if (!new and round > 0) try std.testing.expect(try state(db, round - 1));
        } else return error.CommitNeverFinished;
    }
    try std.testing.expect(losses > 100 and kept[0] > 0 and kept[1] > 0);
}

test "crash: a commit without finish is refused, not half an index" {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    try change(db, 1);
    {
        var txn = try db.beginWrite();
        const ix = (try zs.Index.open(&txn, "x")).?;
        var w = try zs.Writer.init(ix, &txn, a, .{});
        defer w.deinit();
        _ = try w.put("new", &.{"text"});
        var hits: [1]zs.Hit = undefined;
        try std.testing.expectError(error.Unfinished, zs.find(&ix, &txn, a, "text", .{}, &hits));
        try txn.commit();
    }
    var txn = try db.beginRead();
    defer txn.end();
    const ix = (try zs.Index.open(&txn, "x")).?;
    var hits: [1]zs.Hit = undefined;
    try std.testing.expectError(error.Unfinished, zs.find(&ix, &txn, a, "text", .{}, &hits));
}
