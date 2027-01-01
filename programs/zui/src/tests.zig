//! The zui suite: a demo window driven by random input, where every damage-driven repaint
//! must equal a full repaint, at scales 1 and 2; crisp rules at scale 2; and golden frames of
//! the window, an open menu and a dialog at scales 1 and 2.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const harness = @import("zraster_testing");
const goldens = @import("goldens");
const build_options = @import("build_options");

const testing = std.testing;
const w = zui.widgets;
const sym = zui.event.sym;
const Event = zui.Event;
const Widget = zui.Widget;

const items = [_][]const u8{ "Documents", "Downloads", "Music", "Pictures", "Projects", "Public", "Templates", "Videos", "zig-forge", "zigix-os" };
const rows = [_][]const u8{ "boot.log", "kernel.zig", "console.zig", "virtio_gpu.zig", "evdev.zig", "memfd.zig", "unix.zig", "seat.zig", "zcomp.zig", "zui.zig", "zfont.zig", "zraster.zig" };

/// The demo window: a title, two fields, two buttons, a list and a scroll view, 320×240.
const Demo = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Account", .size = 16 },
    name: w.TextField = .{ .placeholder = "Name" },
    pass: w.TextField = .{ .placeholder = "Password", .password = true },
    spacer: w.Label = .{ .text = "" },
    cancel: w.Button = .{ .label = "Cancel" },
    save: w.Button = .{ .label = "Save", .primary = true },
    buttons: w.Box = .{ .dir = .horizontal },
    list: w.List = .{ .items = &items },
    labels: [rows.len]w.Label = undefined,
    column: w.Box = .{ .spacing = 4, .padding = 6 },
    scroller: w.ScrollView = undefined,
    lower: w.Box = .{ .dir = .horizontal },
    root: w.Box = .{ .padding = 12 },
    menu: w.Menu = .{ .items = &.{ .{ .label = "Open" }, .{ .label = "Rename" }, .{ .label = "Copy path", .enabled = false }, .{ .label = "Move to Trash" } } },
    dialog: w.Dialog = .{ .title = "Move to Trash?", .message = "kernel.zig goes to the trash folder. You can restore it from there.", .buttons = &.{ "Move", "Cancel" } },

    button_kids: [3]Widget = undefined,
    label_kids: [rows.len]Widget = undefined,
    lower_kids: [2]Widget = undefined,
    root_kids: [5]Widget = undefined,

    fn init(d: *Demo, scale: u16) !void {
        d.* = .{};
        d.button_kids = .{ d.spacer.widget(), d.cancel.widget(), d.save.widget() };
        d.buttons.kids = &d.button_kids;
        d.buttons.constraints = &.{.{ .flex = 1 }};
        for (&d.labels, &d.label_kids, rows) |*l, *k, r| {
            l.* = .{ .text = r, .font = .mono, .size = 12 };
            k.* = l.widget();
        }
        d.column.kids = &d.label_kids;
        d.scroller = .{ .child = d.column.widget() };
        d.lower_kids = .{ d.list.widget(), d.scroller.widget() };
        d.lower.kids = &d.lower_kids;
        d.lower.constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 } };
        d.root_kids = .{ d.title.widget(), d.name.widget(), d.pass.widget(), d.buttons.widget(), d.lower.widget() };
        d.root.kids = &d.root_kids;
        d.root.constraints = &.{ .{ .fixed = 22 }, .{ .fixed = 30 }, .{ .fixed = 30 }, .{ .fixed = 30 }, .{ .flex = 1 } };
        var theme = try zui.Theme.zinc(testing.allocator);
        theme.scale = scale;
        try d.ui.init(testing.allocator, theme, d.root.widget());
        d.ui.resize(320, 240);
        d.name.setText("Zigix");
        d.pass.setText("hunter2");
    }

    fn deinit(d: *Demo) void {
        d.ui.deinit();
    }

    fn surface(d: *Demo) !zr.Surface {
        return zr.Surface.init(testing.allocator, 320 * @as(u32, d.ui.scale), 240 * @as(u32, d.ui.scale));
    }
};

// ---- property: damage-driven repaint equals full repaint --------------------------------

