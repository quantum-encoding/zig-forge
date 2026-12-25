//! Files made to break the engine: every checksum is right, the structure is not. Each must
//! end in an error (or a harmless answer), in bounded time and memory. Also the few ways a
//! caller's ordinary input could.

const std = @import("std");
const T = std.testing;
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const Txn = db_mod.Txn;
const verify = @import("verify.zig");
const vector = @import("vector.zig");
const text = @import("text.zig");
const MemStorage = @import("storage.zig").MemStorage;
const share = @import("share.zig");
const locks_mod = @import("locks.zig");
const page = @import("page.zig");
const simlocks = @import("simlocks.zig");

const page_size = 4096;

fn wr(comptime I: type, p: []u8, at: usize, v: I) void {
    std.mem.writeInt(I, p[at..][0..@sizeOf(I)], v, .little);
}

/// A file image put together page by page.
const Image = struct {
    b: std.ArrayList(u8) = .empty,
    txn: u64 = 10,

    fn pageAt(im: *Image, no: usize) ![]u8 {
        const need = (no + 1) * page_size;
        if (im.b.items.len < need) {
            const old = im.b.items.len;
            try im.b.resize(T.allocator, need);
            @memset(im.b.items[old..], 0);
        }
        return im.b.items[no * page_size ..][0..page_size];
    }

    fn header(im: *Image, no: usize, kind: u8, n: u16) ![]u8 {
        const p = try im.pageAt(no);
        @memset(p, 0);
        p[4] = kind;
        wr(u16, p, 6, n);
        wr(u64, p, 8, no);
        wr(u64, p, 16, im.txn);
        return p;
    }

    /// A branch whose cells name `kids`, with the empty key first.
    fn branch(im: *Image, no: usize, kids: []const [2]u64, first_key: u8) !void {
        const p = try im.header(no, 2, @intCast(kids.len));
        var top: usize = page_size;
        for (kids, 0..) |k, i| {
            const klen: usize = if (i == 0) 0 else 2;
            top -= 18 + klen;
            wr(u16, p, 32 + 2 * i, @intCast(top));
            wr(u16, p, top, @intCast(klen));
            wr(u64, p, top + 2, k[0]);
            wr(u64, p, top + 10, k[1]);
            if (klen > 0) {
                p[top + 18] = first_key;
                p[top + 19] = @intCast(i);
            }
        }
        wr(u16, p, 24, @intCast(top));
        verify.reseal(im.b.items, no);
    }

    const Cell = struct { key: []const u8, value: []const u8 = "", big: ?struct { no: u64, txn: u64, len: u32 } = null };

    fn leaf(im: *Image, no: usize, cells: []const Cell) !void {
        const p = try im.header(no, 3, @intCast(cells.len));
        var top: usize = page_size;
        for (cells, 0..) |c, i| {
            top -= 7 + c.key.len + if (c.big != null) 16 else c.value.len;
            wr(u16, p, 32 + 2 * i, @intCast(top));
            wr(u16, p, top, @intCast(c.key.len));
            @memcpy(p[top + 7 ..][0..c.key.len], c.key);
            if (c.big) |x| {
                wr(u32, p, top + 2, x.len);
                p[top + 6] = 1;
                wr(u64, p, top + 7 + c.key.len, x.no);
                wr(u64, p, top + 15 + c.key.len, x.txn);
            } else {
                wr(u32, p, top + 2, @intCast(c.value.len));
                @memcpy(p[top + 7 + c.key.len ..][0..c.value.len], c.value);
            }
        }
        wr(u16, p, 24, @intCast(top));
        verify.reseal(im.b.items, no);
    }

    const MetaFields = struct { root: u64 = 0, free: u64 = 0, free_count: u64 = 0, page_count: u64, entries: u64 = 1 };

    /// Both slots, so that no commit before this one is there to fall back to.
    fn meta(im: *Image, f: MetaFields) !void {
        for (0..2) |slot| {
            const p = try im.header(slot, 1, 0);
            wr(u64, p, 16, im.txn - slot);
            @memcpy(p[32..40], "ZIGDBv1\x00");
            wr(u32, p, 40, 1);
            wr(u32, p, 44, page_size);
            wr(u64, p, 48, f.root);
            wr(u64, p, 56, if (f.root == 0) 0 else im.txn - slot);
            wr(u64, p, 64, f.free);
            wr(u64, p, 72, if (f.free == 0) 0 else im.txn - slot);
            wr(u64, p, 80, f.free_count);
            wr(u64, p, 88, f.page_count);
            wr(u64, p, 96, f.entries);
            verify.reseal(im.b.items, slot);
        }
    }

    fn open(im: *Image, mem: *MemStorage) !*Db {
        mem.* = .init(T.allocator);
        errdefer mem.deinit();
        try mem.bytes.appendSlice(T.allocator, im.b.items);
        return Db.open(T.allocator, mem.storage(), .{ .cache_pages = 16, .max_readers = 2 });
    }

    /// Open it, read it all both ways, then write all over it.
    fn abuse(im: *Image) !void {
        defer im.b.deinit(T.allocator);
        var mem: MemStorage = undefined;
        const db = im.open(&mem) catch |e| return e;
        defer mem.deinit();
        defer db.close();
        const a = use(db);
        const b = if (db.compact(.{})) |_| {} else |e| @as(anyerror!void, e);
        try a;
        try b;
    }

    fn use(db: *Db) !void {
        {
            var r = try db.beginRead();
            defer r.end();
            var c = r.cursorRaw();
            defer c.deinit();
            var e = try c.first();
            while (e != null) e = try c.next();
            e = try c.last();
            while (e != null) e = try c.prev();
        }
        var w = try db.beginWrite();
        errdefer w.abort();
        var v: [900]u8 = @splat('v');
        for (0..200) |i| {
            var kb: [8]u8 = undefined;
            const k = try std.fmt.bufPrint(&kb, "{d}", .{i * 7919 % 1000});
            try w.put(k, v[0 .. i * 37 % 900]);
            if (i % 3 == 0) _ = try w.delete(k);
        }
        try w.commit();
    }
};

