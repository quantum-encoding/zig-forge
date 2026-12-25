//! Records that anyone may have written, under page checksums that are right: refused or read,
//! never a crash, a hang or a read out of bounds. zig_db's own tests cover damaged pages.
const std = @import("std");
const zs = @import("zig_search");
const zdb = @import("zig_db");
const common = @import("common.zig");
const a = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;

const Record = struct { key: []u8, value: []u8 };

fn collect(arena: std.mem.Allocator, txn: *zdb.Txn) ![]Record {
    var out: std.ArrayList(Record) = .empty;
    var cur = txn.cursorRaw();
    defer cur.deinit();
    var e = try cur.first();
    while (e) |kv| : (e = try cur.next()) try out.append(arena, .{ .key = try arena.dupe(u8, kv.key), .value = try arena.dupe(u8, kv.value) });
    return out.items;
}

/// Everything an owner might do with the index. Errors are fine.
fn use(txn: *zdb.Txn, rnd: std.Random) !void {
    const ix = zs.Index.open(txn, "x") catch return orelse return;
    _ = zs.check(&ix, txn, a) catch |e| if (e == error.OutOfMemory) return e;
    var hits: [20]zs.Hit = undefined;
    for ([_][]const u8{ "co", "co di fu", "\"co di\"", "c*", "\"co d\"*", "+co +di -fu", "*", "-co", "(co AND di) OR (fu AND ga)" }) |q| {
        const n = zs.find(&ix, txn, a, q, .{}, &hits) catch |e| {
            if (e == error.OutOfMemory) return e;
            continue;
        };
        for (hits[0..n]) |h| _ = ix.keyOf(txn, h.doc) catch {};
    }
    if (zs.Vectors.open(&ix, txn) catch null) |v| {
        const q = [4]f32{ 0.5, -0.1, 0.3, 0.2 };
        for ([_]bool{ true, false }) |exact| _ = v.top(txn, a, &q, .{ .exact = exact, .ef = 20 }, &hits) catch |e| if (e == error.OutOfMemory) return e;
        var both: [10]zs.hybrid.Hit = undefined;
        _ = zs.hybrid.find(&ix, &v, txn, a, "co di", &q, .{}, &both) catch |e| if (e == error.OutOfMemory) return e;
    }
    var w = zs.Writer.init(ix, txn, a, .{ .memory = 3000 }) catch return;
    defer w.deinit();
    var fields: [zs.index.max_fields][]const u8 = @splat("co di co fu ga");
    for (0..12) |_| {
        var kb: [8]u8 = undefined;
        const key = try std.fmt.bufPrint(&kb, "{d}", .{rnd.uintLessThan(u32, 330)});
        if (rnd.boolean()) {
            _ = w.delete(key) catch return;
        } else {
            _ = w.put(key, fields[0..ix.field_count]) catch return;
            if (w.vectors != null) _ = w.setVector(key, &.{ rnd.float(f32), 0.5, 0.1, rnd.float(f32) }) catch return;
        }
    }
    w.finish() catch return;
}

fn damage(rnd: std.Random, arena: std.mem.Allocator, r: Record, other: Record) ![]const u8 {
    if (r.value.len == 0) return "x";
    const v = try arena.dupe(u8, r.value);
    switch (rnd.uintLessThan(u8, 7)) {
        0 => v[rnd.uintLessThan(usize, v.len)] ^= @as(u8, 1) << rnd.int(u3),
        1 => v[rnd.uintLessThan(usize, @min(v.len, 12))] = rnd.int(u8),
        2 => return v[0..rnd.uintLessThan(usize, v.len)],
        3 => return std.mem.concat(arena, u8, &.{ v, v[0..rnd.uintAtMost(usize, v.len)] }),
        4 => return other.value,
        5 => rnd.bytes(v[rnd.uintLessThan(usize, v.len)..]),
        else => @memset(v[rnd.uintLessThan(usize, v.len)..][0..1], 0xFF),
    }
    return v;
}

