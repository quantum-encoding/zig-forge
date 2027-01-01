//! The bar's styles and the themes: what is the same in all of them, and changing them while the session runs.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const zcomp = @import("zcomp");
const bar = @import("zcomp_panel");
const demo = @import("zcomp_demo");
const client = @import("zcomp_client");
const world = @import("world.zig");
const launchers = @import("session.zig").launchers;
const World = world.World;
const Panel = bar.Panel;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const key = zcomp.keymap.key;

/// A session with the panel and the two demos.
pub const Desk = struct {
    w: World = undefined,
    panel: Panel = undefined,
    notes: demo.Notes = undefined,
    counter: demo.Counter = undefined,
    bar: *world.Program = undefined,
    never: bool = false,

    /// `d` stays where it is.
    pub fn init(d: *Desk, style: *const bar.Style, setup: world.Setup) !void {
        d.* = .{};
        try d.w.init(setup);
        try d.panel.init(testing.allocator, &launchers, style);
        d.panel.setClock("09:41");
        d.bar = try d.w.launchWith(&d.panel.ui, d.panel.options(), &d.never, .{ .ctx = &d.panel, .f = step });
        try d.notes.init(testing.allocator);
        _ = try d.w.launch(&d.notes.ui, d.notes.options(), &d.notes.quit);
        try d.counter.init(testing.allocator);
        _ = try d.w.launch(&d.counter.ui, d.counter.options(), &d.counter.quit);
        try expect(d.w.comp.activate(d.window(2).number));
        try d.w.run();
    }
    pub fn deinit(d: *Desk) void {
        d.w.deinit();
        d.panel.deinit();
        d.notes.deinit();
        d.counter.deinit();
    }
    fn step(ctx: *anyopaque, app: *client.App) client.Error!bool {
        const panel: *Panel = @ptrCast(@alignCast(ctx));
        return panel.step(app);
    }
    pub fn window(d: *Desk, i: usize) *zcomp.compositor.Window {
        return d.w.programs.items[i].client.windows.get(1).?;
    }
    /// A click in the middle of something in the bar.
    fn click(d: *Desk, item: bar.model.Item) !void {
        const r = (d.panel.bar.places.of(item) orelse return error.NoPlace).at;
        const s: i32 = d.panel.ui.scale;
        const high: i32 = @intCast(d.w.mem.scanout.front().height);
        try d.w.click((r.x + @divTrunc(r.w, 2)) * s, high - (@as(i32, @intCast(d.panel.ui.height)) - r.y - @divTrunc(r.h, 2)) * s);
        try d.w.run();
    }
};

/// A panel without a compositor.
fn alone(panel: *Panel, style: *const bar.Style, wide: u32) !void {
    try panel.init(testing.allocator, &launchers, style);
    panel.setClock("09:41");
    panel.ui.background = 0;
    panel.ui.resize(wide, style.height);
}

fn tell(panel: *Panel, number: u32, program: []const u8, title: []const u8, focused: bool) void {
    const o = panel.options();
    o.on_program.?(o.ctx, number, program);
    o.on_window.?(o.ctx, number, .{ .focused = focused }, title);
}

test "styles: by their names, each once, and any other name is the default" {
    try testing.expectEqualStrings("dock", bar.styles.default.name);
    for (bar.styles.all, 0..) |s, i| {
        try expectEqual(s, bar.styles.named(s.name));
        for (bar.styles.all[0..i]) |o| try expect(!std.mem.eql(u8, o.name, s.name));
    }
    for ([_][]const u8{ "", "Dock", "dock ", "\xff" }) |n| try expectEqual(bar.styles.default, bar.styles.named(n));
}

var told: [zui.elements.size]u8 align(8) = undefined;

/// What a screen reader is told of the bar, sorted: role, name, and whether it is in use.
fn heard(panel: *Panel, out: *[64][80]u8) ![][80]u8 {
    @memset(&told, 0);
    zui.describe.window(&panel.ui, &told);
    const r = try zui.elements.Reader.init(&told);
    for (0..r.count) |i| {
        const e = try r.get(@intCast(i), panel.ui.width, panel.ui.height);
        out[i] = @splat(0);
        _ = try std.fmt.bufPrint(&out[i], "{t} {s} {}", .{ e.role, e.name, e.flags.chosen });
    }
    std.mem.sort([80]u8, out[0..r.count], {}, struct {
        fn less(_: void, a: [80]u8, b: [80]u8) bool {
            return std.mem.lessThan(u8, &a, &b);
        }
    }.less);
    return out[0..r.count];
}

