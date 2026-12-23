//! `zig-db-ann-bench [vectors] [dimensions]`: recall of the approximate search against the
//! exact scan as ground truth, with both latencies, on three kinds of synthetic data.

const std = @import("std");
const builtin = @import("builtin");
const zdb = @import("zig_db");
const clock = zdb.clock;

const Shape = enum {
    /// 24 hidden factors spread over all dimensions plus a little noise: how text and image
    /// embeddings behave, whose vectors fill only a few directions.
    latent,
    /// Points around n/100 centres.
    clustered,
    /// Independent Gaussians in every dimension: no structure to find, the hardest case.
    gaussian,
};

const Data = struct {
    r: std.Random,
    shape: Shape,
    dim: usize,
    /// latent: 24 x dim directions; clustered: centres.
    basis: []f32,

    const factors = 24;

    fn init(a: std.mem.Allocator, r: std.Random, shape: Shape, dim: usize, n: usize) !Data {
        const rows = switch (shape) {
            .latent => factors,
            .clustered => @max(n / 100, 1),
            .gaussian => 0,
        };
        const basis = try a.alloc(f32, rows * dim);
        for (basis) |*x| x.* = r.floatNorm(f32);
        return .{ .r = r, .shape = shape, .dim = dim, .basis = basis };
    }

    fn next(d: *Data, v: []f32) void {
        switch (d.shape) {
            .gaussian => for (v) |*x| {
                x.* = d.r.floatNorm(f32);
            },
            .clustered => {
                const c = d.r.uintLessThan(usize, d.basis.len / d.dim);
                for (v, d.basis[c * d.dim ..][0..d.dim]) |*x, b| x.* = b + 0.7 * d.r.floatNorm(f32);
            },
            .latent => {
                for (v) |*x| x.* = 0.3 * d.r.floatNorm(f32);
                for (0..factors) |f| {
                    const w = d.r.floatNorm(f32);
                    for (v, d.basis[f * d.dim ..][0..d.dim]) |*x, b| x.* += w * b;
                }
            },
        }
    }
};

const out = std.debug.print;
const queries = 200;
const k = 10;

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const n: usize = if (argv.len > 1) try std.fmt.parseInt(usize, argv[1], 10) else 10_000;
    const dim: u32 = if (argv.len > 2) try std.fmt.parseInt(u32, argv[2], 10) else 384;
    const p: zdb.AnnParams = .{};
    out("ann bench: {s} {s}, {d} vectors x {d}, M {d}, ef_construction {d}, cosine, k {d}, {d} queries not in the index\n", .{
        @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), n, dim, p.m, p.ef_construction, k, queries,
    });
    for ([_]Shape{ .latent, .clustered, .gaussian }) |shape| for ([_]zdb.vector.Kind{ .f32, .i8 }) |kind| {
        var prng = std.Random.DefaultPrng.init(42);
        var d = try Data.init(a, prng.random(), shape, dim, n);
        defer a.free(d.basis);
        // In memory: this measures the search, not the disk.
        var mem = zdb.MemStorage.init(a);
        defer mem.deinit();
        const db = try zdb.Db.open(a, mem.storage(), .{ .cache_pages = 65536 });
        defer db.close();
        const v = try a.alloc(f32, dim);
        defer a.free(v);
        const ix = blk: {
            var w = try db.beginWrite();
            errdefer w.abort();
            const ix = try zdb.vector.Index.create(&w, "v", dim, kind);
            for (0..n) |id| {
                d.next(v);
                try ix.add(&w, id, v);
            }
            try w.commit();
            break :blk ix;
        };
        const plain = mem.bytes.items.len;
        const b0 = clock.nowNs();
        {
            var w = try db.beginWrite();
            errdefer w.abort();
            try ix.enableAnn(&w, p);
            try w.commit();
        }
        const build = clock.nowNs() - b0;
        var one: [100]u64 = undefined;
        {
            var w = try db.beginWrite();
            defer w.abort();
            for (&one, 0..) |*l, i| {
                d.next(v);
                const t0 = clock.nowNs();
                try ix.add(&w, n + i, v);
                l.* = clock.nowNs() - t0;
            }
        }
        std.mem.sort(u64, &one, {}, std.sort.asc(u64));

        var r = try db.beginRead();
        defer r.end();
        const s = try ix.checkAnn(&r);
        const qs = try a.alloc(f32, queries * dim);
        defer a.free(qs);
        var truth: [queries][k]zdb.vector.Hit = undefined;
        var lat: [queries]u64 = undefined;
        for (0..queries) |q| {
            d.next(qs[q * dim ..][0..dim]);
            const t0 = clock.nowNs();
            _ = try ix.search(&r, qs[q * dim ..][0..dim], .cosine, &truth[q]);
            lat[q] = clock.nowNs() - t0;
        }
        std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
        out("{t} {t}: exact p50 {d:.2} ms; graph built in {d:.1} s, add one p50 {d:.2} ms, {d:.1} -> {d:.1} MiB, {d}/{d} reachable\n", .{
            shape,                                      kind,                                                     ms(lat[queries / 2]), ms(build) / 1000, ms(one[50]),
            @as(f64, @floatFromInt(plain)) / (1 << 20), @as(f64, @floatFromInt(mem.bytes.items.len)) / (1 << 20), s.reachable,          s.nodes,
        });
        for ([_]u32{ 16, 32, 64, 128, 256, 512 }) |ef| {
            var hit: usize = 0;
            var got: [k]zdb.vector.Hit = undefined;
            for (0..queries) |q| {
                const t0 = clock.nowNs();
                const m = try ix.searchAnn(&r, qs[q * dim ..][0..dim], ef, &got);
                lat[q] = clock.nowNs() - t0;
                for (got[0..m]) |g| for (truth[q]) |t| {
                    hit += @intFromBool(g.id == t.id);
                };
            }
            std.mem.sort(u64, &lat, {}, std.sort.asc(u64));
            out("  ef {d:>3}: recall@{d} {d:.3}, p50 {d:.2} ms, p99 {d:.2} ms\n", .{ ef, k, @as(f64, @floatFromInt(hit)) / (queries * k), ms(lat[queries / 2]), ms(lat[queries * 99 / 100]) });
        }
    };
}
