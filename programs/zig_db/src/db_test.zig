//! Direct tests of the engine's behaviour (the fuzzer covers the random space).

const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const MemStorage = @import("storage.zig").MemStorage;
const file = @import("file.zig");
const page = @import("page.zig");
const builtin = @import("builtin");

/// A unique path under $TMPDIR (never inside the repo).
pub fn tmpPath(buf: []u8, label: []const u8) ![]const u8 {
    const base: []const u8 = if (builtin.link_libc) blk: {
        const t = std.c.getenv("TMPDIR") orelse break :blk "/tmp";
        break :blk std.mem.trimEnd(u8, std.mem.span(t), "/");
    } else "/tmp";
    var rnd: [8]u8 = undefined;
    if (builtin.link_libc) std.c.arc4random_buf(&rnd, rnd.len) else @memset(&rnd, 7);
    return std.fmt.bufPrint(buf, "{s}/zig-db-{s}-{x}.db", .{ base, label, std.mem.readInt(u64, &rnd, .little) }) catch return error.TestBufferTooSmall;
}

pub fn removeDb(path: []const u8) void {
    var b: [600]u8 = undefined;
    file.unlink(std.fmt.bufPrint(&b, "{s}-lock", .{path}) catch return) catch {};
    file.unlink(path) catch {};
}

test "db: real file survives close and reopen; F_FULLFSYNC or fsync per commit" {
    const a = std.testing.allocator;
    var pb: [512]u8 = undefined;
    const path = try tmpPath(&pb, "file");
    defer removeDb(path);
    const S = struct {
        const v300: [300]u8 = @splat('v');
        const big: [50_000]u8 = @splat(0xAB);
    };
    {
        const db = try Db.openPath(a, path, .{});
        defer db.close();
        var w = try db.beginWrite();
        var i: u32 = 0;
        var kb: [16]u8 = undefined;
        while (i < 500) : (i += 1) try w.put(std.fmt.bufPrint(&kb, "k{d}", .{i}) catch return error.TestBufferTooSmall, &S.v300);
        try w.put("big", &S.big);
        try w.commit();
    }
    {
        const db = try Db.openPath(a, path, .{ .read_only = true });
        defer db.close();
        var r = try db.beginRead();
        defer r.end();
        try std.testing.expectEqual(@as(u64, 501), r.entries);
        const big = (try r.get("big")).?;
        try std.testing.expectEqual(@as(usize, 50_000), big.len);
        try std.testing.expectEqual(@as(u8, 0xAB), big[49_999]);
        try std.testing.expectEqualStrings(&S.v300, (try r.get("k499")).?);
    }
}

test "db: put, get, delete, commit and reopen" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    {
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        try std.testing.expect(db.recovery.created);
        var w = try db.beginWrite();
        try w.put("alpha", "1");
        try w.put("beta", "2");
        try std.testing.expectEqualStrings("1", (try w.get("alpha")).?);
        try std.testing.expect(try w.delete("alpha"));
        try std.testing.expect(!try w.delete("alpha"));
        try w.commit();
    }
    {
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        try std.testing.expect(!db.recovery.created);
        var r = try db.beginRead();
        defer r.end();
        try std.testing.expect((try r.get("alpha")) == null);
        try std.testing.expectEqualStrings("2", (try r.get("beta")).?);
    }
}

test "db: thousands of keys split and merge, cursor walks both ways" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    const n = 5000;
    var kb: [16]u8 = undefined;
    {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const k = std.fmt.bufPrint(&kb, "key{d:0>8}", .{i}) catch return error.TestBufferTooSmall;
            try w.put(k, k);
        }
        try w.commit();
    }
    {
        var r = try db.beginRead();
        defer r.end();
        var c = r.cursor();
        defer c.deinit();
        var count: u32 = 0;
        var e = try c.first();
        while (e) |kv| : (e = try c.next()) {
            const k = std.fmt.bufPrint(&kb, "key{d:0>8}", .{count}) catch return error.TestBufferTooSmall;
            try std.testing.expectEqualStrings(k, kv.key);
            count += 1;
        }
        try std.testing.expectEqual(@as(u32, n), count);
        e = try c.last();
        while (e) |_| : (e = try c.prev()) count -= 1;
        try std.testing.expectEqual(@as(u32, 0), count);
    }
    {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i % 7 == 0) continue;
            const k = std.fmt.bufPrint(&kb, "key{d:0>8}", .{i}) catch return error.TestBufferTooSmall;
            try std.testing.expect(try w.delete(k));
        }
        try w.commit();
    }
    var r = try db.beginRead();
    defer r.end();
    try std.testing.expectEqual(@as(u64, (n + 6) / 7), r.entries);
}

