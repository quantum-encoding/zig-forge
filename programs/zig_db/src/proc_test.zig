//! `zig-db-proc [seconds] [seed] [directory] [mutation]`: the multi-process rules (SPEC §12) with real processes,
//! real files and real SIGKILLs (0 seconds: without the random stress). Needs no libc on Linux. Exit 0 = every check passed.

const std = @import("std");
const builtin = @import("builtin");
const zdb = @import("root.zig");
const file = @import("file.zig");
const locks = @import("locks.zig");
const share = @import("share.zig");
const clock = @import("clock.zig");
const mutation = @import("mutation.zig");
const verify = @import("verify.zig");

const Db = zdb.Db;
const raw_linux = builtin.os.tag == .linux and !builtin.link_libc;
const linux = std.os.linux;
const alloc = std.heap.page_allocator;

// ---- processes ----------------------------------------------------------------------------

const Pid = i32;
extern "c" fn fork() c_int;

fn forkProc() !Pid {
    if (raw_linux) {
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
        return @intCast(rc);
    }
    const rc = fork();
    if (rc < 0) return error.ForkFailed;
    return rc;
}

fn exitNow(code: u8) noreturn {
    if (raw_linux) linux.exit_group(code);
    std.c._exit(code);
}

const Sig = if (raw_linux) linux.SIG else std.c.SIG;

fn send(pid: Pid, sig: Sig) void {
    if (raw_linux) _ = linux.kill(pid, sig) else _ = std.c.kill(pid, sig);
}

/// Exit code, or null when a signal ended the process.
fn wait(pid: Pid) ?u8 {
    var st: c_int = 0;
    while (true) {
        if (raw_linux) {
            const e = linux.errno(linux.waitpid(pid, &st, 0));
            if (e == .INTR) continue;
        } else {
            const rc = std.c.waitpid(pid, &st, 0);
            if (rc < 0 and std.c.errno(rc) == .INTR) continue;
        }
        break;
    }
    const u: u32 = @bitCast(st);
    if (u & 0x7f != 0) return null;
    return @truncate(u >> 8);
}

fn kill9(pid: Pid) void {
    send(pid, .KILL);
    _ = wait(pid);
}

/// Memory every process sees (anonymous shared mapping; the library itself maps nothing).
const Board = extern struct {
    /// Highest generation whose commit has returned.
    acked: std.atomic.Value(u64) = .init(0),
    commits: std.atomic.Value(u64) = .init(0),
    snapshots: std.atomic.Value(u64) = .init(0),
    busy: std.atomic.Value(u64) = .init(0),
    compactions: std.atomic.Value(u64) = .init(0),
    max_pages: std.atomic.Value(u64) = .init(0),
    flag: std.atomic.Value(u64) = .init(0),
    errors: std.atomic.Value(u64) = .init(0),
};

var board: *Board = undefined;

fn mapBoard() !void {
    const len = std.heap.page_size_max;
    const p: [*]u8 = if (raw_linux) blk: {
        const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) return error.MapFailed;
        break :blk @ptrFromInt(rc);
    } else blk: {
        const m = std.c.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (m == std.c.MAP_FAILED) return error.MapFailed;
        break :blk @ptrCast(m);
    };
    board = @ptrCast(@alignCast(p));
    board.* = .{};
}

const print = std.debug.print;

/// Run `f` in a child; an error there is a nonzero exit.
fn spawn(comptime f: anytype, args: anytype) !Pid {
    const pid = try forkProc();
    if (pid != 0) return pid;
    @call(.auto, f, args) catch |e| {
        print("  child: {t}\n", .{e});
        exitNow(1);
    };
    exitNow(0);
}

fn waitFlag(v: u64) !void {
    const t0 = clock.nowNs();
    while (board.flag.load(.seq_cst) < v) {
        if (clock.nowNs() - t0 > 20 * std.time.ns_per_s) return error.ChildNeverReady;
        clock.sleepNs(200_000);
    }
}

fn hang() noreturn {
    while (true) clock.sleepNs(std.time.ns_per_s);
}

// ---- files ----------------------------------------------------------------------------------

var name_seed: u64 = 0;
var tmp_dir: []const u8 = "/tmp";

