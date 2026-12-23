//! How much one frame can hold, measured without a window: a large fogged ground and a crowd of
//! walkers, of rigid parts or of one skinned mesh each.
//!
//!     zplay-crowd [UNITS] [MODEL.glb]

const std = @import("std");
const zp = @import("zplay");
const zwin = zp.zwin;
const m = zp.math;
const v3 = m.v3;
const all = m.all;

const side = 128;
const parts = 6;

const Crowd = struct {
    stage: zp.Stage,
    scene: zp.Scene,
    ui: zp.Ui,
    grid: zp.Grid,
    map: *zp.Sheet,
    ground: zp.MeshId,
    part: [parts]zp.MeshId,
    ring: zp.MeshId,
    model: ?*const zp.Model,
    pose: ?*zp.Pose,
    units: usize,
    frames: usize = 0,
    cpu: f64 = 0,
    gpu: f64 = 0,
    tris: usize = 0,

    pub fn event(_: *Crowd, _: zwin.Window, _: zwin.Event) !void {}
    pub fn draw(c: *Crowd, w: zwin.Window, f: zwin.Frame) !void {
        const t0 = now();
        const s = &c.scene;
        const time = f.seconds();
        s.begin();
        s.time = time;
        s.camera = .{ .eye = v3(0, 26, 17), .target = v3(0, 0, 1), .fov = 0.7 };
        s.light.shadow_reach = 26;
        // The fog moves every sixth frame.
        if (c.frames % 6 == 0) for (c.grid.cells, 0..) |*k, i| {
            const x = @as(f32, @floatFromInt(i % side)) - side / 2;
            const z = @as(f32, @floatFromInt(i / side)) - side / 2;
            const far = @sqrt(x * x + z * z) + 3 * @sin(time);
            k.seen = if (far < 18) 1 else if (far < 24) 0.5 else 0;
        };
        s.grid = &c.grid;
        s.add(c.ground, .{}, .{ .board = true, .fogged = true });
        c.ui.begin();
        const across: usize = @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(c.units)) * 1.6)));
        for (0..c.units) |i| {
            const k: f32 = @floatFromInt(i);
            const at = v3((@as(f32, @floatFromInt(i % across)) - @as(f32, @floatFromInt(across)) / 2) * 1.15 + @sin(time + k) * 0.3, 0, (@as(f32, @floatFromInt(i / across)) - @as(f32, @floatFromInt(c.units / across)) / 2) * 1.15);
            const root = zp.Placement.of(at, .{ 0, time * 0.5 + k, 0 }, all(1));
            const tint = if (i % 2 == 0) v3(1, 0.7, 0.3) else v3(0.5, 0.6, 1);
            if (c.model) |q| {
                const p = c.pose.?;
                q.rest(p);
                if (q.file.clips.len > 0) q.play(p, 0, @mod(time + k * 0.13, @max(q.file.clips[0].length, 0.01)));
                q.settle(p);
                const size = 1.1 / @max(m.length(q.high - q.low), 1e-6);
                q.draw(s, p, root.mul(.scale(all(size))), .{ .fogged = true });
            } else for (c.part, 0..) |id, j| {
                const swing = @sin(time * 6 + k + @as(f32, @floatFromInt(j)) * 2) * 0.4;
                s.add(id, root.mul(.of(v3((@as(f32, @floatFromInt(j % 2)) - 0.5) * 0.3, 0.15 + @as(f32, @floatFromInt(j / 2)) * 0.25, 0), .{ swing, 0, 0 }, all(1))), .{ .fogged = true, .tint = tint });
            }
            if (i % 2 == 0) {
                s.add(c.ring, .move(at + v3(0, 0.02, 0)), .{ .lit = false, .casts = false, .tint = v3(0.3, 2, 0.6) });
                if (s.camera.project(at + v3(0, 1.1, 0), @floatFromInt(f.surface.width), @floatFromInt(f.surface.height))) |p| {
                    c.ui.panel(.{ .x = p[0] - 20, .y = p[1], .w = 40, .h = 5 }, 2, 0xc0000000);
                    c.ui.panel(.{ .x = p[0] - 19, .y = p[1] + 1, .w = 30, .h = 3 }, 1, 0xff40e060);
                }
            }
        }
        // A small map, painted anew each time.
        for (c.map.pixels, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @truncate((i +% c.frames) *% 0x10203));
        c.map.version += 1;
        c.ui.picture(.{ .x = 10, .y = 10, .w = side * 2, .h = side * 2 }, .{ .x = 0, .y = 0, .w = side, .h = side }, 6, 0xffffffff);
        if (s.dropped > 0 or c.ui.dropped > 0) return error.TooMuch;
        try c.stage.draw(s, &c.ui, f);
        if (c.frames > 20) {
            c.cpu += now() - t0;
            c.gpu += c.stage.metal.?.gpu_seconds;
        }
        c.frames += 1;
        c.tris = 0;
        for (s.items[0..s.n]) |*i| c.tris += s.meshes.ranges.items[@intFromEnum(i.mesh)].tris;
        w.requestFrame();
    }
};