pub fn round(seed: u64, records: []const Record) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    for (records) |r| try txn.putRaw(r.key, r.value);
    for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| {
        const r = records[rnd.uintLessThan(usize, records.len)];
        const o = records[rnd.uintLessThan(usize, records.len)];
        switch (rnd.uintLessThan(u8, 8)) {
            0 => _ = try txn.deleteRaw(r.key),
            1 => try txn.putRaw(o.key, r.value),
            2 => {
                const k = try arena.dupe(u8, r.key);
                k[rnd.intRangeLessThan(usize, 3, k.len)] = rnd.int(u8);
                try txn.putRaw(k, r.value);
            },
            else => try txn.putRaw(r.key, try damage(rnd, arena, r, o)),
        }
    }
    try use(&txn, rnd);
}

/// The records of a small index with all kinds of them.
pub fn sample(arena: std.mem.Allocator) ![]const Record {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    defer txn.abort();
    const ix = try zs.Index.create(&txn, "x", .{ .fields = &.{ "a", "b" } });
    const v = try zs.Vectors.create(&ix, &txn, .{ .dim = 4, .metric = .dot, .max_norm = 2 });
    try v.enableGraph(&txn, .{ .m = 4, .ef_construction = 16 });
    var w = try zs.Writer.init(ix, &txn, a, .{});
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(99);
    for (0..300) |i| {
        const t = try common.text(prng.random(), arena, 12, 12);
        const key = try std.fmt.allocPrint(arena, "{d}", .{i});
        _ = try w.put(key, &.{ t, "co di" });
        const rnd = prng.random();
        if (i % 2 == 0) _ = try w.setVector(key, &.{ rnd.float(f32), rnd.float(f32), -rnd.float(f32), rnd.float(f32) });
    }
    try w.finish();
    return collect(arena, &txn);
}

test "hostile: damaged records" {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const records = try sample(arena_state.allocator());
    for (0..2500) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try round(seed, records);
    }
}

/// The file of a small index.
pub fn sampleFile(gpa: std.mem.Allocator, records: []const Record) ![]u8 {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    errdefer txn.abort();
    for (records) |r| try txn.putRaw(r.key, r.value);
    try txn.commit();
    return gpa.dupe(u8, mem.bytes.items);
}

/// Damage pages and make their checksums right again: then the tree lies as well, about the
/// order of its keys or the pages below.
pub fn fileRound(seed: u64, file: []const u8) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    try mem.bytes.appendSlice(a, file);
    const bytes = mem.bytes.items;
    const size = 4096;
    for (0..rnd.intRangeAtMost(usize, 1, 3)) |_| {
        const page = bytes[rnd.intRangeLessThan(usize, 2, bytes.len / size) * size ..][0..size];
        const at = rnd.intRangeLessThan(usize, 4, size);
        switch (rnd.uintLessThan(u8, 4)) {
            0 => page[at] ^= @as(u8, 1) << rnd.int(u3),
            1 => page[at] = rnd.int(u8),
            // Keys out of order: swap two slots or many.
            2 => {
                const n = @max(1, @min(500, std.mem.readInt(u16, page[6..8], .little)));
                for (0..if (rnd.boolean()) 1 else n) |_|
                    std.mem.swap([2]u8, page[32 + 2 * rnd.uintLessThan(usize, n) ..][0..2], page[32 + 2 * rnd.uintLessThan(usize, n) ..][0..2]);
            },
            else => {
                const n = rnd.intRangeAtMost(usize, 1, 64);
                const from = rnd.uintLessThan(usize, size - n);
                const to = rnd.intRangeLessThan(usize, 32, size - n);
                std.mem.copyForwards(u8, page[to..][0..n], page[from..][0..n]);
            },
        }
        std.mem.writeInt(u32, page[0..4], zdb.crc32c.checksum(page[4..]), .little);
    }
    const db = zdb.Db.open(a, mem.storage(), .{}) catch return;
    defer db.close();
    var txn = db.beginWrite() catch return;
    defer txn.abort();
    try use(&txn, rnd);
}

