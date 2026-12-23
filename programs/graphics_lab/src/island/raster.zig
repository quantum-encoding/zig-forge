//! A triangle rasterizer for many threads. Triangles are set up in chunks and sorted into
//! tiles; each tile is then filled by one thread, so no two ever write the same pixel. A pixel
//! gets the nearest triangle's number at each of its samples and is shaded later, once.
//!
//! Edges are integers on a grid of 1/16 pixel, so triangles that share an edge neither overlap
//! nor leave a gap, on any number of lanes and threads.

const std = @import("std");
const Pool = @import("../stage.zig").Pool;

pub const V = @Vector(4, f32);

pub const none: u32 = std.math.maxInt(u32);
pub const tile = 64;
const sub = 16;
/// Coordinates beyond this many pixels would overflow the edge arithmetic.
const guard = 16000.0;
const chunk = 1024;

/// Where samples sit in a pixel, in sixteenths: a rotated grid, or the centre.
fn offsets(comptime samples: comptime_int) [samples][2]i32 {
    return switch (samples) {
        1 => .{.{ 8, 8 }},
        4 => .{ .{ 6, 2 }, .{ 14, 6 }, .{ 2, 10 }, .{ 10, 14 } },
        else => @compileError("1 or 4 samples"),
    };
}

/// A camera or a light: world to screen. `depth` grows toward the viewer.
pub const Lens = struct {
    right: V,
    up: V,
    forward: V,
    origin: V,
    /// Pixels for one unit at distance 1, or for one unit at any distance.
    focal: f32,
    cx: f32,
    cy: f32,
    perspective: bool,
    near: f32 = 0.2,
    far: f32 = 200,

    const Point = struct { x: f32, y: f32, d: f32, z: f32 };

    pub inline fn project(l: Lens, p: V) Point {
        const q = p - l.origin;
        const z = dot(q, l.forward);
        const s = if (l.perspective) l.focal / @max(z, 1e-6) else l.focal;
        return .{
            .x = l.cx + dot(q, l.right) * s,
            .y = l.cy - dot(q, l.up) * s,
            .d = if (l.perspective) 1 / @max(z, 1e-6) else 1 - z / l.far,
            .z = z,
        };
    }
};

pub inline fn dot(a: V, b: V) f32 {
    return @reduce(.Add, a * b);
}

/// A triangle ready to fill: three edges (inside where all are >= 0) and its depth's plane.
const Setup = struct {
    a: [3]i32,
    b: [3]i32,
    c: [3]i64,
    d0: f32,
    dx: f32,
    dy: f32,
    id: u32,
    x0: u16,
    y0: u16,
    x1: u16,
    y1: u16,
};

const Chunk = struct {
    setups: std.ArrayList(Setup) = .empty,
    /// Setup numbers sorted by tile; tile t has start[t]..start[t + 1].
    sorted: std.ArrayList(u32) = .empty,
    start: std.ArrayList(u32) = .empty,
    failed: bool = false,
};