test "hostile: many slots naming one cell" {
    var im: Image = .{};
    try im.leaf(2, &.{.{ .key = "\x00k", .value = &@as([900]u8, @splat('x')) }});
    const p = try im.pageAt(2);
    const off = std.mem.readInt(u16, p[32..34], .little);
    wr(u16, p, 6, 1500);
    for (0..1500) |i| wr(u16, p, 32 + 2 * i, off);
    verify.reseal(im.b.items, 2);
    try im.meta(.{ .root = 2, .page_count = 3 });
    try T.expectError(error.Corrupt, im.abuse());
}

test "hostile: overlapping cells, and dead space that does not add up" {
    for (0..2) |what| {
        var im: Image = .{};
        try im.leaf(2, &.{ .{ .key = "\x00a", .value = "0123456789012345678901234567890123456789" }, .{ .key = "\x00b", .value = "x" } });
        const p = try im.pageAt(2);
        if (what == 0) {
            // The second cell moves into the value of the first, sizes unchanged.
            const a = std.mem.readInt(u16, p[32..34], .little);
            const b = std.mem.readInt(u16, p[34..36], .little);
            std.mem.copyForwards(u8, p[a + 12 ..][0..10], p[b..][0..10]);
            wr(u16, p, 34, a + 12);
        } else wr(u16, p, 26, 4000);
        verify.reseal(im.b.items, 2);
        try im.meta(.{ .root = 2, .page_count = 3, .entries = 2 });
        try T.expectError(error.Corrupt, im.abuse());
    }
}

test "hostile: a value length that wraps round" {
    for ([_]u32{ std.math.maxInt(u32), std.math.maxInt(u32) - 8, 1 << 30, 4080 }) |len| {
        var im: Image = .{};
        try im.leaf(2, &.{.{ .key = "\x00a", .value = "0123456789" }});
        const p = try im.pageAt(2);
        wr(u32, p, std.mem.readInt(u16, p[32..34], .little) + 2, len);
        verify.reseal(im.b.items, 2);
        try im.meta(.{ .root = 2, .page_count = 3 });
        try T.expectError(error.Corrupt, im.abuse());
    }
}

test "hostile: a child named with the id of the next writer" {
    var im: Image = .{};
    try im.leaf(3, &.{.{ .key = "\x00a" }});
    // The open burns id 11, so the first write transaction is 12.
    try im.branch(2, &.{ .{ 3, 10 }, .{ 4, 12 } }, 'm');
    im.txn = 9; // the root itself is older, so opening does not look at it
    const p = try im.pageAt(2);
    wr(u64, p, 16, 9);
    verify.reseal(im.b.items, 2);
    im.txn = 10;
    try im.meta(.{ .root = 2, .page_count = 5 });
    for (0..2) |slot| {
        wr(u64, try im.pageAt(slot), 56, 9);
        verify.reseal(im.b.items, slot);
    }
    try T.expectError(error.Corrupt, im.abuse());
}

test "hostile: a tree that is really a graph is given up on soon" {
    // 12 levels of 100 pointers each to the same page below: 10^24 ways to the leaf.
    for ([_]u64{ 15, 1 << 40 }) |count| {
        var im: Image = .{};
        for (2..14) |no| {
            const kids: [100][2]u64 = @splat(.{ no + 1, 10 });
            try im.branch(no, &kids, 'b');
        }
        try im.leaf(14, &.{.{ .key = "\x00a" }});
        try im.meta(.{ .root = 2, .page_count = count });
        try T.expectError(error.Corrupt, im.abuse());
    }
}

test "hostile: the same graph written by older commits, so that only use finds it" {
    for ([_]bool{ false, true }) |empty| {
        var im: Image = .{ .txn = 5 };
        for (2..14) |no| {
            const kids: [100][2]u64 = @splat(.{ no + 1, 5 });
            try im.branch(no, &kids, 'b');
        }
        try im.leaf(14, if (empty) &.{} else &.{ .{ .key = "\x00a" }, .{ .key = "\x00c" } });
        im.txn = 10;
        try im.meta(.{ .root = 2, .page_count = 15 });
        for (0..2) |slot| {
            wr(u64, try im.pageAt(slot), 56, 5);
            verify.reseal(im.b.items, slot);
        }
        try T.expectError(error.Corrupt, im.abuse());
    }
}

test "hostile: a freelist that goes round, names a page twice or one in use" {
    for (0..3) |what| {
        var im: Image = .{};
        try im.leaf(2, &.{.{ .key = "\x00a" }});
        const n: u16 = 400;
        const p = try im.header(3, 5, n);
        for (0..n) |i| wr(u64, p, 32 + 8 * i, if (what == 1) 5 else if (what == 2) 2 else 4 + i);
        if (what == 0) wr(u64, p, 24, 3);
        verify.reseal(im.b.items, 3);
        try im.meta(.{ .root = 2, .free = 3, .free_count = n, .page_count = if (what == 0) 1 << 40 else 1000 });
        im.abuse() catch |e| {
            if (e != error.Corrupt) return e;
            continue;
        };
        return error.Accepted;
    }
}

