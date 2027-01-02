//! Maximising, halves, minimising and Alt+Tab, by keys and by the pointer, through the compositor.

const std = @import("std");
const zcomp = @import("zcomp");
const zr = @import("zraster");
const world = @import("world.zig");
const Window = zcomp.compositor.Window;
const Peer = world.Peer;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const key = zcomp.keymap.key;
const btn_left = zcomp.input.btn_left;

const n_windows = 3;

/// Three clients with a window each. The last is in use.
const Three = struct {
    w: world.World,
    c: [n_windows]*Peer,

    fn init(t: *Three) !void {
        try t.w.init(.{});
        for (&t.c, 0..) |*c, i| {
            c.* = try t.w.peer();
            const w = try c.*.window(1, 200, 100, zr.color.rgb(0x2040ff));
            w.x = 20 + 210 * @as(i32, @intCast(i));
            w.y = 60;
            // Nobody but the user gives the keyboard.
            try t.w.click(w.x + 5, w.y + 5);
        }
        t.w.comp.outputResized();
        try t.w.step();
        t.w.clearLogs();
    }

    fn win(t: *Three, i: usize) *Window {
        return t.c[i].win(1);
    }
    fn focused(t: *Three) ?usize {
        const f = t.w.comp.focused orelse return null;
        return for (0..n_windows) |i| {
            if (t.win(i) == f) break i;
        } else null;
    }
    fn with(t: *Three, held: u16, code: u16) !void {
        try t.w.key(held, true);
        try t.w.tap(code);
        try t.w.key(held, false);
    }
    /// The client draws the size it was asked for.
    fn answer(t: *Three, i: usize) !void {
        const s = t.win(i).sent orelse return error.NotAsked;
        try t.c[i].ackCommit(1, s.w, s.h);
        try t.w.step();
        try t.w.expectWhole();
    }
    fn place(t: *Three, i: usize) zr.Rect {
        return t.win(i).content();
    }
    fn outer(t: *Three, i: usize) zr.Rect {
        return t.w.comp.chrome.outer(t.place(i));
    }
    fn title(t: *Three, i: usize) struct { x: i32, y: i32 } {
        const r = t.place(i);
        return .{ .x = r.x + 30, .y = r.y - 10 };
    }
};

test "keys: Super with an arrow fills the screen or a half; Down gives the place back, and then minimises" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const was = t.place(2);
    const Row = struct { u16, zr.Rect };
    for ([_]Row{
        .{ key.up, zr.Rect.init(0, 0, 640, 480) },
        .{ key.left, zr.Rect.init(0, 0, 320, 480) },
        .{ key.right, zr.Rect.init(320, 0, 320, 480) },
    }) |r| {
        try t.with(key.left_meta, r[0]);
        // From one half to the other it keeps its size.
        if (r[0] == key.right) try expect(t.win(2).sent == null) else try t.answer(2);
        try expectEqual(r[1], t.outer(2));
        // Again changes nothing.
        try t.with(key.left_meta, r[0]);
        try expect(t.win(2).sent == null);
    }
    try t.with(key.left_meta, key.down);
    try t.answer(2);
    try expectEqual(was, t.place(2));
    try t.with(key.left_meta, key.down);
    try expect(t.win(2).hidden and !t.win(2).shown());
    try expectEqual(1, t.focused().?);
    try t.w.step();
    try t.w.expectWhole();
    // The arrows were the desktop's: no window saw one.
    for (t.c) |c| for (c.log.items) |e| if (e.op == .key) {
        const d = try @import("zwp").decodeEvent(e.bytes, 0, &c.scratch);
        try expect(d.body.key.keycode == key.left_meta);
    };
    // With another modifier they are the window's.
    t.w.clearLogs();
    try t.w.key(key.left_ctrl, true);
    try t.with(key.left_meta, key.up);
    try t.w.key(key.left_ctrl, false);
    try expectEqual(@as(u16, key.up), blk: {
        for (t.c[1].log.items) |e| if (e.op == .key) {
            const d = try @import("zwp").decodeEvent(e.bytes, 0, &t.c[1].scratch);
            if (d.body.key.keycode == key.up) break :blk @as(u16, @intCast(d.body.key.keycode));
        };
        break :blk 0;
    });
    try expect(t.win(1).tile == .none);
}

