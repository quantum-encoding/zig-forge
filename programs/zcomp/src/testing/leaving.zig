//! Closing all windows before a session ends: who is asked, in which order, what the panel is told,
//! and that nothing is ended that the user did not choose to end.

const std = @import("std");
const zui = @import("zui");
const zwp = @import("zwp");
const p = zwp.protocol;
const zcomp = @import("zcomp");
const world = @import("world.zig");
const Desk = @import("rules.zig").Desk;
const demo = @import("zcomp_demo");
const client = @import("zcomp_client");
const bar = @import("zcomp_panel");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const s = std.time.ns_per_s;

fn begin(t: *Desk) !void {
    const serial = try t.clickBar();
    try t.panel.send(0, .{ .panel_close_all = .{ .serial = serial } });
}

fn told(t: *Desk) !p.PanelClosing {
    return t.panel.last(.panel_closing);
}

fn expectTold(t: *Desk, times: usize, window: u32, state: p.ClosingState) !void {
    try expectEqual(times, t.panel.count(.panel_closing));
    try expectEqual(p.PanelClosing{ .window = window, .state = state }, try told(t));
}

fn answer(c: *world.Peer, state: ?p.CloseAnswer) !void {
    const serial = (try c.last(.close)).serial;
    try c.send(1, .{ .ack_close = .{ .serial = serial } });
    if (state) |x| try c.send(1, .{ .close_state = .{ .serial = serial, .state = x } });
}

fn later(t: *Desk, ns: u64) !void {
    t.w.now += ns;
    try t.w.step();
}

test "leaving: one window after another is asked, the front one first, and at the end it is said" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try begin(&t);
    try expectEqual(1, t.b.count(.close));
    try expectEqual(0, t.a.count(.close));
    try answer(t.b, null);
    try later(&t, s);
    try expectEqual(0, t.a.count(.close));
    try t.b.send(1, .window_destroy);
    try t.w.step();
    try expectEqual(1, t.a.count(.close));
    try expectEqual(0, t.panel.count(.panel_closing));
    try answer(t.a, null);
    try t.a.send(1, .window_destroy);
    try t.w.step();
    try expectTold(&t, 1, 0, .closed);
    try expect(!t.a.closed and !t.b.closed and t.w.comp.leaving == null);
    // With nothing open it is over at once.
    try begin(&t);
    try expectTold(&t, 2, 0, .closed);
}

test "leaving: a window that asks comes forward, also one that was minimised; where it is kept the others are left alone" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const a = try t.number("A");
    const b = try t.number("B");
    try begin(&t);
    try answer(t.b, .asking);
    try expectTold(&t, 1, b, .asking);
    // The user does something else meanwhile. Asked again, the question comes back, and nobody is asked twice.
    try expect(t.w.comp.activate(a));
    try begin(&t);
    try expectEqual(t.b.win(1), t.w.comp.focused.?);
    try expectTold(&t, 2, b, .asking);
    try expectEqual(1, t.b.count(.close));
    try later(&t, 60 * s);
    try expectEqual(2, t.panel.count(.panel_closing));
    const serial = (try t.b.last(.close)).serial;
    try t.b.send(1, .{ .close_state = .{ .serial = serial, .state = .kept } });
    try expectTold(&t, 3, b, .kept);
    try later(&t, 60 * s);
    try expectEqual(0, t.a.count(.close));
    try expect(!t.b.closed);
    // The next time it closes, and the one that is off the screen asks.
    try t.b.send(1, .window_destroy);
    t.a.win(1).hidden = true;
    try begin(&t);
    try answer(t.a, .asking);
    try expect(!t.a.win(1).hidden);
    try expectEqual(t.a.win(1), t.w.comp.focused.?);
}

