//! Deterministic fuzzer for several processes on one file (SPEC §12): simulated processes
//! over one `SimBlockDevice` and one simulated lock table, all driven by one seed.
//!
//! Processes open, read, write and close in any order; another process acts in the middle
//! of a call; a process is killed at any call, or power is lost for all of them. Checked:
//!   - a snapshot equals one commit for its whole life, whoever writes meanwhile;
//!   - a new snapshot is the last commit, or the one whose writer died just before
//!     returning, and once one answer is seen it stays;
//!   - after a power loss, nothing any process had seen committed is gone;
//!   - no page is reported corrupt, and no operation fails unless its process was killed.

const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const Txn = db_mod.Txn;
const SimBlockDevice = @import("sim.zig").SimBlockDevice;
const simlocks = @import("simlocks.zig");
const Kernel = simlocks.Kernel;
const Proc = simlocks.Proc;
const oracle_mod = @import("oracle.zig");
const Oracle = oracle_mod.Oracle;
const State = oracle_mod.State;
const Collector = @import("fuzz.zig").Collector;
const mutation = @import("mutation.zig");

pub const Stats = struct {
    ops: u64 = 0,
    opens: u64 = 0,
    first_opens: u64 = 0,
    commits: u64 = 0,
    handoffs: u64 = 0,
    snapshots: u64 = 0,
    snapshot_checks: u64 = 0,
    kills: u64 = 0,
    kills_mid_commit: u64 = 0,
    power_losses: u64 = 0,
    interleaved: u64 = 0,
    busy: u64 = 0,
    compactions: u64 = 0,
    max_pages: u64 = 0,

    pub fn add(a: *Stats, b: Stats) void {
        inline for (.{ "ops", "opens", "first_opens", "commits", "handoffs", "snapshots", "snapshot_checks", "kills", "kills_mid_commit", "power_losses", "interleaved", "busy", "compactions" }) |f|
            @field(a, f) += @field(b, f);
        a.max_pages = @max(a.max_pages, b.max_pages);
    }
};

const Fail = error{ FuzzFailed, OutOfMemory };

const Reader = struct { txn: Txn, snapshot: State };

const P = struct {
    proc: Proc,
    db: ?*Db = null,
    readers: [2]?Reader = .{ null, null },
    /// The open write transaction, if this process has it.
    writer: ?Txn = null,
    /// Inside a call: the interleaved step must pick another process.
    busy: bool = false,
};