test "title: a double click fills the screen and gives the place back; two slow ones do not" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const was = t.place(0);
    for ([_]bool{ true, false }) |full| {
        const at = t.title(0);
        try t.w.click(at.x, at.y);
        try t.w.click(at.x, at.y);
        try t.answer(0);
        if (full) try expectEqual(zr.Rect.init(0, 0, 640, 480), t.outer(0)) else try expectEqual(was, t.place(0));
    }
    const at = t.title(0);
    try t.w.click(at.x, at.y);
    t.w.now += 500 * std.time.ns_per_ms;
    try t.w.click(at.x, at.y);
    try expect(t.win(0).tile == .none);
    // One on each of two titles is not a double click either.
    t.w.now += std.time.ns_per_s;
    try t.w.click(at.x, at.y);
    const other = t.title(1);
    try t.w.click(other.x, other.y);
    try expect(t.win(0).tile == .none and t.win(1).tile == .none);
}

test "buttons: they work when let go on them, and not beside them" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const ch = &t.w.comp.chrome;
    const was = t.place(1);
    for ([_]zr.Rect{ zr.Rect.init(0, 0, 640, 480), ch.outer(was) }) |to| {
        const b = ch.toolButton(t.place(1), .maximise);
        try t.w.point(b.x + 5, b.y + 5);
        try t.w.step();
        try t.w.expectWhole();
        try t.w.key(btn_left, true);
        try t.w.step();
        try t.w.expectWhole();
        // Away and let go: nothing.
        try t.w.point(300, 300);
        try t.w.key(btn_left, false);
        try expect(t.win(1).sent == null);
        try t.w.click(b.x + 5, b.y + 5);
        try t.answer(1);
        try expectEqual(to, t.outer(1));
    }
    const b = ch.toolButton(t.place(1), .minimise);
    try t.w.click(b.x + 5, b.y + 5);
    try expect(t.win(1).hidden);
    try expect(t.focused().? != 1);
    try t.w.step();
    try t.w.expectWhole();
    // Where it was is nothing to click on.
    try t.w.point(was.x + 5, was.y + 5);
    try expect(t.w.comp.hover == null);
    // A narrow window has its title and the close button.
    try expect(ch.toolButton(zr.Rect.init(0, 50, 100, 50), .maximise).w == 0);
}

test "dragging: to an edge and let go, it takes that part; dragged away, it has its own size" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const was = t.place(0);
    const Row = struct { x: i32, y: i32, outer: zr.Rect };
    for ([_]Row{
        .{ .x = 300, .y = 0, .outer = zr.Rect.init(0, 0, 640, 480) },
        .{ .x = 0, .y = 200, .outer = zr.Rect.init(0, 0, 320, 480) },
        .{ .x = 639, .y = 200, .outer = zr.Rect.init(320, 0, 320, 480) },
    }) |r| {
        const at = t.title(0);
        try t.w.point(at.x, at.y);
        try t.w.key(btn_left, true);
        try t.w.point(300, 200);
        if (t.win(0).sent != null) try t.answer(0);
        try expectEqual(was.w, t.place(0).w);
        try t.w.point(r.x, r.y);
        try t.w.step();
        try t.w.expectWhole();
        // Not before it is let go.
        try expect(t.win(0).tile == .none);
        try t.w.key(btn_left, false);
        try t.answer(0);
        try expectEqual(r.outer, t.outer(0));
        // The place it had, not one it had on the way.
        try expectEqual(was, t.win(0).back.?);
    }
    // A click on a maximised window's title at the very top is no drag.
    try t.with(key.left_meta, key.up);
    try t.answer(0);
    try t.w.click(200, 0);
    try t.w.click(100, 3);
    try expect(t.win(0).tile == .full);
    // The corner of the screen is the close button's.
    t.w.clearLogs();
    try t.w.click(639, 0);
    try expectEqual(@as(usize, 1), t.c[0].count(.close));
    try expect(t.win(0).tile == .full);
    // A half has a size of its own once its inner edge is pulled.
    try t.with(key.left_meta, key.left);
    try t.answer(0);
    const r = t.place(0);
    try t.w.point(@intCast(r.right() + 1), 200);
    try t.w.key(btn_left, true);
    try expect(t.win(0).tile == .left);
    try t.w.point(@intCast(r.right() + 41), 200);
    try expect(t.win(0).tile == .none);
    try t.answer(0);
    try t.w.key(btn_left, false);
    try expectEqual(r.w + 40, t.place(0).w);
}

