//! `zig-db-audit hostile <seed> <seeds>`: valid files with fields altered and every
//! checksum made right again, then read and written through every interface. Fails on a
//! panic, on a case that takes too long or on one that asks for too much memory.
//! `zig-db-audit replay <script> <database>`: applies the operations tools/sqlite_diff.py
//! wrote, prints what it reads, and checks every page of the file after each part.

const std = @import("std");
const zdb = @import("root.zig");
const Db = zdb.Db;
const page = @import("page.zig");
const verify = @import("verify.zig");
const clock = @import("clock.zig");
const MemStorage = @import("storage.zig").MemStorage;
const file = @import("file.zig");

const size = page.size;
const words = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa" };

/// Counts what is held and refuses past a limit.
const Capped = struct {
    under: std.mem.Allocator,
    held: usize = 0,
    limit: usize,
    hit: bool = false,

    fn allocator(c: *Capped) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(c: *Capped, from: usize, to: usize) bool {
        if (to > from and c.held + (to - from) > c.limit) {
            c.hit = true;
            return false;
        }
        return true;
    }
    fn alloc(p: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Capped = @ptrCast(@alignCast(p));
        if (!c.grow(0, n)) return null;
        const r = c.under.rawAlloc(n, al, ra) orelse return null;
        c.held += n;
        return r;
    }
    fn resize(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Capped = @ptrCast(@alignCast(p));
        if (!c.grow(m.len, n) or !c.under.rawResize(m, al, n, ra)) return false;
        c.held = c.held - m.len + n;
        return true;
    }
    fn remap(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Capped = @ptrCast(@alignCast(p));
        if (!c.grow(m.len, n)) return null;
        const r = c.under.rawRemap(m, al, n, ra) orelse return null;
        c.held = c.held - m.len + n;
        return r;
    }
    fn free(p: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const c: *Capped = @ptrCast(@alignCast(p));
        c.under.rawFree(m, al, ra);
        c.held -= m.len;
    }
};

fn key(r: std.Random, buf: []u8) []const u8 {
    const n = r.uintLessThan(u32, 400);
    const long = n % 23 == 0;
    @memset(buf, 'k');
    _ = std.fmt.bufPrint(buf, "{d:0>4}", .{n}) catch @panic("key buffer");
    return buf[0..if (long) 480 else 4];
}

fn sentence(r: std.Random, buf: []u8) []const u8 {
    var n: usize = 0;
    for (0..1 + r.uintLessThan(usize, 12)) |_| {
        const w = words[r.uintLessThan(usize, words.len)];
        @memcpy(buf[n..][0..w.len], w);
        buf[n + w.len] = ' ';
        n += w.len + 1;
    }
    return buf[0..n];
}

fn build(a: std.mem.Allocator, r: std.Random) !std.ArrayList(u8) {
    var mem = MemStorage.init(a);
    errdefer mem.deinit();
    const db = try Db.open(a, mem.storage(), .{});
    defer db.close();
    const big = try a.alloc(u8, 20000);
    defer a.free(big);
    @memset(big, 'B');
    const commits = 2 + r.uintLessThan(u32, 6);
    for (0..commits) |c| {
        var t = try db.beginWrite();
        errdefer t.abort();
        for (0..r.uintLessThan(u32, 150)) |_| {
            var kb: [480]u8 = undefined;
            const k = key(r, &kb);
            if (r.uintLessThan(u32, 4) == 0) _ = try t.delete(k) else try t.put(k, big[0..switch (r.uintLessThan(u32, 12)) {
                0 => r.uintLessThan(usize, 20000),
                1 => 900 + r.uintLessThan(usize, 200),
                else => r.uintLessThan(usize, 120),
            }]);
        }
        const ix = try zdb.text.Index.init("t");
        const f = try zdb.vector.Index.create(&t, "f", 3, .f32);
        const q = try zdb.vector.Index.create(&t, "q", 3, .i8);
        if (c == 1) {
            try f.enableAnn(&t, .{ .m = 2, .ef_construction = 8 });
            try q.enableAnn(&t, .{ .m = 4, .ef_construction = 8 });
        }
        for (0..r.uintLessThan(u32, 12)) |_| {
            var sb: [200]u8 = undefined;
            try ix.add(&t, r.uintLessThan(u64, 30), sentence(r, &sb));
            const v: [3]f32 = .{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) };
            try f.add(&t, r.uintLessThan(u64, 40), &v);
            try q.add(&t, r.uintLessThan(u64, 40), &v);
        }
        try t.commit();
    }
    return mem.bytes;
}

