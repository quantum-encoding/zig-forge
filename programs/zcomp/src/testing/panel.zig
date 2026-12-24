//! The panel by itself: its window buttons, the clock's room, and when it asks.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const bar = @import("zcomp_panel");
const Panel = bar.Panel;
const World = @import("world.zig").World;
const client = @import("zcomp_client");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

const Alone = struct {
    panel: Panel,

    fn init(t: *Alone, wide: u32) !void {
        try t.panel.init(testing.allocator, &.{ "One", "Two" });
        t.panel.setClock("09:41");
        t.panel.ui.resize(wide, 36);
    }
    fn tell(t: *Alone, number: u32, title: ?[]const u8) void {
        const o = t.panel.options();
        o.on_window.?(o.ctx, number, .{}, title);
    }
    fn button(t: *Alone, x: i32, pressed: bool) void {
        const at: f32 = @floatFromInt(t.panel.tasks.node.bounds.x + x);
        t.panel.ui.dispatch(.{ .button = .{ .x = at, .y = 18, .pressed = pressed } });
    }
    fn click(t: *Alone, x: i32) ?u32 {
        t.button(x, true);
        t.button(x, false);
        defer t.panel.tasks.clicked = null;
        return t.panel.tasks.clicked;
    }
};

test "bar: a button for each window, in order, at most 180 wide, all of them while there is room" {
    var t: Alone = undefined;
    try t.init(1280);
    defer t.panel.deinit();
    try expectEqual(@as(?u32, null), t.click(5));
    for (1..4) |n| t.tell(@intCast(10 * n), "a title");
    try expectEqual(@as(?u32, 10), t.click(5));
    try expectEqual(@as(?u32, 10), t.click(179));
    try expectEqual(@as(?u32, null), t.click(181)); // between two
    try expectEqual(@as(?u32, 20), t.click(185));
    try expectEqual(@as(?u32, 30), t.click(2 * 184 + 5));
    try expectEqual(@as(?u32, null), t.click(3 * 184 + 5));
    // A new title is no new button; one that went closes the gap.
    t.tell(20, "another");
    try expectEqual(@as(?u32, 20), t.click(185));
    t.tell(10, null);
    try expectEqual(@as(?u32, 20), t.click(5));
    t.tell(77, null); // never heard of
    // Twenty share the room; hundreds do not break it.
    for (100..118) |n| t.tell(@intCast(n), "x");
    const room = t.panel.tasks.node.bounds.w;
    try expectEqual(@as(?u32, 117), t.click(room - 20));
    for (200..600) |n| t.tell(@intCast(n), "\u{4e2d}\u{6587}, a title longer than any button is wide, by far");
    try expectEqual(@as(?u32, 20), t.click(5));
    var s = try zr.Surface.init(testing.allocator, 1280, 36);
    defer s.deinit(testing.allocator);
    _ = t.panel.ui.paint(s);
}

test "bar: a title too long for its button ends in an ellipsis, after a whole character" {
    var t: Alone = undefined;
    try t.init(1280);
    defer t.panel.deinit();
    var buf: [259]u8 = undefined;
    const ui = &t.panel.ui;
    try testing.expectEqualStrings("short", bar.fit(ui, "short", 100, &buf));
    // Two and three bytes a character: a cut at any other byte is no UTF-8.
    inline for (.{ "\u{2014}", "\u{0429}", "\u{20ac}", "\u{4e2d}", "\u{00c6}" }) |ch| {
        const long = ch ++ ch ++ ch ++ ch ++ ch ++ ch ++ ch ++ ch ++ ch ++ ch;
        var room: f32 = 0;
        while (room < 200) : (room += 0.25) {
            const s = bar.fit(ui, long, room, &buf);
            try expect(std.unicode.utf8ValidateSlice(s));
            try expect(ui.textWidth(.ui, ui.theme.font_size, s) <= room);
            try expect(s.len == 0 or std.mem.eql(u8, s, long) or std.mem.endsWith(u8, s, "\u{2026}"));
        }
    }
}