test "leaving: who does not answer is named, and ended only when the panel's user says so" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const b = try t.number("B");
    try begin(&t);
    // Not before it is silent, not another, and not without a click.
    try t.panel.send(0, .{ .panel_end_window = .{ .window = b, .serial = try t.clickBar() } });
    try later(&t, 4 * s);
    try expectEqual(0, t.panel.count(.panel_closing));
    try later(&t, 2 * s);
    try expectTold(&t, 1, b, .silent);
    try t.panel.send(0, .{ .panel_end_window = .{ .window = try t.number("A"), .serial = try t.clickBar() } });
    try t.panel.send(0, .{ .panel_end_window = .{ .window = b, .serial = 0 } });
    // Asked for again, nothing is ended for that, as it would be by its own button.
    try begin(&t);
    try expectTold(&t, 2, b, .silent);
    try later(&t, 600 * s);
    try expect(!t.a.closed and !t.b.closed);
    try t.panel.send(0, .{ .panel_end_window = .{ .window = b, .serial = try t.clickBar() } });
    try expect(t.b.closed and !t.a.closed);
    try expectEqual(.closed_by_user, try t.b.refusal());
    try t.w.step();
    try expectEqual(1, t.a.count(.close));
}

test "leaving: one that answers late goes on as any other; one that says nothing more is named, too" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const b = try t.number("B");
    try begin(&t);
    try later(&t, 6 * s);
    try expectTold(&t, 1, b, .silent);
    try answer(t.b, null);
    try later(&t, 14 * s);
    try expectEqual(1, t.panel.count(.panel_closing));
    try later(&t, 2 * s);
    try expectTold(&t, 2, b, .silent);
    const serial = (try t.b.last(.close)).serial;
    try t.b.send(1, .{ .close_state = .{ .serial = serial, .state = .asking } });
    try expectTold(&t, 3, b, .asking);
    // The user who was told that it is silent may still end it.
    try t.panel.send(0, .{ .panel_end_window = .{ .window = b, .serial = try t.clickBar() } });
    try expect(t.b.closed and !t.a.closed);
}

test "leaving: a question that nobody answers does not end the session hours later" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const b = try t.number("B");
    try begin(&t);
    try answer(t.b, .asking);
    try later(&t, 299 * s);
    try expectEqual(1, t.panel.count(.panel_closing));
    try later(&t, 2 * s);
    try expectTold(&t, 2, b, .kept);
    try t.b.send(1, .window_destroy);
    try later(&t, s);
    try expectEqual(0, t.a.count(.close));
}

test "leaving: given up by the panel, nobody else is asked and nothing more is told" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try begin(&t);
    try t.panel.send(0, .panel_keep);
    try t.b.send(1, .window_destroy);
    try later(&t, 60 * s);
    try expectEqual(0, t.a.count(.close));
    try expectEqual(0, t.panel.count(.panel_closing));
}

test "leaving: a pause in any part of it is a no, and nothing is asked or told after it" {
    for (0..5) |part| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        const b = try t.number("B");
        const serial = try t.clickBar();
        if (part > 0) try t.panel.send(0, .{ .panel_close_all = .{ .serial = serial } });
        if (part == 2) try answer(t.b, null);
        if (part == 3) try answer(t.b, .asking);
        if (part == 4) try later(&t, 6 * s);
        const before = t.panel.count(.panel_closing);
        t.w.comp.pause(t.w.now);
        try t.w.settle();
        if (part > 0) try expectTold(&t, before + 1, b, .kept);
        // Asked for while nobody is there: no.
        try t.panel.send(0, .{ .panel_close_all = .{ .serial = serial } });
        const n = before + 1 + @intFromBool(part > 0);
        try expectTold(&t, n, 0, .kept);
        // What closes meanwhile, or answers, counts for nothing.
        if (part == 1) try answer(t.b, .asking);
        try t.b.send(1, .window_destroy);
        try later(&t, 30 * s);
        const held: zcomp.input.KeySet = .{};
        t.w.comp.goOn(&held, t.w.now);
        try later(&t, 30 * s);
        try expectEqual(n, t.panel.count(.panel_closing));
        try expectEqual(0, t.a.count(.close));
        try expect(t.w.comp.leaving == null);
    }
}

test "leaving: only the panel may ask for it, and only right after its user did something" {
    for ([_]p.Request{ .{ .panel_close_all = .{ .serial = 1 } }, .panel_keep, .{ .panel_end_window = .{ .window = 1, .serial = 1 } } }) |r| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        try t.b.send(0, r);
        try expectEqual(.not_panel, try t.b.refusal());
        try expect(!t.a.closed);
    }
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const serial = try t.clickBar();
    t.w.now += 6 * s;
    try t.panel.send(0, .{ .panel_close_all = .{ .serial = serial } });
    try expectTold(&t, 1, 0, .kept);
    try expectEqual(0, t.a.count(.close) + t.b.count(.close));
}

