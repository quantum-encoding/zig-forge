//! Three toys on a board. Point at a cell to mark it, click to send the red toy there, drag to
//! turn, scroll to come closer, space to make them jump.

const std = @import("std");
const zp = @import("zplay");
const bundled = @import("zfont_bundled");
const zwin = zp.zwin;
const m = zp.math;
const v3 = m.v3;
const all = m.all;
const paint = zp.mesh.paint;
const glossy = zp.mesh.glossy;

const Part = enum { body, head };
const Rig = zp.rig.Rig(Part);
const idle = Rig.Clip{ .length = 2, .loops = true, .tracks = &.{
    .{ .part = .body, .channel = .scale_y, .keys = &.{ .{ 0, 0, .smooth }, .{ 1, 0.04, .smooth }, .{ 2, 0, .smooth } } },
    .{ .part = .head, .channel = .turn_y, .keys = &.{ .{ 0, -0.3, .smooth }, .{ 1, 0.3, .smooth }, .{ 2, -0.3, .smooth } } },
} };
const jump = Rig.Clip{ .length = 0.55, .tracks = &.{
    .{ .part = .body, .channel = .move_y, .keys = &.{ .{ 0.1, 0, .linear }, .{ 0.3, 0.7, .out }, .{ 0.5, 0, .in } } },
    .{ .part = .body, .channel = .scale_y, .keys = &.{ .{ 0, 0, .linear }, .{ 0.1, -0.3, .out }, .{ 0.25, 0.2, .smooth }, .{ 0.5, -0.2, .smooth }, .{ 0.55, 0, .smooth } } },
} };

const Toy = struct { cell: usize, at: zp.V, last: zp.V, player: Rig.Player = .{}, wobble: zp.rig.Spring = .{} };