test "bar: a press on one window's button never becomes a click on another's" {
    var t: Alone = undefined;
    try t.init(1280);
    defer t.panel.deinit();
    t.tell(1, "first");
    t.tell(2, "second");
    // The first goes away under the pointer.
    t.button(5, true);
    t.tell(1, null);
    t.button(5, false);
    try expectEqual(@as(?u32, null), t.panel.tasks.clicked);
    // Pressed on one, let go on the other.
    t.tell(3, "third");
    t.button(5, true);
    t.button(185, false);
    try expectEqual(@as(?u32, null), t.panel.tasks.clicked);
}

test "bar: the clock has the room it needs, and takes it from the windows" {
    var t: Alone = undefined;
    try t.init(1280);
    defer t.panel.deinit();
    const before = t.panel.tasks.node.bounds.right();
    t.panel.setClock("09:41 (UTC)");
    try expect(t.panel.tasks.node.bounds.right() < before);
    try expect(t.panel.clock.node.bounds.right() <= 1280);
    // Too narrow for anything: nothing breaks.
    t.panel.ui.resize(20, 36);
    try expect(t.panel.tasks.node.bounds.w == 0);
}

/// On a compositor, with a program or without.
fn leave(open: bool) !Panel.Choice {
    var w: World = undefined;
    try w.init(.{ .w = 1280, .h = 800 });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(testing.allocator, &.{"One"});
    defer panel.deinit();
    const done = false;
    const g = try w.launchWith(&panel.ui, panel.options(), &done, .{ .ctx = &panel, .f = step });
    if (open) {
        const c = try w.peer();
        _ = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
        for (0..8) |_| try w.run();
    }
    // Up from the top wraps to the last: Log out. It is by keys, so the menu had the keyboard.
    try w.click(30, 782);
    try w.run();
    try expect(g.app.expanded and panel.ui.n_overlays == 1);
    try w.tap(103);
    try w.tap(28);
    try w.run();
    if (open) {
        try expect(panel.choice == null and panel.ui.isOpen(panel.ask.widget()));
        // Escape is Cancel, and the bar is a bar again.
        try w.tap(1);
        try w.run();
        try expect(panel.choice == null and !g.app.expanded and panel.ui.height == 36);
        try w.click(30, 782);
        try w.run();
        try w.tap(103);
        try w.tap(28);
        try w.run();
        try w.tap(15); // Tab: from Cancel to Log out
        try w.tap(28);
        try w.run();
    }
    return panel.choice orelse error.NothingChosen;
}

fn step(ctx: *anyopaque, app: *client.App) client.Error!bool {
    const panel: *Panel = @ptrCast(@alignCast(ctx));
    return panel.step(app);
}

test "bar: logging out asks when something is open, and only then" {
    try expectEqual(Panel.Choice.log_out, try leave(false));
    try expectEqual(Panel.Choice.log_out, try leave(true));
}

test "bar: a click beside the menu closes it, and reaches no window" {
    var w: World = undefined;
    try w.init(.{ .w = 1280, .h = 800 });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(testing.allocator, &.{"One"});
    defer panel.deinit();
    const done = false;
    const g = try w.launchWith(&panel.ui, panel.options(), &done, .{ .ctx = &panel, .f = step });
    const c = try w.peer();
    const win = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
    try w.run();
    try w.click(30, 782);
    try w.run();
    c.clear();
    try w.click(win.x + 10, win.y + 10);
    try w.run();
    try expectEqual(@as(usize, 0), c.count(.pointer_button));
    try expect(!g.app.expanded and panel.choice == null);
    try expectEqual(win, w.comp.focused.?);
    // The menu's button closes it too, rather than open it again.
    try w.click(30, 782);
    try w.run();
    try expect(g.app.expanded);
    try w.click(30, 782);
    try w.run();
    try expect(!g.app.expanded and panel.ui.n_overlays == 0);
}