pub const Multi = struct {
    allocator: std.mem.Allocator,
    seed: u64,
    prng: std.Random.DefaultPrng,
    dev: SimBlockDevice,
    kernel: Kernel,
    procs: [4]P = undefined,
    oracle: Oracle,
    /// The published commit.
    last: State = &.{},
    /// A commit whose writer has not returned (running, or dead).
    limbo: ?State = null,
    /// The limbo commit's writer died and someone has since seen the commit before it:
    /// it may only come back through a first open.
    limbo_passed_over: bool = false,
    last_writer: usize = 0,
    depth: u32 = 0,
    stats: Stats = .{},
    failure: [512]u8 = undefined,
    failure_len: usize = 0,
    val: [12_000]u8 = undefined,

    pub fn create(allocator: std.mem.Allocator, seed: u64) !*Multi {
        const m = try allocator.create(Multi);
        m.* = .{
            .allocator = allocator,
            .seed = seed,
            .prng = std.Random.DefaultPrng.init(seed),
            .dev = SimBlockDevice.init(allocator, seed ^ 0xD15C),
            .kernel = Kernel.init(allocator, seed ^ 0x10C5),
            .oracle = Oracle.init(allocator),
        };
        for (&m.procs) |*p| p.* = .{ .proc = Proc.spawn(&m.kernel, m.dev.storage()) };
        m.kernel.interleave = interleave;
        m.kernel.interleave_ctx = m;
        return m;
    }

    pub fn destroy(m: *Multi) void {
        m.kernel.interleave = null;
        for (&m.procs) |*p| m.reap(p);
        m.kernel.deinit();
        m.dev.deinit();
        m.oracle.deinit();
        m.allocator.destroy(m);
    }

    pub fn failureMessage(m: *const Multi) []const u8 {
        return m.failure[0..m.failure_len];
    }

    fn fail(m: *Multi, comptime fmt: []const u8, args: anytype) error{FuzzFailed} {
        if (m.failure_len > 0) return error.FuzzFailed; // keep the first
        var w: std.Io.Writer = .fixed(&m.failure);
        w.print("multi seed={d} op={d}: ", .{ m.seed, m.stats.ops }) catch {};
        w.print(fmt, args) catch {};
        m.failure_len = w.end;
        return error.FuzzFailed;
    }

    fn rnd(m: *Multi) std.Random {
        return m.prng.random();
    }

    fn below(m: *Multi, n: usize) usize {
        return m.rnd().uintLessThan(usize, n);
    }

    // ---- processes ------------------------------------------------------------------------

    /// Free a dead process's memory (the model of its exit). Its calls all fail.
    fn reap(m: *Multi, p: *P) void {
        p.proc.kill();
        for (&p.readers) |*r| {
            if (r.*) |*x| x.txn.end();
            r.* = null;
        }
        if (p.writer) |*w| {
            w.abort();
            m.oracle.abort();
        }
        p.writer = null;
        if (p.db) |d| d.close();
        p.db = null;
        p.proc = Proc.spawn(&m.kernel, m.dev.storage());
    }

    fn closeProc(_: *Multi, p: *P) void {
        for (&p.readers) |*s| {
            if (s.*) |*x| x.txn.end();
            s.* = null;
        }
        p.db.?.close();
        p.db = null;
    }

    fn killProc(m: *Multi, p: *P) void {
        m.stats.kills += 1;
        m.reap(p);
    }

    fn liveCount(m: *const Multi) usize {
        var n: usize = 0;
        for (m.procs) |p| n += @intFromBool(p.db != null and !p.proc.dead);
        return n;
    }

    /// A call failed. Fine if its process was killed or power is gone; else a bug.
    fn died(m: *Multi, p: *P, what: []const u8, e: anyerror) Fail!void {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (m.dev.dead) return; // handled by the outer step
        if (!p.proc.dead) return m.fail("{s} failed in a live process: {t}", .{ what, e });
        m.killProc(p);
    }

    fn arm(m: *Multi, p: *P, permille: usize, within: usize) void {
        if (m.depth == 0 and m.below(1000) < permille) p.proc.kill_in = 1 + m.below(within);
    }

    fn openProc(m: *Multi, p: *P) Fail!void {
        const first = m.liveCount() == 0;
        m.arm(p, 80, 10);
        p.busy = true;
        defer p.busy = false;
        const d = Db.openLocked(m.allocator, p.proc.storage(), p.proc.locks(), .{
            .cache_pages = if (m.rnd().boolean()) 0 else 16,
            .max_readers = 4,
        }) catch |e| {
            if (m.dev.dead) return;
            return m.died(p, "open", e);
        };
        p.db = d;
        p.proc.kill_in = null;
        m.stats.opens += 1;
        if (!first and m.liveCount() == 1) {
            // The others went while this one was opening: it may have recovered the file,
            // or joined their session just before they left.
            m.limbo_passed_over = false;
            try m.observe(p);
        } else if (first) {
            // Recovery chose; whatever it did not choose is overwritten.
            m.stats.first_opens += 1;
            m.limbo_passed_over = false;
            try m.observe(p);
            if (p.db != null) m.limbo = null;
        }
    }

    // ---- what a snapshot may show -----------------------------------------------------------

    fn scan(t: *Txn, c: *Collector) !void {
        var cur = t.cursor();
        defer cur.deinit();
        var e = try cur.first();
        while (e) |kv| : (e = try cur.next()) try c.visit(kv.key, kv.value);
    }

    /// Match a fresh snapshot against the acceptable commits and record which one it is.
    fn classify(m: *Multi, t: *Txn) !State {
        const maybe: ?State = if (m.limbo_passed_over) null else m.limbo;
        var c = Collector.init(&.{ m.last, maybe }, false);
        scan(t, &c) catch |e| switch (e) {
            error.Mismatch => {},
            else => return e,
        };
        const i = c.matched() orelse return m.fail("a new snapshot is neither the last commit nor the interrupted one ({d} entries read, limbo={}, passed over={})", .{ c.seen, m.limbo != null, m.limbo_passed_over });
        if (i == 1) {
            m.last = maybe.?;
            m.limbo = null;
        } else if (m.limbo != null and !m.committing()) m.limbo_passed_over = true;
        return m.last;
    }

    fn committing(m: *const Multi) bool {
        for (m.procs) |p| if (p.writer != null) return true;
        return false;
    }

    fn observe(m: *Multi, p: *P) Fail!void {
        var t = p.db.?.beginRead() catch |e| return m.died(p, "beginRead", e);
        defer t.end();
        _ = m.classify(&t) catch |e| switch (e) {
            error.FuzzFailed => return error.FuzzFailed,
            else => return m.died(p, "scan", e),
        };
    }

    // ---- operations ---------------------------------------------------------------------------

    fn key(m: *Multi, buf: *[40]u8) []const u8 {
        const n = m.below(90);
        const len = 4 + (n * 7) % 30;
        @memset(buf[0..len], @intCast('a' + n % 26));
        for (buf[0..4], [4]usize{ 1000, 100, 10, 1 }) |*c, unit| c.* = @intCast('0' + n / unit % 10);
        return buf[0..len];
    }

    fn value(m: *Multi) []const u8 {
        const len = if (m.below(12) == 0) 900 + m.below(11_000) else m.below(300);
        m.rnd().bytes(m.val[0..len]);
        return m.val[0..len];
    }

    fn openReader(m: *Multi, p: *P, slot: *?Reader) Fail!void {
        m.arm(p, 40, 4);
        p.busy = true;
        defer p.busy = false;
        var t = p.db.?.beginRead() catch |e| return m.died(p, "beginRead", e);
        p.proc.kill_in = null;
        const s = m.classify(&t) catch |e| {
            t.end();
            if (e == error.FuzzFailed) return error.FuzzFailed;
            return m.died(p, "scan", e);
        };
        slot.* = .{ .txn = t, .snapshot = s };
        m.stats.snapshots += 1;
    }

    fn checkReader(m: *Multi, p: *P, r: *Reader) Fail!void {
        var c = Collector.init(&.{r.snapshot}, false);
        scan(&r.txn, &c) catch |e| switch (e) {
            error.Mismatch => {},
            else => return m.died(p, "snapshot scan", e),
        };
        if (c.matched() == null) return m.fail("a snapshot changed under its reader", .{});
        m.stats.snapshot_checks += 1;
    }

    fn beginWriter(m: *Multi, p: *P) Fail!bool {
        const taken = m.committing();
        m.arm(p, 60, 8);
        p.busy = true;
        defer p.busy = false;
        const t = p.db.?.beginWrite() catch |e| {
            if (e == error.WriterActive and (taken or m.depth > 0 or m.committing())) {
                p.proc.kill_in = null;
                m.stats.busy += 1;
                return false;
            }
            try m.died(p, "beginWrite", e);
            return false;
        };
        p.proc.kill_in = null;
        if (m.committing()) {
            p.writer = t;
            m.oracle.abort();
            return m.fail("two write transactions at once", .{});
        }
        p.writer = t;
        m.oracle.in_txn = true;
        _ = m.classify(&p.writer.?) catch |e| {
            if (e == error.FuzzFailed) return error.FuzzFailed;
            try m.died(p, "scan", e);
            return false;
        };
        m.oracle.in_txn = false;
        // A dead writer's commit that this transaction does not build on is overwritten.
        m.limbo = null;
        m.limbo_passed_over = false;
        m.oracle.reset(m.last);
        m.oracle.begin();
        const me = m.index(p);
        if (me != m.last_writer) m.stats.handoffs += 1;
        m.last_writer = me;
        return true;
    }

    fn index(m: *const Multi, p: *const P) usize {
        return (@intFromPtr(p) - @intFromPtr(&m.procs)) / @sizeOf(P);
    }

    fn change(m: *Multi, p: *P, n: usize) Fail!void {
        const w = &p.writer.?;
        for (0..n) |_| {
            var kb: [40]u8 = undefined;
            const k = m.key(&kb);
            if (m.below(4) == 0) {
                const got = w.delete(k) catch |e| return m.died(p, "delete", e);
                if (got != try m.oracle.delete(k)) return m.fail("delete disagrees with the oracle", .{});
            } else {
                const v = m.value();
                w.put(k, v) catch |e| return m.died(p, "put", e);
                try m.oracle.put(k, v);
            }
        }
    }

    fn commitWriter(m: *Multi, p: *P) Fail!void {
        const pending = try m.oracle.pendingState();
        m.limbo = pending;
        m.limbo_passed_over = false;
        if (m.depth == 0) {
            if (m.below(1000) < 150) m.dev.armPowerLoss(1 + m.below(10));
            m.arm(p, 200, 14);
        }
        p.busy = true;
        defer p.busy = false;
        const before = p.db.?.meta.txn;
        p.writer.?.commit() catch |e| {
            p.writer = null;
            m.oracle.abort();
            if (!m.dev.dead) m.stats.kills_mid_commit += 1;
            // Someone who looked during the commit saw the one before; that is still allowed
            // to change until the writer is known dead.
            return m.died(p, "commit", e);
        };
        p.writer = null;
        m.oracle.abort();
        m.dev.disarm();
        p.proc.kill_in = null;
        m.last = pending;
        m.limbo = null;
        if (p.db.?.meta.txn != before) m.stats.commits += 1;
        m.stats.max_pages = @max(m.stats.max_pages, p.db.?.meta.page_count);
    }

    fn compactFile(m: *Multi, p: *P) Fail!void {
        if (m.committing()) return;
        // Whatever a dead writer left is settled by the first round's beginWrite, so settle
        // the model the same way first.
        if (!try m.beginWriter(p)) return;
        p.writer.?.abort();
        p.writer = null;
        m.oracle.abort();
        if (m.depth == 0 and m.below(1000) < 150) m.dev.armPowerLoss(1 + m.below(30));
        m.arm(p, 200, 60);
        p.busy = true;
        defer p.busy = false;
        const others = m.stats.interleaved;
        const got = p.db.?.compact(.{ .max_pages = 64 }) catch |e| {
            // Another process may take the lock between two rounds.
            if (e == error.WriterActive) {
                p.proc.kill_in = null;
                m.dev.disarm();
                return;
            }
            return m.died(p, "compact", e);
        };
        m.dev.disarm();
        p.proc.kill_in = null;
        if (others == m.stats.interleaved and got.pages_after > got.pages_before + 8) return m.fail("compact grew the file from {d} to {d} pages", .{ got.pages_before, got.pages_after });
        m.stats.compactions += 1;
    }

    fn quickCommit(m: *Multi, p: *P) Fail!void {
        if (!try m.beginWriter(p)) return;
        try m.change(p, 1 + m.below(12));
        if (p.writer != null) try m.commitWriter(p);
    }

    fn powerLoss(m: *Multi) Fail!void {
        m.stats.power_losses += 1;
        for (&m.procs) |*p| m.reap(p);
        const style: @import("sim.zig").CrashStyle = switch (m.below(6)) {
            0 => .drop_all,
            1 => .keep_all,
            else => .random,
        };
        const image = try m.dev.crashImage(style);
        defer m.allocator.free(image);
        const seed = m.rnd().int(u64);
        m.dev.deinit();
        m.dev = try SimBlockDevice.initFromImage(m.allocator, seed, image);
        // The lock file was never synced: anything may be left of it.
        switch (m.below(3)) {
            0 => {},
            1 => m.kernel.state = @splat(0),
            else => m.rnd().bytes(m.kernel.state[0 .. 1 + m.below(m.kernel.state.len)]),
        }
        m.limbo_passed_over = false;
    }

    fn step(m: *Multi) Fail!void {
        const p = &m.procs[m.below(m.procs.len)];
        if (p.db == null) return m.openProc(p);
        const r = m.below(1000);
        if (r < 330) {
            if (p.writer == null) {
                if (!try m.beginWriter(p)) return;
            }
            try m.change(p, 1 + m.below(10));
            if (p.writer != null and m.below(3) != 0) try m.commitWriter(p);
        } else if (r < 400) {
            if (p.writer != null) try m.commitWriter(p);
        } else if (r < 420) {
            if (p.writer) |*w| {
                w.abort();
                p.writer = null;
                m.oracle.abort();
            }
        } else if (r < 800) {
            const slot = &p.readers[m.below(2)];
            if (slot.*) |*x| {
                try m.checkReader(p, x);
                if (slot.* != null and m.below(3) == 0) {
                    slot.*.?.txn.end();
                    slot.* = null;
                }
            } else try m.openReader(p, slot);
        } else if (r < 840) {
            if (p.writer != null) return;
            m.closeProc(p);
            if (m.liveCount() == 0) m.limbo_passed_over = false;
        } else if (r < 860) {
            m.killProc(p);
            if (m.liveCount() == 0) m.limbo_passed_over = false;
        } else if (r < 864) {
            // Everyone dies at once, power stays on.
            for (&m.procs) |*q| m.killProc(q);
            m.limbo_passed_over = false;
        } else if (r < 890) {
            try m.compactFile(p);
        } else if (r < 892) {
            m.dev.dead = true;
        }
    }

    /// Between two calls of process `outer`, something happens in another one.
    fn interleave(ctx: *anyopaque, outer: *Proc) void {
        const m: *Multi = @ptrCast(@alignCast(ctx));
        if (m.depth > 0 or m.dev.dead or m.failure_len > 0 or m.below(100) >= 12) return;
        m.depth = 1;
        defer m.depth = 0;
        const p = &m.procs[m.below(m.procs.len)];
        if (&p.proc == outer or p.busy or p.db == null or p.proc.dead) return;
        m.stats.interleaved += 1;
        m.other(p) catch |e| {
            if (m.failure_len == 0 and !m.dev.dead) m.fail("interleaved step: {t}", .{e}) catch {};
        };
    }

    fn other(m: *Multi, p: *P) Fail!void {
        if (m.below(8) == 0) {
            if (p.writer != null) return;
            if (m.below(2) == 0) return m.killProc(p);
            return m.closeProc(p);
        }
        if (m.below(2) == 0) {
            const slot = &p.readers[m.below(2)];
            if (slot.*) |*x| return m.checkReader(p, x);
            return m.openReader(p, slot);
        }
        // Several commits, so pages freed by the first are reused by the last.
        if (p.writer != null or m.committing()) return;
        for (0..1 + m.below(3)) |_| {
            if (p.db == null or m.dev.dead) return;
            try m.quickCommit(p);
        }
    }

    pub fn run(m: *Multi, ops: u64) Fail!void {
        while (m.stats.ops < ops) : (m.stats.ops += 1) {
            try m.step();
            if (m.failure_len > 0) return error.FuzzFailed;
            if (m.dev.dead) try m.powerLoss();
        }
        // Everything that ever committed is still there for a fresh process.
        for (&m.procs) |*p| m.reap(p);
        m.limbo_passed_over = false;
        while (m.procs[0].db == null) {
            try m.openProc(&m.procs[0]);
            if (m.dev.dead) try m.powerLoss();
        }
        try m.observe(&m.procs[0]);
    }
};

