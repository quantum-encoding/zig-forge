//! The two renderers against each other: one scene with every kind of thing in it.

const std = @import("std");
const zwin = @import("zwin");
const zp = @import("root.zig");
const bundled = @import("zfont_bundled");
const m = zp.math;
const v3 = m.v3;
const t = std.testing;

const Sample = struct {
    stage: zp.Stage,
    scene: zp.Scene,
    flat: zp.Ui,

    pub fn event(_: *Sample, _: zwin.Window, _: zwin.Event) !void {}
    pub fn draw(s: *Sample, _: zwin.Window, f: zwin.Frame) !void {
        try s.stage.draw(&s.scene, &s.flat, f);
    }
};

/// Mean difference of a channel in levels of 255, and the share of pixels more than 24 off.
fn compare(a: []const u32, b: []const u32) struct { mean: f64, far: f64 } {
    var sum: u64 = 0;
    var far: usize = 0;
    for (a, b) |p, q| {
        var worst: u32 = 0;
        inline for (.{ 0, 8, 16 }) |s| {
            const d = @abs(@as(i32, @intCast(p >> s & 255)) - @as(i32, @intCast(q >> s & 255)));
            sum += d;
            worst = @max(worst, d);
        }
        far += @intFromBool(worst > 24);
    }
    const n: f64 = @floatFromInt(a.len);
    return .{ .mean = @as(f64, @floatFromInt(sum)) / (n * 3), .far = @as(f64, @floatFromInt(far)) / n };
}

