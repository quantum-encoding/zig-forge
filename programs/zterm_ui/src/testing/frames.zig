//! Golden frames of goldens/screen.vt: colours, attributes, box drawing and the cursor.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const tu = @import("zterm_ui");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");

const cols = 80;
const rows = 24;

fn never(_: *anyopaque) bool {
    return false;
}

/// Select from one cell's left edge to another's.
fn drag(win: *tu.Window, c0: f32, r0: f32, c1: f32, r1: f32) void {
    const x0 = 6 + c0 * 8 + 1;
    const y0 = 6 + r0 * 18 + 5;
    win.ui.dispatch(.{ .button = .{ .x = x0, .y = y0, .pressed = true } });
    win.ui.dispatch(.{ .motion = .{ .x = 6 + c1 * 8 + 1, .y = 6 + r1 * 18 + 5 } });
    win.ui.dispatch(.{ .button = .{ .x = 6 + c1 * 8 + 1, .y = 6 + r1 * 18 + 5, .pressed = false } });
}

const What = enum { shell, asks, selected, pastes, colors };

fn scene(comptime scale: u16, comptime active: bool, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return sceneIn(null, scale, active, what);
}

/// `theme`: chosen when all of it is there already.
fn sceneIn(comptime theme: ?[]const u8, comptime scale: u16, comptime active: bool, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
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
            if (what != .colors) v.feed(goldens.screen);
            switch (what) {
                .shell => {},
                // Each of the sixteen as a ground, with plain text, black, white and bright white on it; and as text, and inverse.
                .colors => for (0..16) |i| {
                    var b: [200]u8 = undefined;
                    const ground: u8 = @intCast(if (i < 8) 40 + i else 92 + i);
                    const ink: u8 = @intCast(if (i < 8) 30 + i else 82 + i);
                    v.feed(try std.fmt.bufPrint(&b, "\x1b[{d}m plain \x1b[30m black \x1b[37m white \x1b[97m bright \x1b[0m  \x1b[{d}mas text\x1b[0m  \x1b[7;{d}m inverse \x1b[0m  {d}\r\n", .{ ground, ink, ink, i }));
                },
                .asks => win.ask.open(&win.ui),
                .selected => {
                    // From "notes" on the second line to the middle of the drawn boxes.
                    drag(&win, 25, 1, 13, 8);
                },
                .pastes => win.pasted("one\ntwo\n"),
            }
            if (theme) |t| win.ui.setTheme(try zui.Theme.of(a, zui.theme.named(t).?));
            win.ui.paintAll(s);
        }
    }.render;
}

test "goldens: a shell's screen, its colours and lines, with and without the keyboard" {
    const z = tu.view.sizeFor(cols, rows);
    const scenes = [_]harness.Scene{
        .{ .name = "terminal@1x", .width = z.w, .height = z.h, .render = scene(1, true, .shell) },
        .{ .name = "terminal@2x", .width = 2 * z.w, .height = 2 * z.h, .render = scene(2, true, .shell) },
        .{ .name = "terminal-behind@1x", .width = z.w, .height = z.h, .render = scene(1, false, .shell) },
        .{ .name = "terminal-asks@1x", .width = z.w, .height = z.h, .render = scene(1, true, .asks) },
        .{ .name = "terminal-selected@1x", .width = z.w, .height = z.h, .render = scene(1, true, .selected) },
        .{ .name = "terminal-light@1x", .width = z.w, .height = z.h, .render = sceneIn("light", 1, true, .selected) },
        .{ .name = "terminal-colors@1x", .width = z.w, .height = z.h, .render = scene(1, true, .colors) },
        .{ .name = "terminal-colors-light@1x", .width = z.w, .height = z.h, .render = sceneIn("light", 1, true, .colors) },
        .{ .name = "terminal-pastes@1x", .width = z.w, .height = z.h, .render = scene(1, true, .pastes) },
    };
    try harness.check(std.testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