pub fn Raster(comptime samples: comptime_int) type {
    return struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        width: usize = 0,
        height: usize = 0,
        tiles_x: usize = 0,
        tiles_y: usize = 0,
        /// Per sample, tile after tile, each tile row after row.
        depth: []f32 = &.{},
        ids: []u32 = &.{},
        points: []Lens.Point = &.{},
        chunks: []Chunk = &.{},
        lanes: enum { one, eight } = .eight,

        // What `draw` is working on.
        lens: Lens = undefined,
        verts: []const V = &.{},
        tris: []const [3]u32 = &.{},

        pub fn deinit(r: *Self) void {
            for (r.chunks) |*c| {
                c.setups.deinit(r.gpa);
                c.sorted.deinit(r.gpa);
                c.start.deinit(r.gpa);
            }
            r.gpa.free(r.chunks);
            r.gpa.free(r.points);
            r.gpa.free(r.depth);
            r.gpa.free(r.ids);
        }

        pub fn resize(r: *Self, w: usize, h: usize) !void {
            if (r.width == w and r.height == h) return;
            const tx = (w + tile - 1) / tile;
            const ty = (h + tile - 1) / tile;
            const n = tx * ty * tile * tile * samples;
            r.width = 0;
            r.depth = try r.gpa.realloc(r.depth, n);
            r.ids = try r.gpa.realloc(r.ids, n);
            r.width = w;
            r.height = h;
            r.tiles_x = tx;
            r.tiles_y = ty;
        }

        /// The index of a pixel's first sample.
        pub inline fn at(r: *const Self, x: usize, y: usize) usize {
            const t = (y / tile) * r.tiles_x + x / tile;
            return (t * tile * tile + (y % tile) * tile + x % tile) * samples;
        }

        /// Set up and sort the triangles. Afterwards `fill` may be called for each tile, from
        /// any thread.
        pub fn begin(r: *Self, pool: *Pool, lens: Lens, verts: []const V, tris: []const [3]u32) !void {
            r.lens = lens;
            r.verts = verts;
            r.tris = tris;
            if (r.points.len < verts.len) r.points = try r.gpa.realloc(r.points, verts.len + verts.len / 4);
            const n = (tris.len + chunk - 1) / chunk;
            if (r.chunks.len < n) {
                const old = r.chunks.len;
                r.chunks = try r.gpa.realloc(r.chunks, n);
                for (r.chunks[old..]) |*c| c.* = .{};
            }
            pool.run((verts.len + chunk - 1) / chunk, r, struct {
                fn go(s: *Self, i: usize) void {
                    const a = i * chunk;
                    const b = @min(a + chunk, s.verts.len);
                    for (s.verts[a..b], s.points[a..b]) |p, *o| o.* = s.lens.project(p);
                }
            }.go);
            pool.run(n, r, struct {
                fn go(s: *Self, i: usize) void {
                    const c = &s.chunks[i];
                    c.failed = false;
                    s.sort(c, i) catch {
                        c.failed = true;
                    };
                }
            }.go);
            for (r.chunks[0..n]) |c| if (c.failed) return error.OutOfMemory;
        }

        pub fn tiles(r: *const Self) usize {
            return r.tiles_x * r.tiles_y;
        }

        fn sort(r: *Self, c: *Chunk, index: usize) !void {
            c.setups.clearRetainingCapacity();
            const a = index * chunk;
            for (r.tris[a..@min(a + chunk, r.tris.len)], a..) |t, id| {
                const p = [3]Lens.Point{ r.points[t[0]], r.points[t[1]], r.points[t[2]] };
                const near = r.lens.near;
                if (p[0].z >= near and p[1].z >= near and p[2].z >= near) {
                    try r.setup(c, p, @intCast(id));
                } else if (p[0].z >= near or p[1].z >= near or p[2].z >= near) {
                    try r.clip(c, t, @intCast(id));
                }
            }
            const nt = r.tiles();
            try c.start.resize(r.gpa, nt + 1);
            @memset(c.start.items, 0);
            // Count, sum, place.
            for (c.setups.items) |*s| for (s.y0 / tile..s.y1 / tile + 1) |ty| for (s.x0 / tile..s.x1 / tile + 1) |tx| {
                c.start.items[ty * r.tiles_x + tx] += 1;
            };
            var sum: u32 = 0;
            for (c.start.items) |*v| {
                sum += v.*;
                v.* = sum;
            }
            try c.sorted.resize(r.gpa, sum);
            var i = c.setups.items.len;
            while (i > 0) {
                i -= 1;
                const s = &c.setups.items[i];
                for (s.y0 / tile..s.y1 / tile + 1) |ty| for (s.x0 / tile..s.x1 / tile + 1) |tx| {
                    const v = &c.start.items[ty * r.tiles_x + tx];
                    v.* -= 1;
                    c.sorted.items[v.*] = @intCast(i);
                };
            }
        }

        /// Cut a triangle at the near plane into one or two that are in front of it.
        fn clip(r: *Self, c: *Chunk, t: [3]u32, id: u32) !void {
            var out: [4]V = undefined;
            var n: usize = 0;
            for (0..3) |i| {
                const p = r.verts[t[i]];
                const q = r.verts[t[(i + 1) % 3]];
                const dp = dot(p - r.lens.origin, r.lens.forward) - r.lens.near;
                const dq = dot(q - r.lens.origin, r.lens.forward) - r.lens.near;
                if (dp >= 0) {
                    out[n] = p;
                    n += 1;
                }
                if ((dp >= 0) != (dq >= 0)) {
                    out[n] = p + (q - p) * @as(V, @splat(dp / (dp - dq)));
                    n += 1;
                }
            }
            if (n < 3) return;
            for (1..n - 1) |i| {
                try r.setup(c, .{ r.lens.project(out[0]), r.lens.project(out[i]), r.lens.project(out[i + 1]) }, id);
            }
        }

        fn setup(r: *Self, c: *Chunk, p: [3]Lens.Point, id: u32) !void {
            var x: [3]i32 = undefined;
            var y: [3]i32 = undefined;
            for (p, 0..) |q, i| {
                if (!(@abs(q.x) < guard and @abs(q.y) < guard)) return;
                x[i] = @intFromFloat(@round(q.x * sub));
                y[i] = @intFromFloat(@round(q.y * sub));
            }
            const area = @as(i64, x[1] - x[0]) * (y[2] - y[0]) - @as(i64, x[2] - x[0]) * (y[1] - y[0]);
            // Counterclockwise in the world is clockwise on a screen whose y points down.
            if (area >= 0) return;
            const x0 = @max(@divFloor(@min(x[0], @min(x[1], x[2])), sub), 0);
            const y0 = @max(@divFloor(@min(y[0], @min(y[1], y[2])), sub), 0);
            const x1 = @min(@divFloor(@max(x[0], @max(x[1], x[2])), sub), @as(i32, @intCast(r.width)) - 1);
            const y1 = @min(@divFloor(@max(y[0], @max(y[1], y[2])), sub), @as(i32, @intCast(r.height)) - 1);
            if (x0 > x1 or y0 > y1) return;
            var s: Setup = undefined;
            for (0..3) |i| {
                const j = (i + 1) % 3;
                s.a[i] = y[j] - y[i];
                s.b[i] = x[i] - x[j];
                // A sample exactly on an edge belongs to one of the two triangles there.
                const owns = s.a[i] > 0 or (s.a[i] == 0 and s.b[i] > 0);
                s.c[i] = -(@as(i64, s.a[i]) * x[i] + @as(i64, s.b[i]) * y[i]) - @intFromBool(!owns);
            }
            const inv = 1 / @as(f32, @floatFromInt(area));
            const e1 = [3]f32{ @floatFromInt(x[1] - x[0]), @floatFromInt(y[1] - y[0]), p[1].d - p[0].d };
            const e2 = [3]f32{ @floatFromInt(x[2] - x[0]), @floatFromInt(y[2] - y[0]), p[2].d - p[0].d };
            s.dx = (e1[2] * e2[1] - e2[2] * e1[1]) * inv;
            s.dy = (e2[2] * e1[0] - e1[2] * e2[0]) * inv;
            s.d0 = p[0].d - s.dx * @as(f32, @floatFromInt(x[0])) - s.dy * @as(f32, @floatFromInt(y[0]));
            s.id = id;
            s.x0 = @intCast(x0);
            s.y0 = @intCast(y0);
            s.x1 = @intCast(x1);
            s.y1 = @intCast(y1);
            try c.setups.append(r.gpa, s);
        }

        /// Clear tile `t` and draw what falls in it.
        pub fn fill(r: *Self, t: usize) void {
            const n = tile * tile * samples;
            const depth = r.depth[t * n ..][0..n];
            const ids = r.ids[t * n ..][0..n];
            @memset(depth, 0);
            @memset(ids, none);
            const tx = t % r.tiles_x;
            const ty = t / r.tiles_x;
            for (r.chunks[0 .. (r.tris.len + chunk - 1) / chunk]) |*c| {
                for (c.sorted.items[c.start.items[t]..c.start.items[t + 1]]) |i| switch (r.lanes) {
                    .one => one(1, &c.setups.items[i], tx * tile, ty * tile, depth, ids),
                    .eight => one(8, &c.setups.items[i], tx * tile, ty * tile, depth, ids),
                };
            }
        }

        /// Draw one triangle's part of a tile, `n` samples at a time.
        fn one(comptime n: comptime_int, s: *const Setup, ox: usize, oy: usize, depth: *[tile * tile * samples]f32, ids: *[tile * tile * samples]u32) void {
            const I = @Vector(n, i32);
            const F = @Vector(n, f32);
            // Pixels in a step; with one lane a step is one sample of a pixel.
            const wide = @max(n / samples, 1);
            const parts = @max(samples / n, 1);
            const x0 = (@max(s.x0, ox) - ox) / wide * wide;
            const x1 = @min(s.x1, ox + tile - 1) - ox;
            const y0 = @max(s.y0, oy) - oy;
            const y1 = @min(s.y1, oy + tile - 1) - oy;
            const px: i32 = @intCast(ox * sub);
            const py: i32 = @intCast(oy * sub);

            inline for (0..parts) |part| {
                // Each lane's sample, in sixteenths from the step's first pixel.
                const lx, const ly = comptime lanes: {
                    var a: [n]i32 = undefined;
                    var b: [n]i32 = undefined;
                    for (0..n) |k| {
                        const o = offsets(samples)[(k + part) % samples];
                        a[k] = o[0] + @as(i32, k / samples) * sub;
                        b[k] = o[1];
                    }
                    break :lanes .{ @as(I, a), @as(I, b) };
                };
                var edge: [3]I = undefined;
                var step_x: [3]I = undefined;
                var step_y: [3]I = undefined;
                inline for (0..3) |i| {
                    // Inside a tile an edge changes by less than 2^30, so a value this far from
                    // zero keeps its sign.
                    const at0 = s.c[i] + @as(i64, s.a[i]) * px + @as(i64, s.b[i]) * py;
                    const base: i32 = @intCast(std.math.clamp(at0, -(1 << 30), 1 << 30));
                    step_x[i] = @splat(s.a[i] * sub * wide);
                    step_y[i] = @splat(s.b[i] * sub);
                    edge[i] = @as(I, @splat(base)) + @as(I, @splat(s.a[i])) * lx + @as(I, @splat(s.b[i])) * ly +
                        step_y[i] * @as(I, @splat(@intCast(y0))) + @as(I, @splat(s.a[i] * sub * @as(i32, @intCast(x0))));
                }
                const dlane = @as(F, @splat(s.dx)) * @as(F, @floatFromInt(lx)) + @as(F, @splat(s.dy)) * @as(F, @floatFromInt(ly));
                for (y0..y1 + 1) |y| {
                    var e = edge;
                    var x = x0;
                    const fy: f32 = @floatFromInt(py + @as(i32, @intCast(y * sub)));
                    while (x <= x1) : (x += wide) {
                        const outside = (e[0] | e[1] | e[2]) < @as(I, @splat(0));
                        if (!@reduce(.And, outside)) {
                            const i = (y * tile + x) * samples + part;
                            const fx: f32 = @floatFromInt(px + @as(i32, @intCast(x * sub)));
                            const z = @as(F, @splat(s.d0 + s.dx * fx + s.dy * fy)) + dlane;
                            const have: F = depth[i..][0..n].*;
                            const behind = z <= have;
                            const keep = @select(bool, outside, outside, behind);
                            depth[i..][0..n].* = @select(f32, keep, have, z);
                            ids[i..][0..n].* = @select(u32, keep, @as(@Vector(n, u32), ids[i..][0..n].*), @as(@Vector(n, u32), @splat(s.id)));
                        }
                        inline for (0..3) |k| e[k] += step_x[k];
                    }
                    inline for (0..3) |k| edge[k] += step_y[k];
                }
            }
        }
    };
}