test "dragging: a size that comes on the way does not take the window off the pointer" {
    // How far the client has got with the size it was asked for when the drag begins.
    for ([_]enum { asked, acknowledged }{ .asked, .acknowledged }) |how| {
        for ([_]u16{ key.up, key.down }) |code| {
            var t: Three = undefined;
            try t.init();
            defer t.w.deinit();
            if (code == key.down) {
                try t.with(key.left_meta, key.up);
                try t.answer(2);
            }
            // Maximised, or given its own size back, and not drawn so yet.
            try t.with(key.left_meta, code);
            const s = t.win(2).sent.?;
            if (how == .acknowledged) try t.c[2].ack(1);
            try t.w.step();
            const at = t.title(2);
            try t.w.point(at.x, at.y);
            try t.w.key(btn_left, true);
            try t.w.point(at.x + 40, at.y + 150);
            const there = t.place(2);
            const f = try t.c[2].createBuffer(90, s.w, s.h, .xrgb8888);
            @memset(f.pixels(), zr.color.rgb(0xff0000));
            if (how == .asked) try t.c[2].ack(1);
            try t.c[2].show(1, 90, .{ .x = 0, .y = 0, .width = @intCast(s.w), .height = @intCast(s.h) });
            try t.w.step();
            try expectEqual(@as(i32, @intCast(s.w)), t.place(2).w);
            try expectEqual([2]i32{ there.x, there.y }, [2]i32{ t.place(2).x, t.place(2).y });
            try t.w.key(btn_left, false);
            try t.w.step();
            try t.w.expectWhole();
        }
    }
}

test "minimised: its program asks for it, and it is on the screen before it has the keyboard" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const other = try t.c[2].window(2, 200, 100, zr.color.rgb(0x20ff40));
    other.x = 20;
    other.y = 300;
    t.w.comp.outputResized();
    try t.w.click(other.x + 5, other.y + 5);
    try t.w.click(t.win(2).x + 5, t.win(2).y + 5);
    try t.with(key.left_meta, key.down);
    try expect(t.win(2).hidden);
    // A key for the window that is left is the user's word for either.
    try t.w.click(other.x + 5, other.y + 5);
    try expectEqual(other, t.w.comp.focused.?);
    try t.w.tap(key.tab);
    const serial = (try t.c[2].last(.key)).serial;
    try t.c[2].send(1, .{ .request_raise = .{ .serial = serial } });
    try t.w.step();
    try expect(!t.win(2).hidden);
    try expectEqual(t.win(2), t.w.comp.focused.?);
    try t.w.expectWhole();
}