fn rd(comptime I: type, p: []const u8, at: usize) I {
    return std.mem.readInt(I, p[at..][0..@sizeOf(I)], .little);
}
fn wr(comptime I: type, p: []u8, at: usize, v: I) void {
    std.mem.writeInt(I, p[at..][0..@sizeOf(I)], v, .little);
}

const Alter = struct {
    r: std.Random,
    im: []u8,

    fn number(x: Alter, old: u64) u64 {
        const r = x.r;
        const pages = x.im.len / size;
        const p = x.im[r.uintLessThan(usize, pages) * size ..][0..size];
        return switch (r.uintLessThan(u32, 14)) {
            0 => 0,
            1 => 1,
            2 => std.math.maxInt(u64),
            3 => @as(u64, 1) << r.int(u6),
            4 => (@as(u64, 1) << r.int(u6)) -% 1,
            5 => old +% 1,
            6 => old -% 1,
            7 => pages,
            8, 9, 10 => r.uintLessThan(u64, pages + 2),
            11 => rd(u64, p, 8),
            12 => rd(u64, p, 16),
            else => r.uintLessThan(u64, 4200),
        };
    }

    fn field(x: Alter, comptime I: type, p: []u8, at: usize) void {
        if (at + @sizeOf(I) > size) return;
        wr(I, p, at, @truncate(x.number(rd(I, p, at))));
    }

    /// One change that means something to the page's kind.
    fn one(x: Alter) void {
        const r = x.r;
        const pages = x.im.len / size;
        const no = if (r.uintLessThan(u32, 4) == 0) r.uintLessThan(usize, 2) else r.uintLessThan(usize, pages);
        const p = x.im[no * size ..][0..size];
        const n = rd(u16, p, 6);
        switch (r.uintLessThan(u32, 16)) {
            0 => x.field(u16, p, 6),
            1 => x.field(u64, p, 16),
            2 => x.field(u64, p, 24),
            3 => p[r.uintLessThan(usize, size)] = r.int(u8),
            4 => { // another page's contents under this number
                const from = r.uintLessThan(usize, pages);
                if (from != no) {
                    @memcpy(p, x.im[from * size ..][0..size]);
                    wr(u64, p, 8, no);
                }
            },
            5 => p[4] = 1 + r.uintLessThan(u8, 5),
            else => switch (p[4]) {
                1 => {
                    const at = 48 + 8 * r.uintLessThan(usize, 7);
                    x.field(u64, p, at);
                    // Mostly in both slots, or the open falls back to the other commit.
                    if (r.uintLessThan(u32, 3) > 0) wr(u64, x.im[(1 - no % 2) * size ..], at, rd(u64, p, at));
                },
                2, 3 => if (n > 0) {
                    const slot = 32 + 2 * r.uintLessThan(usize, @min(n, 2000));
                    const off = rd(u16, p, slot);
                    if (off >= size - 40) return x.field(u16, p, slot);
                    switch (r.uintLessThan(u32, 8)) {
                        0 => x.field(u16, p, slot),
                        1 => wr(u16, p, slot, rd(u16, p, 32 + 2 * r.uintLessThan(usize, @min(n, 2000)))),
                        2 => x.field(u16, p, off),
                        3 => if (p[4] == 2) x.field(u64, p, off + 2) else x.field(u32, p, off + 2),
                        4 => if (p[4] == 2) x.field(u64, p, off + 10) else {
                            p[off + 6] ^= 1;
                        },
                        5 => x.field(u8, p, off + 7 + r.uintLessThan(usize, 30)),
                        // Values: overflow pointers, counters, links, records.
                        6 => x.field(u64, p, off + 7 + @as(usize, @min(rd(u16, p, off), 600)) + r.uintLessThan(usize, 9)),
                        else => x.field(u32, p, off + 7 + @as(usize, @min(rd(u16, p, off), 600)) + r.uintLessThan(usize, 30)),
                    }
                },
                5 => x.field(u64, p, 32 + 8 * r.uintLessThan(usize, @max(1, @min(n, 500)))),
                else => p[32 + r.uintLessThan(usize, size - 32)] = r.int(u8),
            },
        }
    }
};