test "db: overwrite workload reuses freed pages instead of growing the file" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    var kb: [16]u8 = undefined;
    var vb: [6000]u8 = undefined;
    var pages_at_warmup: u64 = 0;
    var round: u32 = 0;
    while (round < 400) : (round += 1) {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < 40) : (i += 1) {
            const k = std.fmt.bufPrint(&kb, "k{d}", .{r.uintLessThan(u32, 800)}) catch return error.TestBufferTooSmall;
            const len = if (r.uintLessThan(u8, 20) == 0) 1000 + r.uintLessThan(usize, 5000) else r.uintLessThan(usize, 200);
            r.bytes(vb[0..len]);
            try w.put(k, vb[0..len]);
        }
        try w.commit();
        if (round == 100) pages_at_warmup = db.meta.page_count;
    }
    // Steady state: the free set absorbs the churn.
    try std.testing.expect(db.meta.page_count <= pages_at_warmup + pages_at_warmup / 4);
    try std.testing.expect(db.meta.free_count < db.meta.page_count / 2);
}

test "db: a reader holds its pages; they are reused once it ends" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    var kb: [16]u8 = undefined;
    {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < 300) : (i += 1) try w.put(std.fmt.bufPrint(&kb, "k{d}", .{i}) catch return error.TestBufferTooSmall, "old");
        try w.commit();
    }
    var reader = try db.beginRead();
    var round: u32 = 0;
    while (round < 30) : (round += 1) {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < 300) : (i += 1) try w.put(std.fmt.bufPrint(&kb, "k{d}", .{i}) catch return error.TestBufferTooSmall, "new");
        try w.commit();
    }
    // The snapshot still reads the old values from pages the writer was not allowed to reuse.
    var i: u32 = 0;
    while (i < 300) : (i += 1) try std.testing.expectEqualStrings("old", (try reader.get(std.fmt.bufPrint(&kb, "k{d}", .{i}) catch return error.TestBufferTooSmall)).?);
    const grown = db.meta.page_count;
    reader.end();
    round = 0;
    while (round < 30) : (round += 1) {
        var w = try db.beginWrite();
        var j: u32 = 0;
        while (j < 300) : (j += 1) try w.put(std.fmt.bufPrint(&kb, "k{d}", .{j}) catch return error.TestBufferTooSmall, "newer");
        try w.commit();
    }
    try std.testing.expectEqual(grown, db.meta.page_count);
}

const Shared = struct {
    db: *Db,
    stop: std.atomic.Value(bool) = .init(false),
    snapshots: std.atomic.Value(u64) = .init(0),
    torn: std.atomic.Value(u64) = .init(0),
    errors: std.atomic.Value(u64) = .init(0),
};

fn readerThread(s: *Shared) void {
    while (!s.stop.load(.seq_cst)) {
        var r = s.db.beginRead() catch {
            _ = s.errors.fetchAdd(1, .seq_cst);
            return;
        };
        defer r.end();
        var c = r.cursor();
        defer c.deinit();
        var gen: ?[]const u8 = null;
        var first_buf: [32]u8 = undefined;
        var e = c.first() catch {
            _ = s.errors.fetchAdd(1, .seq_cst);
            return;
        };
        var n: usize = 0;
        while (e) |kv| : (e = c.next() catch {
            _ = s.errors.fetchAdd(1, .seq_cst);
            return;
        }) {
            n += 1;
            if (gen) |g| {
                if (!std.mem.eql(u8, g, kv.value[0..g.len])) _ = s.torn.fetchAdd(1, .seq_cst);
            } else {
                const len = (std.mem.indexOfScalar(u8, kv.value, ':') orelse kv.value.len - 1) + 1;
                @memcpy(first_buf[0..len], kv.value[0..len]);
                gen = first_buf[0..len];
            }
        }
        if (n != 0 and n != 200) _ = s.torn.fetchAdd(1, .seq_cst);
        _ = s.snapshots.fetchAdd(1, .seq_cst);
    }
}

test "db: readers on other threads always see one whole commit" {
    const a = std.testing.allocator;
    var pb: [512]u8 = undefined;
    const path = try tmpPath(&pb, "threads");
    defer removeDb(path);
    const db = try Db.openPath(a, path, .{ .sync = .fsync });
    defer db.close();
    var s: Shared = .{ .db = db };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, readerThread, .{&s});
    var kb: [16]u8 = undefined;
    var vb: [64]u8 = undefined;
    var g: u32 = 0;
    while (g < 150) : (g += 1) {
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < 200) : (i += 1) {
            const v = std.fmt.bufPrint(&vb, "g{d}:{d}", .{ g, i }) catch return error.TestBufferTooSmall;
            try w.put(std.fmt.bufPrint(&kb, "k{d:0>4}", .{i}) catch return error.TestBufferTooSmall, v);
        }
        try w.commit();
    }
    s.stop.store(true, .seq_cst);
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u64, 0), s.errors.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 0), s.torn.load(.seq_cst));
    try std.testing.expect(s.snapshots.load(.seq_cst) > 0);
}