const Path = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn make(comptime label: []const u8) !Path {
        var p: Path = .{};
        name_seed += 1;
        const s = try std.fmt.bufPrint(&p.buf, "{s}/zig-db-proc-{d}-{d}-" ++ label ++ ".db", .{ tmp_dir, locks.getpid(), name_seed });
        p.len = s.len;
        return p;
    }

    fn get(p: *const Path) []const u8 {
        return p.buf[0..p.len];
    }

    fn lockFile(p: *const Path, buf: *[600]u8) []const u8 {
        @memcpy(buf[0..p.len], p.get());
        @memcpy(buf[p.len..][0..5], "-lock");
        return buf[0 .. p.len + 5];
    }

    fn remove(p: *const Path) void {
        var b: [600]u8 = undefined;
        file.unlink(p.lockFile(&b)) catch {};
        file.unlink(p.get()) catch {};
    }
};

fn linkFiles(from: []const u8, to: []const u8, symbolic: bool) !void {
    var fb: [600]u8 = undefined;
    var tb: [600]u8 = undefined;
    const f = try std.fmt.bufPrint(&fb, "{s}\x00", .{from});
    const t = try std.fmt.bufPrint(&tb, "{s}\x00", .{to});
    const fz: [*:0]const u8 = @ptrCast(f.ptr);
    const tz: [*:0]const u8 = @ptrCast(t.ptr);
    const ok = if (raw_linux)
        linux.errno(if (symbolic) linux.symlinkat(fz, linux.AT.FDCWD, tz) else linux.linkat(linux.AT.FDCWD, fz, linux.AT.FDCWD, tz, 0)) == .SUCCESS
    else
        (if (symbolic) std.c.symlink(fz, tz) else std.c.link(fz, tz)) == 0;
    if (!ok) return error.LinkFailed;
}

const opts: zdb.Options = .{ .sync = .fsync, .cache_pages = 0 };

// ---- a workload whose every commit is checkable ------------------------------------------------

const n_keys = 40;

fn valueLen(i: usize) usize {
    return if (i % 13 == 0) 9000 else 20 + i * 5;
}

/// Every key carries the same generation, so any mix of two commits shows.
fn writeGeneration(t: *zdb.Txn, gen: u64) !void {
    var v: [9000]u8 = undefined;
    @memset(&v, @truncate(gen *% 31));
    std.mem.writeInt(u64, v[0..8], gen, .little);
    var kb: [16]u8 = undefined;
    for (0..n_keys) |i| try t.put(try std.fmt.bufPrint(&kb, "key{d:0>4}", .{i}), v[0..valueLen(i)]);
}

fn readGeneration(t: *zdb.Txn) !u64 {
    var kb: [16]u8 = undefined;
    var gen: ?u64 = null;
    for (0..n_keys) |i| {
        const v = (try t.get(try std.fmt.bufPrint(&kb, "key{d:0>4}", .{i}))) orelse {
            if (i == 0) return 0;
            return error.KeyMissing;
        };
        if (v.len != valueLen(i)) return error.WrongLength;
        const g = std.mem.readInt(u64, v[0..8], .little);
        if (gen) |x| if (x != g) return error.MixedCommits;
        gen = g;
        for (v[8..]) |b| if (b != @as(u8, @truncate(g *% 31))) return error.WrongBytes;
    }
    return gen.?;
}

fn stressWriter(path: []const u8, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    while (true) {
        const db = try Db.openPath(alloc, path, opts);
        var left = 1 + r.uintLessThan(u32, 200);
        while (left > 0) : (left -= 1) {
            const seen = board.acked.load(.seq_cst);
            var t = db.beginWriteWait(10_000) catch |e| {
                if (e == error.WriterActive) {
                    _ = board.busy.fetchAdd(1, .seq_cst);
                    continue;
                }
                return e;
            };
            const g = try readGeneration(&t);
            if (g < seen) return error.LostCommit;
            try writeGeneration(&t, g + 1);
            if (r.uintLessThan(u8, 10) == 0) {
                t.abort();
                continue;
            }
            try t.commit();
            _ = board.acked.fetchMax(g + 1, .seq_cst);
            _ = board.commits.fetchAdd(1, .seq_cst);
            _ = board.max_pages.fetchMax(db.meta.page_count, .seq_cst);
            if (r.uintLessThan(u8, 25) == 0) {
                const c = db.compact(.{ .max_pages = 64, .wait_ms = 10_000 }) catch |e| {
                    if (e == error.WriterActive) continue;
                    return e;
                };
                if (c.truncate_failed) return error.TruncateFailed;
                _ = board.compactions.fetchAdd(1, .seq_cst);
            }
        }
        db.close();
    }
}