var tally: struct { cases: u64 = 0, refused: u64 = 0, corrupt: u64 = 0, clean: u64 = 0, slowest_ns: u64 = 0 } = .{};

fn note(e: anyerror) !void {
    switch (e) {
        error.Corrupt, error.NotADatabase, error.UnsupportedVersion => tally.corrupt += 1,
        error.NoSpace, error.TxnFailed, error.TxnClosed, error.Poisoned, error.IndexMismatch, error.NoAnnIndex => {},
        else => return e,
    }
}

fn exercise(db: *Db, r: std.Random) !void {
    if (db.beginRead()) |t0| {
        var t = t0;
        defer t.end();
        for ([_]bool{ true, false }) |fwd| {
            var c = t.cursorRaw();
            defer c.deinit();
            var e = (if (fwd) c.first() else c.last()) catch |x| {
                try note(x);
                continue;
            };
            while (e != null) e = (if (fwd) c.next() else c.prev()) catch |x| {
                try note(x);
                break;
            };
        }
        try indexes(&t, r, false);
    } else |e| try note(e);
    for (0..3) |_| {
        var t = db.beginWrite() catch |e| {
            try note(e);
            break;
        };
        for (0..60) |_| {
            var kb: [480]u8 = undefined;
            const k = key(r, &kb);
            var v: [1500]u8 = @splat('v');
            (switch (r.uintLessThan(u32, 3)) {
                0 => if (t.delete(k)) |_| {} else |e| @as(anyerror!void, e),
                1 => if (t.get(k)) |got| (if (got) |g| t.put("copy", g[0..@min(g.len, 3000)]) else {}) else |e| @as(anyerror!void, e),
                else => t.put(k, v[0..r.uintLessThan(usize, v.len)]),
            }) catch |e| try note(e);
        }
        try indexes(&t, r, true);
        if (r.boolean()) t.abort() else t.commit() catch |e| try note(e);
    }
    if (db.compact(.{})) |_| {} else |e| try note(e);
}

fn indexes(t: *zdb.Txn, r: std.Random, write: bool) !void {
    var hits: [8]zdb.vector.Hit = undefined;
    const v: [3]f32 = .{ r.floatNorm(f32), r.floatNorm(f32), r.floatNorm(f32) };
    for ([_][]const u8{ "f", "q" }) |name| {
        const ix = (zdb.vector.Index.open(t, name) catch |e| {
            try note(e);
            continue;
        }) orelse continue;
        // The alteration may have changed the dimension.
        if (ix.dim == 3) {
            if (ix.search(t, &v, .cosine, &hits)) |_| {} else |e| try note(e);
            if (ix.searchAnn(t, &v, 16, &hits)) |_| {} else |e| try note(e);
            if (write) for (0..4) |_| {
                const id = r.uintLessThan(u64, 40);
                if (r.boolean()) (if (ix.remove(t, id)) |_| {} else |e| try note(e)) else ix.add(t, id, &v) catch |e| try note(e);
            };
        }
        if (ix.checkAnn(t)) |_| {} else |e| try note(e);
        if (write and r.uintLessThan(u32, 6) == 0) ix.disableAnn(t) catch |e| try note(e);
        if (write and r.uintLessThan(u32, 6) == 0) ix.enableAnn(t, .{ .m = 3, .ef_construction = 9 }) catch |e| try note(e);
    }
    const ix = try zdb.text.Index.init("t");
    var sb: [200]u8 = undefined;
    var th: [8]zdb.text.Hit = undefined;
    if (ix.search(t, sentence(r, &sb), &th)) |_| {} else |e| try note(e);
    if (write) for (0..6) |_| {
        const id = r.uintLessThan(u64, 30);
        if (r.boolean()) (if (ix.remove(t, id)) |_| {} else |e| try note(e)) else ix.add(t, id, sentence(r, &sb)) catch |e| try note(e);
    };
}

