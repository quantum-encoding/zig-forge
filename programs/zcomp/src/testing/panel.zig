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
const taskbar = bar.styles.named("taskbar");
const styles = bar.styles.all;

/// The middle of the menu's button, on an output `high` pixels high.
fn menuButton(panel: *const Panel, high: u32) [2]i32 {
    const r = panel.bar.places.of(.menu).?.at;
    return .{ r.x + @divTrunc(r.w, 2), @as(i32, @intCast(high - panel.ui.height)) + r.y + @divTrunc(r.h, 2) };
}

fn clickMenu(w: *World, panel: *const Panel, high: u32) !void {
    const at = menuButton(panel, high);
    try w.click(at[0], at[1]);
}

const Alone = struct {
    panel: Panel,

    fn init(t: *Alone, wide: u32) !void {
        try t.panel.init(testing.allocator, &.{ .{ .name = "One" }, .{ .name = "Two" } }, taskbar);
        t.panel.setClock("09:41");
        t.panel.ui.resize(wide, taskbar.height);
    }
    fn tell(t: *Alone, number: u32, title: ?[]const u8) void {
        const o = t.panel.options();
        o.on_window.?(o.ctx, number, .{}, title);
    }
    /// Where the windows' buttons are: from the menu to the clock.
    fn windows(t: *Alone) zr.Rect {
        const places = &t.panel.bar.places;
        var from: i64 = 0;
        for (places.slice()) |x| if (x.item != .window) {
            from = x.at.right() + 9;
        };
        return zr.Rect.fromEdges(from, 0, places.clock.x - 12, taskbar.height);
    }
    fn button(t: *Alone, x: i32, pressed: bool) void {
        const at: f32 = @floatFromInt(t.windows().x + x);
        t.panel.ui.dispatch(.{ .button = .{ .x = at, .y = 18, .pressed = pressed } });
    }
    fn click(t: *Alone, x: i32) ?u32 {
        t.button(x, true);
        t.button(x, false);
        defer t.panel.activate = null;
        return t.panel.activate;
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
    const room = t.windows().w;
    try expectEqual(@as(?u32, 117), t.click(room - 20));
    for (200..600) |n| t.tell(@intCast(n), "\u{4e2d}\u{6587}, a title longer than any button is wide, by far");
    try expectEqual(@as(?u32, 20), t.click(5));
    var s = try zr.Surface.init(testing.allocator, 1280, taskbar.height);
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
    try expectEqual(@as(?u32, null), t.panel.activate);
    // Pressed on one, let go on the other.
    t.tell(3, "third");
    t.button(5, true);
    t.button(185, false);
    try expectEqual(@as(?u32, null), t.panel.activate);
}

test "bar: the clock has the room it needs, and takes it from the windows" {
    var t: Alone = undefined;
    try t.init(1280);
    defer t.panel.deinit();
    const before = t.windows().right();
    t.panel.setClock("09:41 (UTC)");
    try expect(t.windows().right() < before);
    try expect(t.panel.bar.places.clock.right() <= 1280);
    // Too narrow for anything: nothing breaks.
    t.panel.ui.resize(20, taskbar.height);
    try expect(t.panel.bar.places.n == 0 and t.panel.bar.places.clock.isEmpty());
}

/// Choose a way out on a compositor, with a program or without; when it asks, first think better
/// of it, twice.
fn leave(style: *const bar.Style, end: Panel.End, open: bool) !Panel.Choice {
    var w: World = undefined;
    try w.init(.{ .w = 1280, .h = 800 });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(testing.allocator, &.{.{ .name = "One" }}, style);
    defer panel.deinit();
    const done = false;
    const g = try w.launchWith(&panel.ui, panel.options(), &done, .{ .ctx = &panel, .f = step });
    const c = if (open) try w.peer() else null;
    if (c) |x| {
        _ = try x.window(1, 100, 100, zr.color.rgb(0xff0000));
        for (0..8) |_| try w.run();
    }
    const asks = open or end != .log_out;
    // Escape is Cancel, and so is Enter, for Cancel has the focus. Tab goes to the other.
    for ([_][]const u16{ &.{1}, &.{28}, &.{ 15, 28 } }) |answer| {
        // Up from the top wraps to the last. It is by keys, so the menu had the keyboard.
        try clickMenu(&w, &panel, 800);
        try w.run();
        try expect(g.app.expanded and panel.ui.n_overlays == 1);
        for (0..@as(usize, 3) - @intFromEnum(end)) |_| try w.tap(103);
        try w.tap(28);
        try w.run();
        if (!asks) break;
        try expect(panel.choice == null and panel.ui.isOpen(panel.ask.widget()));
        for (answer) |key| try w.tap(key);
        try w.run();
        try expect(!g.app.expanded and panel.ui.height == style.height);
        if (answer.len == 1) try expect(panel.choice == null);
        const x = c orelse continue;
        try expectEqual(answer.len - 1, x.count(.close));
        if (answer.len == 1) continue;
        // Not before its window is closed.
        try expect(panel.choice == null);
        try x.send(1, .{ .ack_close = .{ .serial = (try x.last(.close)).serial } });
        try x.send(1, .window_destroy);
        try w.run();
    }
    return panel.choice orelse error.NothingChosen;
}

fn step(ctx: *anyopaque, app: *client.App) client.Error!bool {
    const panel: *Panel = @ptrCast(@alignCast(ctx));
    return panel.step(app);
}

test "bar: logging out asks when something is open; restarting and shutting down always do" {
    for (styles) |style| for ([_]Panel.End{ .log_out, .restart, .shut_down }) |end| for ([_]bool{ false, true }) |open| {
        try expectEqual(Panel.Choice{ .end = end }, try leave(style, end, open));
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
    for (styles) |style| try besideMenu(style);
}

fn besideMenu(style: *const bar.Style) !void {
    var w: World = undefined;
    try w.init(.{ .w = 1280, .h = 800 });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(testing.allocator, &.{.{ .name = "One" }}, style);
    defer panel.deinit();
    const done = false;
    const g = try w.launchWith(&panel.ui, panel.options(), &done, .{ .ctx = &panel, .f = step });
    const c = try w.peer();
    const win = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
    try w.run();
    try clickMenu(&w, &panel, 800);
    try w.run();
    c.clear();
    try w.click(win.x + 10, win.y + 10);
    try w.run();
    try expectEqual(@as(usize, 0), c.count(.pointer_button));
    try expect(!g.app.expanded and panel.choice == null);
    try expectEqual(win, w.comp.focused.?);
    // The menu's button closes it too, rather than open it again.
    try clickMenu(&w, &panel, 800);
    try w.run();
    try expect(g.app.expanded);
    try clickMenu(&w, &panel, 800);
    try w.run();
    try expect(!g.app.expanded and panel.ui.n_overlays == 0);
}

test "bar: the key opens the menu, closes it, and leaves a question alone" {
    for (styles) |style| try byKey(style);
}

fn byKey(style: *const bar.Style) !void {
    var w: World = undefined;
    try w.init(.{ .w = 1280, .h = 800 });
    defer w.deinit();
    var panel: Panel = undefined;
    try panel.init(testing.allocator, &.{.{ .name = "One" }}, style);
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

test "bar: asked from elsewhere, it asks its user whether to shut down, and once" {
    for (styles) |style| for ([_]bool{ false, true }) |with_menu| {
        var w: World = undefined;
        try w.init(.{ .w = 1280, .h = 800 });
        defer w.deinit();
        var panel: Panel = undefined;
        try panel.init(testing.allocator, &.{.{ .name = "One" }}, style);
        defer panel.deinit();
        const done = false;
        const g = try w.launchWith(&panel.ui, panel.options(), &done, .{ .ctx = &panel, .f = step });
        if (with_menu) try w.tap(@import("zcomp").keymap.key.left_meta);
        try w.run();
        try expectEqual(with_menu, panel.ui.isOpen(panel.menu.widget()));
        for (0..2) |_| {
            panel.askFor(.shut_down);
            _ = try panel.step(&g.app);
            try w.run();
            try expect(panel.ui.isOpen(panel.ask.widget()) and panel.ui.n_overlays == 1 and panel.choice == null);
        }
        // Enter is Cancel: nothing happens by a press and a key.
        try w.tap(28);
        try w.run();
        try expect(!panel.ui.isOpen(panel.ask.widget()) and panel.choice == null);
        panel.askFor(.shut_down);
        _ = try panel.step(&g.app);
        try w.run();
        try w.tap(105); // left, to Shut down
        try w.tap(28);
        try w.run();
        try expectEqual(Panel.Choice{ .end = .shut_down }, panel.choice.?);
    };
}

/// The bar in a session, taken one message's way at a time.
const Slow = struct {
    w: World,
    panel: Panel,
    done: bool,
    g: *@import("world.zig").Program,
    empty: zr.Pixel,
    /// Where the menu will be.
    spot: [2]u32,

    const menu_key = @import("zcomp").keymap.key.left_meta;

    fn init(t: *Slow, style: *const bar.Style) !void {
        t.done = false;
        try t.w.init(.{ .w = 1280, .h = 800 });
        try t.panel.init(testing.allocator, &.{.{ .name = "One" }}, style);
        t.g = try t.w.launchWith(&t.panel.ui, t.panel.options(), &t.done, .{ .ctx = &t.panel, .f = step });
        const places = &t.panel.bar.places;
        t.spot = .{ @intCast(places.of(.menu).?.at.x + 100), @intCast(800 - @as(i32, style.height) + places.ground.y - 6 - 33) };
        t.empty = t.at();
    }
    fn deinit(t: *Slow) void {
        t.w.deinit();
        t.panel.deinit();
    }
    /// The display, in the middle of where the menu is.
    fn at(t: *Slow) zr.Pixel {
        return t.w.mem.scanout.front().get(t.spot[0], t.spot[1]);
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
    for (styles) |style| for (std.enums.values(Again)) |again| {
        var late: usize = 0;
        for (0..24) |n| {
            var t: Slow = undefined;
            try t.init(style);
            defer t.deinit();
            try clickMenu(&t.w, &t.panel, 800);
            // Where it was pressed stays the button's place, whatever the window does.
            const button = menuButton(&t.panel, 800);
            var seen = false;
            for (0..n) |i| {
                try t.go(i);
                seen = seen or t.seen();
            }
            late += @intFromBool(!seen);
            switch (again) {
                .click => try t.w.click(button[0], button[1]),
                .click_beside => try t.w.click(600, 300),
                .hold => try t.w.key(@import("zcomp").input.btn_left, true),
                .key => try t.w.tap(Slow.menu_key),
            }
            try t.w.run();
            try t.w.point(@intCast(t.spot[0]), @intCast(t.spot[1]));
            try t.w.run();
            try expectEqual(!seen, t.open());
            try expect(again == .hold or t.panel.bar.hand.pressed == null);
        }
        // The display was late, and then it was not.
        try expect(late > 4 and late < 24);
    };
}

test "bar: a click from before a question was on the display does not answer it" {
    for (styles) |style| try beforeQuestion(style);
}

fn beforeQuestion(style: *const bar.Style) !void {
    const Asked = struct {
        /// The menu is open, and "Restart" chosen in it a moment ago; if `busy`, with its last frame not shown yet.
        fn init(t: *Slow, in: *const bar.Style, busy: bool) !void {
            try t.init(in);
            try t.w.tap(Slow.menu_key);
            try t.w.run();
            const b = t.panel.menu.node.bounds;
            const row = @divTrunc(b.h - 8, 4); // One, Log out, Restart, Shut down
            const top = 800 - @as(i32, @intCast(t.panel.ui.height));
            try t.w.point(b.x + 20, top + b.y + 4 + 2 * row + 10);
            if (busy) try t.go(0);
            try t.w.tap(@import("zcomp").input.btn_left);
        }
    };
    const at = blk: {
        var t: Slow = undefined;
        try Asked.init(&t, style, false);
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
            try Asked.init(&t, style, busy);
            defer t.deinit();
            const before = t.w.mem.scanout.front().get(@intCast(at[0]), @intCast(at[1]));
            var seen = false;
            for (0..n) |i| {
                try t.go(i);
                seen = seen or (t.w.mem.scanout.front().get(@intCast(at[0]), @intCast(at[1])) != before and !t.w.comp.flipPending());
            }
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
    for (styles) |style| for ([_]bool{ false, true }) |held| {
        var t: Slow = undefined;
        try t.init(style);
        defer t.deinit();
        const x, const y = menuButton(&t.panel, 800);
        const fx: f32 = @floatFromInt(x);
        const up: f32 = @floatFromInt(800 - y);
        try t.w.click(x, y);
        try t.expectPlace(0, 0);
        if (held) try t.w.key(@import("zcomp").input.btn_left, true);
        try t.w.run();
        try expect(t.open());
        const high: f32 = @floatFromInt(t.panel.ui.height);
        try expect(high > 100 and high < 400);
        try t.expectPlace(fx, high - up);
        if (held) try t.w.key(@import("zcomp").input.btn_left, false);
        try t.w.tap(Slow.menu_key);
        try t.w.run();
        try expect(!t.open());
        try t.expectPlace(fx, @as(f32, @floatFromInt(style.height)) - up);
    };
}

test "bar: opening the menu takes memory for the menu, once, and shows it with the first frame" {
    for (styles) |style| try menuMemory(style);
}

fn menuMemory(style: *const bar.Style) !void {
    var t: Slow = undefined;
    t.done = false;
    try t.w.init(.{ .w = 1920, .h = 1080 });
    try t.panel.init(testing.allocator, &@import("session.zig").launchers, style);
    t.g = try t.w.launchWith(&t.panel.ui, t.panel.options(), &t.done, .{ .ctx = &t.panel, .f = step });
    defer t.deinit();
    const window = t.g.client.windows.get(1).?;
    const files = &t.w.plat.files;
    const from_foot: i32 = @as(i32, style.height) - t.panel.bar.places.ground.y;
    for (0..3) |round| {
        const before = files.items.len;
        try clickMenu(&t.w, &t.panel, 1080);
        var n: usize = 0;
        while (window.h == style.height) : (n += 1) {
            try expect(n < 40);
            try t.go(n);
        }
        const menu = t.panel.menu.node.bounds;
        try expect(t.open());
        // Its frame, in the first picture the higher window has.
        try expect(window.current.?.surface.get(@intCast(menu.x + 60), @intCast(menu.y)) != 0);
        // Two pictures of the output's width, from the bar's foot to the shadow over the menu.
        var bytes: u64 = 0;
        for (files.items[before..]) |f| bytes += f.size;
        const most = 2 * 1920 * 4 * @as(u64, @intCast(from_foot + 6 + menu.h + 21));
        try expect(bytes == if (round == 0) most else 0);
        try t.w.run();
        try t.w.expectWhole();
        // A question has the whole output, and leaves none of it behind.
        if (round == 1) {
            const row = @divTrunc(menu.h - 8, 10);
            try t.w.click(menu.x + 20, 1080 - from_foot - 6 - menu.h + 4 + 8 * row + 10);
            try t.w.run();
            try expect(t.panel.ui.isOpen(t.panel.ask.widget()) and window.h == 1080);
            try t.w.tap(1); // Escape
        } else try t.w.click(1000, 100);
        try t.w.run();
        try expect(window.h == style.height and !t.g.app.expanded and t.panel.ui.n_overlays == 0);
        try t.w.expectWhole();
    }
    try expect(t.g.app.spare.shadow.?.height < 400);
}

test "bar: the key three times at once leaves the menu open, and whole" {
    for (styles) |style| try threeTimes(style);
}

fn threeTimes(style: *const bar.Style) !void {
    var t: Slow = undefined;
    try t.init(style);
    defer t.deinit();
    try t.w.tap(Slow.menu_key);
    try t.w.run();
    try expect(t.open());
    // Closed and wanted again before zcomp read of either: its first answer is for the low bar.
    try t.w.tap(Slow.menu_key);
    try t.go(0);
    try t.w.tap(Slow.menu_key);
    try t.go(0);
    try t.w.run();
    try expect(t.open());
    const menu = t.panel.menu.node.bounds;
    try expectEqual(t.panel.bar.places.ground.y - 6, menu.bottom());
    try t.w.expectWhole();
}

test "bar: a menu that fills a small output, and a question after it" {
    for (styles) |style| try fullMenu(style);
}

fn fullMenu(style: *const bar.Style) !void {
    var t: Slow = undefined;
    t.done = false;
    try t.w.init(.{ .w = 640, .h = 180 });
    try t.panel.init(testing.allocator, &.{ .{ .name = "One" }, .{ .name = "Two" }, .{ .name = "Three" } }, style);
    t.g = try t.w.launchWith(&t.panel.ui, t.panel.options(), &t.done, .{ .ctx = &t.panel, .f = step });
    defer t.deinit();
    try t.w.tap(Slow.menu_key);
    try t.w.run();
    try expect(t.open() and t.panel.ui.height == 180);
    // The question asks for the size the window has.
    const b = t.panel.menu.node.bounds;
    const row = @divTrunc(b.h - 8, 6);
    try t.w.click(b.x + 20, b.y + 4 + 4 * row + 10);
    try t.w.run();
    try expect(t.panel.ui.isOpen(t.panel.ask.widget()));
}

test "a program's menu and dialog: a press from before each was on the display is not for it" {
    const Program = struct {
        ui: zui.Ui = undefined,
        button: zui.widgets.Button = .{ .label = "Open" },
        menu: zui.widgets.Menu = .{ .items = &.{ .{ .label = "Delete" }, .{ .label = "Rename" } } },
        ask: zui.widgets.Dialog = .{ .title = "Delete?", .message = "It goes.", .buttons = &.{ "Cancel", "Delete" } },
        chosen: usize = 0,
        answers: usize = 0,

        fn open(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.menu.open(&s.ui, 100, 100);
        }
        fn choose(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.chosen += 1;
            s.ask.open(&s.ui);
        }
        fn answer(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.answers += 1;
        }
    };
    // Whether zcomp has shown anything between the two presses.
    for ([_]bool{ false, true }) |shown| {
        var w: World = undefined;
        try w.init(.{ .w = 1280, .h = 800 });
        defer w.deinit();
        var s: Program = .{};
        s.button.on_click = .{ .ctx = &s, .f = Program.open };
        s.menu.on_activate = .{ .ctx = &s, .f = Program.choose };
        s.ask.on_result = .{ .ctx = &s, .f = Program.answer };
        try s.ui.init(testing.allocator, try zui.Theme.zinc(testing.allocator), s.button.widget());
        defer s.ui.deinit();
        const quit = false;
        const g = try w.launch(&s.ui, .{ .title = "Program", .name = "program", .width = 400, .height = 300 }, &quit);
        const win = g.client.windows.get(1).?;
        const at = win.content();

        try w.click(at.x + 120, at.y + 115);
        if (shown) try w.run();
        try w.click(at.x + 120, at.y + 115); // "Delete" in the menu
        if (!shown) {
            try w.run();
            try expect(s.ui.isOpen(s.menu.widget()) and s.chosen == 0);
            try w.click(at.x + 120, at.y + 115);
        }
        // Down over the dialog's right button.
        if (shown) try w.run();
        const right = 200 + 150 - 40;
        for (0..12) |i| try w.click(at.x + right, at.y + 150 + @as(i32, @intCast(i)) * 6);
        if (!shown) {
            try w.run();
            try expect(s.ui.isOpen(s.ask.widget()) and s.answers == 0);
            for (0..12) |i| try w.click(at.x + right, at.y + 150 + @as(i32, @intCast(i)) * 6);
        }
        try w.run();
        try expectEqual(@as(usize, 1), s.chosen);
        try expectEqual(@as(usize, 1), s.answers);
    }
}