const Demo = struct {
    stage: zp.Stage,
    scene: zp.Scene,
    ui: zp.Ui,
    grid: zp.Grid,
    clock: zp.motion.Clock = .{},
    sparks: zp.motion.Particles,
    board: zp.MeshId,
    parts: [3][2]zp.MeshId,
    chip: zp.MeshId,
    rig: Rig = .{ .joints = .{ .{}, .{ .parent = .body, .at = .{ 0, 0.75, 0 } } } },
    toys: [3]Toy,
    yaw: f32 = 0.5,
    dist: f32 = 13,
    hover: ?usize = null,
    pointer: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 1, 1 },
    pressed: bool = false,
    moved: f32 = 0,

    pub fn event(d: *Demo, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .resize => |r| d.size = .{ r.width, r.height },
            .motion => |p| {
                if (d.pressed) {
                    d.yaw -= (p.x - d.pointer[0]) * 0.008;
                    d.moved += @abs(p.x - d.pointer[0]);
                }
                d.pointer = .{ p.x, p.y };
            },
            .button => |b| {
                d.pressed = b.pressed;
                if (b.pressed) d.moved = 0 else if (d.moved < 4) if (d.hover) |h| d.send(h);
            },
            .scroll => |s| d.dist = std.math.clamp(d.dist * @exp(s.dy * 0.002), 7, 24),
            .key => |k| if (k.pressed and k.sym == zwin.sym.space) {
                for (&d.toys) |*t| t.player.shoot(&jump);
            } else if (k.pressed and k.sym == zwin.sym.escape) w.close(),
            .close => w.close(),
            else => {},
        }
        w.requestFrame();
    }

    fn send(d: *Demo, cell: usize) void {
        for (d.toys) |t| if (t.cell == cell) return;
        d.toys[0].cell = cell;
        d.toys[0].player.shoot(&jump);
        d.toys[0].wobble.kick(5);
        d.sparks.burst(.{ .mesh = d.chip, .at = d.grid.center(cell, 0.1), .count = 24, .colors = &.{ 0xffd060, 0xff6040, 0x60c0ff }, .speed = 3.5 });
    }

    fn step(d: *Demo, dt: f32) void {
        for (&d.toys) |*t| {
            t.last = t.at;
            t.at += (d.grid.center(t.cell, 0) - t.at) * all(m.approach(7, dt));
            t.player.step(dt);
            t.wobble.step(dt);
        }
        d.sparks.step(dt);
    }

    pub fn draw(d: *Demo, w: zwin.Window, f: zwin.Frame) !void {
        for (0..d.clock.advance(f.time_ns)) |_| d.step(d.clock.step);
        const k = d.clock.alpha();
        const s = &d.scene;
        s.begin();
        s.time = f.seconds();
        s.camera = .{ .eye = v3(@sin(d.yaw) * d.dist * 0.75, d.dist * 0.62, @cos(d.yaw) * d.dist * 0.75), .target = v3(0, 0.4, 0) };
        s.light.exposure = 0.72;
        s.light.haze_from = 100;
        const ray = s.camera.ray(d.pointer[0], d.pointer[1], d.size[0], d.size[1]);
        d.hover = d.grid.pick(ray, &.{0}, {}, struct {
            fn flat(_: void, _: usize) f32 {
                return 0;
            }
        }.flat);
        d.grid.clear();
        for (d.grid.cells, 0..) |_, i| {
            const at = d.toys[0].cell;
            const far = @abs(@as(i32, @intCast(i % 8)) - @as(i32, @intCast(at % 8))) + @abs(@as(i32, @intCast(i / 8)) - @as(i32, @intCast(at / 8)));
            if (far <= 2) d.grid.mark(i, .{ .color = 0x20b8c8, .strength = 0.35, .zone = 1 }) else if (far <= 4) d.grid.mark(i, .{ .color = 0xe8a030, .strength = 0.35, .zone = 2, .pattern = .hatch });
        }
        if (d.hover) |h| d.grid.mark(h, .{ .color = 0xffffff, .strength = 0.6, .zone = 3 });
        s.grid = &d.grid;
        s.add(d.board, .{}, .{ .board = true });
        for (&d.toys, d.parts) |*t, p| {
            var out: [2]zp.Placement = undefined;
            const pose = t.player.pose();
            d.rig.place(&pose, .of(m.mix(t.last, t.at, k), .{ 0, 0, t.wobble.at * 0.2 }, all(1)), &out);
            for (out, p) |at, id| s.add(id, at, .{});
        }
        d.sparks.draw(s, k);

        const u = &d.ui;
        u.begin();
        const c = f.scale;
        const box = zp.ui.Rect{ .x = 16 * c, .y = 16 * c, .w = 330 * c, .h = 34 * c };
        u.blur(box, 8 * c, 8 * c, 0x60000000);
        u.panel(box, 8 * c, 0xe0202830);
        _ = u.text(.text, 14 * c, 30 * c, 38 * c, .left, 0xffffffff, "Click to move, drag to turn, space to jump");
        try d.stage.draw(s, u, f);
        w.requestFrame();
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    var png: ?[]const u8 = null;
    var soft = false;
    var background = false;
    var args = init.args.iterate();
    _ = args.skip();
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--png")) png = args.next() orelse return error.Usage;
        if (std.mem.eql(u8, a, "--soft")) soft = true;
        if (std.mem.eql(u8, a, "--background")) background = true;
    }
    var pool: zp.Pool = undefined;
    try pool.init(gpa, 3);
    defer pool.deinit();
    var meshes = zp.Meshes{ .gpa = gpa };
    defer meshes.deinit();
    var b = zp.mesh.Builder{ .gpa = gpa };
    defer b.deinit();

    try b.box(paint(0x7a5c40), .{ 0, -0.3, 0 }, .{ 8.6, 0.5, 8.6 }, .{ 0, 0, 0 }, 0.12, 3);
    for (0..64) |i| {
        const x = @as(f32, @floatFromInt(i % 8)) - 3.5;
        const z = @as(f32, @floatFromInt(i / 8)) - 3.5;
        try b.box(paint(if ((i % 8 + i / 8) % 2 == 0) 0xd8c8a8 else 0xb89c78), .{ x, -0.04, z }, .{ 0.96, 0.08, 0.96 }, .{ 0, 0, 0 }, 0.02, 1);
    }
    const board = try meshes.add(&b);
    var parts: [3][2]zp.MeshId = undefined;
    for (&parts, [3]u24{ 0xe04030, 0x3070d0, 0x40a050 }, 0..) |*p, color, i| {
        const g = glossy(color, 0.7);
        switch (i) {
            0 => try b.egg(g, .{ 0, 0.38, 0 }, .{ 0.34, 0.38, 0.34 }, .{ 0, 0, 0 }),
            1 => try b.box(g, .{ 0, 0.36, 0 }, .{ 0.62, 0.72, 0.62 }, .{ 0, 0, 0 }, 0.12, 4),
            else => try b.drum(g, .{ 0, 0.36, 0 }, 0.18, 0.38, 0.72, .{ 0, 0, 0 }, 32),
        }
        p[0] = try meshes.add(&b);
        try b.egg(glossy(0xf4e4c8, 0.4), .{ 0, 0.16, 0 }, .{ 0.2, 0.2, 0.2 }, .{ 0, 0, 0 });
        for ([2]f32{ 1, -1 }) |x| try b.egg(glossy(0x101014, 1), .{ x * 0.075, 0.19, 0.175 }, .{ 0.03, 0.04, 0.025 }, .{ 0, 0, 0 });
        p[1] = try meshes.add(&b);
    }
    try b.box(glossy(0xffffff, 0.5), .{ 0, 0, 0 }, .{ 0.09, 0.02, 0.06 }, .{ 0, 0, 0 }, 0, 1);
    const chip = try meshes.add(&b);

    var fonts = try zp.Fonts.init(gpa, bundled.inter_regular, bundled.inter_regular, bundled.inter_regular);
    defer fonts.deinit();
    var d = Demo{
        .stage = .{ .gpa = gpa, .pool = &pool, .limits = .{ .items = 512, .quads = 256 } },
        .scene = try .init(gpa, &meshes, 512),
        .ui = try .init(gpa, &fonts, 256),
        .grid = try .init(gpa, 8, 8, 1),
        .sparks = try .init(gpa, 200, 1),
        .board = board,
        .parts = parts,
        .chip = chip,
        .toys = undefined,
    };
    for (&d.toys, [3]usize{ 27, 21, 50 }) |*t, cell| {
        t.* = .{ .cell = cell, .at = d.grid.center(cell, 0), .last = d.grid.center(cell, 0) };
        t.player.play(&idle, 0);
    }
    const o = zwin.Options{ .title = "zplay", .width = 1000, .height = 680, .graphics = if (soft) .cpu else .metal, .background = background };
    if (png) |path| {
        var s = try zwin.headless.run(gpa, o, .from(&d), .{ .frames = 20, .png = path, .steps = &.{.{ .frame = 1, .event = .press(zwin.sym.space) }} });
        s.deinit(gpa);
    } else try zwin.run(gpa, o, .from(&d));
}
