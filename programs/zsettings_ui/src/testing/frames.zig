//! Golden frames of the pages and of a setting that was not saved.

const std = @import("std");
const zr = @import("zraster");
const zui = @import("zui");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");
const System = @import("window.zig").System;
const sym = zui.event.sym;

const width = 680;
const height = 440;
const What = enum { time, zone, keyboard, display, appearance, light, sound, network, disks, users, light_users, about, unsaved };

fn scene(comptime scale: u16, comptime what: What) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var d: System = .{};
            try d.init(a);
            defer d.win.deinit();
            d.win.ui.scale = scale;
            d.win.ui.theme.scale = scale;
            d.win.ui.resize(width, height);
            switch (what) {
                .time => {},
                .zone => for ([_]u32{ sym.down, sym.tab, sym.down }) |k| d.key(k),
                .keyboard => for (0..2) |_| d.key(sym.down),
                .display => for (0..3) |_| d.key(sym.down),
                .appearance, .light => {
                    for (0..4) |_| d.key(sym.down);
                    if (what == .light) {
                        for ([_]u32{ sym.tab, sym.right, sym.tab, sym.right }) |k| d.key(k);
                        // As zcomp has it do once the file says so.
                        d.win.ui.setTheme(try zui.Theme.of(a, zui.theme.named("light").?));
                    }
                },
                .sound => for (0..5) |_| d.key(sym.down),
                .network => for (0..6) |_| d.key(sym.down),
                .disks => for (0..7) |_| d.key(sym.down),
                .users, .light_users => {
                    for (0..8) |_| d.key(sym.down);
                    if (what == .light_users) {
                        d.win.ui.setTheme(try zui.Theme.of(a, zui.theme.named("light").?));
                        for ([_]u32{ sym.tab, sym.down, sym.tab, sym.tab, sym.@"return" }) |k| d.key(k);
                    }
                },
                .about => d.key(sym.end),
                .unsaved => {
                    d.fault = error.DiskFull;
                    d.key(sym.tab);
                    d.key(sym.right);
                },
            }
            d.win.ui.paintAll(s);
        }
    }.render;
}

test "goldens: each page, and a setting that was not saved" {
    const w = width;
    const h = height;
    const scenes = [_]harness.Scene{
        .{ .name = "time@1x", .width = w, .height = h, .render = scene(1, .time) },
        .{ .name = "zone@1x", .width = w, .height = h, .render = scene(1, .zone) },
        .{ .name = "keyboard@1x", .width = w, .height = h, .render = scene(1, .keyboard) },
        .{ .name = "display@1x", .width = w, .height = h, .render = scene(1, .display) },
        .{ .name = "appearance@1x", .width = w, .height = h, .render = scene(1, .appearance) },
        .{ .name = "appearance-light@1x", .width = w, .height = h, .render = scene(1, .light) },
        .{ .name = "sound@1x", .width = w, .height = h, .render = scene(1, .sound) },
        .{ .name = "network@1x", .width = w, .height = h, .render = scene(1, .network) },
        .{ .name = "disks@1x", .width = w, .height = h, .render = scene(1, .disks) },
        .{ .name = "disks@2x", .width = 2 * w, .height = 2 * h, .render = scene(2, .disks) },
        .{ .name = "users@1x", .width = w, .height = h, .render = scene(1, .users) },
        .{ .name = "users-remove-light@1x", .width = w, .height = h, .render = scene(1, .light_users) },
        .{ .name = "about@1x", .width = w, .height = h, .render = scene(1, .about) },
        .{ .name = "unsaved@1x", .width = w, .height = h, .render = scene(1, .unsaved) },
    };
    try harness.check(std.testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}
