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

/// Choose a way out on a compositor, with a program or without; when it asks, first think better
/// of it, twice.
fn leave(end: Panel.End, open: bool) !Panel.Choice {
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
    const asks = open or end != .log_out;
    // Escape is Cancel, and so is Enter, for Cancel has the focus. Tab goes to the other.
    for ([_][]const u16{ &.{1}, &.{28}, &.{ 15, 28 } }) |answer| {
        // Up from the top wraps to the last. It is by keys, so the menu had the keyboard.
        try w.click(30, 782);
        try w.run();
        try expect(g.app.expanded and panel.ui.n_overlays == 1);
        for (0..@as(usize, 3) - @intFromEnum(end)) |_| try w.tap(103);
        try w.tap(28);
        try w.run();
        if (!asks) break;
        try expect(panel.choice == null and panel.ui.isOpen(panel.ask.widget()));
        for (answer) |key| try w.tap(key);
        try w.run();
        try expect(!g.app.expanded and panel.ui.height == 36);
        if (answer.len == 1) try expect(panel.choice == null);
    }
    return panel.choice orelse error.NothingChosen;
}

fn step(ctx: *anyopaque, app: *client.App) client.Error!bool {
    const panel: *Panel = @ptrCast(@alignCast(ctx));
    return panel.step(app);
}

test "bar: logging out asks when something is open; restarting and shutting down always do" {
    for ([_]Panel.End{ .log_out, .restart, .shut_down }) |end| for ([_]bool{ false, true }) |open| {
        try expectEqual(Panel.Choice{ .end = end }, try leave(end, open));
    };
}