/// Every key, its value checked; returns how many there are.
fn checkAll(db: *Db) !u64 {
    var r = try db.beginRead();
    defer r.end();
    var c = r.cursor();
    defer c.deinit();
    var n: u64 = 0;
    var e = try c.first();
    while (e) |kv| : (e = try c.next()) {
        n += 1;
        for (kv.value) |b| if (b != kv.key[kv.key.len - 1]) return error.WrongData;
    }
    return n;
}

fn fillAndThin(db: *Db, seed: u64, keys: u32, keep_one_in: u32, big_every: u32) !u64 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var kb: [16]u8 = undefined;
    var vb: [20_000]u8 = undefined;
    var i: u32 = 0;
    while (i < keys) {
        var w = try db.beginWrite();
        const end = @min(i + 1000, keys);
        while (i < end) : (i += 1) {
            const k = try std.fmt.bufPrint(&kb, "k{d:0>7}", .{i *% 7919 % keys});
            const len = if (big_every != 0 and i % big_every == 0) 1100 + r.uintLessThan(usize, 18_000) else r.uintLessThan(usize, 300);
            @memset(vb[0..len], k[k.len - 1]);
            try w.put(k, vb[0..len]);
        }
        try w.commit();
    }
    var w = try db.beginWrite();
    var left: u64 = 0;
    i = 0;
    while (i < keys) : (i += 1) {
        if (r.uintLessThan(u32, keep_one_in) == 0) {
            left += 1;
        } else _ = try w.delete(try std.fmt.bufPrint(&kb, "k{d:0>7}", .{i}));
    }
    try w.commit();
    return left;
}

test "compact: the file shrinks to what it holds, and holds it" {
    const a = std.testing.allocator;
    for ([_]u32{ 0, 5 }) |big_every| {
        var mem = MemStorage.init(a);
        defer mem.deinit();
        const db = try Db.open(a, mem.storage(), .{});
        defer db.close();
        const want = try fillAndThin(db, 3, 20_000, 10, big_every);
        const r = try db.compact(.{});
        try std.testing.expect(!r.blocked_by_readers and !r.truncate_failed);
        try std.testing.expectEqual(want, try checkAll(db));
        const live = db.meta.page_count - db.meta.free_count;
        // Little is left free, and the file ends where the database does.
        try std.testing.expect(r.pages_after < r.pages_before / 3);
        try std.testing.expect(r.pages_after <= live + live / 16 + 32);
        try std.testing.expectEqual(r.pages_after * 4096, mem.bytes.items.len);
        // Still a working database, also after a reopen.
        var w = try db.beginWrite();
        try w.put("x", "xx");
        try w.commit();
        const again = try Db.open(a, mem.storage(), .{ .read_only = true });
        defer again.close();
        try std.testing.expectEqual(want + 1, try checkAll(again));
    }
}

test "compact: an open snapshot keeps its pages; the space comes back after it ends" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{ .cache_pages = 0 });
    defer db.close();
    const want = try fillAndThin(db, 4, 6000, 8, 9);
    var old = try db.beginRead();
    const r = try db.compact(.{ .max_pages = 200 });
    try std.testing.expect(r.blocked_by_readers);
    var c = old.cursor();
    var n: u64 = 0;
    var e = try c.first();
    while (e) |_| : (e = try c.next()) n += 1;
    c.deinit();
    try std.testing.expectEqual(want, n);
    old.end();
    const s = try db.compact(.{});
    try std.testing.expect(!s.blocked_by_readers and s.pages_after < r.pages_after);
    try std.testing.expectEqual(want, try checkAll(db));
}

test "compact: an empty and a full database are left as they are" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    _ = try db.compact(.{});
    const n = try fillAndThin(db, 5, 3000, 1, 7);
    const before = db.meta.page_count;
    const r = try db.compact(.{});
    try std.testing.expect(r.pages_after <= before);
    try std.testing.expectEqual(n, try checkAll(db));
}