test "hostile: counters at their ends" {
    {
        var im: Image = .{};
        try im.leaf(2, &.{.{ .key = "\x00a" }});
        try im.meta(.{ .root = 2, .page_count = 3, .entries = std.math.maxInt(u64) });
        try im.abuse();
    }
    // More pages than the file and the freelist account for: writing would leave a hole.
    var im: Image = .{};
    try im.leaf(2, &.{.{ .key = "\x00a" }});
    try im.meta(.{ .root = 2, .page_count = 1 << 50 });
    try T.expectError(error.Corrupt, im.abuse());
}

test "hostile: a value that claims a gigabyte is not given one" {
    var im: Image = .{ .txn = 5 };
    try im.leaf(2, &.{.{ .key = "\x00a", .big = .{ .no = 3, .txn = 5, .len = 1 << 30 } }});
    const p = try im.header(3, 4, 4064);
    p[40] = 1;
    verify.reseal(im.b.items, 3);
    im.txn = 10;
    try im.meta(.{ .root = 2, .page_count = 1 << 30 });
    for (0..2) |slot| {
        wr(u64, try im.pageAt(slot), 56, 5);
        verify.reseal(im.b.items, slot);
    }
    defer im.b.deinit(T.allocator);
    var mem = MemStorage.init(T.allocator);
    defer mem.deinit();
    try mem.bytes.appendSlice(T.allocator, im.b.items);
    var small = std.testing.FailingAllocator.init(T.allocator, .{});
    const db = try Db.open(small.allocator(), mem.storage(), .{ .cache_pages = 16, .read_only = true });
    defer db.close();
    var r = try db.beginRead();
    defer r.end();
    const before = small.allocated_bytes;
    try T.expectError(error.Corrupt, r.get("a"));
    try T.expect(small.allocated_bytes - before < 1 << 20);
}

fn fresh(mem: *MemStorage) !*Db {
    mem.* = .init(T.allocator);
    return Db.open(T.allocator, mem.storage(), .{ .cache_pages = 16 });
}

test "hostile: a document record with a term longer than any" {
    var mem: MemStorage = undefined;
    const db = try fresh(&mem);
    defer mem.deinit();
    defer db.close();
    var w = try db.beginWrite();
    defer w.abort();
    const name: [64]u8 = @splat('n');
    const ix = try text.Index.init(&name);
    try ix.add(&w, 7, "word");
    // The only record that begins with length 1, one term of 4 bytes: document 7.
    var key: [75]u8 = undefined;
    var c = w.cursorRaw();
    defer c.deinit();
    var e = try c.first();
    var found = false;
    while (e) |kv| : (e = try c.next()) if (kv.key.len == key.len and std.mem.startsWith(u8, kv.value, &.{ 1, 0, 0, 0, 1, 0, 0, 0, 4 })) {
        @memcpy(&key, kv.key);
        found = true;
    };
    try T.expect(found);
    var rec: [8 + 1 + 255 + 4]u8 = @splat('t');
    wr(u32, &rec, 0, 1);
    wr(u32, &rec, 4, 1);
    rec[8] = 255;
    try w.putRaw(&key, &rec);
    try T.expectError(error.Corrupt, ix.remove(&w, 7));
}

test "text: an update that fails part way cannot be committed" {
    // Every allocation in turn fails; what is then committed must still be one of the two.
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var mem = MemStorage.init(T.allocator);
        defer mem.deinit();
        var fa = std.testing.FailingAllocator.init(T.allocator, .{});
        const db = try Db.open(fa.allocator(), mem.storage(), .{ .cache_pages = 0 });
        defer db.close();
        const ix = try text.Index.init("t");
        var w = try db.beginWrite();
        try ix.add(&w, 1, "old words here");
        try w.commit();
        w = try db.beginWrite();
        try w.put("unrelated", "x");
        fa.fail_index = fa.alloc_index + fail;
        const done = if (ix.add(&w, 1, "new text of other words")) |_| true else |e| blk: {
            try T.expectEqual(error.OutOfMemory, e);
            break :blk false;
        };
        fa.fail_index = std.math.maxInt(usize);
        if (w.commit()) |_| {} else |e| try T.expectEqual(error.TxnFailed, e);
        var r = try db.beginRead();
        defer r.end();
        var hits: [4]text.Hit = undefined;
        const old = try ix.search(&r, "old", &hits);
        const new = try ix.search(&r, "new", &hits);
        const both = try ix.search(&r, "words", &hits);
        try T.expectEqual(@as(usize, 1), old + new);
        try T.expectEqual(@as(usize, 1), both);
        try T.expectEqual(@as(u64, 1), try ix.docCount(&r));
        if (done) break;
    }
    try T.expect(fail > 0);
}

test "hostile: a graph with nodes and no entry point" {
    var mem: MemStorage = undefined;
    const db = try fresh(&mem);
    defer mem.deinit();
    defer db.close();
    var w = try db.beginWrite();
    defer w.abort();
    const ix = try vector.Index.create(&w, "v", 2, .f32);
    try ix.add(&w, 1, &.{ 1, 0 });
    try ix.add(&w, 2, &.{ 0, 1 });
    try ix.enableAnn(&w, .{});
    var gc: @import("ann.zig").Config = .{ .params = (try ix.annParams(&w)).? };
    gc.entry = null;
    try ix.setAnn(&w, gc);
    try T.expectError(error.Corrupt, ix.remove(&w, 1));
}