test "dragging: a size that waits for the one before it does not take the window off the pointer" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const was = t.place(2);
    // Maximised and given back at once: the second is asked for when the first is answered.
    try t.with(key.left_meta, key.up);
    try t.with(key.left_meta, key.down);
    try expect(t.win(2).sent != null and t.win(2).want != null);
    const at = t.title(2);
    try t.w.point(at.x, at.y);
    try t.w.key(btn_left, true);
    try t.w.point(at.x + 40, at.y + 150);
    const there = t.place(2);
    try t.answer(2);
    try t.answer(2);
    try expectEqual([4]i32{ there.x, there.y, was.w, was.h }, [4]i32{ t.place(2).x, t.place(2).y, t.place(2).w, t.place(2).h });
    try t.w.key(btn_left, false);
}

test "minimised: what draws under the place it had is seen" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    t.win(1).x = t.win(2).x;
    t.w.comp.outputResized();
    try t.with(key.left_meta, key.down);
    try expect(t.win(2).hidden);
    try t.w.step();
    try t.w.expectWhole();
    // Another picture, as large as the one that is off the screen.
    const f = try t.c[1].createBuffer(90, 200, 100, .xrgb8888);
    @memset(f.pixels(), zr.color.rgb(0xff0000));
    try t.c[1].show(1, 90, .{ .x = 0, .y = 0, .width = 200, .height = 100 });
    try t.w.step();
    try t.w.expectWhole();
    try expectEqual(zr.color.rgb(0xff0000), t.w.mem.scanout.front().get(@intCast(t.win(1).x + 50), @intCast(t.win(1).y + 50)));
    // A small window within that place closes, and only the desktop is left there.
    try t.c[1].send(1, .window_destroy);
    const small = try t.c[0].window(2, 60, 20, zr.color.rgb(0x20ff40));
    small.x = t.win(2).x + 20;
    small.y = t.win(2).y + 50;
    t.w.comp.outputResized();
    try t.w.step();
    try expect(t.win(2).content().containsRect(t.w.comp.chrome.outer(small.content())));
    // Frames of another place between, so that what one of them painted does not make up for the next.
    for (0..3) |_| {
        try t.c[0].show(1, 101, .{ .x = 0, .y = 0, .width = 10, .height = 10 });
        try t.w.step();
    }
    try t.c[0].send(2, .window_destroy);
    try t.w.step();
    try t.w.expectWhole();
}

test "Alt+Tab: the list lies where it says, and nowhere when it is gone" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const f = t.w.mem.scanout.front();
    var before = try zr.Surface.init(std.testing.allocator, f.width, f.height);
    defer before.deinit(std.testing.allocator);
    var during = try zr.Surface.init(std.testing.allocator, f.width, f.height);
    defer during.deinit(std.testing.allocator);
    t.w.comp.paintReference(before);
    try expect(t.w.comp.switcherBox() == null);
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    t.w.comp.paintReference(during);
    var left: i32 = std.math.maxInt(i32);
    var top: i32 = left;
    var right: i32 = 0;
    var bottom: i32 = 0;
    for (0..f.height) |y| for (0..f.width) |x| {
        const at: [2]i32 = .{ @intCast(x), @intCast(y) };
        if (before.get(@intCast(x), @intCast(y)) == during.get(@intCast(x), @intCast(y))) continue;
        left = @min(left, at[0]);
        top = @min(top, at[1]);
        right = @max(right, at[0] + 1);
        bottom = @max(bottom, at[1] + 1);
    };
    try expectEqual(zr.Rect.init(left, top, right - left, bottom - top), t.w.comp.switcherBox().?);
    try t.w.key(key.left_alt, false);
    try expect(t.w.comp.switcherBox() == null);
}