test "styles: each tells a screen reader the same things, by the same names" {
    var first: [64][80]u8 = undefined;
    var n: usize = 0;
    for (bar.styles.all, 0..) |style, i| {
        var panel: Panel = undefined;
        try alone(&panel, style, 1280);
        defer panel.deinit();
        tell(&panel, 1, "terminal", "zsh", false);
        tell(&panel, 2, "files", "Documents", false);
        tell(&panel, 3, "terminal", "zstorm", true);
        var buf: [64][80]u8 = undefined;
        const got = try heard(&panel, if (i == 0) &first else &buf);
        if (i == 0) {
            n = got.len;
            // The menu, five programs, three windows and the time.
            try expectEqual(@as(usize, 10), n);
        } else try testing.expectEqualSlices([80]u8, first[0..n], got);
    }
}

test "styles: on an output of any width everything is inside of it and apart, and can be drawn" {
    for (bar.styles.all) |style| {
        var panel: Panel = undefined;
        try alone(&panel, style, 1280);
        defer panel.deinit();
        const o = panel.options();
        for (0..40) |n| {
            tell(&panel, @intCast(n + 1), ([_][]const u8{ "terminal", "files", "one", "two", "zdemo-notes" })[n % 5], "A title", n == 7);
            if (n % 3 == 0) o.on_window.?(o.ctx, @intCast(n + 1), .{ .minimised = true }, "Away");
        }
        var wide: u32 = 1;
        while (wide < 2000) : (wide += 13) {
            panel.ui.resize(wide, style.height);
            const places = &panel.bar.places;
            const all = panel.ui.bounds();
            try expect(places.ground.isEmpty() or all.containsRect(places.ground));
            try expect(places.clock.isEmpty() or places.ground.containsRect(places.clock));
            var end: i64 = 0;
            for (places.slice()) |x| {
                try expect(places.ground.containsRect(x.at));
                try expect(x.at.intersect(places.clock).isEmpty());
                // The windows of the dock are in their program's place.
                if (x.item == .window and style == bar.styles.default) continue;
                try expect(x.at.x >= end);
                end = x.at.right();
            }
            var s = try zr.Surface.init(testing.allocator, wide, style.height);
            defer s.deinit(testing.allocator);
            panel.ui.paintAll(s);
            // Nothing is drawn beside it.
            for (0..style.height) |y| for (0..wide) |x| {
                if (!places.ground.contains(@intCast(x), @intCast(y))) try expectEqual(@as(zr.Pixel, 0), s.get(@intCast(x), @intCast(y)));
            };
        }
        // Where there is room, all of the programs have a place.
        try expect(places: {
            var it = panel.model.programs();
            while (it.next()) |p| if (style == bar.styles.default and panel.bar.places.of(p) == null) break :places false;
            break :places panel.bar.places.of(.menu) != null;
        });
    }
}

test "dock: a dot for each window brings that one; the icon goes round them, and starts what is not open" {
    var panel: Panel = undefined;
    try alone(&panel, bar.styles.named("dock"), 1280);
    defer panel.deinit();
    tell(&panel, 1, "terminal", "first", false);
    tell(&panel, 2, "terminal", "second", true);
    const click = struct {
        fn f(p: *Panel, item: bar.model.Item, dx: i32, dy: i32) void {
            const r = p.bar.places.of(item).?.at;
            for ([_]bool{ true, false }) |down| p.ui.dispatch(.{ .button = .{ .x = @floatFromInt(r.x + dx), .y = @floatFromInt(r.y + dy), .pressed = down } });
        }
    }.f;
    for ([_]u32{ 2, 1 }) |n| {
        click(&panel, .{ .window = n }, 4, 6);
        try expectEqual(@as(?u32, n), panel.activate);
    }
    panel.activate = null;
    click(&panel, .{ .launcher = 0 }, 20, 20);
    try expectEqual(@as(?u32, 1), panel.activate);
    try expect(panel.choice == null);
    click(&panel, .{ .launcher = 1 }, 20, 20);
    try expectEqual(Panel.Choice{ .start = 1 }, panel.choice.?);
}