test "leaving: what a window says of another close, or unasked, changes nothing" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    for ([_]u32{ 0, 1, 77 }) |serial| try t.a.send(1, .{ .close_state = .{ .serial = serial, .state = .kept } });
    try begin(&t);
    // Of the one in front of it, which is being asked, and before it has answered itself.
    try t.a.send(1, .{ .close_state = .{ .serial = (try t.b.last(.close)).serial, .state = .kept } });
    try t.b.send(1, .{ .close_state = .{ .serial = (try t.b.last(.close)).serial, .state = .kept } });
    try expectEqual(0, t.panel.count(.panel_closing));
    try expect(t.w.comp.leaving != null and !t.a.closed and !t.b.closed);
}

test "leaving: a program of an older version is waited for, as its question cannot be told" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const old = try t.w.connect();
    try old.send(0, .{ .hello = .{ .protocol_version = 7, .client_name = "old" } });
    const win = try old.window(1, 100, 100, 0xff00ff00);
    try t.w.click(win.x + 5, win.y + 5);
    try begin(&t);
    try old.send(1, .{ .ack_close = .{ .serial = (try old.last(.close)).serial } });
    try expectEqual(0, t.panel.count(.panel_closing));
    try later(&t, 2 * s);
    try expectTold(&t, 1, win.number, .asking);
}

// ---- the real panel and real programs -----------------------------------------------------------

const Session = struct {
    w: world.World,
    panel: bar.Panel,
    done: bool,
    notes: demo.Notes,
    counter: demo.Counter,

    fn init(t: *Session) !void {
        t.done = false;
        try t.w.init(.{ .w = 1280, .h = 800 });
        try t.panel.init(testing.allocator, &@import("session.zig").launchers, bar.styles.default);
        _ = try t.w.launchWith(&t.panel.ui, t.panel.options(), &t.done, .{ .ctx = &t.panel, .f = step });
        try t.counter.init(testing.allocator);
        _ = try t.w.launch(&t.counter.ui, t.counter.options(), &t.counter.quit);
        try t.notes.init(testing.allocator);
        const notes = try t.w.launch(&t.notes.ui, t.notes.options(), &t.notes.quit);
        // In front.
        try expect(t.w.comp.activate(notes.client.windows.get(1).?.number));
        for (0..8) |_| try t.w.run();
    }
    fn deinit(t: *Session) void {
        t.notes.ui.deinit();
        t.counter.ui.deinit();
        t.panel.deinit();
        t.w.deinit();
    }
    fn step(ctx: *anyopaque, app: *client.App) client.Error!bool {
        const panel: *bar.Panel = @ptrCast(@alignCast(ctx));
        return panel.step(app);
    }
    const key = zcomp.keymap.key;
    /// By keys: the menu, so many up from its end, Enter; then the question's other button.
    fn leave(t: *Session, up: usize, sure: bool) !void {
        try t.w.tap(key.left_meta);
        try t.w.run();
        for (0..up) |_| try t.w.tap(103);
        try t.w.tap(28);
        try t.w.run();
        if (!sure) return;
        try expect(t.panel.ui.isOpen(t.panel.ask.widget()));
        try t.w.tap(15);
        try t.w.tap(28);
        try t.w.run();
        for (0..8) |_| try t.w.run();
    }
};