test "Alt+Tab: to the last one used, further with each Tab, back with Shift; Escape leaves it" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    // Used last: 2, 1, 0.
    try t.with(key.left_alt, key.tab);
    try expectEqual(1, t.focused().?);
    try t.with(key.left_alt, key.tab);
    try expectEqual(2, t.focused().?);
    // Nothing changes until Alt is up; what is typed meanwhile is nobody's.
    t.w.clearLogs();
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    try t.w.tap(key.tab);
    try t.w.tap(30);
    try expectEqual(2, t.focused().?);
    try t.w.step();
    try t.w.expectWhole();
    try expectEqual(@as(usize, 1), t.c[2].count(.key));
    try t.w.key(key.left_alt, false);
    try expectEqual(0, t.focused().?);
    // 0, 2, 1: back is the last.
    try t.w.key(key.left_alt, true);
    try t.w.key(key.left_shift, true);
    try t.w.tap(key.tab);
    try t.w.key(key.left_shift, false);
    try t.w.key(key.left_alt, false);
    try expectEqual(1, t.focused().?);
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    try t.w.tap(key.escape);
    try t.w.key(key.left_alt, false);
    try expectEqual(1, t.focused().?);
    try expect(t.w.comp.switching == null);
    try t.w.step();
    try t.w.expectWhole();
}

test "Alt+Tab: a minimised window comes back, and one that goes meanwhile is not chosen" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    for (0..n_windows) |_| try t.with(key.left_meta, key.down);
    for (0..n_windows) |i| try expect(t.win(i).hidden);
    try expect(t.w.comp.focused == null);
    try t.w.step();
    try t.w.expectWhole();
    // The one minimised last comes first.
    try t.with(key.left_alt, key.tab);
    try expectEqual(0, t.focused().?);
    try expect(t.win(0).shown());
    try t.w.step();
    try t.w.expectWhole();
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    const number = t.w.comp.switching.?.chosen().?;
    const j = for (0..n_windows) |k| {
        if (t.win(k).number == number) break k;
    } else unreachable;
    try t.c[j].send(1, .window_destroy);
    try t.w.step();
    try expectEqual(@as(usize, n_windows - 1), t.w.comp.switching.?.n);
    try t.w.expectWhole();
    try t.w.key(key.left_alt, false);
    try expect(t.w.comp.switching == null);
    try expect(t.w.comp.focused != null);
}

test "Alt+Tab: the program left does not see Alt let go alone" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.with(key.left_alt, key.tab);
    try expectEqual(1, t.focused().?);
    try expectEqual(@as(usize, 1), t.c[2].count(.key));
    try expectEqual(@as(usize, 1), t.c[2].count(.focus_out));
    try expectEqual(@as(usize, 0), t.c[1].count(.key));
    // It stays: then it is told.
    t.w.clearLogs();
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    try t.w.tap(key.escape);
    try t.w.key(key.left_alt, false);
    try expectEqual(@as(usize, 2), t.c[1].count(.key));
}

test "Alt+Tab: a click while the list is there ends it, and is for no window" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    t.w.clearLogs();
    const at = t.place(0);
    try t.w.click(at.x + 5, at.y + 5);
    try expect(t.w.comp.switching == null);
    try t.w.key(key.left_alt, false);
    try expectEqual(2, t.focused().?);
    try expectEqual(@as(usize, 0), t.c[0].count(.pointer_button));
    try t.w.click(at.x + 5, at.y + 5);
    try expectEqual(0, t.focused().?);
}

test "keys: with a button held the desktop's keys do nothing, and no window sees them" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const at = t.place(2);
    try t.w.point(at.x + 5, at.y + 5);
    try t.w.key(btn_left, true);
    t.w.clearLogs();
    try t.with(key.left_alt, key.tab);
    for ([_]u16{ key.up, key.left, key.right, key.down }) |k| try t.with(key.left_meta, k);
    try expect(t.w.comp.switching == null and t.win(2).tile == .none and !t.win(2).hidden);
    try expectEqual(2, t.focused().?);
    // Alt and Super themselves, down and up.
    try expectEqual(@as(usize, 10), t.c[2].count(.key));
    try t.w.key(btn_left, false);
}