test "Metal and the software renderer draw the same picture" {
    const gpa = t.allocator;
    var pool: zp.Pool = undefined;
    try pool.init(gpa, 2);
    defer pool.deinit();
    var meshes = zp.Meshes{ .gpa = gpa };
    defer meshes.deinit();
    var b = zp.mesh.Builder{ .gpa = gpa };
    defer b.deinit();
    const paint = zp.mesh.paint;
    try b.box(paint(0xb0a080), .{ 0, -0.25, 0 }, .{ 9, 0.5, 9 }, .{ 0, 0, 0 }, 0.1, 2);
    const ground = try meshes.add(&b);
    try b.egg(zp.mesh.glossy(0xe0a020, 0.7), .{ 0, 0.5, 0 }, .{ 0.5, 0.5, 0.5 }, .{ 0, 0, 0 });
    try b.box(paint(0x3050c0), .{ 0, 1.2, 0 }, .{ 0.5, 0.4, 0.5 }, .{ 0, 0.5, 0 }, 0.08, 3);
    const toy = try meshes.add(&b);
    try b.drum(zp.mesh.glossy(0xffffff, 1), .{ 0, 1, 0 }, 0.3, 0.8, 2, .{ 0, 0, 0 }, 24);
    const cone = try meshes.add(&b);

    var grid = try zp.Grid.init(gpa, 8, 8, 1);
    defer grid.deinit(gpa);
    for (grid.cells, 0..) |*c, i| c.seen = if (i % 8 > 5) 0 else 1;
    grid.mark(27, .{ .color = 0x20c0a0, .strength = 0.5, .zone = 1 });
    grid.mark(28, .{ .color = 0x20c0a0, .strength = 0.5, .zone = 1, .pattern = .hatch });
    grid.mark(35, .{ .color = 0xf04020, .strength = 0.7, .zone = 2, .pattern = .dots });

    var fonts = try zp.Fonts.init(gpa, bundled.inter_regular, bundled.inter_regular, bundled.jetbrains_mono_regular);
    defer fonts.deinit();
    var s = Sample{ .stage = .{ .gpa = gpa, .pool = &pool, .limits = .{ .items = 64, .quads = 256 } }, .scene = try .init(gpa, &meshes, 64), .flat = try .init(gpa, &fonts, 256) };
    defer s.stage.deinit();
    defer s.scene.deinit(gpa);
    defer s.flat.deinit(gpa);

    const sc = &s.scene;
    sc.begin();
    sc.effects = .none;
    sc.camera = .{ .eye = v3(3, 7, 9), .target = v3(0, 0.3, 0), .roll = 0.03 };
    sc.light.clouds = 0.4;
    sc.light.haze_from = 8;
    sc.light.haze = 0.03;
    sc.grid = &grid;
    sc.time = 1.3;
    sc.lamp(.{ .at = .{ -2, 1.5, 2 }, .reach = 3, .color = .{ 3, 1.5, 0.5 } });
    sc.lamp(.{ .at = .{ 2, 5, 1 }, .reach = 9, .color = .{ 0.4, 1.5, 3 }, .cone = 0.95, .soft = 0.02 });
    sc.add(ground, .{}, .{ .board = true, .fogged = true });
    for (0..5) |i| {
        const k: f32 = @floatFromInt(i);
        sc.add(toy, .of(v3(k * 1.4 - 3, 0, @sin(k * 2) * 2), .{ 0, k, 0.1 * k }, v3(1, 1 - 0.1 * k, 1)), .{ .fogged = true, .tint = v3(1, 1 - k * 0.15, 1), .glow = v3(0, 0, k * 0.05), .outline = i == 4 });
    }
    sc.add(toy, .move(v3(1, 0, 3)), .{ .blend = .glass, .alpha = 0.4 });
    sc.add(cone, .move(v3(-1, 0, 1)), .{ .blend = .light, .alpha = 0.3, .lit = false });
    s.flat.begin();
    s.flat.blur(.{ .x = 20, .y = 20, .w = 140, .h = 50 }, 10, 8, 0x80000000);
    s.flat.gradient(.{ .x = 20, .y = 16, .w = 140, .h = 50 }, 10, 0xff4a1f3d, 0xe0361430);
    s.flat.ring(.{ .x = 20, .y = 16, .w = 140, .h = 50 }, 10, 2, 0xffffe3a0);
    _ = s.flat.text(.text, 18, 34, 47, .left, 0xffffffff, "Same picture");
    // A picture off the sheet at two scales, over neighbours that must not show at its edges.
    var sheet = try zp.Sheet.init(gpa, 40, 24);
    defer sheet.deinit(gpa);
    for (sheet.pixels, 0..) |*p, i| {
        const x: u32 = @intCast(i % 40);
        const y: u32 = @intCast(i / 40);
        p.* = if (x < 4 or x >= 28 or y < 4 or y >= 20) 0xffff00ff else (55 + x * 7) << 24 | (x * 9) << 16 | (y * 12) << 8 | if ((x + y) % 5 == 0) @as(u32, 255) else 40;
    }
    s.flat.sheet = &sheet;
    s.flat.picture(.{ .x = 300, .y = 20, .w = 24, .h = 16 }, .{ .x = 4, .y = 4, .w = 24, .h = 16 }, 0, 0xffffffff);
    s.flat.picture(.{ .x = 340, .y = 20, .w = 90, .h = 60 }, .{ .x = 4, .y = 4, .w = 24, .h = 16 }, 14, 0xc0ffd0a0);

    const o = zwin.Options{ .width = 480, .height = 320 };
    var soft = try zwin.headless.run(gpa, o, .from(&s), .{});
    defer soft.deinit(gpa);
    var with_gpu = o;
    with_gpu.graphics = .metal;
    var hard = zwin.headless.run(gpa, with_gpu, .from(&s), .{}) catch |e| return if (e == error.NoGpu) {} else e;
    defer hard.deinit(gpa);
    if (std.c.getenv("ZPLAY_KEEP")) |dir| {
        var name: [512]u8 = undefined;
        try zwin.png.write(gpa, try std.fmt.bufPrint(&name, "{s}/soft.png", .{std.mem.span(dir)}), soft);
        try zwin.png.write(gpa, try std.fmt.bufPrint(&name, "{s}/metal.png", .{std.mem.span(dir)}), hard);
    }
    const d = compare(soft.pixels, hard.pixels);
    errdefer std.debug.print("mean {d:.3} levels, {d:.3}% of pixels more than 24 off\n", .{ d.mean, d.far * 100 });
    try t.expect(d.mean < 0.8);
    try t.expect(d.far < 0.006);
}