fn testLens(w: f32, h: f32) Lens {
    return .{ .right = .{ 1, 0, 0, 0 }, .up = .{ 0, 1, 0, 0 }, .forward = .{ 0, 0, -1, 0 }, .origin = .{ 0, 0, 5, 0 }, .focal = 100, .cx = w / 2, .cy = h / 2, .perspective = true };
}

test "a mesh over the screen covers each sample exactly once" {
    const t = std.testing;
    // Triangles whose corners are shared, moved about at random, all at one depth: if two
    // covered a sample, or none did, the counts would show it.
    var prng = std.Random.DefaultPrng.init(5);
    const n = 13;
    var verts: [n * n]V = undefined;
    for (0..n) |y| for (0..n) |x| {
        const edge = x == 0 or y == 0 or x == n - 1 or y == n - 1;
        const j: f32 = if (edge) 0 else 0.3;
        const r = prng.random();
        verts[y * n + x] = .{ (@as(f32, @floatFromInt(x)) - 6 + j * (r.float(f32) - 0.5)) * 1.5, (@as(f32, @floatFromInt(y)) - 6 + j * (r.float(f32) - 0.5)) * 1.5, 0, 0 };
    };
    var tris: [(n - 1) * (n - 1) * 2][3]u32 = undefined;
    for (0..n - 1) |y| for (0..n - 1) |x| {
        const a: u32 = @intCast(y * n + x);
        const k = (y * (n - 1) + x) * 2;
        tris[k] = .{ a, a + 1, a + n + 1 };
        tris[k + 1] = .{ a, a + n + 1, a + n };
    };
    var pool: Pool = undefined;
    try pool.init(t.allocator, 2);
    defer pool.deinit();
    var r = Raster(4){ .gpa = t.allocator };
    defer r.deinit();
    try r.resize(150, 100);
    const count = try t.allocator.alloc(u8, r.ids.len);
    defer t.allocator.free(count);
    @memset(count, 0);
    for (tris) |one_tri| {
        try r.begin(&pool, testLens(150, 100), &verts, &.{one_tri});
        for (0..r.tiles()) |i| r.fill(i);
        for (r.ids, count) |id, *c| c.* += @intFromBool(id != none);
    }
    for (0..100) |y| for (0..150) |x| for (0..4) |s| try t.expectEqual(@as(u8, 1), count[r.at(x, y) + s]);
}