test "bar: what a question says fits, however many windows there are" {
    var t: Alone = undefined;
    try t.init(1280);
    defer t.panel.deinit();
    for (1..1500) |n| t.tell(@intCast(n), "x");
    for ([_]Panel.End{ .log_out, .restart, .shut_down }) |end| {
        try expect(std.mem.indexOf(u8, t.panel.warning(end), "1499 windows are open") != null);
    }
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

test "bar: the key opens the menu, closes it, and leaves a question alone" {
    var w: World = undefined;
    try w.init(.{ .w = 1280, .h = 800 });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(testing.allocator, &.{"One"});
    defer panel.deinit();
    const done = false;
    const g = try w.launchWith(&panel.ui, panel.options(), &done, .{ .ctx = &panel, .f = step });
    const meta = @import("zcomp").keymap.key.left_meta;
    for ([_]bool{ true, false }) |open| {
        try w.tap(meta);
        try w.run();
        try expectEqual(open, g.app.expanded);
        try expectEqual(open, panel.ui.isOpen(panel.menu.widget()));
    }
    // From the key to a program without the pointer.
    try w.tap(meta);
    try w.run();
    try w.tap(28);
    try w.run();
    try expectEqual(Panel.Choice{ .start = 0 }, panel.choice.?);
    panel.choice = null;
    try w.tap(meta);
    try w.run();
    try w.tap(103); // up, to Shut down
    try w.tap(28);
    try w.run();
    try expect(panel.ui.isOpen(panel.ask.widget()));
    try w.tap(meta);
    try w.run();
    try expect(panel.ui.isOpen(panel.ask.widget()) and !panel.ui.isOpen(panel.menu.widget()) and panel.choice == null);
}

/// The bar in a session, taken one message's way at a time.
const Slow = struct {
    w: World,
    panel: Panel,
    done: bool,
    g: *@import("world.zig").Program,
    empty: zr.Pixel,

    const menu_key = @import("zcomp").keymap.key.left_meta;

    fn init(t: *Slow) !void {
        t.done = false;
        try t.w.init(.{ .w = 1280, .h = 800 });
        try t.panel.init(testing.allocator, &.{"One"});
        t.g = try t.w.launchWith(&t.panel.ui, t.panel.options(), &t.done, .{ .ctx = &t.panel, .f = step });
        t.empty = t.at();
    }
    fn deinit(t: *Slow) void {
        t.w.deinit();
        t.panel.deinit();
    }
    /// The display, in the middle of where the menu is.
    fn at(t: *Slow) zr.Pixel {
        return t.w.mem.scanout.front().get(120, 725);
    }
    fn seen(t: *Slow) bool {
        return t.at() != t.empty and !t.w.comp.flipPending();
    }
    fn go(t: *Slow, n: usize) !void {
        switch (n % 4) {
            0 => {
                try t.g.app.turn();
                _ = try step(&t.panel, &t.g.app);
            },
            1 => t.w.comp.clientReadable(t.g.client, t.w.now),
            2 => {
                t.w.now += 20 * std.time.ns_per_ms;
                t.w.comp.tick(t.w.now);
            },
            else => t.w.comp.flipDone(t.w.now),
        }
    }
    fn open(t: *Slow) bool {
        return t.panel.ui.isOpen(t.panel.menu.widget());
    }
    /// The pointer is where the program was told it is.
    fn expectPlace(t: *Slow, x: f32, y: f32) !void {
        try testing.expectApproxEqAbs(x, t.g.app.px, 1);
        try testing.expectApproxEqAbs(y, t.g.app.py, 1);
    }
};

test "bar: a press or a key from before the menu was on the display does not close it" {
    const Again = enum { click, click_beside, hold, key };
    for (std.enums.values(Again)) |again| {
        var late: usize = 0;
        for (0..24) |n| {
            var t: Slow = undefined;
            try t.init();
            defer t.deinit();
            try t.w.click(30, 782);
            for (0..n) |i| try t.go(i);
            const seen = t.seen();
            late += @intFromBool(!seen);
            switch (again) {
                .click => try t.w.click(30, 782),
                .click_beside => try t.w.click(600, 300),
                .hold => try t.w.key(@import("zcomp").input.btn_left, true),
                .key => try t.w.tap(Slow.menu_key),
            }
            try t.w.run();
            try t.w.point(40, 700);
            try t.w.run();
            try expectEqual(!seen, t.open());
            try expect(again == .hold or !t.panel.menu_button.pressed);
        }
        // The display was late, and then it was not.
        try expect(late > 4 and late < 24);
    }
}

test "bar: a click from before a question was on the display does not answer it" {
    const Asked = struct {
        /// The menu is open, and "Restart" chosen in it a moment ago; if `busy`, with its last frame not shown yet.
        fn init(t: *Slow, busy: bool) !void {
            try t.init();
            try t.w.tap(Slow.menu_key);
            try t.w.run();
            const b = t.panel.menu.node.bounds;
            const row = @divTrunc(b.h - 8, 4); // One, Log out, Restart, Shut down
            try t.w.point(b.x + 20, b.y + 4 + 2 * row + 10);
            if (busy) try t.go(0);
            try t.w.tap(@import("zcomp").input.btn_left);
        }
    };
    const at = blk: {
        var t: Slow = undefined;
        try Asked.init(&t, false);
        defer t.deinit();
        try t.w.run();
        try expect(t.panel.ui.isOpen(t.panel.ask.widget()));
        // Where a click says yes, by trying.
        const card = t.panel.ask.card;
        var x = card.x + 4;
        while (x < card.right()) : (x += 8) {
            try t.w.click(x, @intCast(card.bottom() - 30));
            try t.w.run();
            if (t.panel.choice != null) break :blk .{ x, @as(i32, @intCast(card.bottom() - 30)) };
            try expect(t.panel.ui.isOpen(t.panel.ask.widget()));
        }
        return error.NoYes;
    };
    for ([_]bool{ false, true }) |busy| {
        var answered: usize = 0;
        for (0..24) |n| {
            var t: Slow = undefined;
            try Asked.init(&t, busy);
            defer t.deinit();
            const before = t.w.mem.scanout.front().get(@intCast(at[0]), @intCast(at[1]));
            for (0..n) |i| try t.go(i);
            const seen = t.w.mem.scanout.front().get(@intCast(at[0]), @intCast(at[1])) != before and !t.w.comp.flipPending();
            try t.w.click(at[0], at[1]);
            try t.w.run();
            try expectEqual(seen, t.panel.choice != null);
            try expectEqual(!seen, t.panel.ui.isOpen(t.panel.ask.widget()));
            answered += @intFromBool(seen);
        }
        try expect(answered > 0 and answered < 20);
    }
}

test "bar: the pointer's place is right as soon as the bar is higher, and when it is low again" {
    for ([_]bool{ false, true }) |held| {
        var t: Slow = undefined;
        try t.init();
        defer t.deinit();
        try t.w.click(30, 782);
        try t.expectPlace(0, 0);
        if (held) try t.w.key(@import("zcomp").input.btn_left, true);
        try t.w.run();
        try expect(t.open());
        try t.expectPlace(30, 782);
        if (held) try t.w.key(@import("zcomp").input.btn_left, false);
        try t.w.tap(Slow.menu_key);
        try t.w.run();
        try expect(!t.open());
        try t.expectPlace(30, 18);
    }
}