test "styles: another while the session runs; what is maximised has its room, and nothing old is left" {
    for ([_]u16{ 1, 2 }) |scale| {
        var d: Desk = undefined;
        try d.init(bar.styles.named("dock"), .{ .w = 1280 * @as(u32, scale), .h = 800 * @as(u32, scale), .scale = scale, .theme = "dark" });
        defer d.deinit();
        try d.w.key(key.left_meta, true);
        try d.w.tap(key.up);
        try d.w.key(key.left_meta, false);
        try d.w.run();
        for ([_][]const u8{ "taskbar", "dock", "dock", "taskbar" }) |name| {
            const style = bar.styles.named(name);
            d.panel.setStyle(style);
            try d.w.run();
            try expectEqual(style, d.panel.bar.style);
            try expectEqual(@as(u32, style.height), d.panel.ui.height);
            const win = d.window(2);
            try expect(win.tile == .full);
            try expectEqual(@as(i64, (800 - @as(i64, style.height)) * scale), d.w.comp.chrome.outer(win.content()).bottom());
            try d.w.expectWhole();
            try expect(!d.bar.app.expanded and d.w.comp.focused == win);
            // It does what the other did.
            try d.click(.menu);
            try expect(d.panel.ui.isOpen(d.panel.menu.widget()));
            try d.w.expectWhole();
            try d.w.tap(1);
            try d.w.run();
            try d.click(.{ .window = d.window(1).number });
            try expectEqual(d.window(1), d.w.comp.focused.?);
            try d.click(.{ .window = win.number });
        }
    }
}

test "styles: one that is chosen with the menu or a question open waits until that is closed" {
    var d: Desk = undefined;
    try d.init(bar.styles.named("dock"), .{ .w = 1280, .h = 800, .theme = "dark" });
    defer d.deinit();
    try d.click(.menu);
    d.panel.setStyle(bar.styles.named("taskbar"));
    try d.w.run();
    try expect(d.panel.ui.isOpen(d.panel.menu.widget()));
    try testing.expectEqualStrings("dock", d.panel.bar.style.name);
    try d.w.tap(103); // up, to Shut down
    try d.w.tap(28);
    try d.w.run();
    try expect(d.panel.ui.isOpen(d.panel.ask.widget()));
    try testing.expectEqualStrings("dock", d.panel.bar.style.name);
    try d.w.tap(1);
    try d.w.run();
    try testing.expectEqualStrings("taskbar", d.panel.bar.style.name);
    try d.w.expectWhole();
    // There and back before anything was done about it.
    d.panel.setStyle(bar.styles.named("dock"));
    d.panel.setStyle(bar.styles.named("taskbar"));
    try d.w.run();
    try testing.expectEqualStrings("taskbar", d.panel.bar.style.name);
    try d.w.expectWhole();
}

test "dock: a window under it can be clicked beside it, and is not covered there" {
    var d: Desk = undefined;
    try d.init(bar.styles.named("dock"), .{ .w = 1280, .h = 800, .theme = "dark" });
    defer d.deinit();
    const win = d.window(1);
    try d.w.point(win.x + 40, win.y - 17);
    try d.w.key(zcomp.input.btn_left, true);
    try d.w.point(140, 690);
    try d.w.key(zcomp.input.btn_left, false);
    try d.w.run();
    try d.w.expectWhole();
    try expect(d.w.comp.focused == win and win.content().contains(150, 750));
    const g = d.panel.bar.places.ground;
    try expect(g.x > 170);
    try d.w.click(150, 750);
    try expect(d.w.comp.hover == win);
    try d.w.click(g.x + 4, 740);
    try expectEqual(@as(?*zcomp.Client, d.bar.client), if (d.w.comp.hover) |h| h.client else null);
}

test "themes: another while the session runs is in every window, the frames, the bar and the background" {
    var d: Desk = undefined;
    try d.init(bar.styles.named("dock"), .{ .w = 1280, .h = 800, .theme = "dark" });
    defer d.deinit();
    d.notes.field.setText("typed before");
    try d.w.run();
    for ([_][]const u8{ "light", "dark", "light" }) |name| {
        const t = try zui.Theme.of(testing.allocator, zui.theme.named(name).?);
        d.w.comp.setTheme(t, name);
        try d.w.run();
        try d.w.expectWhole();
        const front = d.w.mem.scanout.front();
        for ([_]usize{ 1, 2 }) |i| {
            const c = d.window(i).content();
            try expectEqual(t.ground, front.get(@intCast(c.x + 3), @intCast(c.y + 3)));
            try expectEqual(t.frame.title, front.get(@intCast(c.x + 150), @intCast(c.y - 30)));
        }
        const g = d.panel.bar.places.ground;
        try expectEqual(t.bar.ground, front.get(@intCast(g.x + 5), 740));
        const light = front.get(640, 799);
        try expect(@abs(@as(i32, zr.color.green(light)) - zr.color.green(t.background.colors[0])) <= 2);
        try testing.expectEqualStrings("typed before", d.notes.field.text());
    }
    // A program that starts now has it from its first frame on.
    var late: demo.Counter = undefined;
    try late.init(testing.allocator);
    defer late.deinit();
    const g = try d.w.launch(&late.ui, late.options(), &late.quit);
    const c = g.client.windows.get(1).?.content();
    try d.w.run();
    try expectEqual(late.ui.theme.ground, (try zui.Theme.of(testing.allocator, zui.theme.named("light").?)).ground);
    try expectEqual(late.ui.theme.ground, g.app.shadow.?.get(3, 3));
    try expect(c.w > 0);
}