test "leaving: the session ends when all is closed; a note half typed is asked about first, and Cancel keeps the session" {
    for ([_]bar.Panel.End{ .log_out, .restart, .shut_down }, [_]usize{ 3, 2, 1 }) |end, up| {
        var t: Session = undefined;
        try t.init();
        defer t.deinit();
        t.notes.field.setText("half");
        try t.leave(up, true);
        try expect(t.notes.ui.isOpen(t.notes.ask.widget()));
        try expect(t.panel.choice == null and !t.counter.quit);
        try expectEqual(.asking, t.w.comp.leaving.?.state);
        // Once more, as one does who thinks that nothing happened: Enter does no harm, nor does the same answer.
        for (0..2) |same| {
            try t.leave(up, false);
            try expectEqual(3, t.panel.ask.buttons.len);
            if (same == 1) try t.w.tap(15);
            try t.w.tap(28);
            for (0..8) |_| try t.w.run();
            try expect(t.panel.ui.n_overlays == 0 and t.panel.choice == null);
            try expect(t.notes.ui.isOpen(t.notes.ask.widget()) and !t.counter.quit);
        }
        // The question has the keyboard, and Enter is Cancel there.
        try t.w.tap(28);
        try t.w.run();
        try expect(!t.notes.quit and !t.counter.quit and t.panel.choice == null and t.panel.leaving == null);
        try t.leave(up, true);
        try t.w.tap(15);
        try t.w.tap(28);
        for (0..8) |_| try t.w.run();
        try expect(t.notes.quit and t.counter.quit);
        try expectEqual(bar.Panel.Choice{ .end = end }, t.panel.choice.?);
    }
}

test "leaving: who starts a program meanwhile does not want to leave" {
    var t: Session = undefined;
    try t.init();
    defer t.deinit();
    t.notes.field.setText("half");
    try t.leave(3, true);
    try t.w.tap(Session.key.left_meta);
    try t.w.run();
    try t.w.tap(28);
    try t.w.run();
    try expect(t.panel.choice.? == .start and t.panel.leaving == null and t.w.comp.leaving == null);
    t.panel.choice = null;
    t.notes.quit = true;
    for (0..8) |_| try t.w.run();
    try expect(!t.counter.quit and t.panel.choice == null);
}

test "leaving: whatever the windows say, the user can end the session" {
    for ([_]enum { says_kept, asks, new_ones }{ .says_kept, .asks, .new_ones }) |trick| {
        var t: Session = undefined;
        try t.init();
        defer t.deinit();
        const bad = try t.w.peer();
        const win = try bad.window(1, 200, 100, 0xff112233);
        try t.w.click(win.x + 5, win.y + 5);
        for (0..8) |_| try t.w.run();
        try t.leave(3, true);
        for (0..5) |i| {
            const serial = (try bad.last(.close)).serial;
            const id: u32 = if (trick == .new_ones) @intCast(1 + i) else 1;
            try bad.send(id, .{ .ack_close = .{ .serial = serial } });
            if (trick == .new_ones) {
                // In front, as the one before had the keyboard.
                _ = try bad.window(id + 1, 200, 100, 0xff112233);
                try bad.send(id, .window_destroy);
            } else try bad.send(1, .{ .close_state = .{ .serial = serial, .state = if (trick == .asks) .asking else .kept } });
            for (0..8) |_| try t.w.run();
            if (trick != .new_ones) break;
        }
        try expect(t.panel.choice == null and !t.counter.quit);
        try t.leave(3, false);
        // While the question is there, what it says takes neither that nor the keyboard.
        const keys = t.w.comp.focused.?;
        for ([_]p.CloseAnswer{ .asking, .kept, .asking }) |x| {
            const id: u32 = if (trick == .new_ones) 6 else 1;
            const serial = (try bad.last(.close)).serial;
            if (bad.win(id).close_serial != 0) try bad.send(id, .{ .ack_close = .{ .serial = serial } });
            try bad.send(id, .{ .close_state = .{ .serial = serial, .state = x } });
            for (0..3) |_| try t.w.run();
        }
        try expect(t.w.comp.focused.? == keys and keys.dock != null and t.panel.ui.isOpen(t.panel.ask.widget()));
        try t.w.tap(15);
        try t.w.tap(15);
        try t.w.tap(28);
        try t.w.run();
        try expectEqual(bar.Panel.Choice{ .end = .log_out }, t.panel.choice.?);
    }
}

