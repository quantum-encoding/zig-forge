//! Golden frames: a system that counts processor time, one that does not, and the questions.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const m = @import("zmonitor_ui");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");
const window = @import("window.zig");
const System = window.System;
const sym = zui.event.sym;

const width = 720;
const height = 480;
const What = enum { busy, uncounted, asks, force, others, overview };

fn scene(comptime scale: u16, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return sceneIn(null, scale, what);
}

/// `theme`: chosen when all of it is there already.
fn sceneIn(comptime theme: ?[]const u8, comptime scale: u16, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var sys: System = undefined;
            var list = window.programs;
            for (&list, 0..) |*p, i| p.resident = if (what == .uncounted) 0 else p.virtual / 3 + i * 1000;
            try sys.init(a, 1000, &list, if (what == .uncounted) null else .{ .busy = 0, .all = 1000 });
            defer sys.win.deinit();
            sys.win.ui.scale = scale;
            sys.win.ui.theme.scale = scale;
            sys.win.ui.resize(width, height);
            if (what != .uncounted) for (0..45) |i| {
                const some = 40 + 300 * (i % 9) / 8 + 3 * i;
                sys.cpu = .{ .busy = sys.cpu.?.busy + some, .all = sys.cpu.?.all + 1000 };
                list[3].ticks += some * 2 / 3;
                list[5].ticks += some / 4;
                sys.win.tick();
            };
            switch (what) {
                .busy, .uncounted => sys.key(sym.home),
                .overview => sys.key('1'),
                .asks => {
                    sys.key(sym.home);
                    sys.key(sym.delete);
                },
                .force => {
                    sys.key(sym.home);
                    sys.key(sym.delete);
                    sys.key(sym.tab);
                    sys.key(sym.@"return");
                    for (0..m.window.patience) |_| sys.win.tick();
                },
                .others => for (sys.win.list.rows, 0..) |p, i| {
                    if (p.pid == 40) sys.win.list.select(i);
                },
            }
            if (theme) |t| sys.win.ui.setTheme(try zui.Theme.of(a, zui.theme.named(t).?));
            sys.win.ui.paintAll(s);
        }
    }.render;
}

test "goldens: busy, not counted, and the questions" {
    const scenes = [_]harness.Scene{
        .{ .name = "busy@1x", .width = width, .height = height, .render = scene(1, .busy) },
        .{ .name = "busy@2x", .width = 2 * width, .height = 2 * height, .render = scene(2, .busy) },
        .{ .name = "uncounted@1x", .width = width, .height = height, .render = scene(1, .uncounted) },
        .{ .name = "overview@1x", .width = width, .height = height, .render = scene(1, .overview) },
        .{ .name = "asks@1x", .width = width, .height = height, .render = scene(1, .asks) },
        .{ .name = "force@1x", .width = width, .height = height, .render = scene(1, .force) },
        .{ .name = "overview-light@1x", .width = width, .height = height, .render = sceneIn("light", 1, .overview) },
        .{ .name = "busy-light@1x", .width = width, .height = height, .render = sceneIn("light", 1, .busy) },
        .{ .name = "others@1x", .width = width, .height = height, .render = scene(1, .others) },
    };
    try harness.check(std.testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
