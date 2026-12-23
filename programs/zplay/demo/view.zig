//! Looks at a .glb: drag to turn it, scroll to come closer, space for the next clip.

const std = @import("std");
const zp = @import("zplay");
const zwin = zp.zwin;
const m = zp.math;

const View = struct {
    stage: zp.Stage,
    scene: zp.Scene,
    model: *const zp.Model,
    pose: zp.Pose,
    clip: ?u16,
    /// Holds a clip at one moment instead of playing it.
    held: ?f32,
    yaw: f32,
    pitch: f32,
    far: f32 = 1,
    drag: ?[2]f32 = null,

    pub fn event(v: *View, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .close => w.close(),
            .button => |b| v.drag = if (b.pressed) .{ b.x, b.y } else null,
            .motion => |p| if (v.drag) |q| {
                v.yaw -= (p.x - q[0]) * 0.01;
                v.pitch = std.math.clamp(v.pitch + (p.y - q[1]) * 0.01, -1.5, 1.5);
                v.drag = .{ p.x, p.y };
            },
            .scroll => |s| v.far = std.math.clamp(v.far * @exp(s.dy * 0.003), 0.2, 5),
            .key => |k| if (k.sym == zwin.sym.escape) w.close() else if (k.sym == zwin.sym.space and v.model.file.clips.len > 0) {
                v.clip = if (v.clip) |c| (c + 1) % @as(u16, @intCast(v.model.file.clips.len)) else 0;
            },
            else => {},
        }
        w.requestFrame();
    }
    pub fn draw(v: *View, w: zwin.Window, f: zwin.Frame) !void {
        v.model.rest(&v.pose);
        if (v.clip) |c| {
            const t = v.held orelse @mod(f.seconds(), @max(v.model.file.clips[c].length, 0.001));
            v.model.play(&v.pose, c, t);
            if (v.held == null) w.requestFrame();
        }
        v.model.settle(&v.pose);

        const s = &v.scene;
        s.begin();
        // Whatever its size in the file, it is shown a few units tall.
        const size = m.length(v.model.high - v.model.low);
        const k = 4 / @max(size, 1e-6);
        const mid = (v.model.low + v.model.high) * m.all(0.5 * k);
        const c = @cos(v.pitch);
        s.camera = .{ .target = m.all(0), .eye = m.v3(@sin(v.yaw) * c, @sin(v.pitch), @cos(v.yaw) * c) * m.all(8.5 * v.far), .near = 0.1 };
        s.light = .{ .sun = m.v3(0.4, 0.7, 0.8), .sun_color = m.v3(1.3, 1.25, 1.2), .sky = m.v3(0.45, 0.48, 0.54), .ground = m.v3(0.22, 0.21, 0.2), .zenith = m.v3(0.16, 0.19, 0.24), .horizon = m.v3(0.3, 0.32, 0.36), .haze = 0, .shadow_reach = 4 };
        v.model.draw(s, &v.pose, .{ .x = m.v3(k, 0, 0), .y = m.v3(0, k, 0), .z = m.v3(0, 0, k), .at = -mid }, .{});
        try v.stage.draw(s, null, f);
        if (s.dropped > 0) return error.TooMuch;
    }
};

fn usage() error{Usage} {
    std.debug.print("view FILE.glb [--clip N] [--time SECONDS] [--turn RADIANS] [--tilt RADIANS] [--png OUT.png] [--soft] [--size PIXELS]\n", .{});
    return error.Usage;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var args = init.args.iterate();
    _ = args.skip();
    var path: ?[:0]const u8 = null;
    var png: ?[]const u8 = null;
    var soft = false;
    var clip: ?u16 = null;
    var held: ?f32 = null;
    var yaw: f32 = 0;
    var pitch: f32 = 0;
    var size: u32 = 700;
    while (args.next()) |a| {
        const eql = std.mem.eql;
        if (eql(u8, a, "--soft")) {
            soft = true;
        } else if (a.len > 2 and eql(u8, a[0..2], "--")) {
            const v = args.next() orelse return usage();
            if (eql(u8, a, "--png")) png = v else if (eql(u8, a, "--clip")) clip = try std.fmt.parseInt(u16, v, 10) else if (eql(u8, a, "--time")) held = try std.fmt.parseFloat(f32, v) else if (eql(u8, a, "--turn")) yaw = try std.fmt.parseFloat(f32, v) else if (eql(u8, a, "--tilt")) pitch = try std.fmt.parseFloat(f32, v) else if (eql(u8, a, "--size")) size = try std.fmt.parseInt(u32, v, 10) else return usage();
        } else path = a;
    }

    const limits = zp.glb.Limits{};
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(threaded.io(), path orelse return usage(), gpa, .limited(limits.bytes));
    defer gpa.free(bytes);
    var file = try zp.glb.read(gpa, bytes, limits);
    defer file.deinit();
    var meshes = zp.Meshes{ .gpa = gpa };
    defer meshes.deinit();
    var model = try zp.Model.init(gpa, &meshes, &file, .{ .max_side = 2048 });
    defer model.deinit(gpa);
    file.dropArt();
    std.debug.print("{d} triangles, {d} pictures, {d} nodes", .{ meshes.tris.items.len, meshes.textures.items.len, file.nodes.len });
    for (file.clips, 0..) |c, i| std.debug.print(", clip {d} \"{s}\" {d:.2} s", .{ i, c.name, c.length });
    std.debug.print("\n", .{});
    if (clip == null and file.clips.len > 0 and png == null) clip = 0;
    if (clip) |c| if (c >= file.clips.len) return error.NoSuchClip;

    var pool: zp.Pool = undefined;
    try pool.init(gpa, 3);
    defer pool.deinit();
    var v = View{ .stage = .{ .gpa = gpa, .pool = &pool, .limits = .{ .items = 4096, .quads = 1 } }, .scene = try .init(gpa, &meshes, 4096), .model = &model, .pose = try model.pose(gpa), .clip = clip, .held = held, .yaw = yaw, .pitch = pitch };
    try v.scene.allowJoints(gpa, 4096);
    const o = zwin.Options{ .title = "zplay view", .width = size, .height = size, .graphics = if (soft) .cpu else .metal };
    if (png) |out| {
        var s = try zwin.headless.run(gpa, o, .from(&v), .{ .frames = 1, .png = out });
        s.deinit(gpa);
    } else try zwin.run(gpa, o, .from(&v));
}