test "vector: numbers at the ends of f32" {
    var mem: MemStorage = undefined;
    const db = try fresh(&mem);
    defer mem.deinit();
    defer db.close();
    var w = try db.beginWrite();
    defer w.abort();
    const tiny = std.math.floatTrueMin(f32);
    const q = try vector.Index.create(&w, "q", 3, .i8);
    try q.add(&w, 1, &.{ tiny, 0, -tiny });
    var hits: [3]vector.Hit = undefined;
    _ = try q.search(&w, &.{ 0, tiny, 0 }, .cosine, &hits);

    // A length that overflows has no direction to compare, and must not hide better matches.
    const f = try vector.Index.create(&w, "f", 2, .f32);
    try T.expectError(error.InvalidVector, f.add(&w, 1, &.{ 3e38, 3e38 }));
    try T.expectError(error.InvalidVector, f.search(&w, &.{ 3e38, 1 }, .cosine, &hits));
    // As a hostile file would have it.
    var kb: vector.KeyBuf = undefined;
    _ = &kb;
    try f.add(&w, 1, &.{ 1, 2 });
    try f.add(&w, 2, &.{ 0, 1 });
    var c = w.cursorRaw();
    defer c.deinit();
    var e = try c.first();
    var key: [64]u8 = undefined;
    var klen: usize = 0;
    while (e) |kv| : (e = try c.next()) if (kv.value.len == 12 and kv.key[kv.key.len - 1] == 1) {
        klen = kv.key.len;
        @memcpy(key[0..klen], kv.key);
    };
    try T.expect(klen > 0);
    const nan: u32 = @bitCast(std.math.nan(f32));
    var bad: [12]u8 = undefined;
    for (0..3) |i| wr(u32, &bad, 4 * i, nan);
    try w.putRaw(key[0..klen], &bad);
    try T.expectEqual(@as(usize, 1), try f.search(&w, &.{ 0, 1 }, .cosine, hits[0..1]));
    try T.expectEqual(@as(u64, 2), hits[0].id);
}

test "a value just read can be stored under another key" {
    var mem: MemStorage = undefined;
    const db = try fresh(&mem);
    defer mem.deinit();
    defer db.close();
    var w = try db.beginWrite();
    var kb: [500]u8 = undefined;
    for (0..3000) |i| {
        var v: [40]u8 = undefined;
        @memset(&v, @truncate(i));
        try w.put(try std.fmt.bufPrint(&kb, "k{d:0>5}", .{i}), &v);
    }
    try w.commit();
    var prng = std.Random.DefaultPrng.init(4);
    for (0..300) |round| {
        w = try db.beginWrite();
        const from = prng.random().uintLessThan(usize, 3000);
        const got = (try w.get(try std.fmt.bufPrint(&kb, "k{d:0>5}", .{from}))).?;
        var want: [40]u8 = undefined;
        @memcpy(&want, got);
        // Now and then a key so long that the value moves to a page of its own.
        const long = round % 3 == 0;
        @memset(&kb, 'z');
        const key = kb[0..if (long) 500 else 10];
        _ = try std.fmt.bufPrint(&kb, "k{d:0>5}", .{prng.random().uintLessThan(usize, 3000)});
        try w.put(key, got);
        try T.expectEqualSlices(u8, &want, (try w.get(key)).?);
        try w.commit();
    }
}

/// A lock file whose first reads catch the writer in the middle of a slot.
const TornLocks = struct {
    good: [locks_mod.state_size]u8,
    torn: u32,

    fn read(ctx: *anyopaque, buf: *[locks_mod.state_size]u8) locks_mod.Error!void {
        const s: *TornLocks = @ptrCast(@alignCast(ctx));
        buf.* = s.good;
        if (s.torn == 0) return;
        s.torn -= 1;
        buf[share.Record.size + 60] ^= 0xff;
    }
};

test "share: a record caught half written is read again" {
    var t: TornLocks = .{ .good = undefined, .torn = 2 };
    const old: share.Record = .{ .nonce = 9, .seq = 4, .txn = 8, .root = .{ .pgno = 4, .txn = 8 }, .entries = 3, .page_count = 12 };
    var new = old;
    new.seq = 7;
    new.txn = 11;
    t.good[0..share.Record.size].* = old.encode();
    t.good[share.Record.size..][0..share.Record.size].* = new.encode();
    var vt: locks_mod.Locks.VTable = undefined;
    vt.read = TornLocks.read;
    const r = (try share.Share.readAny(.{ .ctx = &t, .vtable = &vt })).?;
    try T.expectEqual(@as(u64, 11), r.txn);
    // A slot that stays torn is a writer's that died.
    t.torn = 1000;
    try T.expectEqual(@as(u64, 8), (try share.Share.readAny(.{ .ctx = &t, .vtable = &vt })).?.txn);
}

test "one write transaction per handle, and a wait for it that ends" {
    const a = std.testing.allocator;
    var mem = MemStorage.init(a);
    defer mem.deinit();
    var kernel: simlocks.Kernel = .init(a, 1);
    defer kernel.deinit();
    var proc: simlocks.Proc = .spawn(&kernel, mem.storage());
    for ([_]bool{ false, true }) |shared| {
        const db = if (shared) try Db.openLocked(a, proc.storage(), proc.locks(), .{}) else try Db.open(a, mem.storage(), .{});
        defer db.close();
        var w = try db.beginWrite();
        try std.testing.expectError(error.WriterActive, db.beginWrite());
        const from = kernel.clock_ns;
        try std.testing.expectError(error.WriterActive, db.beginWriteWait(20));
        const waited = kernel.clock_ns - from;
        if (shared) try std.testing.expect(waited >= 20 * std.time.ns_per_ms and waited <= 21 * std.time.ns_per_ms);
        try w.put("k", "v");
        try w.commit();
        var again = try db.beginWriteWait(0);
        again.abort();
    }
}