fn hostile(gpa: std.mem.Allocator, seed0: u64, seeds: u64) !u8 {
    var seed = seed0;
    while (seed < seed0 + seeds) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var base = try build(gpa, r);
        defer base.deinit(gpa);
        for (0..100) |case| {
            const one_seed = seed *% 1000 + case;
            var p2 = std.Random.DefaultPrng.init(one_seed);
            const x = p2.random();
            // A panic's trace names no case; this line does.
            current = .{ seed, case };
            const im = try gpa.dupe(u8, base.items);
            defer gpa.free(im);
            const alter: Alter = .{ .r = x, .im = im };
            for (0..1 + x.uintLessThan(u32, 4)) |_| alter.one();
            for (0..im.len / size) |no| verify.reseal(im, no);
            var cap: Capped = .{ .under = gpa, .limit = 64 << 20 };
            var disk: Capped = .{ .under = gpa, .limit = 64 << 20 };
            var mem = MemStorage.init(disk.allocator());
            defer mem.deinit();
            try mem.bytes.appendSlice(disk.allocator(), if (x.uintLessThan(u32, 20) == 0) im[0..x.uintLessThan(usize, im.len)] else im);
            const t0 = clock.nowNs();
            tally.cases += 1;
            const before = tally.corrupt;
            const opened = Db.open(cap.allocator(), mem.storage(), .{ .cache_pages = x.uintLessThan(u32, 3) * 16 });
            if (opened) |db| {
                defer db.close();
                exercise(db, x) catch |e| {
                    std.debug.print("HOSTILE FAIL seed {d} case {d}: {t}, memory limit hit: {}\n", .{ seed, case, e, cap.hit });
                    return 1;
                };
            } else |e| {
                try note(e);
                tally.refused += 1;
            }
            if (tally.corrupt == before) tally.clean += 1;
            const took = clock.nowNs() - t0;
            tally.slowest_ns = @max(tally.slowest_ns, took);
            if (took > 5 * std.time.ns_per_s or cap.hit or disk.hit) {
                std.debug.print("HOSTILE FAIL seed {d} case {d}: {d} ms, memory limit hit: {}, file limit hit: {}\n", .{ seed, case, took / 1_000_000, cap.hit, disk.hit });
                return 1;
            }
        }
    }
    std.debug.print("HOSTILE PASS seeds {d}..{d}: {d} cases, {d} refused at open, {d} without any error, slowest {d} ms\n", .{ seed0, seed - 1, tally.cases, tally.refused, tally.clean, tally.slowest_ns / 1_000_000 });
    return 0;
}

var current: [2]u64 = .{ 0, 0 };

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, at: ?usize) noreturn {
        std.debug.print("HOSTILE FAIL seed {d} case {d}: panic\n", .{ current[0], current[1] });
        std.debug.defaultPanic(msg, at);
    }
}.f);

// ---- replay -------------------------------------------------------------------------------