fn stressReader(path: []const u8, seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    while (true) {
        const db = try Db.openPath(alloc, path, .{ .sync = .fsync, .cache_pages = 0, .read_only = true });
        var left = 1 + r.uintLessThan(u32, 200);
        while (left > 0) : (left -= 1) {
            const seen = board.acked.load(.seq_cst);
            var t = try db.beginRead();
            const g = try readGeneration(&t);
            if (g < seen) return error.StaleSnapshot;
            clock.sleepNs(r.uintLessThan(u64, 4_000_000));
            if (try readGeneration(&t) != g) return error.SnapshotMoved;
            t.end();
            _ = board.snapshots.fetchAdd(1, .seq_cst);
        }
        db.close();
    }
}

fn stressWorker(i: usize, path: []const u8, seed: u64) !void {
    return if (i < 2) stressWriter(path, seed) else stressReader(path, seed);
}

/// Writers and readers killed at random moments and replaced, for `secs` seconds.
fn stress(secs: u64, seed: u64) !void {
    if (secs == 0) return;
    board.* = .{};
    const p = try Path.make("stress");
    defer p.remove();
    {
        // Exists before the read-only openers look for it.
        const db = try Db.openPath(alloc, p.get(), opts);
        var t = try db.beginWrite();
        try writeGeneration(&t, 1);
        try t.commit();
        db.close();
        board.acked.store(1, .seq_cst);
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var kids: [5]Pid = undefined;
    for (&kids, 0..) |*k, i| k.* = try spawn(stressWorker, .{ i, p.get(), r.int(u64) });
    var kills: u64 = 0;
    const t0 = clock.nowNs();
    while (clock.nowNs() - t0 < secs * std.time.ns_per_s) {
        clock.sleepNs(r.uintLessThan(u64, 12_000_000));
        // Now and then everybody dies, so the next open is a first open.
        const all = r.uintLessThan(u8, 40) == 0;
        const one = r.uintLessThan(usize, kids.len);
        for (&kids, 0..) |*k, i| if (all or i == one) {
            send(k.*, .KILL);
        };
        for (&kids, 0..) |*k, i| if (all or i == one) {
            if (wait(k.*)) |code| {
                print("  a worker had failed on its own (exit {d})\n", .{code});
                k.* = 0;
                for (kids) |x| if (x > 0) kill9(x);
                return error.WorkerFailed;
            }
            kills += 1;
        };
        for (&kids, 0..) |*k, i| if (all or i == one) {
            k.* = try spawn(stressWorker, .{ i, p.get(), r.int(u64) });
        };
    }
    for (kids) |k| send(k, .KILL);
    var bad = false;
    for (kids) |k| if (wait(k) != null) {
        bad = true;
    };
    if (bad) return error.WorkerFailed;
    const db = try Db.openPath(alloc, p.get(), opts);
    defer db.close();
    var t = try db.beginRead();
    defer t.end();
    const g = try readGeneration(&t);
    if (g < board.acked.load(.seq_cst)) return error.LostCommit;
    print("  {d} kills, {d} commits, {d} snapshots, {d} compactions, {d} pages at most, generation {d}\n", .{ kills, board.commits.load(.seq_cst), board.snapshots.load(.seq_cst), board.compactions.load(.seq_cst), board.max_pages.load(.seq_cst), g });
    if (board.commits.load(.seq_cst) == 0 or board.snapshots.load(.seq_cst) == 0) return error.NothingHappened;
}

// ---- single rules --------------------------------------------------------------------------------

fn commitGenerations(db: *Db, n: u64) !void {
    for (0..n) |_| {
        var t = try db.beginWriteWait(10_000);
        const g = try readGeneration(&t);
        try writeGeneration(&t, g + 1);
        try t.commit();
    }
}

fn holdSnapshot(path: []const u8) !void {
    const db = try Db.openPath(alloc, path, opts);
    var t = try db.beginRead();
    const g = try readGeneration(&t);
    board.flag.store(1, .seq_cst);
    // Until told to look again.
    while (board.flag.load(.seq_cst) < 2) clock.sleepNs(200_000);
    if (try readGeneration(&t) != g) return error.SnapshotMoved;
    board.flag.store(3, .seq_cst);
    hang();
}

/// A stopped reader keeps its pages; a killed one gives them back at once.
fn readerPins() !void {
    board.* = .{};
    const p = try Path.make("pins");
    defer p.remove();
    const db = try Db.openPath(alloc, p.get(), opts);
    defer db.close();
    try commitGenerations(db, 5);
    const kid = try spawn(holdSnapshot, .{p.get()});
    errdefer kill9(kid);
    try waitFlag(1);
    send(kid, .STOP);
    const before = db.meta.page_count;
    try commitGenerations(db, 60);
    const held = db.meta.page_count;
    if (held < before + 60) return error.PagesReusedUnderAReader;
    send(kid, .CONT);
    board.flag.store(2, .seq_cst);
    try waitFlag(3);
    kill9(kid);
    try commitGenerations(db, 60);
    if (db.meta.page_count > held + 4) return error.DeadReaderStillPins;
}

fn holdWriter(path: []const u8) !void {
    const db = try Db.openPath(alloc, path, opts);
    var t = try db.beginWrite();
    try t.put("never", "committed");
    board.flag.store(1, .seq_cst);
    hang();
}

fn writerLock() !void {
    board.* = .{};
    const p = try Path.make("writer");
    defer p.remove();
    const db = try Db.openPath(alloc, p.get(), opts);
    defer db.close();
    const kid = try spawn(holdWriter, .{p.get()});
    errdefer kill9(kid);
    try waitFlag(1);
    if (db.beginWrite()) |_| return error.TwoWriters else |e| if (e != error.WriterActive) return e;
    const t0 = clock.nowNs();
    if (db.beginWriteWait(50)) |_| return error.TwoWriters else |e| if (e != error.WriterActive) return e;
    if (clock.nowNs() - t0 < 45 * std.time.ns_per_ms) return error.GaveUpEarly;
    kill9(kid);
    var t = try db.beginWrite();
    if (try t.get("never") != null) return error.UncommittedDataVisible;
    try t.commit();
}

fn expectError(want: anyerror, path: []const u8, o: zdb.Options) !void {
    if (Db.openPath(alloc, path, o)) |db| {
        db.close();
        print("  expected {t}, but the open succeeded\n", .{want});
        return error.ShouldHaveFailed;
    } else |e| if (e != want) {
        print("  expected {t}, got {t}\n", .{ want, e });
        return error.WrongError;
    }
}

/// Wait at the gate, then open and commit one key of our own.
fn createAndPut(path: []const u8, who: u64) !void {
    _ = board.commits.fetchAdd(1, .seq_cst);
    while (board.flag.load(.seq_cst) == 0) {}
    const db = try Db.openPath(alloc, path, opts);
    defer db.close();
    var t = try db.beginWriteWait(20_000);
    var kb: [8]u8 = undefined;
    try t.put(try std.fmt.bufPrint(&kb, "k{d}", .{who}), "here");
    try t.commit();
    _ = board.acked.fetchOr(@as(u64, 1) << @intCast(who), .seq_cst);
}

fn openForeign(path: []const u8, read_only: bool) !void {
    _ = board.commits.fetchAdd(1, .seq_cst);
    while (board.flag.load(.seq_cst) == 0) {}
    try expectError(error.NotADatabase, path, .{ .sync = .fsync, .cache_pages = 0, .read_only = read_only });
}

fn openGate(kids: usize) !void {
    const t0 = clock.nowNs();
    while (board.commits.load(.seq_cst) < kids) {
        if (clock.nowNs() - t0 > 20 * std.time.ns_per_s) return error.ChildNeverReady;
        clock.sleepNs(50_000);
    }
    board.flag.store(1, .seq_cst);
}

/// Processes that create one database at the same moment share it, whatever a creation cut
/// short had left there and whoever is killed on the way.
fn createTogether(seed: u64) !void {
    const page = @import("page.zig");
    var first: page.Page = undefined;
    page.writeMeta(&first, 0, .{ .txn = 1 });
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var killed: u32 = 0;
    var round: usize = 0;
    // However fast the storage is, go on until some kills have landed inside an open.
    while (round < 24 or (killed < 4 and round < 2000)) : (round += 1) {
        board.* = .{};
        const p = try Path.make("create");
        defer p.remove();
        if (round % 3 != 0) {
            // Left by a creation cut short: an empty file, or a first page torn somewhere.
            var fs = try file.FileStorage.open(p.get(), .fsync);
            defer fs.close();
            var torn: page.Page = @splat(0);
            const cut = r.uintLessThan(usize, 104);
            @memcpy(torn[0..cut], first[0..cut]);
            if (round % 3 == 1) try fs.storage().write(torn[0 .. cut + r.uintLessThan(usize, page.size - cut)], 0);
        }
        var kids: [3]Pid = undefined;
        for (&kids, 0..) |*k, i| k.* = try spawn(createAndPut, .{ p.get(), i });
        try openGate(kids.len);
        const victim: ?usize = if (round % 2 == 0) null else r.uintLessThan(usize, kids.len);
        if (victim) |v| {
            // From a microsecond to 4 ms, each scale as likely.
            clock.sleepNs(r.uintLessThan(u64, @as(u64, 1) << r.intRangeAtMost(u6, 10, 22)));
            send(kids[v], .KILL);
        }
        var failed = false;
        for (kids, 0..) |k, i| {
            const code = wait(k) orelse {
                killed += 1;
                if (victim != i) failed = true;
                continue;
            };
            if (code != 0) failed = true;
        }
        if (failed) return error.WorkerFailed;
        const db = try Db.openPath(alloc, p.get(), opts);
        defer db.close();
        var t = try db.beginRead();
        defer t.end();
        const acked = board.acked.load(.seq_cst);
        for (0..kids.len) |i| {
            var kb: [8]u8 = undefined;
            const there = try t.get(try std.fmt.bufPrint(&kb, "k{d}", .{i})) != null;
            if (acked >> @intCast(i) & 1 == 1 and !there) return error.LostCommit;
        }
    }
    if (killed < 4) return error.NothingHappened;
}

/// Processes that open a foreign file at the same moment all refuse it and change nothing.
fn foreignTogether(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var text: [8192]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = "notes, not a database\n"[i % 22];
    for (0..40) |_| {
        board.* = .{};
        const p = try Path.make("foreign");
        defer p.remove();
        const n = 1 + r.uintLessThan(usize, text.len);
        var fs = try file.FileStorage.open(p.get(), .fsync);
        defer fs.close();
        try fs.storage().write(text[0..n], 0);
        var kids: [3]Pid = undefined;
        for (&kids, 0..) |*k, i| k.* = try spawn(openForeign, .{ p.get(), i == 2 });
        try openGate(kids.len);
        var failed = false;
        for (kids) |k| if (wait(k) != 0) {
            failed = true;
        };
        if (failed) return error.WorkerFailed;
        var back: [8192]u8 = undefined;
        try fs.storage().read(back[0..n], 0);
        if (try fs.storage().size() != n or !std.mem.eql(u8, text[0..n], back[0..n])) return error.ForeignFileChanged;
    }
}

const exclusive: zdb.Options = .{ .sync = .fsync, .access = .exclusive };

fn accessModes() !void {
    const p = try Path.make("modes");
    defer p.remove();
    try expectError(error.FileNotFound, p.get(), .{ .read_only = true });
    {
        const db = try Db.openPath(alloc, p.get(), exclusive);
        defer db.close();
        try commitGenerations(db, 2);
        // Exclusive mode needs no lock file.
        var b: [600]u8 = undefined;
        if (file.openFd(p.lockFile(&b), .{})) |_| return error.UnexpectedLockFile else |_| {}
        try expectError(error.Locked, p.get(), opts);
        try expectError(error.Locked, p.get(), exclusive);
    }
    const a = try Db.openPath(alloc, p.get(), opts);
    defer a.close();
    try expectError(error.Locked, p.get(), exclusive);
    // Two handles in one process follow the same rules as two processes.
    const b = try Db.openPath(alloc, p.get(), opts);
    defer b.close();
    var t = try a.beginWrite();
    if (b.beginWrite()) |_| return error.TwoWriters else |e| if (e != error.WriterActive) return e;
    try writeGeneration(&t, 3);
    try t.commit();
    var r = try b.beginRead();
    defer r.end();
    if (try readGeneration(&r) != 3) return error.StaleSnapshot;
}

/// Two names for one file must not mean two lock files that ignore each other.
fn aliases() !void {
    const p = try Path.make("name");
    defer p.remove();
    for ([_]bool{ false, true }) |symbolic| {
        const q = try Path.make("alias");
        defer q.remove();
        {
            const db = try Db.openPath(alloc, p.get(), opts);
            db.close();
        }
        try linkFiles(p.get(), q.get(), symbolic);
        // A whole session through the alias leaves a valid but stale lock file there.
        (try Db.openPath(alloc, q.get(), opts)).close();
        const db = try Db.openPath(alloc, p.get(), opts);
        defer db.close();
        try expectError(error.LockFileMismatch, q.get(), opts);
        try expectError(error.Locked, q.get(), exclusive);
        var b: [600]u8 = undefined;
        try file.unlink(q.lockFile(&b));
        try expectError(error.LockFileMismatch, q.get(), opts);
        try commitGenerations(db, 1);
    }
}

fn hostileLockFile(seed: u64) !void {
    const p = try Path.make("hostile");
    defer p.remove();
    var b: [600]u8 = undefined;
    const lock_name = p.lockFile(&b);
    (try Db.openPath(alloc, p.get(), opts)).close();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const fd = try file.openFd(lock_name, .{});
    defer file.closeFd(fd);
    for (0..60) |round| {
        var junk: [locks.state_size]u8 = undefined;
        r.bytes(&junk);
        // Half of the time records that pass their checksum and lie.
        if (round % 2 == 0) for (0..2) |i| {
            const rec: share.Record = .{
                .nonce = r.uintLessThan(u64, share.session_len),
                .seq = r.uintLessThan(u64, 9),
                .txn = 1 + r.uintLessThan(u64, 50),
                .root = .{ .pgno = 2 + r.uintLessThan(u64, 60), .txn = 1 },
                .entries = r.int(u64),
                .page_count = 100,
            };
            junk[i * share.Record.size ..][0..share.Record.size].* = rec.encode();
        };
        // Left over from before: a first open does not care.
        try file.pwriteAll(fd, &junk, 0);
        const db = try Db.openPath(alloc, p.get(), opts);
        defer db.close();
        try commitGenerations(db, 2);
        // Scribbled over while open: a clean error, and the data stays good.
        try file.pwriteAll(fd, &junk, 0);
        if (db.beginRead()) |_| return error.TrustedAForeignRecord else |e| if (e != error.SessionLost) return e;
        if (db.beginWrite()) |_| return error.TrustedAForeignRecord else |e| if (e != error.SessionLost) return e;
        try expectError(error.LockFileMismatch, p.get(), opts);
    }
    const db = try Db.openPath(alloc, p.get(), opts);
    defer db.close();
    var t = try db.beginRead();
    defer t.end();
    if (try readGeneration(&t) != 120) return error.LostCommit;
}

fn useInherited(db: *Db, t: *zdb.Txn, w: *zdb.Txn) !void {
    if (db.beginRead()) |_| return error.ForkedHandleWorked else |e| if (e != error.Forked) return e;
    if (db.beginWrite()) |_| return error.ForkedHandleWorked else |e| if (e != error.Forked) return e;
    if (w.commit()) |_| return error.ForkedHandleWorked else |e| if (e != error.Forked) return e;
    t.end();
    db.close();
}

fn tryBegin(path: []const u8) !void {
    const db = try Db.openPath(alloc, path, opts);
    defer db.close();
    if (db.beginWrite()) |_| return error.TwoWriters else |e| if (e != error.WriterActive) return e;
}

fn forked() !void {
    const p = try Path.make("fork");
    defer p.remove();
    const db = try Db.openPath(alloc, p.get(), opts);
    defer db.close();
    try commitGenerations(db, 3);
    var t = try db.beginRead();
    defer t.end();
    var w = try db.beginWrite();
    defer w.abort();
    try writeGeneration(&w, 4);
    // The child ends the snapshot, fails to commit and closes: none of it may touch the
    // parent's locks.
    if (wait(try spawn(useInherited, .{ db, &t, &w })) != 0) return error.ChildFailed;
    if (wait(try spawn(tryBegin, .{p.get()})) != 0) return error.ParentLockLost;
    try w.commit();
    const other = try Db.openPath(alloc, p.get(), opts);
    defer other.close();
    const before = db.meta.page_count;
    try commitGenerations(other, 40);
    if (other.meta.page_count < before + 40) return error.PinLostByFork;
    if (try readGeneration(&t) != 3) return error.SnapshotMoved;
}

/// The file is replaced (a restored backup) under processes that have it open.
fn replaced() !void {
    const p = try Path.make("replaced");
    defer p.remove();
    const old = try Db.openPath(alloc, p.get(), opts);
    defer old.close();
    try commitGenerations(old, 3);
    try file.unlink(p.get());
    const new = try Db.openPath(alloc, p.get(), opts);
    defer new.close();
    try commitGenerations(new, 1);
    if (old.beginRead()) |_| return error.UsedAnotherSession else |e| if (e != error.SessionLost) return e;
    if (old.beginWrite()) |_| return error.UsedAnotherSession else |e| if (e != error.SessionLost) return e;
    var t = try new.beginRead();
    defer t.end();
    if (try readGeneration(&t) != 1) return error.WrongData;
}

/// One process shrinks the file while another one reads it; then nothing is left over.
fn shrinking() !void {
    board.* = .{};
    const p = try Path.make("shrink");
    defer p.remove();
    const db = try Db.openPath(alloc, p.get(), opts);
    defer db.close();
    try commitGenerations(db, 2);
    {
        var t = try db.beginWrite();
        defer t.abort();
        var v: [3000]u8 = undefined;
        @memset(&v, 1);
        var kb: [16]u8 = undefined;
        for (0..4000) |i| try t.put(try std.fmt.bufPrint(&kb, "bulk{d:0>5}", .{i}), v[0 .. 200 + i % 2800]);
        try t.commit();
        t = try db.beginWrite();
        for (0..4000) |i| _ = try t.delete(try std.fmt.bufPrint(&kb, "bulk{d:0>5}", .{i}));
        try t.commit();
    }
    const kid = try spawn(holdSnapshot, .{p.get()});
    errdefer kill9(kid);
    try waitFlag(1);
    const r1 = try db.compact(.{});
    try commitGenerations(db, 3);
    board.flag.store(2, .seq_cst);
    try waitFlag(3); // the child's snapshot still read back whole
    kill9(kid);
    const r2 = try db.compact(.{});
    const fd = try file.openFd(p.get(), .{});
    defer file.closeFd(fd);
    var fs: file.FileStorage = .{ .fd = fd, .sync_mode = .fsync };
    const size = try fs.storage().size();
    print("  {d} pages, {d} beside a snapshot, {d} after it, {d} bytes\n", .{ r1.pages_before, r1.pages_after, r2.pages_after, size });
    if (r2.pages_after > 150 or r2.blocked_by_readers or size != r2.pages_after * 4096) return error.NotShrunk;
    var t = try db.beginRead();
    defer t.end();
    if (try readGeneration(&t) != 5) return error.WrongData;
}

/// Holds a snapshot at all times, and moves on to the newest when told to.
fn overlappingReader(path: []const u8) !void {
    const db = try Db.openPath(alloc, path, opts);
    var a = try db.beginRead();
    var step: u64 = 1;
    board.acked.store(step, .seq_cst);
    while (true) {
        const want = board.flag.load(.seq_cst);
        if (want == handoff_done) break;
        if (want <= step) {
            clock.sleepNs(20_000);
            continue;
        }
        const b = try db.beginRead();
        a.end();
        a = b;
        step = want;
        board.acked.store(step, .seq_cst);
    }
    a.end();
    db.close();
}

const handoff_done = std.math.maxInt(u64);

fn waitAcked(v: u64) !void {
    const t0 = clock.nowNs();
    while (board.acked.load(.seq_cst) < v) {
        if (clock.nowNs() - t0 > 20 * std.time.ns_per_s) return error.ChildNeverReady;
        clock.sleepNs(20_000);
    }
}

/// Writers taking turns under readers that always overlap still reuse pages. The reader
/// moves on after every fifth commit, never by the clock, so the file has one right size.
fn handoffReuse() !void {
    board.* = .{};
    const p = try Path.make("handoff");
    defer p.remove();
    const a = try Db.openPath(alloc, p.get(), opts);
    defer a.close();
    const b = try Db.openPath(alloc, p.get(), opts);
    defer b.close();
    const kid = try spawn(overlappingReader, .{p.get()});
    errdefer kill9(kid);
    try waitAcked(1);
    var settled: u64 = 0;
    for (0..600) |i| {
        try commitGenerations(if (i % 2 == 0) a else b, 1);
        if (i % 5 == 4) {
            const step = 2 + i / 5;
            board.flag.store(step, .seq_cst);
            try waitAcked(step);
        }
        if (i == 100) settled = @max(a.meta.page_count, b.meta.page_count);
    }
    board.flag.store(handoff_done, .seq_cst);
    if (wait(kid) != 0) return error.ReaderFailed;
    const end = @max(a.meta.page_count, b.meta.page_count);
    const r = try wholeFile(p.get());
    print("  {d} pages after 100 hand-offs, {d} after 600, {d} of them free\n", .{ settled, end, r.free });
    if (end > settled) return error.FileKeepsGrowing;
}

/// Every page of the file on disk is in use or free, once (verify.zig).
fn wholeFile(path: []const u8) !verify.Report {
    const fd = try file.openFd(path, .{});
    defer file.closeFd(fd);
    var fs: file.FileStorage = .{ .fd = fd, .sync_mode = .fsync };
    const image = try alloc.alloc(u8, @intCast(try fs.storage().size()));
    defer alloc.free(image);
    try fs.storage().read(image, 0);
    return verify.check(alloc, image);
}

pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const secs: u64 = if (argv.len > 1) try std.fmt.parseInt(u64, argv[1], 10) else 4;
    const seed: u64 = if (argv.len > 2) try std.fmt.parseInt(u64, argv[2], 0) else 1;
    if (argv.len > 3) {
        tmp_dir = argv[3];
    } else if (builtin.link_libc) {
        if (std.c.getenv("TMPDIR")) |t| tmp_dir = std.mem.trimEnd(u8, std.mem.span(t), "/");
    }
    try mapBoard();
    // A fault for a `-Dmutation=selectable` build.
    if (argv.len > 4 and !mutation.select(argv[4])) return 2;

    var failed: u32 = 0;
    inline for (.{
        .{ "access modes", accessModes, .{} },
        .{ "creating one database together", createTogether, .{seed} },
        .{ "foreign file opened together", foreignTogether, .{seed} },
        .{ "writer lock and its death", writerLock, .{} },
        .{ "reader pins, stopped and killed", readerPins, .{} },
        .{ "links to one file", aliases, .{} },
        .{ "hostile lock file", hostileLockFile, .{seed} },
        .{ "fork", forked, .{} },
        .{ "file replaced while open", replaced, .{} },
        .{ "page reuse across writer hand-offs", handoffReuse, .{} },
        .{ "shrinking beside a reader", shrinking, .{} },
        .{ "stress with kills", stress, .{ secs, seed } },
    }) |c| {
        const t0 = clock.nowNs();
        if (@call(.auto, c[1], c[2])) |_| {
            print("ok   {s} ({d} ms)\n", .{ c[0], (clock.nowNs() - t0) / std.time.ns_per_ms });
        } else |e| {
            print("FAIL {s}: {t}\n", .{ c[0], e });
            failed += 1;
        }
    }
    print("PROC {s}\n", .{if (failed == 0) "PASS" else "FAIL"});
    return if (failed == 0) 0 else 1;
}