/// An index of two words, often repeated, in every document: a term's blocks fill several leaves.
fn blocksFile(gpa: std.mem.Allocator) ![]u8 {
    var mem = zdb.MemStorage.init(a);
    defer mem.deinit();
    const db = try zdb.Db.open(a, mem.storage(), .{});
    defer db.close();
    var txn = try db.beginWrite();
    errdefer txn.abort();
    const ix = try zs.Index.create(&txn, "x", .{ .fields = &.{"a"} });
    var w = try zs.Writer.init(ix, &txn, a, .{});
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const words = comptime blk: {
        var t: [60 * 6]u8 = undefined;
        for (0..60) |i| t[i * 6 ..][0..6].* = "co di ".*;
        break :blk t;
    };
    var kb: [8]u8 = undefined;
    for (0..block_docs) |i| {
        // Words of one document only, for searches that jump right to it.
        var rare: [16]u8 = undefined;
        _ = try w.put(try std.fmt.bufPrint(&kb, "{d}", .{i}), &.{if (i % 8 == 0) try std.fmt.bufPrint(&rare, "co di z{d}", .{i}) else words[0 .. 6 * prng.random().intRangeAtMost(usize, 1, 60)]});
    }
    try w.finish();
    try txn.commit();
    return gpa.dupe(u8, mem.bytes.items);
}

const block_docs = 8000;

test "hostile: blocks out of order" {
    const file = try blocksFile(a);
    defer a.free(file);
    const size = 4096;
    var leaves: std.ArrayList(usize) = .empty;
    defer leaves.deinit(a);
    for (2..file.len / size) |i| {
        const page = file[i * size ..][0..size];
        if (page[4] == 3 and std.mem.indexOf(u8, page, "\x03\x01xp\x00") != null) try leaves.append(a, i * size);
    }
    try std.testing.expect(leaves.items.len >= 6);
    for (0..400) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const rnd = prng.random();
        var mem = zdb.MemStorage.init(a);
        defer mem.deinit();
        try mem.bytes.appendSlice(a, file);
        for (0..rnd.intRangeAtMost(usize, 1, 3)) |_| {
            const page = mem.bytes.items[leaves.items[rnd.uintLessThan(usize, leaves.items.len)]..][0..size];
            if (rnd.boolean()) {
                // The leaf holds what another one does.
                const from = file[leaves.items[rnd.uintLessThan(usize, leaves.items.len)]..][0..size];
                @memcpy(page[6..8], from[6..8]);
                @memcpy(page[24..], from[24..]);
            } else {
                const n = std.mem.readInt(u16, page[6..8], .little);
                for (0..rnd.intRangeAtMost(usize, 1, 6)) |_|
                    std.mem.swap([2]u8, page[32 + 2 * rnd.uintLessThan(usize, n) ..][0..2], page[32 + 2 * rnd.uintLessThan(usize, n) ..][0..2]);
            }
            std.mem.writeInt(u32, page[0..4], zdb.crc32c.checksum(page[4..]), .little);
        }
        const db = try zdb.Db.open(a, mem.storage(), .{});
        defer db.close();
        var txn = try db.beginWrite();
        defer txn.abort();
        const ix = (zs.Index.open(&txn, "x") catch continue) orelse continue;
        var hits: [20]zs.Hit = undefined;
        for ([_][]const u8{ "co di", "\"co di\"", "+co -di" }) |q| _ = zs.find(&ix, &txn, a, q, .{}, &hits) catch {};
        for (0..40) |_| {
            var qb: [24]u8 = undefined;
            const q = try std.fmt.bufPrint(&qb, "+z{d} +co +di", .{8 * rnd.uintLessThan(u32, block_docs / 8)});
            _ = zs.find(&ix, &txn, a, q, .{}, &hits) catch {};
        }
        var w = zs.Writer.init(ix, &txn, a, .{}) catch continue;
        defer w.deinit();
        // Runs of documents, so that blocks run short and are joined with the next.
        var at: u32 = 0;
        for (0..750) |i| {
            if (i % 150 == 0) at = rnd.uintLessThan(u32, block_docs - 150);
            at += 1;
            var kb: [8]u8 = undefined;
            const key = try std.fmt.bufPrint(&kb, "{d}", .{at});
            if (rnd.uintLessThan(u8, 50) == 0) {
                _ = w.put(key, &.{"co"}) catch break;
            } else _ = w.delete(key) catch break;
        }
        w.finish() catch {};
    }
}