test "limits: a window that cannot be as large as its part keeps its title's buttons on the screen" {
    const Row = struct { min: u32 = 0, max: u32 = 0, key: u16, left: ?i32 = null, right: ?i32 = null };
    for ([_]Row{
        .{ .min = 400, .key = key.right, .right = 640 },
        .{ .min = 400, .key = key.left, .left = 0 },
        .{ .min = 900, .key = key.up, .right = 640 },
        .{ .min = 900, .key = key.left, .right = 640 },
        .{ .max = 100, .key = key.right, .right = 640 },
        .{ .max = 100, .key = key.left, .left = 0 },
    }) |row| {
        var t: Three = undefined;
        try t.init();
        defer t.w.deinit();
        try t.c[2].send(1, .{ .set_min_size = .{ .width = row.min, .height = 0 } });
        try t.c[2].send(1, .{ .set_max_size = .{ .width = row.max, .height = 0 } });
        try t.c[2].send(1, .commit);
        try t.w.step();
        try t.with(key.left_meta, row.key);
        try t.answer(2);
        const o = t.outer(2);
        if (row.left) |x| try expectEqual(x, o.x);
        if (row.right) |x| try expectEqual(x, @as(i32, @intCast(o.right())));
    }
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.c[2].send(1, .{ .set_max_size = .{ .width = 100, .height = 0 } });
    try t.c[2].send(1, .commit);
    try t.w.step();
    try t.with(key.left_meta, key.up);
    try t.answer(2);
    // In the middle, but for an odd pixel.
    const o = t.outer(2);
    try expect(@abs(o.x - (640 - @as(i32, @intCast(o.right())))) <= 1);
}

test "keys: maximised again before the program has drawn its own size, it still has that to go back to" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const was = t.place(2);
    try t.with(key.left_meta, key.up);
    try t.answer(2);
    for ([_]bool{ false, true }) |acknowledged| {
        try t.with(key.left_meta, key.down);
        const s = t.win(2).sent.?;
        if (acknowledged) try t.c[2].ack(1);
        try t.w.step();
        try t.with(key.left_meta, key.up);
        try expectEqual(was, t.win(2).back.?);
        if (!acknowledged) try t.c[2].ack(1);
        const f = try t.c[2].createBuffer(if (acknowledged) 91 else 90, s.w, s.h, .xrgb8888);
        @memset(f.pixels(), zr.color.rgb(0xff0000));
        try t.c[2].show(1, if (acknowledged) 91 else 90, .{ .x = 0, .y = 0, .width = @intCast(s.w), .height = @intCast(s.h) });
        try t.w.step();
        try t.answer(2);
        try expectEqual(zr.Rect.init(0, 0, 640, 480), t.outer(2));
    }
    try t.with(key.left_meta, key.down);
    try t.answer(2);
    try expectEqual(was, t.place(2));
}

test "edges: a half is pulled at its inner one alone, and one that is only touched changes nothing" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.with(key.left_meta, key.right);
    try t.answer(2);
    t.w.clearLogs();
    // The screen's corner closes, as with a maximised one.
    try t.w.click(639, 0);
    try expectEqual(@as(usize, 1), t.c[2].count(.close));
    for ([_][2]i32{ .{ 639, 200 }, .{ 500, 479 }, .{ 639, 479 } }) |at| {
        try t.w.click(at[0], at[1]);
        t.w.now += std.time.ns_per_s;
        try expect(t.win(2).tile == .right and t.win(2).sent == null);
    }
    // Its own size is on the way when the inner edge is touched.
    try t.with(key.left_meta, key.down);
    const s = t.win(2).sent.?;
    try t.w.click(t.place(2).x - 1, 200);
    try expect(t.win(2).want == null);
    try t.c[2].ackCommit(1, s.w, s.h);
    try t.w.step();
    try expect(t.win(2).sent == null);
    try expectEqual(@as(i32, @intCast(s.w)), t.place(2).w);
}

test "dragging: a maximised window taken by its lower border has its title under the pointer" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.with(key.left_meta, key.up);
    try t.answer(2);
    try t.w.point(300, 479);
    try t.w.key(btn_left, true);
    try t.w.point(300, 240);
    try t.answer(2);
    try expect(t.outer(2).contains(300, 240) and !t.place(2).contains(300, 240));
    try t.w.key(btn_left, false);
}