test "transaction ids end before their range does" {
    const a = std.testing.allocator;
    const last = page.max_txn - 2;
    for ([_]u64{ last - 3, last - 2, last - 1, last }) |txn| {
        var mem = MemStorage.init(a);
        defer mem.deinit();
        var buf: page.Page = undefined;
        for (0..2) |slot| {
            page.writeMeta(&buf, slot, .{ .txn = txn - slot, .root = page.Ptr.none, .free = page.Ptr.none, .free_count = 0, .page_count = 2, .entries = 0 });
            try mem.storage().write(&buf, slot * page.size);
        }
        {
            const r = try Db.open(a, mem.storage(), .{ .read_only = true });
            r.close();
        }
        // A reader first: the writer then takes the next id over from it.
        {
            var copy = MemStorage.init(a);
            defer copy.deinit();
            for (0..2) |slot| {
                try mem.storage().read(&buf, slot * page.size);
                try copy.storage().write(&buf, slot * page.size);
            }
            var kernel: simlocks.Kernel = .init(a, 1);
            defer kernel.deinit();
            var p1: simlocks.Proc = .spawn(&kernel, copy.storage());
            var p2: simlocks.Proc = .spawn(&kernel, copy.storage());
            const reader = try Db.openLocked(a, p1.storage(), p1.locks(), .{ .read_only = true });
            defer reader.close();
            const writer = try Db.openLocked(a, p2.storage(), p2.locks(), .{});
            defer writer.close();
            if (txn == last - 3) {
                var w = try writer.beginWrite();
                w.abort();
            } else {
                try std.testing.expectError(error.Corrupt, writer.beginWrite());
                // With no id left, nothing is written.
                if (txn == last) try std.testing.expectEqualSlices(u8, mem.bytes.items, copy.bytes.items);
            }
        }
        if (txn == last) {
            try std.testing.expectError(error.Corrupt, Db.open(a, mem.storage(), .{}));
            continue;
        }
        const db = try Db.open(a, mem.storage(), .{}); // takes one id
        defer db.close();
        for (txn + 1..last) |_| {
            var w = try db.beginWrite();
            try w.put("k", "v");
            try w.commit();
        }
        try std.testing.expectError(error.Corrupt, db.beginWrite());
    }
}

/// The newest commit (id 10) breaks at most one rule of SPEC section 5; the one before it is an
/// empty database. Twelve pages in the file, eight of them the database's.
const Newest = enum {
    sound,
    root_past_count,
    root_is_a_metapage,
    root_from_later,
    free_past_count,
    free_is_a_metapage,
    free_from_later,
    free_next_past_count,
    free_count_low,
    free_count_without_list,
    old_child_past_count,
    old_value_past_count,
    value_page_of_wrong_length,
    value_page_torn,
    value_past_the_file,
    too_deep,
};

test "recovery: a commit that breaks one rule is passed over for the one before" {
    for (std.enums.values(Newest)) |what| {
        var im: Image = .{};
        defer im.b.deinit(T.allocator);
        var m: page.Meta = .{ .txn = 10, .root = .{ .pgno = 2, .txn = 10 }, .free = .{ .pgno = 3, .txn = 10 }, .free_count = 1, .page_count = 8, .entries = 1 };
        _ = try im.pageAt(43);
        for ([_]usize{ 2, 9 }) |no| try im.leaf(no, &.{.{ .key = "\x00k", .value = "v" }});
        for ([_]usize{ 3, 10 }) |no| {
            const f = try im.header(no, 5, 1);
            wr(u64, f, 24, if (what == .free_next_past_count and no == 3) 10 else 0);
            wr(u64, f, 32, 4);
            verify.reseal(im.b.items, no);
        }
        switch (what) {
            .sound => {},
            .root_past_count => m.root.pgno = 9,
            .root_is_a_metapage => m.root = .{ .pgno = 1, .txn = 9 },
            .root_from_later, .free_from_later => {
                im.txn = 11;
                if (what == .root_from_later) {
                    try im.leaf(2, &.{.{ .key = "\x00k", .value = "v" }});
                    m.root.txn = 11;
                } else {
                    const f = try im.header(3, 5, 1);
                    wr(u64, f, 32, 4);
                    verify.reseal(im.b.items, 3);
                    m.free.txn = 11;
                }
                im.txn = 10;
            },
            .free_past_count => m.free.pgno = 10,
            .free_is_a_metapage => m.free = .{ .pgno = 1, .txn = 9 },
            .free_next_past_count => m.free_count = 2,
            .free_count_low => m.free_count = 0,
            .free_count_without_list => m.free = page.Ptr.none,
            // Pages of earlier commits are not read, but they are inside the database.
            .old_child_past_count => try im.branch(2, &.{ .{ 9, 5 }, .{ 9, 6 } }, 'k'),
            .old_value_past_count => try im.leaf(2, &.{.{ .key = "\x00k", .big = .{ .no = 7, .txn = 5, .len = 5000 } }}),
            .value_page_of_wrong_length => {
                const v = try im.header(5, 4, 100);
                v[40] = 1;
                verify.reseal(im.b.items, 5);
                try im.leaf(2, &.{.{ .key = "\x00k", .big = .{ .no = 5, .txn = 10, .len = 101 } }});
            },
            .value_page_torn => {
                const v = try im.header(5, 4, 100);
                verify.reseal(im.b.items, 5);
                v[40] = 1;
                try im.leaf(2, &.{.{ .key = "\x00k", .big = .{ .no = 5, .txn = 10, .len = 100 } }});
            },
            .value_past_the_file => {
                m.page_count = 1000;
                try im.leaf(2, &.{.{ .key = "\x00k", .big = .{ .no = 5, .txn = 10, .len = 500 * 4064 } }});
            },
            .too_deep => {
                m.page_count = 44;
                m.free = page.Ptr.none;
                m.free_count = 0;
                for (2..43) |no| try im.branch(no, &.{.{ no + 1, 10 }}, 'k');
                try im.leaf(43, &.{.{ .key = "\x00k", .value = "v" }});
            },
        }
        page.writeMeta((try im.pageAt(0))[0..page_size], 0, m);
        page.writeMeta((try im.pageAt(1))[0..page_size], 1, .{ .txn = 9, .root = page.Ptr.none, .free = page.Ptr.none, .free_count = 0, .page_count = 2, .entries = 0 });
        for ([_]bool{ true, false }) |read_only| {
            var mem = MemStorage.init(T.allocator);
            defer mem.deinit();
            try mem.bytes.appendSlice(T.allocator, im.b.items);
            const db = try Db.open(T.allocator, mem.storage(), .{ .read_only = read_only });
            defer db.close();
            errdefer std.debug.print("{t}\n", .{what});
            try T.expectEqual(@as(u64, if (what == .sound) 10 else 9), db.recovery.txn);
            try T.expectEqual(what != .sound, db.recovery.fell_back);
            var r = try db.beginRead();
            defer r.end();
            try T.expectEqual(what == .sound, (try r.get("k")) != null);
        }
    }
}

