//! Crash tests that leave nothing to chance: one workload, its storage calls recorded, and
//! power lost at every one of them, with each 512-byte sector of what was not yet synced
//! landing or not on its own. A second sweep makes every sync fail in turn the way Linux
//! reports it: once, with the lost pages still readable from the cache afterwards.
//! Images are judged by verify.zig, not by the engine.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("db.zig").Db;
const verify = @import("verify.zig");
const storage_mod = @import("storage.zig");
const Storage = storage_mod.Storage;
const simlocks = @import("simlocks.zig");

const sector = 512;

const Op = struct {
    kind: enum { write, sync, truncate },
    at: u64 = 0,
    data: []u8 = &.{},
};

const Bytes = std.ArrayList(u8);

fn resize(a: Allocator, b: *Bytes, len: u64) !void {
    const old = b.items.len;
    try b.resize(a, @intCast(len));
    if (len > old) @memset(b.items[old..], 0);
}

/// A medium with a cache in front of it. Every call is recorded.
const Device = struct {
    a: Allocator,
    cache: Bytes = .empty,
    log: std.ArrayList(Op) = .empty,
    /// The sync call (from 1) that fails, and what reached the medium by then.
    fail_sync: ?u64 = null,
    syncs: u64 = 0,
    failed_at: ?usize = null,

    fn deinit(d: *Device) void {
        for (d.log.items) |o| d.a.free(o.data);
        d.log.deinit(d.a);
        d.cache.deinit(d.a);
    }

    fn storage(d: *Device) Storage {
        return .{ .ctx = d, .vtable = &.{ .read = read, .write = write, .sync = sync, .size = size, .truncate = truncate } };
    }
    fn self(ctx: *anyopaque) *Device {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, buf: []u8, at: u64) storage_mod.Error!void {
        storage_mod.copyOut(self(ctx).cache.items, buf, at);
    }
    fn write(ctx: *anyopaque, buf: []const u8, at: u64) storage_mod.Error!void {
        const d = self(ctx);
        d.put(buf, at) catch return error.NoSpace;
    }
    fn put(d: *Device, buf: []const u8, at: u64) !void {
        const own = try d.a.dupe(u8, buf);
        errdefer d.a.free(own);
        try d.log.append(d.a, .{ .kind = .write, .at = at, .data = own });
        if (at + buf.len > d.cache.items.len) try resize(d.a, &d.cache, at + buf.len);
        @memcpy(d.cache.items[@intCast(at)..][0..buf.len], buf);
    }
    fn sync(ctx: *anyopaque) storage_mod.Error!void {
        const d = self(ctx);
        d.syncs += 1;
        if (d.fail_sync == d.syncs) {
            d.failed_at = d.log.items.len;
            return error.Io;
        }
        d.log.append(d.a, .{ .kind = .sync }) catch return error.NoSpace;
    }
    fn size(ctx: *anyopaque) storage_mod.Error!u64 {
        return self(ctx).cache.items.len;
    }
    fn truncate(ctx: *anyopaque, len: u64) storage_mod.Error!void {
        const d = self(ctx);
        d.log.append(d.a, .{ .kind = .truncate, .at = len }) catch return error.NoSpace;
        resize(d.a, &d.cache, len) catch return error.NoSpace;
    }
};

const Landing = enum { none, all, sectors };

/// Apply `op` to the medium; `sectors`: each sector lands or not on its own.
fn land(a: Allocator, medium: *Bytes, op: Op, how: Landing, rnd: std.Random) !void {
    if (how == .none) return;
    switch (op.kind) {
        .sync => {},
        .truncate => if (how == .all or rnd.boolean()) try resize(a, medium, op.at),
        .write => {
            // A write often lands whole or not at all; the rest of the time it tears.
            const mode = if (how == .all) 0 else rnd.uintLessThan(u8, 4);
            if (mode == 1) return;
            var i: usize = 0;
            while (i < op.data.len) : (i += sector) {
                if (mode > 1 and rnd.boolean()) continue;
                const n = @min(sector, op.data.len - i);
                const at = op.at + i;
                if (at + n > medium.items.len) try resize(a, medium, at + n);
                @memcpy(medium.items[@intCast(at)..][0..n], op.data[i..][0..n]);
            }
        },
    }
}

/// The content after a commit: its hash, and how many storage calls had been made when
/// `commit` returned.
const State = struct { hash: u64, acked: usize };

const keys = 260;