test "themes: one with other sizes keeps the windows, and fits what is maximised" {
    var d: Desk = undefined;
    try d.init(bar.styles.named("taskbar"), .{ .w = 1280, .h = 800, .theme = "dark" });
    defer d.deinit();
    try d.w.key(key.left_meta, true);
    try d.w.tap(key.up);
    try d.w.key(key.left_meta, false);
    try d.w.run();
    const notes = d.window(1).content();
    d.w.comp.setTheme(try zui.Theme.zinc(testing.allocator), "zinc");
    try d.w.run();
    try expectEqual(@as(i32, 28), d.w.comp.chrome.metrics.title);
    try expectEqual(notes, d.window(1).content());
    try expectEqual(zr.Rect.init(0, 0, 1280, 760), d.w.comp.chrome.outer(d.window(2).content()));
    try d.w.expectWhole();
    // No program knows that name: each stays as it was.
    try expectEqual((try zui.Theme.standard(testing.allocator)).ground, d.counter.ui.theme.ground);
}

test "themes: a client of an older version is not told, and lives" {
    var w: World = undefined;
    try w.init(.{ .theme = "dark" });
    defer w.deinit();
    const old = try w.connect();
    try old.send(0, .{ .hello = .{ .protocol_version = 6, .client_name = "old" } });
    const new = try w.peer();
    try testing.expectEqualStrings("dark", (try new.last(.theme)).name);
    w.comp.setTheme(try zui.Theme.of(testing.allocator, &zui.theme.all[1]), "light");
    try w.settle();
    try testing.expectEqualStrings("light", (try new.last(.theme)).name);
    try expect(old.count(.theme) == 0 and !old.closed);
}

test "styles: where a click is the panel's is what it is said to take, with nothing open, a menu, and a question" {
    for (bar.styles.all) |style| {
        var d: Desk = undefined;
        try d.init(style, .{ .w = 1280, .h = 800, .theme = "dark" });
        defer d.deinit();
        // Windows under all of it, so that a click is always somebody's.
        const wins = [_]usize{ 1, 2 };
        for (wins, [_][2]i32{ .{ 380, 640 }, .{ 10, 640 } }) |i, at| {
            d.window(i).x = at[0];
            d.window(i).y = at[1];
        }
        d.w.comp.outputResized();
        try d.w.run();
        for ([_]enum { nothing, menu, question }{ .nothing, .menu, .question }) |open| {
            switch (open) {
                .nothing => {},
                .menu => try d.w.tap(key.left_meta),
                .question => {
                    try d.w.tap(103); // up, to Shut down
                    try d.w.tap(28);
                },
            }
            try d.w.run();
            try expectEqual(open == .question, d.panel.ui.isOpen(d.panel.ask.widget()));
            const takes = d.w.comp.panelTakes().?;
            try expect(open == .nothing or takes.eql(d.w.comp.screen()));
            try expect(open != .nothing or takes.h < 92);
            var others: usize = 0;
            var y: i32 = 3;
            while (y < 800) : (y += 11) {
                var x: i32 = 5;
                while (x < 1280) : (x += 23) {
                    try d.w.point(x, y);
                    const whose = if (d.w.comp.hover) |h| h.client == d.bar.client else false;
                    try expectEqual(takes.contains(x, y), whose);
                    others += @intFromBool(d.w.comp.hover != null and !whose);
                }
            }
            try expectEqual(open == .nothing, others > 0);
        }
    }
    // Nobody's without one, and at the login screen.
    var w: World = undefined;
    try w.init(.{ .kiosk = true });
    defer w.deinit();
    try expectEqual(@as(?zr.Rect, null), w.comp.panelTakes());
}