test "a longer file without the magic is not a database; with it, it is a damaged one" {
    for ([_]bool{ false, true }) |magic| for ([_]bool{ false, true }) |read_only| {
        var mem = MemStorage.init(T.allocator);
        defer mem.deinit();
        try mem.bytes.resize(T.allocator, 3 * page_size);
        @memset(mem.bytes.items, 'x');
        if (magic) @memcpy(mem.bytes.items[page_size + 32 ..][0..8], "ZIGDBv1\x00");
        const before = try T.allocator.dupe(u8, mem.bytes.items);
        defer T.allocator.free(before);
        try T.expectError(if (magic) error.Corrupt else error.NotADatabase, Db.open(T.allocator, mem.storage(), .{ .read_only = read_only }));
        try T.expectEqualSlices(u8, before, mem.bytes.items);
    };
}

/// Pages of a commit long past (id 5), with at most one thing wrong. Opening does not read
/// the tree's or the values'; the free list it does.
const Older = enum {
    sound,
    list_goes_round,
    list_past_count,
    list_torn,
    list_names_a_metapage,
    list_names_the_page_past_the_end,
    list_shorter_than_counted,
    leaf_from_elsewhere,
    leaf_of_another_commit,
    value_torn,
    value_shorter_than_its_key_says,
    keys_descend,
    deep,

    fn atOpen(o: Older) bool {
        return switch (o) {
            .sound, .leaf_from_elsewhere, .leaf_of_another_commit, .value_torn, .value_shorter_than_its_key_says, .keys_descend, .deep => false,
            else => true,
        };
    }
};

test "a damaged page of an older commit is an error when it is read" {
    for (std.enums.values(Older)) |what| {
        errdefer std.debug.print("{t}\n", .{what});
        var im: Image = .{ .txn = 5 };
        defer im.b.deinit(T.allocator);
        var m: page.Meta = .{ .txn = 10, .root = .{ .pgno = 2, .txn = 5 }, .free = .{ .pgno = 3, .txn = 5 }, .free_count = 1, .page_count = 8, .entries = 1 };
        _ = try im.pageAt(51);
        const value = try im.header(5, 4, 100);
        verify.reseal(im.b.items, 5);
        try im.leaf(2, &.{.{ .key = "\x00k", .big = .{ .no = 5, .txn = 5, .len = if (what == .value_shorter_than_its_key_says) 101 else 100 } }});
        for ([_]usize{ 3, 10 }) |no| {
            const f = try im.header(no, 5, 1);
            if (no == 3) wr(u64, f, 24, switch (what) {
                .list_goes_round => 3,
                .list_past_count => 10,
                else => 0,
            });
            wr(u64, f, 32, switch (what) {
                .list_names_a_metapage => 1,
                .list_names_the_page_past_the_end => 8,
                else => 4,
            });
            verify.reseal(im.b.items, no);
            if (what == .list_torn) f[4000] ^= 1;
        }
        switch (what) {
            .list_past_count, .list_shorter_than_counted => m.free_count = 2,
            .leaf_from_elsewhere => {
                wr(u64, try im.pageAt(2), 8, 6);
                verify.reseal(im.b.items, 2);
            },
            .leaf_of_another_commit => {
                wr(u64, try im.pageAt(2), 16, 6);
                verify.reseal(im.b.items, 2);
            },
            .value_torn => value[40] ^= 1,
            .keys_descend => try im.leaf(2, &.{ .{ .key = "\x00m" }, .{ .key = "\x00k" }, .{ .key = "\x00a" } }),
            .deep => {
                // Free pages below and past it, enough that compacting sets out.
                const f = try im.header(3, 5, 74);
                for (0..74) |i| wr(u64, f, 32 + 8 * i, if (i < 6) 4 + i else 46 + i);
                verify.reseal(im.b.items, 3);
                m.free_count = 74;
                m.page_count = 120;
                for (10..51) |no| try im.branch(if (no == 10) 2 else no, &.{.{ no + 1, 5 }}, 'k');
                try im.leaf(51, &.{.{ .key = "\x00k", .value = "v" }});
            },
            else => {},
        }
        page.writeMeta((try im.pageAt(0))[0..page_size], 0, m);
        m.txn = 9;
        page.writeMeta((try im.pageAt(1))[0..page_size], 1, m);
        for ([_]bool{ true, false }) |read_only| {
            var mem = MemStorage.init(T.allocator);
            defer mem.deinit();
            try mem.bytes.appendSlice(T.allocator, im.b.items);
            const opened = Db.open(T.allocator, mem.storage(), .{ .read_only = read_only });
            if (what.atOpen()) {
                try T.expectError(error.Corrupt, opened);
                try T.expectEqualSlices(u8, im.b.items, mem.bytes.items);
                continue;
            }
            const db = try opened;
            defer db.close();
            var r = try db.beginRead();
            defer r.end();
            var c = r.cursor();
            defer c.deinit();
            if (what == .sound) {
                try T.expectEqual(@as(usize, 100), (try r.get("k")).?.len);
                try T.expectEqual(@as(usize, 100), (try c.first()).?.value.len);
            } else {
                var raw = r.cursorRaw();
                defer raw.deinit();
                try T.expectError(error.Corrupt, raw.first());
                try T.expectError(error.Corrupt, raw.last());
                if (what == .keys_descend) continue;
                try T.expectError(error.Corrupt, c.first());
                try T.expectError(error.Corrupt, r.get("k"));
                try T.expectError(error.Corrupt, c.seek("k"));
                if (read_only or what == .value_torn or what == .value_shorter_than_its_key_says) continue;
                {
                    var w = try db.beginWrite();
                    defer w.abort();
                    try T.expectError(error.Corrupt, w.put("k", "v"));
                }
                if (what == .deep) try T.expectError(error.Corrupt, db.compact(.{}));
            }
        }
    }
}