/// The reference: plain arrays.
const Model = struct {
    len: [keys]u32 = @splat(0),
    fill: [keys]u8 = @splat(0),
    there: [keys]bool = @splat(false),

    fn name(buf: *[40]u8, i: usize) []const u8 {
        // Lengths vary, so do the prefixes separators can be cut to.
        const s = std.fmt.bufPrint(buf, "{d:0>4}-{s}", .{ i * 7919 % 1000 * 10 + i % 10, "abcdefghijklmnopqrstuvwxyz"[0 .. i % 26] }) catch @panic("name buffer");
        return s;
    }

    fn hash(m: *const Model, a: Allocator) !u64 {
        var order: [keys]usize = undefined;
        for (&order, 0..) |*o, i| o.* = i;
        std.mem.sortUnstable(usize, &order, {}, struct {
            fn less(_: void, x: usize, y: usize) bool {
                var b1: [40]u8 = undefined;
                var b2: [40]u8 = undefined;
                return std.mem.lessThan(u8, name(&b1, x), name(&b2, y));
            }
        }.less);
        var h: verify.ContentHash = .{};
        const buf = try a.alloc(u8, 32 << 10);
        defer a.free(buf);
        for (order) |i| if (m.there[i]) {
            @memset(buf[0..m.len[i]], m.fill[i]);
            var kb: [41]u8 = undefined;
            kb[0] = 0; // the user namespace (SPEC §9)
            var nb: [40]u8 = undefined;
            const n = name(&nb, i);
            @memcpy(kb[1..][0..n.len], n);
            h.add(kb[0 .. n.len + 1], buf[0..m.len[i]]);
        };
        return h.final();
    }
};

/// One transaction of random puts and deletes on both.
fn change(db: *Db, m: *Model, rnd: std.Random, n: usize) !void {
    var next = m.*;
    var t = try db.beginWrite();
    errdefer t.abort();
    var kb: [40]u8 = undefined;
    var buf: [20000]u8 = undefined;
    const deleting = rnd.uintLessThan(u8, 4) == 0;
    for (0..n) |_| {
        const i = rnd.uintLessThan(usize, keys);
        if (deleting and rnd.uintLessThan(u8, 8) != 0) {
            const had = try t.delete(Model.name(&kb, i));
            if (had != next.there[i]) return error.WrongAnswer;
            next.there[i] = false;
            continue;
        }
        const len = switch (rnd.uintLessThan(u8, 10)) {
            0 => rnd.uintLessThan(u32, buf.len),
            1, 2 => rnd.uintLessThan(u32, 1100),
            else => rnd.uintLessThan(u32, 120),
        };
        next.len[i] = len;
        next.fill[i] = rnd.int(u8);
        next.there[i] = true;
        @memset(buf[0..len], next.fill[i]);
        try t.put(Model.name(&kb, i), buf[0..len]);
    }
    try t.commit();
    m.* = next;
}

const opts: @import("db.zig").Options = .{ .cache_pages = 64, .max_readers = 2 };

/// Commits, a shrink now and then, and a reopen in the middle.
fn workload(a: Allocator, dev: *Device, states: *std.ArrayList(State), seed: u64, commits: usize) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var m: Model = .{};
    var open: ?*Db = try Db.open(a, dev.storage(), opts);
    defer if (open) |db| db.close();
    try states.append(a, .{ .hash = try m.hash(a), .acked = dev.log.items.len });
    for (0..commits) |i| {
        if (i == commits / 2) {
            open.?.close();
            open = null;
            open = try Db.open(a, dev.storage(), opts);
        }
        const db = open.?;
        if (i % 9 == 8) _ = try db.compact(.{});
        try change(db, &m, rnd, 1 + rnd.uintLessThan(usize, 25));
        try states.append(a, .{ .hash = try m.hash(a), .acked = dev.log.items.len });
    }
}

/// Open `image` as after a reboot: its content must be one of `allowed`; then
/// it must take a commit. Every storage call of the recovery is a crash point too.
fn survives(a: Allocator, image: []const u8, allowed: []const ?u64, rnd: std.Random) !void {
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    try dev.cache.appendSlice(a, image);
    const got = blk: {
        const db = try Db.open(a, dev.storage(), opts);
        defer db.close();
        const r = try verify.check(a, dev.cache.items);
        if (std.mem.findScalar(?u64, allowed, r.hash) == null) return error.WrongContent;
        var t = try db.beginWrite();
        errdefer t.abort();
        try t.put("after", "crash");
        try t.commit();
        break :blk r.hash;
    };
    _ = try verify.check(a, dev.cache.items);

    // Again, with power lost inside that recovery or the commit after it.
    const cut = rnd.uintLessThan(usize, dev.log.items.len);
    var medium: Bytes = .empty;
    defer medium.deinit(a);
    try crashAt(a, &medium, image, dev.log.items, cut, .sectors, rnd);
    var again: Device = .{ .a = a };
    defer again.deinit();
    try again.cache.appendSlice(a, medium.items);
    const db = try Db.open(a, again.storage(), opts);
    defer db.close();
    var t = try db.beginWrite();
    defer t.abort();
    _ = try t.delete("after");
    try t.commit();
    if ((try verify.check(a, again.cache.items)).hash != got) return error.WrongContentAfterSecondCrash;
}

