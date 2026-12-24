//! Golden frames of goldens/screen.vt: colours, attributes, box drawing and the cursor.

const std = @import("std");
const zr = @import("zraster");
const tu = @import("zterm_ui");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");

const cols = 80;
const rows = 24;

fn never(_: *anyopaque) bool {
    return false;
}

fn scene(comptime scale: u16, comptime active: bool, comptime asks: bool) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var win: tu.Window = undefined;
            var x: u8 = 0;
            try win.init(a, &x, never);
            defer win.deinit();
            win.ui.scale = scale;
            win.ui.theme.scale = scale;
            const z = tu.view.sizeFor(cols, rows);
            win.ui.resize(z.w, z.h);
            win.view.setActive(active);
            const v = &win.view;
            v.feed(goldens.screen);
            if (asks) win.ask.open(&win.ui);
            win.ui.paintAll(s);
        }
    }.render;
}

test "goldens: a shell's screen, its colours and lines, with and without the keyboard" {
    const z = tu.view.sizeFor(cols, rows);
    const scenes = [_]harness.Scene{
        .{ .name = "terminal@1x", .width = z.w, .height = z.h, .render = scene(1, true, false) },
        .{ .name = "terminal@2x", .width = 2 * z.w, .height = 2 * z.h, .render = scene(2, true, false) },
        .{ .name = "terminal-behind@1x", .width = z.w, .height = z.h, .render = scene(1, false, false) },
        .{ .name = "terminal-asks@1x", .width = z.w, .height = z.h, .render = scene(1, true, true) },
    };
    try harness.check(std.testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
