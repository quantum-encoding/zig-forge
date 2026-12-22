//! Direct tests of the engine's behaviour (the fuzzer covers the random space).

const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const MemStorage = @import("storage.zig").MemStorage;
const file = @import("file.zig");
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

fn removeDb(path: []const u8) void {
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