/// The medium after `log[0..cut]` completed and `log[cut]` was under way.
fn crashAt(a: Allocator, medium: *Bytes, image: []const u8, log: []const Op, cut: usize, how: Landing, rnd: std.Random) !void {
    medium.clearRetainingCapacity();
    try medium.appendSlice(a, image);
    var synced: usize = 0;
    for (log[0..cut], 0..) |op, i| if (op.kind == .sync) {
        synced = i + 1;
    };
    for (log[0..synced]) |op| try land(a, medium, op, .all, rnd);
    for (log[synced..@min(cut + 1, log.len)]) |op| try land(a, medium, op, how, rnd);
}

/// Returns the number of images judged.
pub fn everyCall(a: Allocator, seed: u64, commits: usize, tears: usize) !u64 {
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    var states: std.ArrayList(State) = .empty;
    defer states.deinit(a);
    try workload(a, &dev, &states, seed, commits);

    var prng = std.Random.DefaultPrng.init(seed ^ 0x5eed);
    const rnd = prng.random();
    var medium: Bytes = .empty;
    defer medium.deinit(a);
    var images: u64 = 0;
    for (0..dev.log.items.len) |cut| {
        var at: usize = 0;
        while (at + 1 < states.items.len and states.items[at + 1].acked <= cut) at += 1;
        const next = if (at + 1 < states.items.len) states.items[at + 1].hash else null;
        for (0..tears + 2) |i| {
            try crashAt(a, &medium, &.{}, dev.log.items, cut, if (i == 0) .none else if (i == 1) .all else .sectors, rnd);
            survives(a, medium.items, &.{ states.items[at].hash, next }, rnd) catch |e| {
                std.debug.print("seed {d}, power lost at storage call {d} of {d}, image {d}: {t}\n", .{ seed, cut, dev.log.items.len, i, e });
                return e;
            };
            images += 1;
        }
    }
    return images;
}

/// Let sync number `k` fail, go on in the same boot after a reopen, and lose power at every
/// later storage call. Null: the workload has fewer syncs.
fn failedSync(a: Allocator, seed: u64, commits: usize, k: u64) !?u64 {
    var dev: Device = .{ .a = a, .fail_sync = k };
    defer dev.deinit();
    var states: std.ArrayList(State) = .empty;
    defer states.deinit(a);
    if (workload(a, &dev, &states, seed, commits)) |_| return null else |e| if (e != error.Io) return e;
    const failed = dev.failed_at.?;

    var prng = std.Random.DefaultPrng.init(seed ^ k << 20);
    const rnd = prng.random();
    // What the medium got of it: the cache keeps all, and no later sync writes it again.
    var base: Bytes = .empty;
    defer base.deinit(a);
    try crashAt(a, &base, &.{}, dev.log.items[0..failed], failed, if (rnd.boolean()) .none else .sectors, rnd);
    dev.fail_sync = null;

    // Reopened by the same boot: from here every call works.
    var seen: std.ArrayList(State) = .empty;
    defer seen.deinit(a);
    {
        const db = try Db.open(a, dev.storage(), opts);
        defer db.close();
        const found = (try verify.check(a, dev.cache.items)).hash;
        try seen.append(a, .{ .hash = found, .acked = dev.log.items.len });
        for (0..3) |i| {
            var t = try db.beginWrite();
            errdefer t.abort();
            var kb: [16]u8 = undefined;
            try t.put(try std.fmt.bufPrint(&kb, "later{d}", .{i}), "x");
            try t.commit();
            try seen.append(a, .{ .hash = (try verify.check(a, dev.cache.items)).hash, .acked = dev.log.items.len });
        }
    }
    const later = dev.log.items[failed..];
    var medium: Bytes = .empty;
    defer medium.deinit(a);
    const before: ?u64 = if (states.items.len > 0) states.items[states.items.len - 1].hash else null;
    var images: u64 = 0;
    for (0..later.len + 1) |cut| for ([_]Landing{ .none, .all, .sectors }) |how| {
        try crashAt(a, &medium, base.items, later, cut, how, rnd);
        // Before the reopen finished, the commit whose sync failed may be there or not.
        var at: ?usize = null;
        for (seen.items, 0..) |s, i| if (s.acked <= failed + cut) {
            at = i;
        };
        const want = if (at) |i| seen.items[i].hash else before orelse seen.items[0].hash;
        const other: ?u64 = if (at) |i| (if (i + 1 < seen.items.len) seen.items[i + 1].hash else null) else seen.items[0].hash;
        survives(a, medium.items, &.{ want, other }, rnd) catch |e| {
            std.debug.print("seed {d}, sync {d} failed, power lost {d} calls later ({t}): {t}\n", .{ seed, k, cut, how, e });
            return e;
        };
        images += 1;
    };
    return images;
}