/// A file whose branch pages all share their children: 200^12 paths in 14 pages.
fn sharedChildren(mem: *MemStorage, tree_txn: u64) !void {
    const st = mem.storage();
    const depth = 12;
    var buf: page.Page = undefined;
    var cell: [page.max_cell]u8 = undefined;
    for (0..depth) |d| {
        const no = 2 + d;
        page.initNode(&buf, if (d + 1 < depth) .branch else .leaf, no, tree_txn);
        if (d + 1 < depth) for (0..150) |i| {
            const key = [2]u8{ @intCast(i), 1 };
            _ = page.insertCell(&buf, i, page.buildBranchCell(&cell, if (i == 0) "" else &key, .{ .pgno = no + 1, .txn = tree_txn }));
        };
        page.seal(&buf);
        try st.write(&buf, no * page.size);
    }
    @memset(&buf, 0);
    page.initHeader(&buf, .freelist, 900, 7);
    page.setCount(&buf, 400);
    for (0..400) |i| page.setFreeAt(&buf, i, 100 + i);
    page.seal(&buf);
    try st.write(&buf, 900 * page.size);
    page.writeMeta(&buf, 1, .{ .txn = 7, .root = .{ .pgno = 2, .txn = tree_txn }, .free = .{ .pgno = 900, .txn = 7 }, .free_count = 400, .page_count = 1000, .entries = 1 });
    try st.write(&buf, page.size);
}

test "hostile file: shared children end as Corrupt, not as an endless walk" {
    const a = std.testing.allocator;
    {
        // Written by the last commit: open walks it.
        var mem = MemStorage.init(a);
        defer mem.deinit();
        try sharedChildren(&mem, 7);
        try std.testing.expectError(error.Corrupt, Db.open(a, mem.storage(), .{}));
    }
    // Written earlier: open does not look, compact does.
    var mem = MemStorage.init(a);
    defer mem.deinit();
    try sharedChildren(&mem, 3);
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    try std.testing.expectError(error.Corrupt, db.compact(.{}));
}

test "hostile file: metapages with ids or sizes near the integer limits are refused" {
    const a = std.testing.allocator;
    for ([_]page.Meta{
        .{ .txn = std.math.maxInt(u64) },
        .{ .txn = page.max_txn + 1 },
        .{ .txn = 5, .page_count = std.math.maxInt(u64) },
    }) |m| {
        var mem = MemStorage.init(a);
        defer mem.deinit();
        var buf: page.Page = undefined;
        page.writeMeta(&buf, 0, m);
        try mem.storage().write(&buf, 0);
        try mem.storage().truncate(16 * page.size);
        try std.testing.expectError(error.Corrupt, Db.open(a, mem.storage(), .{}));
    }
    // The last id that is still accepted leaves no room for another commit.
    var mem = MemStorage.init(a);
    defer mem.deinit();
    var buf: page.Page = undefined;
    page.writeMeta(&buf, 0, .{ .txn = page.max_txn });
    try mem.storage().write(&buf, 0);
    try std.testing.expectError(error.Corrupt, Db.open(a, mem.storage(), .{}));
}

test "recovery: a commit whose writer was killed before its sync is made durable first" {
    const a = std.testing.allocator;
    const SimBlockDevice = @import("sim.zig").SimBlockDevice;
    var seed: u64 = 0;
    while (seed < 300) : (seed += 1) {
        var dev = SimBlockDevice.init(a, seed);
        defer dev.deinit();
        {
            const db = try Db.open(a, dev.storage(), .{});
            defer db.close();
            for ([_][]const u8{ "one", "two" }) |v| {
                var w = try db.beginWrite();
                for (0..60) |i| {
                    var kb: [8]u8 = undefined;
                    try w.put(try std.fmt.bufPrint(&kb, "k{d}", .{i}), v);
                }
                // The second commit reaches the cache but not the medium.
                if (v[0] == 't') dev.lose_syncs = true;
                try w.commit();
            }
            dev.lose_syncs = false;
        }
        // The next process adopts it, and power fails somewhere in its open.
        dev.armPowerLoss(1 + seed % 3);
        if (Db.open(a, dev.storage(), .{})) |db| db.close() else |e| try std.testing.expectEqual(error.Io, e);
        const image = try dev.crashImage(.random);
        defer a.free(image);
        var after = try SimBlockDevice.initFromImage(a, seed, image);
        defer after.deinit();
        const db = try Db.open(a, after.storage(), .{});
        defer db.close();
        var r = try db.beginRead();
        defer r.end();
        const first = (try r.get("k0")).?[0];
        for (1..60) |i| {
            var kb: [8]u8 = undefined;
            try std.testing.expectEqual(first, (try r.get(try std.fmt.bufPrint(&kb, "k{d}", .{i}))).?[0]);
        }
    }
}