test "minimised: chosen by its number, it is on the screen again" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.with(key.left_meta, key.down);
    try expect(t.win(2).hidden);
    try expect(t.w.comp.activate(t.win(2).number));
    try expect(t.win(2).shown());
    try expectEqual(2, t.focused().?);
    try t.w.step();
    try t.w.expectWhole();
}

test "minimised: brought back under the pointer, it has the pointer at once" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    for (0..2) |i| try t.c[i].send(1, .window_destroy);
    try t.w.step();
    const at = t.place(2);
    try t.w.point(at.x + 5, at.y + 5);
    try t.with(key.left_meta, key.down);
    try t.w.step();
    t.w.clearLogs();
    try t.with(key.left_alt, key.tab);
    try t.w.step();
    try expect(t.win(2).shown());
    try expectEqual(@as(usize, 1), t.c[2].count(.pointer_enter));
    try t.w.expectWhole();
}

test "the panel comes while the list is there: the list is drawn where it belongs now, and nowhere else" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.key(key.left_alt, true);
    try t.w.tap(key.tab);
    try t.w.step();
    const panel = try t.w.panelPeer();
    try panel.hello();
    try panel.send(0, .{ .window_create = .{ .new_id = 1 } });
    try panel.send(1, .{ .panel_dock = .{ .reserve = 100, .height = 100 } });
    // Frames between, so that what one of them painted does not make up for the next.
    for (0..3) |_| {
        try t.w.tap(key.tab);
        try t.w.step();
    }
    try panel.ackCommit(1, 640, 100);
    try t.w.step();
    try expect(t.w.comp.switching != null);
    try t.w.expectWhole();
    for (0..3) |_| {
        try t.w.tap(key.tab);
        try t.w.step();
    }
    try panel.send(1, .window_destroy);
    try t.w.step();
    try expect(t.w.comp.dock == null and t.w.comp.switching != null);
    try t.w.expectWhole();
}

test "the screen changes: what is maximised or in a half changes with it" {
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    try t.with(key.left_meta, key.right);
    try t.answer(2);
    const panel = try t.w.panelPeer();
    try panel.hello();
    try panel.send(0, .{ .window_create = .{ .new_id = 1 } });
    try panel.send(1, .{ .panel_dock = .{ .reserve = 32, .height = 32 } });
    try panel.ackCommit(1, 640, 32);
    try t.answer(2);
    try expectEqual(zr.Rect.init(320, 0, 320, 448), t.outer(2));
}

test "a new window that is larger than the display is made to fit, and its close button can be reached" {
    const Case = struct { w: u32, h: u32, min: u32, fits_w: u32, fits_h: u32 };
    // The display is 640 by 480; a window has a border of 1 and a title bar of 28.
    for ([_]Case{
        .{ .w = 900, .h = 700, .min = 0, .fits_w = 638, .fits_h = 450 },
        .{ .w = 900, .h = 100, .min = 0, .fits_w = 638, .fits_h = 100 },
        .{ .w = 100, .h = 700, .min = 0, .fits_w = 100, .fits_h = 450 },
        .{ .w = 639, .h = 100, .min = 0, .fits_w = 638, .fits_h = 100 },
        // It cannot be as small.
        .{ .w = 900, .h = 100, .min = 700, .fits_w = 700, .fits_h = 100 },
    }) |x| {
        var w: world.World = undefined;
        try w.init(.{});
        defer w.deinit();
        const a = try w.peer();
        try a.send(0, .{ .window_create = .{ .new_id = 1 } });
        if (x.min != 0) try a.send(1, .{ .set_min_size = .{ .width = x.min, .height = 50 } });
        _ = try a.createBuffer(101, x.w, x.h, .xrgb8888);
        try a.ack(1);
        try a.show(1, 101, .{ .x = 0, .y = 0, .width = @intCast(x.w), .height = @intCast(x.h) });
        try w.step();
        const told = try a.last(.configure);
        try testing.expect(told.width == x.fits_w and told.height == x.fits_h);
        try a.ackCommit(1, told.width, told.height);
        for (0..2) |_| try w.step();
        const all = w.comp.chrome.outer(a.win(1).content());
        try testing.expect(all.right() <= 640 and all.y >= 0 and (all.x >= 0 or x.min != 0) and all.bottom() <= 480);
        try w.expectWhole();
        w.clearLogs();
        const close = w.comp.chrome.closeButton(a.win(1).content());
        try w.click(close.x + 14, close.y + 14);
        try testing.expect(a.count(.close) == 1 or a.win(1).unresponsive);
    }
    // One that fits is left as it is.
    var w: world.World = undefined;
    try w.init(.{});
    defer w.deinit();
    const a = try w.peer();
    _ = try a.window(1, 638, 450, 0xff112233);
    const n = a.count(.configure);
    try w.step();
    try testing.expectEqual(n, a.count(.configure));
    try expectEqual(zr.Rect.init(0, 0, 640, 480), w.comp.chrome.outer(a.win(1).content()));
}