/// 400 documents of ten words each: every word has four blocks.
const Fixed = struct {
    mem: *zdb.MemStorage,
    db: *zdb.Db,
    txn: zdb.Txn,
    ix: zs.Index,

    const term = "\x00aa";

    fn init(f: *Fixed) !void {
        f.mem = try a.create(zdb.MemStorage);
        f.mem.* = zdb.MemStorage.init(a);
        f.db = try zdb.Db.open(a, f.mem.storage(), .{});
        f.txn = try f.db.beginWrite();
        f.ix = try zs.Index.create(&f.txn, "x", .{ .fields = &.{"a"} });
        try f.add("", 400);
    }

    fn deinit(f: *Fixed) void {
        f.txn.abort();
        f.db.close();
        f.mem.deinit();
        a.destroy(f.mem);
    }

    fn add(f: *Fixed, prefix: []const u8, n: usize) !void {
        var w = try zs.Writer.init(f.ix, &f.txn, a, .{});
        defer w.deinit();
        var kb: [16]u8 = undefined;
        for (0..n) |i| _ = try w.put(try std.fmt.bufPrint(&kb, "{s}{d}", .{ prefix, i }), &.{"aa ab ac ad ae af ag ah ai aj"});
        try w.finish();
    }

    fn delete(f: *Fixed, from: u32, to: u32) !void {
        var w = try zs.Writer.init(f.ix, &f.txn, a, .{});
        defer w.deinit();
        var kb: [16]u8 = undefined;
        for (from..to) |i| _ = try w.delete(try std.fmt.bufPrint(&kb, "{d}", .{i}));
        try w.finish();
    }

    fn numbers(f: *Fixed, tag: zs.index.Tag, rest: []const u8, head: []const u8, values: []const u64) !void {
        var v: [64]u8 = undefined;
        @memcpy(v[0..head.len], head);
        var at = head.len;
        for (values) |x| at += zs.codec.putVarint(v[at..], x);
        var kb: zs.index.KeyBuf = undefined;
        try f.txn.putRaw(f.ix.recordKey(&kb, tag, rest), v[0..at]);
    }

    /// Replace the block that ends at `last` with one of `n` documents from `first` on, and `last`.
    fn block(f: *Fixed, first: u32, n: u32, last: u32) !void {
        var ps: [zs.codec.max_block]zs.codec.Posting = undefined;
        for (ps[0..n], 0..) |*p, i| p.* = .{ .doc = first + @as(u32, @intCast(i)), .tf = 1, .len = 10 };
        ps[n - 1].doc = last;
        var bb: [zs.codec.max_bytes]u8 = undefined;
        var kb: zs.index.KeyBuf = undefined;
        try f.txn.putRaw(f.ix.blockKey(&kb, .postings, term, last), zs.codec.encode(ps[0..n], &bb));
        try f.txn.putRaw(f.ix.blockKey(&kb, .positions, term, last), (&@as([zs.codec.max_block]u8, @splat(0)))[0..n]);
    }
};

