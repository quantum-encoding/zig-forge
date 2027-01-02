//! The moving Z on the login screen and over a session's first frames (`mark/`).

const std = @import("std");
const zr = @import("zraster");
const zcomp = @import("zcomp");
const world = @import("world.zig");
const login = @import("zcomp_login");
const World = world.World;
const testing = std.testing;
const expect = testing.expect;
const ms = world.ms;

/// The login screen as a machine shows it, with all that its box can have below.
pub fn loginScene(comptime scale: u16) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn none(_: *anyopaque) void {}
        fn submit(_: *anyopaque, _: []const u8, _: []const u8) void {}
        fn render(_: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var w: World = undefined;
            try w.init(.{ .w = s.width, .h = s.height, .scale = scale, .kiosk = true, .mark = .login, .theme = "dark" });
            defer w.deinit();
            var g: login.Greeter = undefined;
            var x: u8 = 0;
            try g.init(testing.allocator, &x, submit);
            defer g.deinit();
            g.offerText(none);
            g.offerCreate(none);
            var quit = false;
            _ = try w.launch(&g.ui, g.options(), &quit);
            try w.run();
            const at = w.comp.mark.?.at;
            const box = w.comp.stack.items[0].content();
            try testing.expectEqual(366 * @as(i32, scale), box.h);
            // Clear of each other, where there is room for both.
            if (!at.isEmpty()) try expect(at.intersect(box).isEmpty() and w.comp.screen().intersect(at).eql(at));
            w.comp.paintReference(s);
        }
    }.render;
}

test "mark: clear of the login box with all its buttons, on any screen" {
    var shown: usize = 0;
    const sizes = [_][3]u32{ .{ 1920, 1080, 1 }, .{ 1366, 768, 1 }, .{ 1280, 800, 1 }, .{ 1024, 768, 1 }, .{ 800, 600, 1 }, .{ 800, 1280, 1 }, .{ 768, 1024, 1 }, .{ 3840, 2160, 2 } };
    inline for (sizes) |z| {
        var s = try zr.Surface.init(testing.allocator, z[0], z[1]);
        defer s.deinit(testing.allocator);
        try loginScene(z[2])(testing.allocator, s);
        shown += 1;
    }
    try testing.expectEqual(sizes.len, shown);
}

test "mark: at a login screen it rests, turns, says no, and every frame is whole" {
    var w: World = undefined;
    try w.init(.{ .w = 1024, .h = 768, .kiosk = true, .mark = .login });
    defer w.deinit();
    // Before the window nothing is shown, and nobody is woken for the picture.
    try expect(w.comp.deadline().? > w.now + 10 * std.time.ns_per_s or w.comp.unseen_since == null);
    const a = try w.peer();
    const win = try a.window(1, 360, 320, zr.color.rgb(0x131a26));
    for (0..10) |_| try w.step();
    try w.expectWhole();
    try expect(w.comp.deadline() == null);
    const at = w.comp.mark.?.at;
    try expect(!at.isEmpty() and at.intersect(win.content()).isEmpty());
    const frames = w.comp.frames;
    w.comp.attemptBegan(w.now);
    for (0..150) |i| {
        try expect(w.comp.deadline() != null);
        try w.step();
        if (i % 9 == 0) try w.expectWhole();
    }
    const n = w.comp.frames - frames;
    try expect(n > 60 and n <= 91);
    w.comp.attemptRefused(w.now);
    for (0..150) |i| {
        try w.step();
        if (i % 9 == 0) try w.expectWhole();
    }
    try expect(w.comp.deadline() == null);
    try w.expectWhole();
}

test "mark: over a desktop it is a picture alone: clicks go through, windows move under it, and then it is gone" {
    var w: World = undefined;
    const t0 = std.time.ns_per_s;
    try w.init(.{ .w = 1024, .h = 768, .mark = .{ .welcome = .{ .began = t0 - 900 * ms, .answered = t0 - 100 * ms } } });
    defer w.deinit();
    const at = w.comp.mark.?.at;
    const a = try w.peer();
    const win = try a.window(1, 500, 400, zr.color.rgb(0x336699));
    const x = at.x + @divTrunc(at.w, 2);
    const y = at.y + @divTrunc(at.h, 2);
    try expect(win.content().contains(x, y));
    // The window came under it, so it is on its way out already; with the pointer alone it would not be.
    w.clearLogs();
    try w.click(x, y);
    try expect(a.count(.pointer_button) == 2);
    try expect(w.comp.mark.?.due() != null);
    for (0..20) |i| {
        if (i % 7 == 0) {
            @memset(a.files.get(101).?.pixels(), zr.color.rgb(@intCast(0x102030 + i)));
            try a.show(1, 101, .{ .x = 0, .y = 0, .width = 500, .height = 400 });
        }
        try w.step();
        try w.expectWhole();
    }
    try expect(w.comp.mark.?.due() == null and w.comp.mark.?.flat == null);
    const old = w.comp.mark;
    w.comp.mark = null;
    try w.expectWhole();
    w.comp.mark = old;
    try w.step();
    try w.step();
    try expect(w.comp.deadline() == null);
}

test "mark: the turn goes on while the pointer moves and the bar is there, and goes at a key, a click or a window" {
    for (0..5) |what| {
        var w: World = undefined;
        const t0 = std.time.ns_per_s;
        try w.init(.{ .w = 1024, .h = 768, .mark = .{ .welcome = .{ .began = t0 - 200 * ms, .answered = t0 - 100 * ms } } });
        defer w.deinit();
        const at = w.comp.mark.?.at;
        const bar = try w.panelPeer();
        try bar.hello();
        for (0..10) |i| {
            try w.point(at.x + @as(i32, @intCast(i)), at.y + 9);
            try w.step();
        }
        try expect(w.comp.mark.?.state.welcome.dismissed == null);
        switch (what) {
            0 => try w.key(30, true),
            1 => try w.click(at.x - 2, at.y - 2),
            2 => _ = try (try w.peer()).window(1, 500, 400, zr.color.rgb(0x336699)),
            // Let go of: Enter, of the password.
            3 => try w.key(28, false),
            else => {},
        }
        for (0..10) |_| try w.step();
        try w.expectWhole();
        try expect((w.comp.mark.?.flat == null) == (what < 3));
        for (0..60) |_| try w.step();
        try expect(w.comp.mark.?.flat == null);
        try w.expectWhole();
    }
}

test "mark: a desktop that comes late shows nothing of it, nor does one that was told nothing" {
    for ([_]zcomp.compositor.Options.Show{ .none, .{ .welcome = .{ .began = 1, .answered = 2 } } }) |show| {
        var w: World = undefined;
        try w.init(.{ .w = 1024, .h = 768, .mark = show });
        defer w.deinit();
        for (0..60) |_| try w.step();
        try expect(w.comp.frames == 1);
    }
}