fn readFile(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try file.openFd(path, .{});
    defer file.closeFd(fd);
    var fs: file.FileStorage = .{ .fd = fd, .sync_mode = .fsync };
    const b = try gpa.alloc(u8, @intCast(try fs.storage().size()));
    try fs.storage().read(b, 0);
    return b;
}

/// Operations: a letter, u16 key length, u32 value length, u32 number, key, value.
fn replay(gpa: std.mem.Allocator, script: []const u8, path: []const u8) !u8 {
    const s = try readFile(gpa, script);
    defer gpa.free(s);
    const opts: zdb.Options = .{ .sync = .fsync, .cache_pages = 64 };
    var db = try Db.openPath(gpa, path, opts);
    var t: ?zdb.Txn = null;
    var at: usize = 0;
    var line: usize = 0;
    while (at < s.len) : (line += 1) {
        const op = s[at];
        const kl = rd(u16, s, at + 1);
        const vl = rd(u32, s, at + 3);
        const n = rd(u32, s, at + 7);
        const k = s[at + 11 ..][0..kl];
        const v = s[at + 11 + kl ..][0..vl];
        at += 11 + kl + vl;
        if (op != 'O' and op != 'K' and t == null) t = try db.beginWrite();
        switch (op) {
            'P' => try t.?.put(k, v),
            'D' => std.debug.print("{d} {d}\n", .{ line, @intFromBool(try t.?.delete(k)) }),
            'G' => if (try t.?.get(k)) |got| std.debug.print("{d} {x:0>8}\n", .{ line, crc32(got) }) else std.debug.print("{d} -\n", .{line}),
            // n entries from k upwards, or from the last one at or below k downwards.
            'S', 'R' => {
                var c = t.?.cursor();
                defer c.deinit();
                var e = try c.seek(k);
                if (op == 'R') {
                    if (e == null) e = try c.last() else if (!std.mem.eql(u8, e.?.key, k)) e = try c.prev();
                }
                var h = std.hash.Crc32.init();
                var left = n;
                var count: u32 = 0;
                while (e) |kv| : (left -= 1) {
                    if (left == 0) break;
                    h.update(kv.key);
                    h.update(kv.value);
                    count += 1;
                    e = if (op == 'S') try c.next() else try c.prev();
                }
                std.debug.print("{d} {d} {x:0>8}\n", .{ line, count, h.final() });
            },
            'C' => {
                try t.?.commit();
                t = null;
            },
            'A' => {
                t.?.abort();
                t = null;
            },
            'O', 'K' => {
                if (t) |*x| x.abort();
                t = null;
                if (op == 'K') _ = try db.compact(.{}) else {
                    db.close();
                    db = try Db.openPath(gpa, path, opts);
                }
                const image = try readFile(gpa, path);
                defer gpa.free(image);
                _ = try verify.check(gpa, image);
            },
            else => return error.BadScript,
        }
    }
    if (t) |*x| x.abort();
    db.close();
    const image = try readFile(gpa, path);
    defer gpa.free(image);
    const rep = try verify.check(gpa, image);
    std.debug.print("end {d} entries, {d} pages, depth {d}\n", .{ rep.entries, rep.pages, rep.depth });
    return 0;
}

fn crc32(b: []const u8) u32 {
    return std.hash.Crc32.hash(b);
}

pub fn main(init: std.process.Init) !u8 {
    const a = try init.minimal.args.toSlice(init.arena.allocator());
    if (a.len == 4 and std.mem.eql(u8, a[1], "hostile")) return hostile(init.gpa, try std.fmt.parseInt(u64, a[2], 0), try std.fmt.parseInt(u64, a[3], 0));
    if (a.len == 4 and std.mem.eql(u8, a[1], "replay")) return replay(init.gpa, a[2], a[3]);
    std.debug.print("usage: zig-db-audit hostile SEED SEEDS | replay SCRIPT DATABASE\n", .{});
    return 2;
}