test "a new window that fits above the panel does not reach under it" {
    for ([_]u32{ 300, 400, 410, 418 }) |h| {
        var w: world.World = undefined;
        try w.init(.{});
        defer w.deinit();
        const panel = try w.panelPeer();
        try panel.hello();
        try panel.send(0, .{ .window_create = .{ .new_id = 1 } });
        try panel.send(1, .{ .panel_dock = .{ .reserve = 32, .height = 32 } });
        try panel.ackCommit(1, 640, 32);
        const a = try w.peer();
        _ = try a.window(1, 400, h, 0xff112233);
        const all = w.comp.chrome.outer(a.win(1).content());
        try expectEqual(@min(24, 448 - all.h), all.y);
        try expectEqual(@as(i32, 24), all.x);
    }
}

test "hostile: keys, drags and clicks at random; no picture is stale and no window is lost" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var t: Three = undefined;
    try t.init();
    defer t.w.deinit();
    const keys = [_]u16{ key.tab, key.up, key.down, key.left, key.right, key.escape, key.left_shift, 30 };
    const held = [_]u16{ key.left_alt, key.left_meta, btn_left, btn_left };
    for (0..600) |_| {
        switch (r.uintLessThan(u8, 6)) {
            0, 1 => try t.w.tap(keys[r.uintLessThan(usize, keys.len)]),
            2 => try t.w.key(held[r.uintLessThan(usize, held.len)], r.boolean()),
            // The edges often.
            3 => try t.w.point(if (r.boolean()) r.uintLessThan(u16, 640) else 639 * @as(i32, r.int(u1)), if (r.boolean()) r.uintLessThan(u16, 480) else 0),
            4 => {
                const i = r.uintLessThan(usize, n_windows);
                const at = t.title(i);
                try t.w.point(std.math.clamp(at.x + r.intRangeAtMost(i32, -40, 180), 0, 639), std.math.clamp(at.y, 0, 479));
            },
            else => for (0..n_windows) |i| if (t.win(i).sent) |s| {
                try t.c[i].ackCommit(1, s.w, s.h);
            },
        }
        try t.w.step();
        try t.w.expectWhole();
        for (0..n_windows) |i| if (t.w.comp.focused == t.win(i)) try expect(t.win(i).shown());
    }
    for (held) |k| try t.w.key(k, false);
    // Each can be had again.
    for (0..n_windows) |i| {
        try t.w.key(key.left_alt, true);
        for (0..n_windows) |_| {
            try t.w.tap(key.tab);
            if (t.w.comp.switching.?.chosen() == t.win(i).number) break;
        }
        try t.w.key(key.left_alt, false);
        try expectEqual(i, t.focused().?);
    }
}
