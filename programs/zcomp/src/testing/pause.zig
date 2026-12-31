//! The display and the inputs given to another program for a while, and back.

const std = @import("std");
const zr = @import("zraster");
const zcomp = @import("zcomp");
const zwp = @import("zwp");
const world = @import("world.zig");
const World = world.World;
const testing = std.testing;
const expect = testing.expect;
const key = zcomp.keymap.key;
const KeySet = zcomp.input.KeySet;
const left = zcomp.input.btn_left;
const none: KeySet = .{};

fn held(codes: []const u16) KeySet {
    var s: KeySet = .{};
    for (codes) |c| s.set(c, true);
    return s;
}

test "pause: the clients hear that everything was let go, nothing is shown or asked for, and then all of it is painted" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const a = try w.peer();
    const win = try a.window(1, 100, 80, zr.color.rgb(0xaa3300));
    try w.point(win.x + 20, win.y + 20);
    try w.key(key.left_shift, true);
    try w.key(30, true);
    try w.key(left, true);
    try w.step();
    // The cursor has yet to be moved.
    try w.point(win.x + 21, win.y + 20);
    w.clearLogs();
    w.comp.pause(w.now);
    try w.settle();
    // Outside of the window first: over a button it would be a click.
    const moved = try a.last(.pointer_motion);
    try expect(moved.x < 0 and moved.y < 0);
    const up = try a.last(.pointer_button);
    try expect(up.state == .released and up.button == left and a.count(.pointer_button) == 1);
    try expect(a.count(.focus_out) == 1 and a.count(.pointer_leave) == 1);
    try expect(w.comp.deadline() == null);

    // It draws on, and hears nothing of what is typed or moved.
    w.clearLogs();
    const shown = w.mem.scanout.presents;
    const moves = w.mem.cursor_moves;
    const color = zr.color.rgb(0x0044aa);
    @memset(a.files.get(101).?.pixels(), color);
    try a.show(1, 101, .{ .x = 0, .y = 0, .width = 100, .height = 80 });
    for ([_]u16{ 30, 31, left, key.left_meta }) |code| try w.tap(code);
    try w.point(5, 5);
    try expect(w.comp.deadline() == null);
    for (0..100) |_| try w.step();
    try expect(w.mem.scanout.presents == shown and w.mem.cursor_moves == moves);
    for ([_]zwp.EventOp{ .key, .pointer_button, .pointer_motion, .pointer_enter, .frame_done, .focus_in }) |op| try expect(a.count(op) == 0);
    try expect(!w.comp.activate(win.number));
    const f = try w.plat.fdFor(try w.plat.file(4096));
    try expect(!w.comp.describe(win.number, f));

    w.comp.goOn(&none, w.now);
    try w.step();
    try w.step();
    try expect(a.count(.focus_in) == 1 and a.count(.focus_out) == 0 and a.count(.frame_done) == 1);
    try w.expectWhole();
    try testing.expectEqual(color, w.mem.scanout.front().get(@intCast(win.x + 50), @intCast(win.y + 40)));
    try expect(w.mem.cursor_moves > moves);
    // Shift is not down any more.
    try w.tap(30);
    const k = try a.last(.key);
    try expect(!k.modifiers.shift);
}

test "pause: who waits for a frame that was on its way is told of the first one after" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const a = try w.peer();
    _ = try a.window(1, 100, 80, zr.color.rgb(0xaa3300));
    try w.step();
    try a.show(1, 101, .{ .x = 0, .y = 0, .width = 9, .height = 9 });
    w.now += 100 * world.ms;
    w.comp.tick(w.now);
    try expect(w.comp.flipPending());
    w.clearLogs();
    w.comp.pause(w.now);
    // Of the old display, and late.
    w.comp.flipDone(w.now);
    try w.settle();
    try expect(a.count(.frame_done) == 0);
    w.comp.goOn(&none, w.now);
    for (0..3) |_| try w.step();
    try expect(a.count(.frame_done) == 1);
}

test "pause: a key that is held at the end is nobody's until it was let go" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const a = try w.peer();
    const win = try a.window(1, 100, 80, zr.color.rgb(0xaa3300));
    try w.point(win.x + 20, win.y + 20);
    w.comp.pause(w.now);
    const enter = 28;
    w.comp.goOn(&held(&.{ enter, key.left_ctrl, left }), w.now);
    try w.step();
    w.clearLogs();
    // As the new device tells of them, and as they repeat.
    for (0..3) |_| for ([_]u16{ enter, key.left_ctrl, left }) |code| try w.key(code, true);
    for (0..100) |_| try w.step();
    try expect(a.count(.key) == 0 and a.count(.pointer_button) == 0);
    // Others are the client's meanwhile, without the Ctrl that is not its own.
    try w.tap(30);
    try expect(a.count(.key) == 2 and !(try a.last(.key)).modifiers.ctrl);
    for ([_]u16{ enter, key.left_ctrl, left }) |code| try w.key(code, false);
    try expect(a.count(.key) == 2 and a.count(.pointer_button) == 0);
    for ([_]u16{ enter, left }) |code| try w.tap(code);
    try expect(a.count(.key) == 4 and a.count(.pointer_button) == 2);
}