/// What becomes of the process whose sync failed, before another one writes.
const Ends = enum { alive, killed, closed_then_reader };

/// Two processes share the file. The first one's sync number `k` fails; the second takes
/// over in the same boot, and power is lost at every later call. Null: fewer syncs than `k`.
fn failedSyncShared(a: Allocator, seed: u64, commits: usize, k: u64, ends: Ends) !?u64 {
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    var kernel: simlocks.Kernel = .init(a, seed);
    defer kernel.deinit();
    var procs: [3]simlocks.Proc = undefined;
    for (&procs) |*p| p.* = .spawn(&kernel, dev.storage());
    var reader_opts = opts;
    reader_opts.read_only = true;
    var prng = std.Random.DefaultPrng.init(seed ^ k << 20);
    const rnd = prng.random();

    var first: ?*Db = try Db.openLocked(a, procs[0].storage(), procs[0].locks(), opts);
    defer if (first) |db| db.close();
    var second: ?*Db = if (ends == .closed_then_reader) null else try Db.openLocked(a, procs[1].storage(), procs[1].locks(), opts);
    defer if (second) |db| db.close();
    var m: Model = .{};
    dev.fail_sync = dev.syncs + k;
    for (0..commits) |_| {
        change(first.?, &m, rnd, 1 + rnd.uintLessThan(usize, 25)) catch |e| if (e == error.Io) break else return e;
    } else return null;
    const failed = dev.failed_at.?;
    dev.fail_sync = null;
    const before = try m.hash(a);
    const lost = (try verify.check(a, dev.cache.items)).hash;
    var base: Bytes = .empty;
    defer base.deinit(a);
    try crashAt(a, &base, &.{}, dev.log.items[0..failed], failed, if (rnd.boolean()) .none else .sectors, rnd);

    var reader: ?*Db = null;
    defer if (reader) |db| db.close();
    switch (ends) {
        .alive => {},
        .killed => procs[0].kill(),
        .closed_then_reader => {
            first.?.close();
            first = null;
            reader = try Db.openLocked(a, procs[2].storage(), procs[2].locks(), reader_opts);
            second = try Db.openLocked(a, procs[1].storage(), procs[1].locks(), opts);
        },
    }
    var seen: std.ArrayList(State) = .empty;
    defer seen.deinit(a);
    for (0..3) |i| {
        var t = try second.?.beginWrite();
        errdefer t.abort();
        var kb: [16]u8 = undefined;
        try t.put(try std.fmt.bufPrint(&kb, "later{d}", .{i}), "x");
        try t.commit();
        try seen.append(a, .{ .hash = (try verify.check(a, dev.cache.items)).hash, .acked = dev.log.items.len });
    }
    const later = dev.log.items[failed..];
    var medium: Bytes = .empty;
    defer medium.deinit(a);
    var images: u64 = 0;
    for (0..later.len + 1) |cut| for ([_]Landing{ .none, .all, .sectors }) |how| {
        try crashAt(a, &medium, base.items, later, cut, how, rnd);
        var done: usize = 0;
        while (done < seen.items.len and seen.items[done].acked <= failed + cut) done += 1;
        const next: ?u64 = if (done < seen.items.len) seen.items[done].hash else null;
        const allowed: [3]?u64 = if (done == 0) .{ before, lost, next } else .{ seen.items[done - 1].hash, next, next };
        survives(a, medium.items, &allowed, rnd) catch |e| {
            std.debug.print("seed {d}, sync {d} of the first process failed ({t}), power lost {d} calls later ({t}): {t}\n", .{ seed, k, ends, cut, how, e });
            return e;
        };
        images += 1;
    };
    return images;
}

pub fn everySyncShared(a: Allocator, seed: u64, commits: usize) !u64 {
    var images: u64 = 0;
    for (std.enums.values(Ends)) |ends| {
        var k: u64 = 1;
        while (try failedSyncShared(a, seed, commits, k, ends)) |n| : (k += 1) images += n;
    }
    return images;
}