fn now() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var args = init.args.iterate();
    _ = args.skip();
    const units = if (args.next()) |a| try std.fmt.parseInt(usize, a, 10) else 400;
    var meshes = zp.Meshes{ .gpa = gpa };
    var b = zp.mesh.Builder{ .gpa = gpa };
    b.detail = 0.6;
    try b.box(zp.mesh.paint(0x50685a), .{ 0, -0.25, 0 }, .{ side, 0.5, side }, .{ 0, 0, 0 }, 0, 1);
    const ground = try meshes.add(&b);
    var part: [parts]zp.MeshId = undefined;
    for (&part, 0..) |*p, i| {
        b.detail = 0.6;
        try b.egg(zp.mesh.glossy(0xd0d0d0, 0.4), .{ 0, 0, 0 }, .{ 0.13, 0.17, 0.1 + 0.02 * @as(f32, @floatFromInt(i)) }, .{ 0, 0, 0 });
        p.* = try meshes.add(&b);
    }
    try b.torus(zp.mesh.paint(0xffffff), .{ 0, 0, 0 }, 0.5, 0.03, .{ 0, 0, 0 });
    const ring = try meshes.add(&b);

    var file: zp.glb.File = undefined;
    var model: ?zp.Model = null;
    var pose: ?zp.Pose = null;
    if (args.next()) |path| {
        var threaded = std.Io.Threaded.init(gpa, .{});
        defer threaded.deinit();
        const bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, gpa, .limited(256 << 20));
        defer gpa.free(bytes);
        file = try zp.glb.read(gpa, bytes, .{});
        model = try .init(gpa, &meshes, &file, .{ .max_side = 256, .two_sided = false });
        pose = try model.?.pose(gpa);
    }
    var pool: zp.Pool = undefined;
    try pool.init(gpa, 2);
    var fonts: zp.Fonts = undefined;
    fonts.cache = try .init(gpa, zp.ui.atlas_size, zp.ui.atlas_pages);
    var map = try zp.Sheet.init(gpa, side, side);
    var c = Crowd{
        .stage = .{ .gpa = gpa, .pool = &pool, .limits = .{ .items = 16384, .quads = 4096, .cells = side * side } },
        .scene = try .init(gpa, &meshes, 16384),
        .ui = try .init(gpa, &fonts, 4096),
        .grid = try .init(gpa, side, side, 1),
        .map = &map,
        .ground = ground,
        .part = part,
        .ring = ring,
        .model = if (model) |*q| q else null,
        .pose = if (pose) |*q| q else null,
        .units = units,
    };
    c.ui.sheet = &map;
    if (model) |q| for (q.file.skins) |s| {
        try c.scene.allowJoints(gpa, s.joints.len * units);
    };
    var last = try zwin.headless.run(gpa, .{ .width = 1100, .height = 720, .graphics = .metal }, .from(&c), .{ .frames = 200, .scale = 2, .png = if (args.next()) |p| p else null });
    last.deinit(gpa);
    const n: f64 = @floatFromInt(c.frames - 21);
    std.debug.print("{d} units, {d} items, {d} joints, {d} triangles, {d} quads: CPU {d:.2} ms, GPU {d:.2} ms on average at 2200x1440\n", .{ units, c.scene.n, c.scene.n_joints, c.tris, c.ui.n, c.cpu / n * 1e3, c.gpu / n * 1e3 });
}