test "a free list that names a page twice is never committed on" {
    // Few pages: the transaction is handed both. Many: it leaves both in the list.
    for ([_]u16{ 2, 40 }) |n| {
        var im: Image = .{};
        defer im.b.deinit(T.allocator);
        _ = try im.pageAt(59);
        try im.leaf(2, &.{.{ .key = "\x00a" }});
        const f = try im.header(3, 5, n);
        for (0..n) |i| wr(u64, f, 32 + 8 * i, 4 + (i -| 1));
        verify.reseal(im.b.items, 3);
        try im.meta(.{ .root = 2, .free = 3, .free_count = n, .page_count = 60 });
        var mem = MemStorage.init(T.allocator);
        defer mem.deinit();
        try mem.bytes.appendSlice(T.allocator, im.b.items);
        const db = try Db.open(T.allocator, mem.storage(), .{});
        defer db.close();
        var w = try db.beginWrite();
        defer w.abort();
        const result = for (0..if (n == 2) 3000 else 1) |i| {
            var kb: [8]u8 = undefined;
            w.put(try std.fmt.bufPrint(&kb, "{d}", .{i}), "some value") catch |e| break e;
        } else w.commit();
        try T.expectError(error.Corrupt, result);
    }
}

test "ann: each rule of a graph's records, one at a time" {
    const ann = @import("ann.zig");
    const none = 0xff;
    const configs = [_]struct { b: [5]u8, sane: bool = false }{
        .{ .b = .{ 1, 2, 2, 0, none }, .sane = true },
        .{ .b = .{ 1, 32, 0, 16, ann.max_layer }, .sane = true },
        .{ .b = .{ 0, 2, 2, 0, none } },
        .{ .b = .{ 2, 2, 2, 0, none } },
        .{ .b = .{ 1, 1, 2, 0, none } },
        .{ .b = .{ 1, 33, 64, 0, none } },
        .{ .b = .{ 1, 4, 3, 0, none } },
        .{ .b = .{ 1, 4, 1, 16, none } },
        .{ .b = .{ 1, 2, 2, 0, ann.max_layer + 1 } },
    };
    for (configs) |c| {
        var b: [ann.Config.size]u8 = @splat(0);
        b[0..5].* = c.b;
        if (c.sane) _ = try ann.Config.decode(&b) else try T.expectError(error.Corrupt, ann.Config.decode(&b));
    }

    var mem: MemStorage = undefined;
    const db = try fresh(&mem);
    defer mem.deinit();
    defer db.close();
    // Layers, then for each a count and that many ids. Two links at most, four on layer 0.
    const id: [8]u8 = .{ 2, 0, 0, 0, 0, 0, 0, 0 };
    const nodes = [_]struct { b: []const u8, sane: bool = false }{
        .{ .b = &[_]u8{ 0, 1 } ++ id, .sane = true },
        .{ .b = &[_]u8{ 0, 4 } ++ id ++ id ++ id ++ id, .sane = true },
        .{ .b = &[_]u8{ ann.max_layer, 1 } ++ id ++ @as([ann.max_layer]u8, @splat(0)), .sane = true },
        .{ .b = &.{} },
        .{ .b = &[_]u8{ ann.max_layer + 1, 1 } ++ id ++ @as([ann.max_layer + 1]u8, @splat(0)) },
        .{ .b = &[_]u8{ 0, 5 } ++ id ++ id ++ id ++ id ++ id },
        .{ .b = &[_]u8{ 1, 0, 3 } ++ id ++ id ++ id },
        .{ .b = &[_]u8{ 0, 2 } ++ id },
        .{ .b = &[_]u8{ 1, 1 } ++ id },
        .{ .b = &[_]u8{ 0, 1 } ++ id ++ .{0} },
    };
    for (nodes) |n| {
        var w = try db.beginWrite();
        defer w.abort();
        const ix = try vector.Index.create(&w, "v", 2, .f32);
        try ix.add(&w, 1, &.{ 1, 0 });
        try ix.enableAnn(&w, .{ .m = 2, .ef_construction = 10 });
        try ix.add(&w, 2, &.{ 0, 1 });
        // The search starts at a sound node 1 and goes on to node 2.
        var gc: ann.Config = .{ .params = (try ix.annParams(&w)).? };
        gc.entry = .{ .id = 1, .level = 0 };
        try ix.setAnn(&w, gc);
        for (1..3) |k| {
            var kb: vector.KeyBuf = undefined;
            try w.putRaw(vector.nodeKey(&kb, "v", k), if (k == 1) nodes[0].b else n.b);
        }
        var hits: [2]vector.Hit = undefined;
        errdefer std.debug.print("{any}\n", .{n.b});
        const got = ix.searchAnn(&w, &.{ 1, 0 }, 10, &hits);
        if (n.sane) _ = try got else try T.expectError(error.Corrupt, got);
    }
}