fn randomEvent(r: std.Random, d: *Demo) ?Event {
    const x = r.float(f32) * 330 - 5;
    const y = r.float(f32) * 250 - 5;
    return switch (r.uintLessThan(u8, 16)) {
        0, 1 => Event.keyPress(sym.tab),
        2 => .{ .key = .{ .sym = sym.tab, .mods = .{ .shift = true } } },
        3 => Event.typed(([_][]const u8{ "a", "é", "漢", " ", "Z", "\x1b" })[r.uintLessThan(usize, 6)]),
        4 => Event.keyPress(([_]u32{ sym.left, sym.right, sym.up, sym.down, sym.home, sym.end, sym.page_down, sym.backspace, sym.delete })[r.uintLessThan(usize, 9)]),
        5 => Event.keyPress(sym.@"return"),
        6, 7 => .{ .motion = .{ .x = x, .y = y } },
        8 => .{ .button = .{ .x = x, .y = y, .pressed = true } },
        9 => .{ .button = .{ .x = x, .y = y, .pressed = false } },
        10 => .{ .scroll = .{ .x = x, .y = y, .dy = r.float(f32) * 6 - 3 } },
        11 => .leave,
        12 => Event.keyPress(sym.escape),
        13 => blk: {
            if (!d.ui.isOpen(d.menu.widget())) d.menu.open(&d.ui, @intFromFloat(x), @intFromFloat(y));
            break :blk null;
        },
        14 => blk: {
            if (r.uintLessThan(u8, 4) == 0 and !d.ui.isOpen(d.dialog.widget())) d.dialog.open(&d.ui);
            break :blk null;
        },
        else => blk: {
            d.title.setText(if (r.boolean()) "Account" else "Accounts and keys");
            break :blk null;
        },
    };
}

fn checkFrames(scale: u16, seeds: u64, steps: usize) !void {
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var d: Demo = undefined;
        try d.init(scale);
        defer d.deinit();
        var inc = try d.surface();
        defer inc.deinit(testing.allocator);
        var full = try d.surface();
        defer full.deinit(testing.allocator);
        _ = d.ui.paint(inc);
        for (0..steps) |step| {
            const e = randomEvent(r, &d);
            if (e) |ev| d.ui.dispatch(ev);
            const region = d.ui.paint(inc);
            d.ui.paintAll(full);
            if (!inc.eql(full)) {
                std.debug.print("scale {d}, seed {d}, step {d}: the damage-driven frame differs from a full repaint after {any}\n", .{ scale, seed, step, e });
                for (region.slice()) |rr| std.debug.print("  repainted {any}\n", .{rr});
                var y: u32 = 0;
                outer: while (y < inc.height) : (y += 1) {
                    var x: u32 = 0;
                    while (x < inc.width) : (x += 1) if (inc.get(x, y) != full.get(x, y)) {
                        std.debug.print("  first stale pixel ({d},{d})\n", .{ x, y });
                        break :outer;
                    };
                }
                return error.TestUnexpectedResult;
            }
        }
        // Nothing happened: nothing to repaint.
        try testing.expect(d.ui.paint(inc).isEmpty());
    }
}

test "property: damage-driven repaint equals full repaint under random input (scale 1)" {
    try checkFrames(1, 40, 60);
}

test "property: damage-driven repaint equals full repaint under random input (scale 2)" {
    try checkFrames(2, 12, 60);
}

test "a widget that comes into the tree after init draws its own changes" {
    var first: w.Label = .{ .text = "Password" };
    var late: w.Label = .{ .text = "" };
    var both = [_]Widget{ first.widget(), late.widget() };
    var root: w.Box = .{ .kids = both[0..1] };
    var ui: zui.Ui = undefined;
    try ui.init(testing.allocator, try zui.Theme.zinc(testing.allocator), root.widget());
    defer ui.deinit();
    root.kids = &both;
    ui.resize(200, 80);
    var s = try zr.Surface.init(testing.allocator, 200, 80);
    defer s.deinit(testing.allocator);
    _ = ui.paint(s);
    try testing.expect(ui.dirty.isEmpty());
    late.setText("Incorrect password.");
    try testing.expect(!ui.dirty.isEmpty());

    // The same in an overlay.
    var name: w.Label = .{ .text = "Name" };
    var hint: w.Label = .{ .text = "" };
    var in_it = [_]Widget{ name.widget(), hint.widget() };
    var box: w.Box = .{ .kids = in_it[0..1] };
    box.node.bounds = .init(10, 10, 150, 60);
    ui.pushOverlay(box.widget());
    box.kids = &in_it;
    ui.relayout();
    _ = ui.paint(s);
    hint.setText("Not a name.");
    try testing.expect(!ui.dirty.isEmpty());
}

// ---- crispness --------------------------------------------------------------------------

