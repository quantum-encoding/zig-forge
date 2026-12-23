//! Island: a small world drawn by a software rasterizer. No GPU touches it before the finished
//! frame.

const std = @import("std");
const zwin = @import("zwin");
const stage = @import("../stage.zig");
const raster = @import("zplay_cpu").raster;
const wd = @import("world.zig");
const lt = @import("light.zig");
const V = raster.V;
const splat = wd.splat;
const dot = raster.dot;
const normalize = wd.normalize;
const cross = wd.cross;
const sym = zwin.sym;

const shadow_size = 1536;

pub const Island = struct {
    gpa: std.mem.Allocator,
    pool: *stage.Pool,
    world: wd.World,
    screen: raster.Raster(4),
    shadow: lt.Shadow,
    sky: lt.Sky = undefined,
    seed: u32,
    hour: f32 = 9.3,
    hour_to: f32 = 9.3,
    passing: bool = true,
    yaw: f32 = 2.55,
    pitch: f32 = 0.36,
    distance: f32 = 50,
    yaw_to: f32 = 2.55,
    pitch_to: f32 = 0.36,
    distance_to: f32 = 50,
    turning: bool = true,
    drag: ?[2]f32 = null,
    moved: f32 = 0,
    lens: raster.Lens = undefined,
    frame_scale: f32 = 1,
    time: f32 = 0,
    last_ns: u64 = 0,
    meter: stage.Meter = .{},
    /// Seconds the last frame spent on each part.
    spent: struct { world: f32 = 0, shadow: f32 = 0, draw: f32 = 0 } = .{},

    /// `self` must stay where it is.
    pub fn init(self: *Island, gpa: std.mem.Allocator, pool: *stage.Pool, seed: u32) !void {
        self.* = .{ .gpa = gpa, .pool = pool, .seed = seed, .world = .{ .gpa = gpa, .mesh = .{ .gpa = gpa } }, .screen = .{ .gpa = gpa }, .shadow = .{ .gpa = gpa } };
        errdefer self.deinit();
        try self.shadow.resize(shadow_size, shadow_size);
        try self.world.grow(seed);
    }

    pub fn deinit(s: *Island) void {
        s.world.deinit();
        s.screen.deinit();
        s.shadow.deinit();
    }

    pub fn event(s: *Island, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .button => |b| if (b.pressed) {
                s.drag = .{ b.x, b.y };
                s.moved = 0;
                s.turning = false;
                w.setCursor(.grabbing);
            } else {
                if (s.drag != null and s.moved < 3) try s.plant(b.x, b.y);
                s.drag = null;
                w.setCursor(.grab);
            },
            .motion => |p| if (s.drag) |from| {
                const dx = p.x - from[0];
                const dy = p.y - from[1];
                s.moved += @abs(dx) + @abs(dy);
                if (s.moved >= 3) {
                    s.yaw_to -= dx * 0.006;
                    s.pitch_to = std.math.clamp(s.pitch_to + dy * 0.005, 0.1, 1.35);
                }
                s.drag = .{ p.x, p.y };
            } else w.setCursor(.grab),
            .scroll => |q| s.distance_to = std.math.clamp(s.distance_to * @exp(q.dy * 0.002), 16, 95),
            .key => |k| if (k.pressed) switch (k.sym) {
                sym.space => {
                    s.seed +%= 1;
                    try s.world.grow(s.seed);
                },
                sym.left => s.hour_to -= 0.5,
                sym.right => s.hour_to += 0.5,
                'n' => s.hour_to += if (@mod(s.hour_to, 24) > 7 and @mod(s.hour_to, 24) < 19) 22 - @mod(s.hour_to, 24) else @mod(9.3 - s.hour_to, 24),
                't' => s.passing = !s.passing,
                'r' => s.turning = !s.turning,
                'v' => {
                    s.screen.lanes = if (s.screen.lanes == .eight) .one else .eight;
                    s.shadow.lanes = if (s.shadow.lanes == .eight) .one else .eight;
                },
                sym.escape => w.close(),
                else => {},
            },
            .close => w.close(),
            else => {},
        }
        w.requestFrame();
    }

    /// Plant a tree where the pixel under (x, y) meets the ground.
    fn plant(s: *Island, x: f32, y: f32) !void {
        const d = s.ray(x * s.frame_scale, y * s.frame_scale);
        var t: f32 = 1;
        while (t < 160) : (t += 0.05) {
            const p = s.lens.origin + d * splat(t);
            if (p[1] < s.world.heightAt(p[0], p[2])) {
                _ = try s.world.plant(p, s.time);
                return;
            }
        }
    }

    inline fn ray(s: *const Island, x: f32, y: f32) V {
        const l = &s.lens;
        return normalize(l.forward + l.right * splat((x - l.cx) / l.focal) + l.up * splat((l.cy - y) / l.focal));
    }

    pub fn draw(s: *Island, w: zwin.Window, f: zwin.Frame) !void {
        const sf = f.surface;
        const dt = std.math.clamp(@as(f32, @floatFromInt(f.time_ns -| s.last_ns)) / 1e9, 0, 0.1);
        s.last_ns = f.time_ns;
        s.frame_scale = f.scale;
        s.time += dt;
        if (s.turning) s.yaw_to += dt * 0.05;
        if (s.passing) s.hour_to += dt * 0.06;
        const k = 1 - @exp(-dt * 10);
        s.yaw += (s.yaw_to - s.yaw) * k;
        s.pitch += (s.pitch_to - s.pitch) * k;
        s.distance += (s.distance_to - s.distance) * k;
        s.hour += (s.hour_to - s.hour) * (1 - @exp(-dt * 2.5));
        s.sky = .at(@mod(s.hour, 24));

        const t0 = stage.now();
        try s.world.animate(s.time);
        const m = &s.world.mesh;
        const t1 = stage.now();

        const light = s.sunLens();
        try s.shadow.begin(s.pool, light, m.verts.items, m.tris.items);
        s.pool.run(s.shadow.tiles(), &s.shadow, lt.Shadow.fill);
        const t2 = stage.now();

        s.aim(sf.width, sf.height);
        try s.screen.resize(sf.width, sf.height);
        try s.screen.begin(s.pool, s.lens, m.verts.items, m.tris.items);
        const Job = struct { s: *Island, sf: @TypeOf(sf), stage: lt.Stage };
        s.pool.run(s.screen.tiles(), Job{ .s = s, .sf = sf, .stage = .{ .sky = s.sky, .world = &s.world, .shadow = &s.shadow, .lens = light, .view = s.lens, .time = s.time } }, struct {
            fn go(j: Job, t: usize) void {
                j.s.screen.fill(t);
                j.s.shadeTile(&j.stage, j.sf, t);
            }
        }.go);
        const t3 = stage.now();
        s.spent = .{ .world = secs(t1 - t0), .shadow = secs(t2 - t1), .draw = secs(t3 - t2) };
        w.requestFrame();
        if (s.meter.tick()) {
            var buf: [220]u8 = undefined;
            const h = @mod(s.hour, 24);
            w.setTitle(std.fmt.bufPrint(&buf, "Island {d}  |  {d} triangles, {d}x{d} 4xAA, CPU, {d:.0} fps, {d:0>2}:{d:0>2}  |  drag, scroll, click to plant, space, arrows, N, T, R", .{
                s.seed, m.tris.items.len, sf.width, sf.height, s.meter.fps, @as(u32, @intFromFloat(h)), @as(u32, @intFromFloat(@mod(h, 1) * 60)),
            }) catch return);
        }
    }

    fn secs(ns: u64) f32 {
        return @as(f32, @floatFromInt(ns)) / 1e9;
    }

    fn aim(s: *Island, width: u32, height: u32) void {
        const cp = @cos(s.pitch);
        const forward = V{ -@sin(s.yaw) * cp, -@sin(s.pitch), -@cos(s.yaw) * cp, 0 };
        const right = normalize(cross(forward, .{ 0, 1, 0, 0 }));
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const target = V{ 0, 2.2, 0, 0 };
        s.lens = .{
            .origin = target - forward * splat(s.distance),
            .forward = forward,
            .right = right,
            .up = cross(right, forward),
            .focal = 1.75 * @min(h, w * 0.7),
            .cx = w / 2,
            .cy = h / 2,
            .perspective = true,
            .near = 0.5,
        };
    }

    /// The sun's view of the island, moved in whole texels so that shadows do not crawl.
    fn sunLens(s: *const Island) raster.Lens {
        const forward = -s.sky.sun;
        const right = normalize(cross(forward, .{ 0, 1, 0, 0 }));
        const reach = 38.0;
        return .{ .origin = s.sky.sun * splat(100), .forward = forward, .right = right, .up = cross(right, forward), .focal = @as(f32, shadow_size) / (2.0 * reach), .cx = shadow_size / 2, .cy = shadow_size / 2, .perspective = false, .near = 0, .far = 200 };
    }

    /// Turn a tile's samples into fragments and shade them, water apart from the rest so that
    /// most batches hold one kind of surface.
    fn shadeTile(s: *Island, st: *const lt.Stage, sf: anytype, t: usize) void {
        const r = &s.screen;
        const size = raster.tile;
        const ox = (t % r.tiles_x) * size;
        const oy = (t / r.tiles_x) * size;
        const w = @min(size, sf.width - ox);
        const h = @min(size, sf.height - oy);
        var sums: [size * size]V = undefined;
        @memset(&sums, @splat(0));
        var queues: [2]Queue = .{ .{}, .{} };
        const faces = s.world.mesh.faces.items;
        for (0..h) |y| for (0..w) |x| {
            const i = r.at(ox + x, oy + y);
            const ids: @Vector(4, u32) = r.ids[i..][0..4].*;
            const depth: @Vector(4, f32) = r.depth[i..][0..4].*;
            var frag = lt.Fragment{
                .id = ids[0],
                .depth = @reduce(.Add, depth) * 0.25,
                .x = @as(f32, @floatFromInt(ox + x)) + 0.5,
                .y = @as(f32, @floatFromInt(oy + y)) + 0.5,
                .pixel = @intCast(y * size + x),
                .weight = 1,
            };
            // Most pixels show one triangle and are shaded once.
            if (@reduce(.And, ids == @as(@Vector(4, u32), @splat(ids[0])))) {
                queues[kindOf(faces, ids[0])].push(s, st, &sums, frag);
                continue;
            }
            inline for (0..4) |k| {
                // A triangle seen by several samples is shaded for the first and counted.
                var count: f32 = 0;
                var seen = false;
                inline for (0..4) |j| if (ids[j] == ids[k]) {
                    if (j < k) seen = true;
                    count += 0.25;
                };
                if (!seen) {
                    frag.id = ids[k];
                    frag.depth = depth[k];
                    frag.weight = count;
                    queues[kindOf(faces, ids[k])].push(s, st, &sums, frag);
                }
            }
        };
        for (&queues) |*q| q.flush(s, st, &sums);
        for (0..h) |y| for (sf.row(@intCast(oy + y))[ox..][0..w], sums[y * size ..][0..w]) |*o, c| {
            o.* = lt.develop(c);
        };
    }

    inline fn kindOf(faces: []const wd.Face, id: u32) usize {
        return @intFromBool(id != raster.none and faces[id].surface == .water);
    }

    const Queue = struct {
        frags: [8]lt.Fragment = undefined,
        n: usize = 0,

        inline fn push(q: *Queue, s: *const Island, st: *const lt.Stage, sums: []V, frag: lt.Fragment) void {
            q.frags[q.n] = frag;
            q.n += 1;
            if (q.n == 8) q.flush(s, st, sums);
        }

        fn flush(q: *Queue, s: *const Island, st: *const lt.Stage, sums: []V) void {
            if (q.n == 0) return;
            // Lanes left over repeat the last fragment and are not counted.
            for (q.frags[q.n..]) |*o| o.* = q.frags[q.n - 1];
            switch (s.screen.lanes) {
                .eight => q.add(8, st, sums),
                .one => q.add(1, st, sums),
            }
            q.n = 0;
        }

        fn add(q: *Queue, comptime n: usize, st: *const lt.Stage, sums: []V) void {
            var i: usize = 0;
            while (i < q.n) : (i += n) {
                const c = lt.Shader(n).shade(st, q.frags[i..][0..n]);
                for (q.frags[i..@min(i + n, q.n)], 0..) |frag, k| {
                    // Light in a shared pixel is held to what the film can show, or its edge
                    // stays jagged.
                    const v = V{ c[0][k], c[1][k], c[2][k], 0 };
                    sums[frag.pixel] += if (frag.weight == 1) v else @min(v, splat(3)) * splat(frag.weight);
                }
            }
        }
    };
};

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    const args = stage.Args.parse(init, .{ .width = 1100, .height = 720, .seed = 2 });
    var pool: stage.Pool = undefined;
    try pool.init(gpa, args.threads);
    defer pool.deinit();
    const island = try gpa.create(Island);
    defer gpa.destroy(island);
    try island.init(gpa, &pool, args.seed);
    defer island.deinit();
    if (args.hour) |h| {
        island.hour = h;
        island.hour_to = h;
    }
    try stage.run(gpa, args, .{ .title = "Island", .render_scale = if (args.headless) 1 else 0.5 }, .from(island));
    if (args.headless) std.debug.print("last frame: moving things {d:.1} ms, shadows {d:.1} ms, picture {d:.1} ms, {d} triangles\n", .{ island.spent.world * 1e3, island.spent.shadow * 1e3, island.spent.draw * 1e3, island.world.mesh.tris.items.len });
}