test "hostile: counts at the end of their range" {
    const top = std.math.maxInt(u32);
    for (0..3) |case| {
        errdefer std.debug.print("case {d}\n", .{case});
        var f: Fixed = undefined;
        try f.init();
        defer f.deinit();
        const r = (try f.ix.termRecord(&f.txn, Fixed.term)).?;
        try std.testing.expectEqual(4, r.blocks);
        switch (case) {
            0 => try f.numbers(.stats, "", "", &.{ 400, 400, std.math.maxInt(u64) }),
            // `take` gives back the documents of the block it reads: more than those come.
            1 => try f.numbers(.term, Fixed.term, "\x01", &.{ top, r.blocks, r.last }),
            else => try f.numbers(.term, Fixed.term, "\x01", &.{ top, top, r.last }),
        }
        try std.testing.expectError(error.Corrupt, zs.check(&f.ix, &f.txn, a));
        if (case < 2) {
            try std.testing.expectError(error.Corrupt, f.add("n", 300));
            continue;
        }
        // The last block goes, with 16 documents; for the three that come, each has a block of its
        // own for its positions. So the blocks reach the end before the documents do.
        var w = try zs.Writer.init(f.ix, &f.txn, a, .{});
        defer w.deinit();
        var kb: [16]u8 = undefined;
        for (384..400) |i| try std.testing.expect(try w.delete(try std.fmt.bufPrint(&kb, "{d}", .{i})));
        for ([_][]const u8{ "x", "y", "z" }) |key| _ = try w.put(key, &.{&@as([3 * 1000]u8, @bitCast(@as([1000][3]u8, @splat("aa ".*))))});
        try std.testing.expectError(error.Corrupt, w.finish());
    }
}

test "hostile: blocks that overlap" {
    const Case = struct { blocks: []const [3]u32, delete: [2]u32 };
    for ([_]Case{
        // The first runs short and is joined with the next, which reaches back over it.
        .{ .blocks = &.{ .{ 0, 30, 127 }, .{ 3, 30, 255 } }, .delete = .{ 5, 6 } },
        // It begins with the document the first one ends with.
        .{ .blocks = &.{ .{ 0, 30, 127 }, .{ 127, 30, 255 } }, .delete = .{ 5, 6 } },
        // Nothing is left of the first.
        .{ .blocks = &.{ .{ 0, 2, 127 }, .{ 100, 30, 255 } }, .delete = .{ 0, 128 } },
        // Both change, each for itself.
        .{ .blocks = &.{.{ 100, 90, 255 }}, .delete = .{ 120, 140 } },
        // The last block, for itself and joined to the one before.
        .{ .blocks = &.{.{ 300, 60, 399 }}, .delete = .{ 380, 390 } },
        .{ .blocks = &.{ .{ 256, 30, 383 }, .{ 300, 10, 399 } }, .delete = .{ 260, 262 } },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var f: Fixed = undefined;
        try f.init();
        defer f.deinit();
        for (c.blocks) |b| try f.block(b[0], b[1], b[2]);
        try std.testing.expectError(error.Corrupt, zs.check(&f.ix, &f.txn, a));
        var hits: [10]zs.Hit = undefined;
        _ = zs.find(&f.ix, &f.txn, a, "aa ab", .{}, &hits) catch {};
        try std.testing.expectError(error.Corrupt, f.delete(c.delete[0], c.delete[1]));
    }
}

test "hostile: damaged pages under right checksums" {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const file = try sampleFile(arena_state.allocator(), try sample(arena_state.allocator()));
    for (0..2500) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        try fileRound(seed, file);
    }
}

test "hostile: one allocation fails, whichever it is" {
    const Once = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var mem = zdb.MemStorage.init(a);
            defer mem.deinit();
            const db = try zdb.Db.open(a, mem.storage(), .{});
            defer db.close();
            var txn = try db.beginWrite();
            defer txn.abort();
            const ix = try zs.Index.create(&txn, "x", .{});
            {
                var w = try zs.Writer.init(ix, &txn, gpa, .{ .memory = 500 });
                defer w.deinit();
                for ([_][]const u8{ "1", "2", "3", "1" }) |k| _ = try w.put(k, &.{"one two\nthree on\u{e9} two"});
                _ = try w.delete("2");
                try w.finish();
            }
            var hits: [3]zs.Hit = undefined;
            try std.testing.expectEqual(2, try zs.find(&ix, &txn, gpa, "o* \"one two\" +(two \"two thr\"*) -four", .{}, &hits));
            _ = try zs.check(&ix, &txn, gpa);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Once.run, .{});
}
