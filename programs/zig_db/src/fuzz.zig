//! Deterministic crash-recovery fuzzer (Task 0 harness, SPEC §8).
//!
//! Drives any store through the same randomised operations as the oracle, cuts power
//! mid-commit on a `SimBlockDevice`, tears and reorders the unsynced writes, flips bits,
//! reopens, and checks:
//!   - after a crash the store equals the last commit that returned, or the one in flight;
//!   - after a bit flip every read returns oracle data or `error.Corrupt`;
//!   - a reader's snapshot never changes while writers commit.
//! Every failure names the seed and the operation that reproduces it.
//!
//! The store is reached through an adapter type `T` (see `ToyTarget` for the shape):
//! `open/deinit/begin/put/delete/get/commit/abort/scanTxn/scanCommitted/fellBack`, plus
//! optionally `compact`, `Reader`, `openReader/readerGet/readerScan/closeReader` and `scanRange`.

const std = @import("std");
const Storage = @import("storage.zig").Storage;
const sim_mod = @import("sim.zig");
const SimBlockDevice = sim_mod.SimBlockDevice;
const oracle_mod = @import("oracle.zig");
const Oracle = oracle_mod.Oracle;
const State = oracle_mod.State;
const Entry = oracle_mod.Entry;

pub const Config = struct {
    seed: u64,
    ops: u64 = 10_000,
    /// Distinct keys the workload draws from (small, so puts overwrite and deletes hit).
    keys: u32 = 300,
    max_key: usize = 511,
    /// Per mille of puts that write a value spanning several pages.
    big_permille: u16 = 25,
    /// Per mille of commits that run with power loss armed.
    crash_permille: u16 = 120,
    /// Per mille of crashes that also flip a bit in the surviving image.
    flip_permille: u16 = 300,
    /// Per mille of operations that close and reopen cleanly.
    reopen_permille: u16 = 4,
    /// Whether the run is on a SimBlockDevice (crashes and flips) or a real file.
    simulated: bool = true,
};

pub const Stats = struct {
    ops: u64 = 0,
    puts: u64 = 0,
    deletes: u64 = 0,
    gets: u64 = 0,
    scans: u64 = 0,
    range_scans: u64 = 0,
    commits: u64 = 0,
    aborts: u64 = 0,
    crashes: u64 = 0,
    recovered_inflight: u64 = 0,
    recovered_last: u64 = 0,
    flips: u64 = 0,
    flips_detected: u64 = 0,
    flips_harmless: u64 = 0,
    flips_fell_back: u64 = 0,
    reopens: u64 = 0,
    reader_checks: u64 = 0,
    compactions: u64 = 0,
    /// Must stay 0. Counted, not just asserted, so the report says it.
    data_loss: u64 = 0,
    undetected_corruption: u64 = 0,

    pub fn add(self: *Stats, o: Stats) void {
        self.ops += o.ops;
        self.puts += o.puts;
        self.deletes += o.deletes;
        self.gets += o.gets;
        self.scans += o.scans;
        self.range_scans += o.range_scans;
        self.commits += o.commits;
        self.aborts += o.aborts;
        self.crashes += o.crashes;
        self.recovered_inflight += o.recovered_inflight;
        self.recovered_last += o.recovered_last;
        self.flips += o.flips;
        self.flips_detected += o.flips_detected;
        self.flips_harmless += o.flips_harmless;
        self.flips_fell_back += o.flips_fell_back;
        self.reopens += o.reopens;
        self.reader_checks += o.reader_checks;
        self.compactions += o.compactions;
        self.data_loss += o.data_loss;
        self.undetected_corruption += o.undetected_corruption;
    }
};