test "vector: each rule of the stored records, one at a time" {
    var mem: MemStorage = undefined;
    const db = try fresh(&mem);
    defer mem.deinit();
    defer db.close();
    // Dimension 2, f32, one vector.
    const sound = [_]u8{ 2, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
    const configs = [_]struct { v: []const u8, sane: bool = false }{
        .{ .v = &sound, .sane = true },
        .{ .v = &([_]u8{0} ++ sound[1..].*) },
        .{ .v = &([_]u8{ 0, 64, 0, 0 } ++ sound[4..].*), .sane = true }, // 16384, the most
        .{ .v = &([_]u8{ 1, 64, 0, 0 } ++ sound[4..].*) },
        .{ .v = &(sound[0..4].* ++ .{0} ++ sound[5..].*) },
        .{ .v = &(sound[0..4].* ++ .{3} ++ sound[5..].*) },
        .{ .v = sound[0..12] },
        .{ .v = &(sound ++ .{0}) },
        .{ .v = &.{} },
    };
    for (configs) |c| {
        var w = try db.beginWrite();
        defer w.abort();
        var kb: vector.KeyBuf = undefined;
        try w.putRaw(vector.configKey(&kb, "v"), c.v);
        errdefer std.debug.print("{any}\n", .{c.v});
        if (c.sane) try T.expect((try vector.Index.open(&w, "v")) != null) else try T.expectError(error.Corrupt, vector.Index.open(&w, "v"));
    }
    for ([_]usize{ 11, 12, 13 }) |len| {
        var w = try db.beginWrite();
        defer w.abort();
        const ix = try vector.Index.create(&w, "v", 2, .f32);
        try ix.add(&w, 1, &.{ 1, 0 });
        var kb: vector.KeyBuf = undefined;
        const bytes: [13]u8 = @splat(0);
        try w.putRaw(vector.vectorKey(&kb, "v", 1), bytes[0..len]);
        var hits: [1]vector.Hit = undefined;
        var out: [2]f32 = undefined;
        if (len == 12) {
            _ = try ix.search(&w, &.{ 1, 0 }, .cosine, &hits);
            try T.expect(try ix.get(&w, 1, &out));
            try T.expect((try ix.rawVector(&w, 1)) != null);
        } else {
            try T.expectError(error.Corrupt, ix.search(&w, &.{ 1, 0 }, .cosine, &hits));
            try T.expectError(error.Corrupt, ix.get(&w, 1, &out));
            try T.expectError(error.Corrupt, ix.rawVector(&w, 1));
        }
    }
}

test "ann: the check of a graph finds each kind of damage" {
    const ann = @import("ann.zig");
    const Damage = enum { none, entry_level, link_twice, link_to_itself, node_gone, node_too_many, count_wrong };
    for (std.enums.values(Damage)) |what| {
        var mem: MemStorage = undefined;
        const db = try fresh(&mem);
        defer mem.deinit();
        defer db.close();
        var w = try db.beginWrite();
        defer w.abort();
        const ix = try vector.Index.create(&w, "v", 2, .f32);
        try ix.add(&w, 1, &.{ 1, 0 });
        try ix.add(&w, 2, &.{ 0, 1 });
        try ix.enableAnn(&w, .{ .m = 2, .ef_construction = 10 });
        var gc: ann.Config = .{ .params = (try ix.annParams(&w)).? };
        gc.entry = .{ .id = 1, .level = if (what == .entry_level) 1 else 0 };
        try ix.setAnn(&w, gc);
        const id1: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
        const id2: [8]u8 = .{ 2, 0, 0, 0, 0, 0, 0, 0 };
        var kb: vector.KeyBuf = undefined;
        try w.putRaw(vector.nodeKey(&kb, "v", 1), switch (what) {
            .link_twice => &([_]u8{ 0, 2 } ++ id2 ++ id2),
            .link_to_itself => &([_]u8{ 0, 2 } ++ id2 ++ id1),
            .node_gone => &.{ 0, 0 }, // nothing leads to the missing one
            else => &([_]u8{ 0, 1 } ++ id2),
        });
        try w.putRaw(vector.nodeKey(&kb, "v", 2), &([_]u8{ 0, 1 } ++ id1));
        switch (what) {
            .node_gone => _ = try w.deleteRaw(vector.nodeKey(&kb, "v", 2)),
            .node_too_many => try w.putRaw(vector.nodeKey(&kb, "v", 3), &([_]u8{ 0, 1 } ++ id1)),
            .count_wrong => {
                var v: [64]u8 = undefined;
                const old = (try w.getRaw(vector.configKey(&kb, "v"))).?;
                @memcpy(v[0..old.len], old);
                v[5] = 3;
                try w.putRaw(vector.configKey(&kb, "v"), v[0..old.len]);
            },
            else => {},
        }
        errdefer std.debug.print("{t}\n", .{what});
        const got = ix.checkAnn(&w);
        if (what == .none) _ = try got else try T.expectError(error.Corrupt, got);
        if (what == .entry_level) {
            var hits: [1]vector.Hit = undefined;
            try T.expectError(error.Corrupt, ix.searchAnn(&w, &.{ 1, 0 }, 10, &hits));
        }
    }
}