test "pause: whatever the pointer had hold of, it does nothing" {
    const Hold = enum { close, maximise, minimise, move, snap, resize, list };
    for (std.enums.values(Hold)) |hold| {
        var w: World = undefined;
        try w.init(.{});
        defer w.deinit();
        const a = try w.peer();
        _ = try a.window(2, 60, 40, zr.color.rgb(0x222222));
        const win = try a.window(1, 200, 80, zr.color.rgb(0xaa3300));
        const x = w.comp.chrome.closeButton(win.content());
        const at = win.content();
        const y = x.y + 5;
        switch (hold) {
            .close => try w.point(x.x + 5, y),
            .maximise => try w.point(x.x - x.w + 5, y),
            .minimise => try w.point(x.x - 2 * x.w + 5, y),
            .move, .snap => try w.point(at.x + 8, y),
            .resize => try w.point(@intCast(at.right()), at.y + 40),
            .list => {},
        }
        if (hold == .list) {
            try w.key(key.left_alt, true);
            try w.tap(key.tab);
            try expect(w.comp.switching != null);
        } else {
            try w.key(left, true);
            try expect(w.comp.grab != .none);
        }
        if (hold == .snap) try w.point(0, 200);
        const front = w.comp.focused.?;
        w.clearLogs();
        w.comp.pause(w.now);
        try expect(w.comp.grab == .none and w.comp.switching == null);
        w.comp.goOn(&none, w.now);
        for (0..200) |_| try w.step();
        try expect(a.count(.close) == 0 and !win.hidden and win.tile == .none and w.comp.focused == front and !a.closed);
        try w.expectWhole();
    }
}

test "pause: windows that come and go meanwhile, and a smaller display after" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const a = try w.peer();
    const b = try w.peer();
    const one = try a.window(1, 100, 80, zr.color.rgb(0xaa3300));
    const two = try b.window(1, 100, 80, zr.color.rgb(0x00aa33));
    try expect(w.comp.activate(two.number) and w.comp.focused == two);
    one.x = 600;
    one.y = 500;
    w.comp.pause(w.now);
    w.comp.pause(w.now);
    w.clearLogs();
    // The one with the keyboard goes: the other is told that it has it only when it can be used.
    try b.send(1, .window_destroy);
    try w.step();
    try expect(w.comp.focused == one and a.count(.focus_in) == 0);
    const c = try w.peer();
    _ = try c.window(1, 50, 50, zr.color.rgb(0x3300aa));
    w.mem.scanout.deinit();
    w.mem.scanout = try zr.MemoryScanout.init(world.alloc, 320, 240);
    w.comp.goOn(&none, w.now);
    w.comp.goOn(&held(&.{30}), w.now);
    try w.step();
    try w.step();
    try w.expectWhole();
    try expect(one.x < 320 and one.y <= 240);
    var with: usize = 0;
    for ([_]*world.Peer{ a, c }) |p| with += p.count(.focus_in);
    try expect(with == 1);
    // The second call was for nothing.
    const f = if (a.count(.focus_in) == 1) a else c;
    w.clearLogs();
    try w.tap(30);
    try expect(f.count(.key) == 2);
}

test "pause: at any moment of any use, no picture is stale after it and no key is left down" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const a = try w.peer();
    for (1..4) |i| _ = try a.window(@intCast(i), 150, 90, zr.color.rgb(@intCast(0x334455 * i)));
    const codes = [_]u16{ 30, key.left_alt, key.tab, key.left_meta, key.left_shift, left, left, left };
    for (0..400) |i| {
        switch (r.uintLessThan(u8, 8)) {
            0, 1, 2 => try w.key(codes[r.uintLessThan(usize, codes.len)], r.boolean()),
            3, 4, 5 => try w.point(r.uintLessThan(u16, 640), r.uintLessThan(u16, 480)),
            6 => try w.step(),
            else => {
                w.comp.pause(w.now);
                try expect(w.comp.keys_down.count() == 0 and w.comp.buttons.count() == 0 and w.comp.repeat == null and w.comp.grab == .none);
                if (r.boolean()) try w.step();
                w.comp.goOn(&none, w.now);
            },
        }
        if (i % 8 == 0) {
            try w.step();
            try w.step();
            try w.expectWhole();
        }
        if (a.closed) break;
    }
}