test "one lane and eight fill the same samples, and the nearest triangle wins" {
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    var verts: [600]V = undefined;
    for (&verts) |*v| v.* = .{ r.float(f32) * 6 - 3, r.float(f32) * 4 - 2, r.float(f32) * 7, 0 };
    var tris: [400][3]u32 = undefined;
    for (&tris) |*q| for (q) |*i| {
        i.* = r.uintLessThan(u32, verts.len);
    };
    var pool: Pool = undefined;
    try pool.init(t.allocator, 2);
    defer pool.deinit();
    inline for (.{ 1, 4 }) |samples| {
        var a = Raster(samples){ .gpa = t.allocator, .lanes = .one };
        defer a.deinit();
        var b = Raster(samples){ .gpa = t.allocator };
        defer b.deinit();
        for ([_]*Raster(samples){ &a, &b }) |q| {
            try q.resize(200, 140);
            try q.begin(&pool, testLens(200, 140), &verts, &tris);
            for (0..q.tiles()) |i| q.fill(i);
        }
        try t.expectEqualSlices(u32, a.ids, b.ids);
        var hit: usize = 0;
        for (a.ids) |id| hit += @intFromBool(id != none);
        try t.expect(hit > a.ids.len / 8);
        for (a.depth, b.depth) |x, y| try t.expectApproxEqAbs(x, y, 1e-4);
    }
}
