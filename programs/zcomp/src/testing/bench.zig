//! `zig build bench -Doptimize=ReleaseFast`: what the compositor spends on a window that is dragged over others, on
//! the menu, and on a program that draws all of its window. On the memory backend: no display is waited for.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const zcomp = @import("zcomp");
const client = @import("zcomp_client");
const bar = @import("zcomp_panel");
const world = @import("world.zig");
const World = world.World;
const Panel = bar.Panel;
const key = zcomp.keymap.key;

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

fn step(ctx: *anyopaque, app: *client.App) client.Error!bool {
    const panel: *Panel = @ptrCast(@alignCast(ctx));
    return panel.step(app);
}

/// The middle one of many measurements.
fn middle(all: []u64) f64 {
    std.mem.sort(u64, all, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(all[all.len / 2])) / 1000;
}

fn frame(w: *World) !u64 {
    w.now += 20 * world.ms;
    const t = now();
    w.comp.tick(w.now);
    const took = now() - t;
    w.comp.flipDone(w.now);
    try w.settle();
    return took;
}

fn run(name: []const u8, style: []const u8, theme: []const u8, wide: u32, high: u32, scale: u16) !void {
    var w: World = undefined;
    try w.init(.{ .w = wide, .h = high, .scale = scale, .theme = theme, .limits = .{ .mapped_bytes = 1 << 40 } });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(world.alloc, &@import("session.zig").launchers, bar.styles.named(style));
    defer panel.deinit();
    panel.setClock("09:41");
    const never = false;
    const g = try w.launchWith(&panel.ui, panel.options(), &never, .{ .ctx = &panel, .f = step });
    const s: i32 = scale;
    var wins: [4]*zcomp.compositor.Window = undefined;
    for (&wins, 0..) |*win, i| {
        const c = try w.peer();
        win.* = try c.window(1, 560 * @as(u32, scale), 360 * @as(u32, scale), zr.color.rgb(0x202830));
        try c.send(1, .{ .set_title = .{ .title = "A window with a title" } });
        win.*.x = (30 + 200 * @as(i32, @intCast(i))) * s;
        win.*.y = (60 + 90 * @as(i32, @intCast(i))) * s;
    }
    w.comp.outputResized();
    for (0..8) |_| _ = try frame(&w);
    var t: [300]u64 = undefined;

    // Round and round over the others and the bar.
    const top = wins[3];
    try w.point(top.x + 60 * s, top.y - 15 * s);
    try w.key(zcomp.input.btn_left, true);
    for (&t, 0..) |*x, i| {
        const a = @as(f32, @floatFromInt(i)) * 0.06;
        try w.point(@intFromFloat(@as(f32, @floatFromInt(wide)) * (0.45 + 0.3 * @cos(a))), @intFromFloat(@as(f32, @floatFromInt(high)) * (0.35 + 0.3 * @sin(a))));
        x.* = try frame(&w);
    }
    try w.key(zcomp.input.btn_left, false);
    const drag = middle(&t);

    // All of a window, as a terminal that scrolls.
    const c = w.peers.items[3];
    for (&t) |*x| {
        try c.show(1, top.current.?.id, .{ .x = 0, .y = 0, .width = @intCast(top.w), .height = @intCast(top.h) });
        x.* = try frame(&w);
    }
    const whole = middle(&t);

    // From the key to the menu on the display, the panel's own drawing included.
    for (0..60) |i| {
        const from = now();
        try w.tap(key.left_meta);
        while (!panel.ui.isOpen(panel.menu.widget()) or g.app.shown < g.app.top_since or g.app.top == null) try w.run();
        t[i] = now() - from;
        try w.tap(key.left_meta);
        try w.run();
    }
    std.debug.print("{s:<24} {d}x{d}: drag {d:.0} us a frame, a whole window {d:.0} us, the menu {d:.0} us\n", .{ name, wide, high, drag, whole, middle(t[0..60]) });
}

test "bench" {
    for ([_][3]u32{ .{ 1280, 800, 1 }, .{ 1920, 1080, 1 }, .{ 2560, 1600, 2 } }) |d| {
        try run("zinc, taskbar", "taskbar", "", d[0], d[1], @intCast(d[2]));
        try run("dark, taskbar", "taskbar", "dark", d[0], d[1], @intCast(d[2]));
        try run("dark, dock", "dock", "dark", d[0], d[1], @intCast(d[2]));
    }
}