test "at scale 2 a 1-px border covers exactly two device columns" {
    var d: Demo = undefined;
    try d.init(2);
    defer d.deinit();
    var s = try d.surface();
    defer s.deinit(testing.allocator);
    d.ui.paintAll(s);
    const b = d.name.node.bounds;
    const x: u32 = @intCast(b.x * 2);
    const y: u32 = @intCast((b.y + @divTrunc(b.h, 2)) * 2);
    const t = d.ui.theme;
    const edge = zr.color.over(t.rule, zr.color.over(t.card, t.ground));
    try testing.expectEqual(edge, s.get(x, y));
    try testing.expectEqual(edge, s.get(x + 1, y));
    try testing.expectEqual(t.card, s.get(x + 2, y));
    try testing.expectEqual(t.ground, s.get(x - 1, y));
}

test "text baselines are whole logical pixels, so whole device pixels at any scale" {
    var d: Demo = undefined;
    try d.init(2);
    defer d.deinit();
    const b = d.name.node.bounds;
    const base = d.ui.baseline(.ui, 13, b);
    try testing.expect(base > b.y and base < b.bottom());
}

// ---- goldens ----------------------------------------------------------------------------

const State = enum { window, menu, dialog };

fn windowScene(comptime s: u16, comptime state: State) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(_: std.mem.Allocator, dst: zr.Surface) anyerror!void {
            var d: Demo = undefined;
            try d.init(s);
            defer d.deinit();
            d.ui.setFocus(d.name.widget());
            d.list.select(&d.ui, 2);
            d.ui.dispatch(.{ .scroll = .{ .x = 250, .y = 200, .dy = 1 } });
            d.ui.dispatch(.{ .motion = .{ .x = 220, .y = 120 } }); // over Cancel
            switch (state) {
                .window => {},
                .menu => {
                    d.menu.open(&d.ui, 150, 70);
                    d.ui.dispatch(Event.keyPress(sym.down));
                },
                .dialog => d.dialog.open(&d.ui),
            }
            d.ui.paintAll(dst);
        }
    }.render;
}

/// Every icon on its tile and in lines, on the bar's ground.
fn iconScene(comptime scale: u16, comptime theme: []const u8) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, dst: zr.Surface) anyerror!void {
            const t = try zui.Theme.of(a, zui.theme.named(theme).?);
            const cv = zr.Canvas.init(dst);
            cv.fillSrc(dst.bounds(), t.bar.ground);
            for (std.enums.values(zui.Icon), 0..) |icon, i| {
                const x = @as(f32, @floatFromInt(10 + 46 * i));
                zui.icons.tile(cv, icon, x * scale, 10 * scale, 36 * scale, &t);
                zui.icons.tile(cv, icon, (x + 6) * scale, 54 * scale, 24 * scale, &t);
                zui.icons.small(cv, icon, (x + 9) * scale, 86 * scale, 18 * scale, t.ink, &t);
            }
        }
    }.render;
}

const scenes = [_]harness.Scene{
    .{ .name = "icons-dark@1x", .width = 332, .height = 114, .render = iconScene(1, "dark") },
    .{ .name = "icons-light@1x", .width = 332, .height = 114, .render = iconScene(1, "light") },
    .{ .name = "icons-dark@2x", .width = 664, .height = 228, .render = iconScene(2, "dark") },
    .{ .name = "icons-light@2x", .width = 664, .height = 228, .render = iconScene(2, "light") },
    .{ .name = "window@1x", .width = 320, .height = 240, .render = windowScene(1, .window) },
    .{ .name = "window@2x", .width = 640, .height = 480, .render = windowScene(2, .window) },
    .{ .name = "menu@1x", .width = 320, .height = 240, .render = windowScene(1, .menu) },
    .{ .name = "menu@2x", .width = 640, .height = 480, .render = windowScene(2, .menu) },
    .{ .name = "dialog@1x", .width = 320, .height = 240, .render = windowScene(1, .dialog) },
    .{ .name = "dialog@2x", .width = 640, .height = 480, .render = windowScene(2, .dialog) },
};

test "golden: the demo window, an open menu and a dialog at scales 1 and 2" {
    try harness.check(testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}

test "a button that is held is let go when a menu opens over it" {
    var b = w.Button{ .label = "Hold" };
    var u: zui.Ui = undefined;
    try u.init(testing.allocator, try zui.Theme.zinc(testing.allocator), b.widget());
    defer u.deinit();
    u.resize(200, 200);
    var menu = w.Menu{ .items = &.{.{ .label = "One" }} };
    u.dispatch(.{ .button = .{ .x = 5, .y = 5, .pressed = true } });
    try testing.expect(b.pressed);
    menu.open(&u, 100, 100);
    try testing.expect(!b.pressed);
    menu.close(&u);
    // Pressed elsewhere, let go here: no click.
    u.dispatch(.{ .button = .{ .x = 5, .y = 5, .pressed = false } });
    try testing.expect(b.clicks == 0);
}