/// Compares a store's ordered output against up to three acceptable states at once.
pub const Collector = struct {
    cands: [3]?State = .{ null, null, null },
    pos: [3]usize = .{ 0, 0, 0 },
    ok: [3]bool = .{ true, true, true },
    reverse: bool = false,
    seen: usize = 0,

    pub fn init(cands: []const ?State, reverse: bool) Collector {
        var c: Collector = .{ .reverse = reverse };
        for (cands, 0..) |s, i| c.cands[i] = s;
        return c;
    }

    pub fn visit(c: *Collector, key: []const u8, value: []const u8) error{Mismatch}!void {
        c.seen += 1;
        var any = false;
        for (c.cands, 0..) |maybe, i| {
            const s = maybe orelse continue;
            if (!c.ok[i]) continue;
            const p = c.pos[i];
            if (p < s.len) {
                const e = if (c.reverse) s[s.len - 1 - p] else s[p];
                if (std.mem.eql(u8, e.key, key) and std.mem.eql(u8, e.value, value)) {
                    c.pos[i] += 1;
                    any = true;
                    continue;
                }
            }
            c.ok[i] = false;
        }
        if (!any) return error.Mismatch;
    }

    /// Index of the first candidate the store's output equals exactly.
    pub fn matched(c: *const Collector) ?usize {
        for (c.cands, 0..) |maybe, i| {
            const s = maybe orelse continue;
            if (c.ok[i] and c.pos[i] == s.len) return i;
        }
        return null;
    }
};

