//! `zig build bench`: throughput and latency on a real file in $TMPDIR (deleted after
//! each section). Prints one line per measurement.

const std = @import("std");
const builtin = @import("builtin");
const zdb = @import("zig_db");
const clock = @import("clock.zig");

const Db = zdb.Db;

var path_buf: [512]u8 = undefined;

fn tmpPath(label: []const u8) []const u8 {
    const base: []const u8 = if (builtin.link_libc) blk: {
        const t = std.c.getenv("TMPDIR") orelse break :blk "/tmp";
        break :blk std.mem.trimEnd(u8, std.mem.span(t), "/");
    } else "/tmp";
    return std.fmt.bufPrint(&path_buf, "{s}/zig-db-bench-{s}.db", .{ base, label }) catch @panic("TMPDIR path too long");
}

fn remove(path: []const u8) void {
    var b: [600]u8 = undefined;
    zdb.unlink(std.fmt.bufPrint(&b, "{s}-lock", .{path}) catch return) catch {};
    zdb.unlink(path) catch {};
}

/// Options for each access mode this library version has (older ones have none).
const has_access = @hasField(zdb.Options, "access");

fn fileSize(path: []const u8) u64 {
    var fs = zdb.FileStorage.open(path, .fsync) catch return 0;
    defer fs.close();
    return fs.storage().size() catch 0;
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e9;
}

fn rate(n: u64, ns: u64) f64 {
    return @as(f64, @floatFromInt(n)) / seconds(ns);
}

fn key(buf: *[16]u8, i: u64) []const u8 {
    std.mem.writeInt(u64, buf[0..8], i, .big);
    @memcpy(buf[8..16], "_bench__");
    return buf[0..16];
}

/// A permutation of 0..n (1_000_003 is prime and divides no n used here), so "random"
/// keys are each written exactly once.
fn scramble(i: u64, n: u64) u64 {
    return @intCast((@as(u128, i % n) * 1_000_003) % n);
}