pub fn runSeeds(allocator: std.mem.Allocator, first: u64, seeds: u64, ops: u64, report: *const fn ([]const u8) void) !Stats {
    var total: Stats = .{};
    var s = first;
    while (s < first + seeds) : (s += 1) {
        const m = try Multi.create(allocator, s);
        defer m.destroy();
        m.run(ops) catch |e| {
            if (e == error.FuzzFailed) report(m.failureMessage());
            return e;
        };
        total.add(m.stats);
    }
    return total;
}

fn printReport(msg: []const u8) void {
    std.debug.print("zig_db multi-process fuzz FAILED {s}\n", .{msg});
}

test "open: a filesystem whose locks exclude nobody is refused" {
    const m = try Multi.create(std.testing.allocator, 1);
    defer m.destroy();
    m.kernel.interleave = null;
    m.kernel.enforced = false;
    const p = &m.procs[0].proc;
    for ([_]db_mod.Access{ .shared, .exclusive }) |access|
        try std.testing.expectError(error.LockingUnsupported, Db.openLocked(std.testing.allocator, p.storage(), p.locks(), .{ .access = access }));
    try std.testing.expectEqual(@as(usize, 0), m.kernel.held.items.len);
}

test "fuzz: simulated processes share a file through kills and power loss" {
    if (mutation.current() != .none) return error.SkipZigTest;
    const s = try runSeeds(std.testing.allocator, 1, 6, 1500, printReport);
    try std.testing.expect(s.kills > 0 and s.power_losses > 0 and s.handoffs > 0 and s.interleaved > 0);
}
