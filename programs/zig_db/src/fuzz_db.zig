//! The engine behind the fuzz harness: adapter, the default deterministic run that
//! `zig build test` executes, and the entry point the soak and mutant runs share.

const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const Txn = db_mod.Txn;
const Storage = @import("storage.zig").Storage;
const fuzz = @import("fuzz.zig");

pub const DbTarget = struct {
    allocator: std.mem.Allocator,
    db: *Db,
    txn: ?Txn = null,

    /// Small caches so the runs exercise page loads, not just cache hits.
    pub var options: db_mod.Options = .{ .cache_pages = 32, .max_readers = 8 };

    pub const Reader = struct { txn: Txn };

    pub fn open(allocator: std.mem.Allocator, storage: Storage) anyerror!*DbTarget {
        const self = try allocator.create(DbTarget);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .db = try Db.open(allocator, storage, options) };
        return self;
    }

    pub fn deinit(self: *DbTarget) void {
        if (self.txn) |*t| t.abort();
        self.db.close();
        self.allocator.destroy(self);
    }

    pub fn begin(self: *DbTarget) anyerror!void {
        self.txn = try self.db.beginWrite();
    }

    pub fn put(self: *DbTarget, k: []const u8, v: []const u8) anyerror!void {
        try self.txn.?.put(k, v);
    }

    pub fn delete(self: *DbTarget, k: []const u8) anyerror!bool {
        return self.txn.?.delete(k);
    }

    pub fn get(self: *DbTarget, k: []const u8) anyerror!?[]const u8 {
        return self.txn.?.get(k);
    }

    /// Returns whether a new commit (metapage) was written; an empty one writes nothing.
    pub fn commit(self: *DbTarget) anyerror!bool {
        defer self.txn = null;
        const before = self.db.meta.txn;
        try self.txn.?.commit();
        return self.db.meta.txn != before;
    }

    pub fn abort(self: *DbTarget) void {
        if (self.txn) |*t| t.abort();
        self.txn = null;
    }

    /// Returns whether it committed anything. The contents never change.
    pub fn compact(self: *DbTarget) anyerror!bool {
        const before = self.db.meta.txn;
        _ = try self.db.compact(.{ .max_pages = 64 });
        return self.db.meta.txn != before;
    }

    fn scanAll(txn: *Txn, c: *fuzz.Collector) anyerror!void {
        var cur = txn.cursor();
        defer cur.deinit();
        var e = try cur.first();
        while (e) |kv| : (e = try cur.next()) try c.visit(kv.key, kv.value);
    }

    pub fn scanTxn(self: *DbTarget, c: *fuzz.Collector) anyerror!void {
        return scanAll(&self.txn.?, c);
    }

    pub fn scanCommitted(self: *DbTarget, c: *fuzz.Collector) anyerror!void {
        var r = try self.db.beginRead();
        defer r.end();
        return scanAll(&r, c);
    }

    pub fn scanRange(self: *DbTarget, lo: []const u8, hi: []const u8, reverse: bool, c: *fuzz.Collector) anyerror!void {
        const txn = &self.txn.?;
        var cur = txn.cursor();
        defer cur.deinit();
        if (!reverse) {
            var e = try cur.seek(lo);
            while (e) |kv| : (e = try cur.next()) {
                if (std.mem.order(u8, kv.key, hi) != .lt) break;
                try c.visit(kv.key, kv.value);
            }
            return;
        }
        var e = try cur.seek(hi);
        e = if (e == null) try cur.last() else try cur.prev();
        while (e) |kv| : (e = try cur.prev()) {
            if (std.mem.order(u8, kv.key, lo) == .lt) break;
            try c.visit(kv.key, kv.value);
        }
    }

    pub fn fellBack(self: *DbTarget) bool {
        return self.db.recovery.fell_back;
    }

    pub fn openReader(self: *DbTarget) anyerror!Reader {
        return .{ .txn = try self.db.beginRead() };
    }

    pub fn readerGet(_: *DbTarget, r: *Reader, k: []const u8) anyerror!?[]const u8 {
        return r.txn.get(k);
    }

    pub fn readerScan(_: *DbTarget, r: *Reader, c: *fuzz.Collector) anyerror!void {
        return scanAll(&r.txn, c);
    }

    pub fn closeReader(_: *DbTarget, r: *Reader) void {
        r.txn.end();
    }
};

pub const DbFuzzer = fuzz.Fuzzer(DbTarget);

/// Run `seeds` consecutive seeds of `ops` operations each; prints the reproducing seed on
/// failure. Returns the summed stats.
pub fn runSeeds(allocator: std.mem.Allocator, first_seed: u64, seeds: u64, ops: u64, report: ?*const fn ([]const u8) void) !fuzz.Stats {
    var total: fuzz.Stats = .{};
    var s = first_seed;
    while (s < first_seed + seeds) : (s += 1) {
        var f = try DbFuzzer.initSim(allocator, .{ .seed = s, .ops = ops });
        defer f.deinit();
        f.run() catch |e| {
            if (e == error.FuzzFailed) {
                if (report) |r| r(f.failureMessage());
            }
            return e;
        };
        total.add(f.stats);
    }
    return total;
}

fn printReport(msg: []const u8) void {
    std.debug.print("zig_db fuzz FAILED {s}\n", .{msg});
}

test "fuzz: engine survives crashes, torn writes and bit flips against the oracle" {
    const stats = try runSeeds(std.testing.allocator, 1, 4, 3000, printReport);
    try std.testing.expectEqual(@as(u64, 0), stats.data_loss);
    try std.testing.expectEqual(@as(u64, 0), stats.undetected_corruption);
    try std.testing.expect(stats.crashes > 0);
}