const out = std.debug.print;

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    out("zig_db bench: {s} {s}, {t}, checksum path {s}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), builtin.mode, zdb.crc32c.implName() });
    var vb: [100]u8 = undefined;
    @memset(&vb, 'v');
    var kb: [16]u8 = undefined;

    // ---- batched puts, gets, scans ------------------------------------------------
    const n: u64 = 200_000;
    const batch: u64 = 10_000;
    for ([_]bool{ false, true }) |random| {
        const path = tmpPath(if (random) "rand" else "seq");
        remove(path);
        defer remove(path);
        const db = try Db.openPath(a, path, .{});
        defer db.close();
        const t0 = clock.nowNs();
        var i: u64 = 0;
        while (i < n) {
            var w = try db.beginWrite();
            const end = i + batch;
            while (i < end) : (i += 1) try w.put(key(&kb, if (random) scramble(i, n) else i), &vb);
            try w.commit();
        }
        const dt = clock.nowNs() - t0;
        out("{s} puts, {d} per commit: {d:.0} puts/s ({d} keys, 16 B keys, 100 B values, F_FULLFSYNC/fsync per commit)\n", .{ if (random) "random" else "sequential", batch, rate(n, dt), n });
        if (!random) continue;

        // Random gets in one read transaction.
        var r = try db.beginRead();
        const g0 = clock.nowNs();
        var j: u64 = 0;
        var found: u64 = 0;
        while (j < n) : (j += 1) {
            if (try r.get(key(&kb, scramble(j *% 7 + 3, n))) != null) found += 1;
        }
        const gdt = clock.nowNs() - g0;
        if (found != n) return error.BenchLostKeys;
        out("random gets: {d:.0} gets/s ({d} keys, one read transaction)\n", .{ rate(n, gdt), n });

        // Full range scan.
        var c = r.cursor();
        const s0 = clock.nowNs();
        var e = try c.first();
        var cnt: u64 = 0;
        while (e) |_| : (e = try c.next()) cnt += 1;
        const sdt = clock.nowNs() - s0;
        c.deinit();
        r.end();
        if (cnt != n) return error.BenchLostKeys;
        out("range scan: {d:.0} entries/s ({d} entries)\n", .{ rate(cnt, sdt), cnt });
        out("database size: {d:.1} MiB for {d} keys ({d} pages)\n", .{ @as(f64, @floatFromInt(fileSize(path))) / (1024 * 1024), n, db.meta.page_count });
    }

    // ---- one commit per put: latency ----------------------------------------------
    for ([_]zdb.SyncMode{ .full, .fsync }) |mode| {
        if (!builtin.os.tag.isDarwin() and mode == .fsync) continue;
        const path = tmpPath("commit");
        remove(path);
        defer remove(path);
        const db = try Db.openPath(a, path, .{ .sync = mode });
        defer db.close();
        const commits: usize = 1000;
        const lat = try a.alloc(u64, commits);
        defer a.free(lat);
        const t0 = clock.nowNs();
        for (lat, 0..) |*l, i| {
            const c0 = clock.nowNs();
            var w = try db.beginWrite();
            try w.put(key(&kb, scramble(i, 1 << 20)), &vb);
            try w.commit();
            l.* = clock.nowNs() - c0;
        }
        const dt = clock.nowNs() - t0;
        std.mem.sort(u64, lat, {}, std.sort.asc(u64));
        const sync_name = if (!builtin.os.tag.isDarwin()) "fsync" else if (mode == .full) "F_FULLFSYNC" else "fsync";
        out("one commit per put ({s}): {d:.0} commits/s, p50 {d:.3} ms, p99 {d:.3} ms ({d} commits, random keys)\n", .{
            sync_name, rate(commits, dt), seconds(lat[commits / 2]) * 1e3, seconds(lat[commits * 99 / 100]) * 1e3, commits,
        });
    }

    // ---- transactions that do almost nothing ---------------------------------------
    inline for (if (has_access) .{ "shared", "exclusive" } else .{"single-process"}) |mode| {
        const path = tmpPath("txn");
        remove(path);
        defer remove(path);
        var o: zdb.Options = .{ .sync = .fsync };
        if (has_access) o.access = @field(zdb.Access, mode);
        const db = try Db.openPath(a, path, o);
        defer db.close();
        {
            var w = try db.beginWrite();
            for (0..1000) |i| try w.put(key(&kb, i), &vb);
            try w.commit();
        }
        const reps = 100_000;
        const r0 = clock.nowNs();
        for (0..reps) |i| {
            var r = try db.beginRead();
            if (try r.get(key(&kb, i % 1000)) == null) return error.BenchLostKeys;
            r.end();
        }
        const rt = clock.nowNs() - r0;
        const w0 = clock.nowNs();
        for (0..reps) |_| {
            var w = try db.beginWrite();
            w.abort();
        }
        const wt = clock.nowNs() - w0;
        out("begin + one get + end ({s}): {d:.2} us; empty write transaction: {d:.2} us\n", .{ mode, seconds(rt) * 1e6 / reps, seconds(wt) * 1e6 / reps });
    }

    // ---- shrinking ----------------------------------------------------------------
    if (@hasDecl(Db, "compact")) for ([_]usize{ 100, 6000 }) |vlen| {
        const path = tmpPath("compact");
        remove(path);
        defer remove(path);
        const db = try Db.openPath(a, path, .{ .sync = .fsync });
        defer db.close();
        const keys: u64 = if (vlen == 100) 200_000 else 10_000;
        const val = try a.alloc(u8, vlen);
        defer a.free(val);
        @memset(val, 'c');
        var i: u64 = 0;
        while (i < keys) {
            var w = try db.beginWrite();
            const end = i + 5000;
            while (i < end) : (i += 1) try w.put(key(&kb, scramble(i, keys)), val);
            try w.commit();
        }
        var w = try db.beginWrite();
        i = 0;
        while (i < keys) : (i += 1) if (i % 10 != 3) {
            _ = try w.delete(key(&kb, scramble(i, keys)));
        };
        try w.commit();
        const before = fileSize(path);
        const t0 = clock.nowNs();
        const r = try db.compact(.{});
        const dt = clock.nowNs() - t0;
        const mib = 1024.0 * 1024.0;
        out("compact, {d} B values, 90% deleted: {d:.1} -> {d:.1} MiB in {d:.0} ms ({d} pages moved, {d} rounds)\n", .{ vlen, @as(f64, @floatFromInt(before)) / mib, @as(f64, @floatFromInt(fileSize(path))) / mib, seconds(dt) * 1e3, r.moved, r.rounds });
    };

    // ---- vector search --------------------------------------------------------------
    {
        const path = tmpPath("vec");
        remove(path);
        defer remove(path);
        const db = try Db.openPath(a, path, .{});
        defer db.close();
        const dim = 384;
        const count = 10_000;
        var prng = std.Random.DefaultPrng.init(1);
        const rnd = prng.random();
        var v: [dim]f32 = undefined;
        var w = try db.beginWrite();
        const fx = try zdb.vector.Index.create(&w, "f32", dim, .f32);
        const qx = try zdb.vector.Index.create(&w, "i8", dim, .i8);
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            for (&v) |*x| x.* = rnd.floatNorm(f32);
            try fx.add(&w, i, &v);
            try qx.add(&w, i, &v);
        }
        try w.commit();
        var r = try db.beginRead();
        defer r.end();
        var hits: [10]zdb.vector.Hit = undefined;
        for ([_]*const zdb.vector.Index{ &fx, &qx }) |ix| {
            const reps = 20;
            var lats: [reps]u64 = undefined;
            for (&lats) |*l| {
                for (&v) |*x| x.* = rnd.floatNorm(f32);
                const t0 = clock.nowNs();
                _ = try ix.search(&r, &v, .cosine, &hits);
                l.* = clock.nowNs() - t0;
            }
            std.mem.sort(u64, &lats, {}, std.sort.asc(u64));
            out("vector search {s}: p50 {d:.2} ms, p99 {d:.2} ms ({d} x {d}-dim, cosine, k=10, exact scan)\n", .{
                @tagName(ix.kind), seconds(lats[reps / 2]) * 1e3, seconds(lats[reps - 1]) * 1e3, count, dim,
            });
        }
    }

    // ---- BM25 ---------------------------------------------------------------------------
    {
        const path = tmpPath("text");
        remove(path);
        defer remove(path);
        const db = try Db.openPath(a, path, .{});
        defer db.close();
        const docs = 20_000;
        const vocab = 5000;
        var prng = std.Random.DefaultPrng.init(2);
        const rnd = prng.random();
        const ix = try zdb.text.Index.init("docs");
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        var d: u64 = 0;
        const t0 = clock.nowNs();
        while (d < docs) {
            var w = try db.beginWrite();
            const end = d + 1000;
            while (d < end) : (d += 1) {
                text.clearRetainingCapacity();
                var wi: usize = 0;
                while (wi < 60) : (wi += 1) {
                    // Zipf-ish: small word numbers are common.
                    const word = @as(u64, @intFromFloat(@as(f64, vocab) * std.math.pow(f64, rnd.float(f64), 3)));
                    try text.print(a, "w{d} ", .{word});
                }
                try ix.add(&w, d, text.items);
            }
            try w.commit();
        }
        const idt = clock.nowNs() - t0;
        out("text index: {d:.0} docs/s ({d} docs x 60 words, vocabulary {d})\n", .{ rate(docs, idt), docs, vocab });
        var r = try db.beginRead();
        defer r.end();
        var hits: [10]zdb.text.Hit = undefined;
        const reps = 50;
        var lats: [reps]u64 = undefined;
        var qb: [64]u8 = undefined;
        for (&lats) |*l| {
            const q = try std.fmt.bufPrint(&qb, "w{d} w{d} w{d}", .{ rnd.uintLessThan(u64, vocab), rnd.uintLessThan(u64, vocab), rnd.uintLessThan(u64, 200) });
            const q0 = clock.nowNs();
            _ = try ix.search(&r, q, &hits);
            l.* = clock.nowNs() - q0;
        }
        std.mem.sort(u64, &lats, {}, std.sort.asc(u64));
        out("BM25 query: p50 {d:.2} ms, p99 {d:.2} ms (3-term OR queries, k=10, {d} docs)\n", .{ seconds(lats[reps / 2]) * 1e3, seconds(lats[reps - 1]) * 1e3, docs });
        out("text database size: {d:.1} MiB\n", .{@as(f64, @floatFromInt(fileSize(path))) / (1024 * 1024)});
    }
}