test "leaving: many windows without a question are closed at once" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    for (0..30) |i| {
        const c = try t.w.peer();
        _ = try c.window(1, 50, 50, 0xff112233);
        _ = i;
    }
    try begin(&t);
    const from = t.w.now;
    // Each goes as soon as it is asked; no wait is between them.
    while (t.w.comp.leaving != null) {
        const c = for (t.w.peers.items) |c| {
            if (c != t.panel and c.client.?.windows.count() > 0 and c.win(1).close_serial != 0) break c;
        } else return error.NobodyAsked;
        try answer(c, null);
        try c.send(1, .window_destroy);
        if (t.w.comp.leaveDue()) |at| {
            try expectEqual(0, at);
            t.w.comp.tick(t.w.now);
            try t.w.settle();
        }
    }
    try expectEqual(from, t.w.now);
    try expectTold(&t, 1, 0, .closed);
}

test "leaving: a program that does not answer is named, with Cancel for Enter" {
    for ([_]bool{ false, true }) |ends| {
        var t: Session = undefined;
        try t.init();
        defer t.deinit();
        const dead = try t.w.peer();
        const win = try dead.window(1, 200, 100, 0xff112233);
        try dead.send(1, .{ .set_title = .{ .title = "Stuck" } });
        try t.w.click(win.x + 5, win.y + 5);
        for (0..8) |_| try t.w.run();
        try t.leave(3, true);
        try expect(!t.panel.ui.isOpen(t.panel.dead.widget()));
        t.w.now += 6 * s;
        for (0..8) |_| try t.w.run();
        try expect(t.panel.ui.isOpen(t.panel.dead.widget()));
        try expect(std.mem.startsWith(u8, t.panel.dead.message, "Stuck\n"));
        if (ends) try t.w.tap(15);
        try t.w.tap(28);
        for (0..8) |_| try t.w.run();
        try expectEqual(ends, dead.closed);
        try expectEqual(ends, t.counter.quit and t.notes.quit);
        try expectEqual(ends, t.panel.choice != null);
        try expectEqual(0, t.panel.ui.n_overlays);
    }
}

test "leaving: a program that answers while it is named leaves the question; Wait shows what it asks" {
    var t: Session = undefined;
    try t.init();
    defer t.deinit();
    const slow = try t.w.peer();
    const win = try slow.window(1, 200, 100, 0xff112233);
    try t.w.click(win.x + 5, win.y + 5);
    for (0..8) |_| try t.w.run();
    try t.leave(3, true);
    t.w.now += 6 * s;
    for (0..8) |_| try t.w.run();
    try expect(t.panel.ui.isOpen(t.panel.dead.widget()));
    const serial = (try slow.last(.close)).serial;
    try slow.send(1, .{ .ack_close = .{ .serial = serial } });
    try slow.send(1, .{ .close_state = .{ .serial = serial, .state = .asking } });
    for (0..8) |_| try t.w.run();
    try expect(t.panel.ui.isOpen(t.panel.dead.widget()) and t.w.comp.focused.?.dock != null);
    try t.w.tap(15);
    try t.w.tap(15);
    try t.w.tap(28);
    for (0..8) |_| try t.w.run();
    try expectEqual(0, t.panel.ui.n_overlays);
    try expectEqual(slow.win(1), t.w.comp.focused.?);
    try expect(t.panel.choice == null);
    try slow.send(1, .window_destroy);
    for (0..8) |_| try t.w.run();
    try expectEqual(0, t.panel.ui.n_overlays);
    try expectEqual(bar.Panel.Choice{ .end = .log_out }, t.panel.choice.?);
}

test "leaving: a program that goes while it is named takes the question with it, and the next can ask" {
    var t: Session = undefined;
    try t.init();
    defer t.deinit();
    t.notes.field.setText("half");
    const slow = try t.w.peer();
    const win = try slow.window(1, 200, 100, 0xff112233);
    try t.w.click(win.x + 5, win.y + 5);
    for (0..8) |_| try t.w.run();
    try t.leave(3, true);
    t.w.now += 6 * s;
    for (0..8) |_| try t.w.run();
    try expect(t.panel.ui.isOpen(t.panel.dead.widget()));
    try slow.send(1, .window_destroy);
    for (0..8) |_| try t.w.run();
    try expectEqual(0, t.panel.ui.n_overlays);
    try expect(t.w.comp.focused.?.dock == null);
    // Notes was behind it.
    try expect(t.notes.ui.isOpen(t.notes.ask.widget()) and !t.counter.quit);
}