pub fn everySync(a: Allocator, seed: u64, commits: usize) !u64 {
    var images: u64 = 0;
    var k: u64 = 1;
    while (try failedSync(a, seed, commits, k)) |n| : (k += 1) images += n;
    return images;
}

test "crash sweep: power lost at every storage call, sector by sector" {
    for (0..3) |seed| _ = try everyCall(std.testing.allocator, seed, 14, 3);
}

test "crash sweep: every sync fails once, then power is lost at every later call" {
    for (0..3) |seed| _ = try everySync(std.testing.allocator, seed, 14);
}

test "crash sweep: a sync fails in one process and another takes over" {
    for (0..3) |seed| _ = try everySyncShared(std.testing.allocator, seed, 8);
}

test "a handle whose commit failed takes no more writes; its reads go on" {
    const a = std.testing.allocator;
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    const db = try Db.open(a, dev.storage(), opts);
    defer db.close();
    var t = try db.beginWrite();
    try t.put("k", "old");
    try t.commit();
    dev.fail_sync = dev.syncs + 1;
    var u = try db.beginWrite();
    try u.put("k", "new");
    try std.testing.expectError(error.Io, u.commit());
    try std.testing.expectError(error.Poisoned, db.beginWrite());
    try std.testing.expectError(error.Poisoned, db.compact(.{}));
    var r = try db.beginRead();
    defer r.end();
    try std.testing.expectEqualStrings("old", (try r.get("k")).?);
}

test "aborted transactions give back the free pages they took" {
    const a = std.testing.allocator;
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    const db = try Db.open(a, dev.storage(), opts);
    defer db.close();
    const big: [40000]u8 = @splat(7);
    for (0..4) |i| {
        var t = try db.beginWrite();
        if (i % 2 == 0) try t.put("big", &big) else _ = try t.delete("big");
        try t.commit();
    }
    const pages = dev.cache.items.len;
    for (0..50) |_| {
        var t = try db.beginWrite();
        try t.put("big", &big);
        t.abort();
        var u = try db.beginWrite();
        try u.put("small", "x");
        try u.commit();
    }
    var t = try db.beginWrite();
    try t.put("big", &big);
    try t.commit();
    try std.testing.expect(dev.cache.items.len <= pages + 2 * 4096);
    _ = try verify.check(a, dev.cache.items);
}

test "a tree that lost its entries is one leaf again, then nothing" {
    const a = std.testing.allocator;
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    const db = try Db.open(a, dev.storage(), opts);
    defer db.close();
    var kb: [40]u8 = undefined;
    for ([_]bool{ true, false }) |adding| {
        var t = try db.beginWrite();
        for (0..3000) |i| {
            const k = try std.fmt.bufPrint(&kb, "a key of some length {d:0>6}", .{i * 7919 % 3000});
            if (adding) try t.put(k, "value") else if (i > 0) try std.testing.expect(try t.delete(k));
        }
        try t.commit();
        const r = try verify.check(a, dev.cache.items);
        if (adding) try std.testing.expect(r.depth >= 1) else try std.testing.expectEqual(0, r.depth);
    }
    var t = try db.beginWrite();
    try std.testing.expect(try t.delete("a key of some length 000000"));
    try t.commit();
    try std.testing.expectEqual(0, (try verify.check(a, dev.cache.items)).entries);
}

test "branches with separators as long as keys can be split and merge" {
    const a = std.testing.allocator;
    var dev: Device = .{ .a = a };
    defer dev.deinit();
    const db = try Db.open(a, dev.storage(), opts);
    defer db.close();
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    // Keys differ only at the end: a branch holds seven of them, and merging two branches
    // takes one more down from above.
    var k: [511]u8 = @splat('k');
    var there: [800]bool = @splat(false);
    var n: u64 = 0;
    for (0..60) |round| {
        var t = try db.beginWrite();
        for (0..300) |_| {
            const i = r.uintLessThan(usize, there.len);
            _ = std.fmt.bufPrint(k[507..], "{d:0>4}", .{i}) catch @panic("four digits");
            // Fill, then empty, by turns.
            if (r.uintLessThan(usize, 10) < if (round / 10 % 2 == 0) @as(usize, 9) else 1) {
                try t.put(&k, "");
                n += @intFromBool(!there[i]);
                there[i] = true;
            } else {
                try std.testing.expectEqual(there[i], try t.delete(&k));
                n -= @intFromBool(there[i]);
                there[i] = false;
            }
        }
        try t.commit();
        try std.testing.expectEqual(n, (try verify.check(a, dev.cache.items)).entries);
    }
}