pub fn Fuzzer(comptime T: type) type {
    const has_readers = @hasDecl(T, "Reader");
    const has_range = @hasDecl(T, "scanRange");
    const has_compact = @hasDecl(T, "compact");

    return struct {
        const Self = @This();

        const ReaderSlot = struct {
            r: if (has_readers) T.Reader else void,
            snapshot: State,
        };

        allocator: std.mem.Allocator,
        cfg: Config,
        prng: std.Random.DefaultPrng,
        oracle: Oracle,
        dev: ?*SimBlockDevice,
        /// Real-file runs: the storage to reopen on.
        file_storage: ?Storage,
        target: ?*T = null,
        in_txn: bool = false,
        /// Committed states: `last` returned from commit, `prev` the one before.
        last: State = &.{},
        prev: State = &.{},
        readers: [2]?ReaderSlot = .{ null, null },
        stats: Stats = .{},
        op: u64 = 0,
        failure: [512]u8 = undefined,
        failure_len: usize = 0,
        key_buf: [600]u8 = undefined,
        val_buf: std.ArrayList(u8) = .empty,
        progress: ?*const fn (ctx: ?*anyopaque, stats: *const Stats) void = null,
        flip_page: u64 = 0,
        flip_kind: u8 = 0,
        last_seen: usize = 0,
        progress_ctx: ?*anyopaque = null,

        pub fn initSim(allocator: std.mem.Allocator, cfg: Config) !Self {
            const dev = try allocator.create(SimBlockDevice);
            dev.* = SimBlockDevice.init(allocator, cfg.seed ^ 0x5eed);
            return .{
                .allocator = allocator,
                .cfg = cfg,
                .prng = std.Random.DefaultPrng.init(cfg.seed),
                .oracle = Oracle.init(allocator),
                .dev = dev,
                .file_storage = null,
            };
        }

        pub fn initFile(allocator: std.mem.Allocator, cfg: Config, file: Storage) Self {
            var c = cfg;
            c.simulated = false;
            return .{
                .allocator = allocator,
                .cfg = c,
                .prng = std.Random.DefaultPrng.init(cfg.seed),
                .oracle = Oracle.init(allocator),
                .dev = null,
                .file_storage = file,
            };
        }

        pub fn deinit(self: *Self) void {
            self.closeReaders();
            if (self.target) |t| t.deinit();
            if (self.dev) |d| {
                d.deinit();
                self.allocator.destroy(d);
            }
            self.oracle.deinit();
            self.val_buf.deinit(self.allocator);
        }

        pub fn failureMessage(self: *const Self) []const u8 {
            return self.failure[0..self.failure_len];
        }

        fn fail(self: *Self, comptime fmt: []const u8, args: anytype) error{FuzzFailed} {
            var w: std.Io.Writer = .fixed(&self.failure);
            w.print("seed=0x{x} op={d}: ", .{ self.cfg.seed, self.op }) catch {};
            w.print(fmt, args) catch {};
            self.failure_len = w.end;
            return error.FuzzFailed;
        }

        fn storage(self: *Self) Storage {
            return if (self.dev) |d| d.storage() else self.file_storage.?;
        }

        fn rand(self: *Self) std.Random {
            return self.prng.random();
        }

        fn chance(self: *Self, permille: u16) bool {
            return self.rand().uintLessThan(u16, 1000) < permille;
        }

        /// Key number `n` always maps to the same bytes; lengths vary from 1 to `max_key`.
        fn key(self: *Self, n: u32) []const u8 {
            var h = std.hash.Wyhash.hash(0x6b6579, std.mem.asBytes(&n));
            const len: usize = switch (h % 16) {
                0 => @min(self.cfg.max_key, 200 + (h >> 8) % 312),
                1, 2 => 1 + (h >> 8) % 4,
                else => 6 + (h >> 8) % 40,
            };
            var i: usize = 0;
            // A sortable prefix keeps neighbouring numbers near each other in the tree.
            const prefix = [_]u8{ @intCast(n >> 8 & 0xff), @intCast(n & 0xff) };
            while (i < len) : (i += 1) {
                if (i < 2) {
                    self.key_buf[i] = prefix[i];
                } else {
                    h = h *% 0x9E3779B97F4A7C15 +% i;
                    self.key_buf[i] = @truncate(h >> 56);
                }
            }
            if (len == 1) self.key_buf[0] = @truncate(n);
            return self.key_buf[0..len];
        }

        fn value(self: *Self) ![]const u8 {
            const r = self.rand();
            const len: usize = if (self.chance(self.cfg.big_permille))
                1000 + r.uintLessThan(usize, 20_000)
            else switch (r.uintLessThan(u8, 10)) {
                0...6 => r.uintLessThan(usize, 64),
                7, 8 => 64 + r.uintLessThan(usize, 600),
                else => 600 + r.uintLessThan(usize, 500),
            };
            try self.val_buf.resize(self.allocator, len);
            r.bytes(self.val_buf.items);
            return self.val_buf.items;
        }

        fn closeReaders(self: *Self) void {
            for (&self.readers) |*slot| {
                if (slot.*) |*s| {
                    if (has_readers) self.target.?.closeReader(&s.r);
                    slot.* = null;
                }
            }
        }

        fn openTarget(self: *Self) !*T {
            return T.open(self.allocator, self.storage());
        }

        pub fn run(self: *Self) error{ FuzzFailed, OutOfMemory }!void {
            self.target = self.openTarget() catch |e| return self.fail("initial open failed: {t}", .{e});
            while (self.op < self.cfg.ops) : (self.op += 1) {
                self.stats.ops += 1;
                if (self.progress) |p| {
                    if (self.op % 2048 == 0) p(self.progress_ctx, &self.stats);
                }
                try self.step();
            }
            if (self.in_txn) {
                self.target.?.abort();
                self.oracle.abort();
                self.in_txn = false;
            }
            self.closeReaders();
            try self.verifyCommitted(&.{ self.last, null, null });
        }

        fn ensureTxn(self: *Self) !void {
            if (self.in_txn) return;
            self.target.?.begin() catch |e| return self.onError(e, false);
            self.oracle.begin();
            self.in_txn = true;
        }

        fn step(self: *Self) error{ FuzzFailed, OutOfMemory }!void {
            self.stepInner() catch |e| switch (e) {
                error.Crashed => {},
                error.FuzzFailed => return error.FuzzFailed,
                error.OutOfMemory => return error.OutOfMemory,
            };
        }

        fn stepInner(self: *Self) error{ FuzzFailed, OutOfMemory, Crashed }!void {
            const r = self.rand().uintLessThan(u16, 1000);
            if (r < 430) return self.doPut();
            if (r < 560) return self.doDelete();
            if (r < 760) return self.doGet();
            if (r < 775) return self.doScanTxn();
            if (r < 800) return self.doRange();
            if (r < 900) return self.doCommit();
            if (r < 915) return self.doAbort();
            if (r < 945) return self.doReader();
            if (r < 945 + self.cfg.reopen_permille) return self.doReopen();
            if (r >= 990) return self.doCompact();
        }

        fn doPut(self: *Self) !void {
            try self.ensureTxn();
            const k = self.key(self.rand().uintLessThan(u32, self.cfg.keys));
            const v = try self.value();
            self.target.?.put(k, v) catch |e| return self.onError(e, false);
            try self.oracle.put(k, v);
            self.stats.puts += 1;
        }

        fn doDelete(self: *Self) !void {
            try self.ensureTxn();
            const k = self.key(self.rand().uintLessThan(u32, self.cfg.keys));
            const got = self.target.?.delete(k) catch |e| return self.onError(e, false);
            const want = try self.oracle.delete(k);
            if (got != want) return self.fail("delete existed={} want {}", .{ got, want });
            self.stats.deletes += 1;
        }

        fn doGet(self: *Self) !void {
            try self.ensureTxn();
            const k = self.key(self.rand().uintLessThan(u32, self.cfg.keys));
            const got = self.target.?.get(k) catch |e| return self.onError(e, false);
            const want = self.oracle.get(k);
            if (!optEql(got, want)) return self.fail("get mismatch: got {s} want {s}", .{ describe(got), describe(want) });
            self.stats.gets += 1;
        }

        fn doScanTxn(self: *Self) !void {
            try self.ensureTxn();
            const want = try self.oracle.view();
            var c = Collector.init(&.{want}, false);
            self.target.?.scanTxn(&c) catch |e| switch (e) {
                error.Mismatch => {},
                else => return self.onError(e, false),
            };
            if (c.matched() == null) return self.fail("txn scan differs from oracle after {d} entries", .{c.seen});
            self.stats.scans += 1;
        }

        fn doRange(self: *Self) !void {
            if (!has_range) return;
            try self.ensureTxn();
            const want = try self.oracle.view();
            const a = self.rand().uintLessThan(u32, self.cfg.keys);
            const b = self.rand().uintLessThan(u32, self.cfg.keys);
            const ka = try self.allocator.dupe(u8, self.key(a));
            defer self.allocator.free(ka);
            const kb = try self.allocator.dupe(u8, self.key(b));
            defer self.allocator.free(kb);
            const lo = if (std.mem.order(u8, ka, kb) == .gt) kb else ka;
            const hi = if (lo.ptr == ka.ptr) kb else ka;
            const reverse = self.rand().boolean();
            // Expected: keys in [lo, hi).
            const first = oracle_mod.lowerBound(want, lo);
            const end = oracle_mod.lowerBound(want, hi);
            var c = Collector.init(&.{want[first..end]}, reverse);
            self.target.?.scanRange(lo, hi, reverse, &c) catch |e| switch (e) {
                error.Mismatch => {},
                else => return self.onError(e, false),
            };
            if (c.matched() == null) return self.fail("range scan (reverse={}) differs after {d} entries", .{ reverse, c.seen });
            self.stats.range_scans += 1;
        }

        fn doCommit(self: *Self) !void {
            if (!self.in_txn) return;
            if (self.cfg.simulated and self.chance(self.cfg.crash_permille)) {
                self.dev.?.armPowerLoss(1 + self.rand().uintLessThan(u64, 12));
            }
            const pending = try self.oracle.pendingState();
            const wrote = self.target.?.commit() catch |e| return self.onErrorInflight(e, pending);
            _ = try self.oracle.commit();
            self.in_txn = false;
            // `prev` is the state of the store's previous commit, which an empty
            // transaction does not create.
            if (wrote) self.prev = self.last;
            self.last = pending;
            self.stats.commits += 1;
        }

        fn doCompact(self: *Self) !void {
            if (!has_compact or self.in_txn) return;
            if (self.cfg.simulated and self.chance(2 * self.cfg.crash_permille)) {
                self.dev.?.armPowerLoss(1 + self.rand().uintLessThan(u64, 40));
            }
            const wrote = self.target.?.compact() catch |e| return self.onError(e, false);
            if (self.dev) |d| d.disarm();
            // Its last commit and the one before hold the same data.
            if (wrote) self.prev = self.last;
            self.stats.compactions += 1;
            // Losing power while truncating is no error: the commit was already durable.
            if (self.dev) |d| if (d.dead) {
                try self.crashAndRecover(null);
                return error.Crashed;
            };
            try self.verifyCommitted(&.{ self.last, null, null });
        }

        fn doAbort(self: *Self) !void {
            if (!self.in_txn) return;
            self.target.?.abort();
            self.oracle.abort();
            self.in_txn = false;
            self.stats.aborts += 1;
        }

        fn doReader(self: *Self) !void {
            if (!has_readers) return;
            const i = self.rand().uintLessThan(usize, self.readers.len);
            if (self.readers[i]) |*slot| {
                switch (self.rand().uintLessThan(u8, 4)) {
                    0 => {
                        self.target.?.closeReader(&slot.r);
                        self.readers[i] = null;
                    },
                    1 => {
                        var c = Collector.init(&.{slot.snapshot}, false);
                        self.target.?.readerScan(&slot.r, &c) catch |e| switch (e) {
                            error.Mismatch => {},
                            else => return self.onError(e, false),
                        };
                        if (c.matched() == null) return self.fail("reader snapshot changed under it (scan, {d} entries)", .{c.seen});
                        self.stats.reader_checks += 1;
                    },
                    else => {
                        const k = self.key(self.rand().uintLessThan(u32, self.cfg.keys));
                        const got = self.target.?.readerGet(&slot.r, k) catch |e| return self.onError(e, false);
                        const want = oracle_mod.lookup(slot.snapshot, k);
                        if (!optEql(got, want)) return self.fail("reader snapshot changed under it: got {s} want {s}", .{ describe(got), describe(want) });
                        self.stats.reader_checks += 1;
                    },
                }
            } else {
                const r = self.target.?.openReader() catch |e| return self.onError(e, false);
                self.readers[i] = .{ .r = r, .snapshot = self.last };
            }
        }

        fn doReopen(self: *Self) !void {
            if (self.in_txn) {
                self.target.?.abort();
                self.oracle.abort();
                self.in_txn = false;
            }
            self.closeReaders();
            self.target.?.deinit();
            self.target = null;
            self.target = self.openTarget() catch |e| {
                // Opening for writing commits once; power may be lost there too.
                if (self.dev) |d| if (d.dead) {
                    try self.crashAndRecover(null);
                    return error.Crashed;
                };
                return self.fail("clean reopen failed: {t}", .{e});
            };
            try self.verifyCommitted(&.{ self.last, null, null });
            self.stats.reopens += 1;
        }

        fn onError(self: *Self, e: anyerror, _: bool) error{ FuzzFailed, Crashed, OutOfMemory } {
            return self.onErrorInflight(e, null);
        }

        /// An operation failed. A dead device means power was lost: recover. Anything else
        /// is a bug in the store.
        fn onErrorInflight(self: *Self, e: anyerror, inflight: ?State) error{ FuzzFailed, Crashed, OutOfMemory } {
            const dev = self.dev orelse return self.fail("operation failed: {t}", .{e});
            if (!dev.dead) return self.fail("operation failed without a power loss: {t}", .{e});
            try self.crashAndRecover(inflight);
            return error.Crashed;
        }

        fn dropTarget(self: *Self) void {
            if (self.target) |t| t.deinit();
            self.target = null;
        }

        fn crashAndRecover(self: *Self, inflight: ?State) error{ FuzzFailed, OutOfMemory }!void {
            self.stats.crashes += 1;
            if (self.in_txn) self.oracle.abort();
            self.in_txn = false;
            self.closeReaders();
            self.dropTarget();

            const dev = self.dev.?;
            const style: sim_mod.CrashStyle = switch (self.rand().uintLessThan(u8, 6)) {
                0 => .drop_all,
                1 => .keep_all,
                else => .random,
            };
            const image = try dev.crashImage(style);
            defer self.allocator.free(image);
            const cands = [3]?State{ inflight, self.last, null };

            if (self.chance(self.cfg.flip_permille)) {
                const flipped = try self.allocator.dupe(u8, image);
                defer self.allocator.free(flipped);
                const hit = dev.flipBit(flipped, null, null);
                self.flip_page = hit;
                self.flip_kind = if (hit * sim_mod.page_size + 4 < image.len) image[@intCast(hit * sim_mod.page_size + 4)] else 0;
                self.stats.flips += 1;
                switch (try self.reopenOn(flipped, cands, true)) {
                    .harmless => {
                        self.stats.flips_harmless += 1;
                        return;
                    },
                    .fell_back => {
                        self.stats.flips_fell_back += 1;
                        return;
                    },
                    .detected => self.stats.flips_detected += 1,
                    .mismatch => {
                        // Wrong data after a flip: corruption that slipped through, unless the
                        // unflipped image is wrong too (then it is plain data loss).
                        self.dropTarget();
                        if (try self.reopenOn(image, cands, false) == .mismatch) {
                            self.stats.data_loss += 1;
                            return self.fail("recovered state is neither the last commit nor the in-flight one (inflight={})", .{cands[0] != null});
                        }
                        self.stats.undetected_corruption += 1;
                        return self.fail("bit flip in page {d} (kind {d}) returned wrong data instead of error.Corrupt (inflight={}, seen={d})", .{ self.flip_page, self.flip_kind, cands[0] != null, self.last_seen });
                    },
                }
                self.dropTarget();
            }
            // Without a flip (or after a detected one) recovery must be exact.
            if (try self.reopenOn(image, cands, false) == .mismatch) {
                self.stats.data_loss += 1;
                return self.fail("recovered state is neither the last commit nor the in-flight one (inflight={})", .{cands[0] != null});
            }
        }

        const Outcome = enum { harmless, detected, fell_back, mismatch };

        fn reopenOn(self: *Self, image: []const u8, cands: [3]?State, flipped: bool) error{ FuzzFailed, OutOfMemory }!Outcome {
            const dev = self.dev.?;
            const seed = dev.prng.random().int(u64);
            dev.deinit();
            dev.* = try SimBlockDevice.initFromImage(self.allocator, seed, image);

            self.target = self.openTarget() catch |e| {
                if (flipped and e == error.Corrupt) return .detected;
                return self.fail("reopen after crash failed: {t} (flipped={})", .{ e, flipped });
            };
            const t = self.target.?;
            // A flip in the newest metapage is indistinguishable from a torn one: the store
            // may fall back to the commit before `last`, and must say it did.
            const with_prev = [3]?State{ cands[0], cands[1], if (flipped and t.fellBack()) self.prev else null };
            var c = Collector.init(&with_prev, false);
            t.scanCommitted(&c) catch |e| switch (e) {
                error.Mismatch => {},
                error.Corrupt => {
                    if (flipped) return .detected;
                    return self.fail("corruption reported after a crash without a bit flip", .{});
                },
                else => return self.fail("scan after reopen failed: {t}", .{e}),
            };
            self.last_seen = c.seen;
            const m = c.matched() orelse return .mismatch;
            const state = with_prev[m].?;
            switch (m) {
                0 => {
                    self.stats.recovered_inflight += 1;
                    self.prev = self.last;
                    self.last = state;
                },
                1 => self.stats.recovered_last += 1,
                else => self.last = state,
            }
            self.oracle.reset(state);
            return if (m == 2) .fell_back else .harmless;
        }

        /// Full scan of the committed state against `cands`.
        fn verifyCommitted(self: *Self, cands: []const ?State) error{ FuzzFailed, OutOfMemory }!void {
            var c = Collector.init(cands, false);
            self.target.?.scanCommitted(&c) catch |e| switch (e) {
                error.Mismatch => {},
                else => return self.fail("committed scan failed: {t}", .{e}),
            };
            if (c.matched() == null) {
                self.stats.data_loss += 1;
                return self.fail("committed state differs from oracle ({d} entries read)", .{c.seen});
            }
        }
    };
}

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn describe(v: ?[]const u8) []const u8 {
    return if (v == null) "null" else "bytes";
}
