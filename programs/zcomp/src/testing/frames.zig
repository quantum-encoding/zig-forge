//! Composition (GUI_SPEC §3.3): what is shown is every window composed from scratch, whatever
//! was damaged and however old the buffer; and the compositor sleeps when nothing changes.

const std = @import("std");
const zcomp = @import("zcomp");
const zwp = @import("zwp");
const zr = @import("zraster");
const world = @import("world.zig");
const quick = @import("build_options").quick;
const World = world.World;
const Peer = world.Peer;
const testing = std.testing;
const btn_left = zcomp.input.btn_left;

/// Draw a random rectangle into the window's buffer, commit it with exactly that damage.
fn draw(r: std.Random, c: *Peer, id: u32) !void {
    const win = c.win(id);
    const b = win.current orelse return;
    const f = c.files.get(b.id) orelse return;
    const x = r.uintLessThan(u32, win.w);
    const y = r.uintLessThan(u32, win.h);
    const rw = 1 + r.uintLessThan(u32, win.w - x);
    const rh = 1 + r.uintLessThan(u32, win.h - y);
    // Any bits at all: a client need not keep the premultiplied rule.
    const color = r.int(u32);
    for (y..y + rh) |yy| @memset(f.pixels()[yy * win.w + x ..][0..rw], color);
    try c.show(id, b.id, .{ .x = @intCast(x), .y = @intCast(y), .width = @intCast(rw), .height = @intCast(rh) });
}

fn answer(c: *Peer, id: u32) !void {
    if (c.win(id).sent == null) return;
    const m = try c.last(.configure);
    const w = if (m.width == 0) 90 else m.width;
    const h = if (m.height == 0) 70 else m.height;
    try c.ackCommit(id, w, h);
}

test "property: damage-only frames on two buffers show every window composed from scratch" {
    var seed: u64 = 1;
    while (seed <= if (quick) 5 else 25) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        const scale: u16 = if (seed % 4 == 0) 2 else 1;
        var w: World = undefined;
        try w.init(.{ .w = 400, .h = 300, .scale = scale, .theme = ([_][]const u8{ "", "dark", "light" })[seed % 3], .limits = .{ .mapped_bytes = 1 << 40, .objects = .{ .max_buffers = 4096 } } });
        defer w.deinit();
        var peers: [3]*Peer = undefined;
        for (&peers, 0..) |*c, i| {
            c.* = try w.peer();
            _ = try c.*.window(1, 60 + 30 * @as(u32, @intCast(i)), 50, zr.color.rgb(0x204060));
            // One window is see-through: AR24.
            if (i == 1) {
                const f = try c.*.createBuffer(500, 90, 50, .argb8888);
                @memset(f.pixels(), 0x40102030);
                try c.*.show(1, 500, .{ .x = 0, .y = 0, .width = 90, .height = 50 });
            }
        }
        try w.step();
        try w.expectWhole();
        for (0..60) |k| {
            for (0..1 + r.uintLessThan(usize, 3)) |_| {
                const c = peers[r.uintLessThan(usize, 3)];
                switch (r.uintLessThan(u8, 11)) {
                    0...3 => try draw(r, c, 1),
                    4...6 => try w.point(r.uintLessThan(u16, 400), r.uintLessThan(u16, 300)),
                    7 => try w.key(btn_left, true),
                    8 => try w.key(btn_left, false),
                    9 => {
                        const b = w.comp.chrome.closeButton(c.win(1).content());
                        if (b.x >= 0 and b.x < 340 and b.y < 270) try w.point(b.x + 3, b.y + 3);
                    },
                    else => try c.send(1, .{ .set_title = .{ .title = if (r.boolean()) "Short" else "A longer window title é" } }),
                }
                for (peers) |x| try answer(x, 1);
            }
            if (k == 30) {
                try w.mem.scanout.resize(350, 280);
                w.comp.outputResized();
            }
            try w.step();
            w.expectWhole() catch |e| {
                std.debug.print("seed {d}, step {d}\n", .{ seed, k });
                return e;
            };
        }
        try testing.expect(w.comp.frames > 20);
    }
}

test "damage: a small change repaints and presents only itself, plus the frame before's" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 200, 150, zr.color.rgb(0xff0000));
    for (0..3) |_| {
        w.comp.outputResized();
        try w.step();
    }
    const spots = [_]zr.Rect{ zr.Rect.init(10, 10, 4, 4), zr.Rect.init(50, 60, 8, 2), zr.Rect.init(100, 20, 3, 9) };
    for (spots, 0..) |s, i| {
        try c.show(1, 101, .{ .x = s.x, .y = s.y, .width = s.w, .height = s.h });
        try w.step();
        if (i == 0) continue;
        const now = s.translate(win.x, win.y);
        const before = spots[i - 1].translate(win.x, win.y);
        const got = w.mem.scanout.presented;
        try testing.expectEqual(@as(usize, 2), got.len);
        for (got.slice()) |g| try testing.expect(g.eql(now) or g.eql(before));
    }
}

test "damage: a client's damage never reaches outside its window" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
    for (0..3) |_| {
        w.comp.outputResized();
        try w.step();
    }
    for (0..2) |_| {
        try c.show(1, 101, .{ .x = -1_000_000, .y = -5, .width = 0x3fff_ffff, .height = 0x3fff_ffff });
        try w.step();
    }
    try testing.expect(w.mem.scanout.presented.bounds().eql(win.content()));
}

test "idle: with nothing to do there is no deadline and nothing is presented" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
    try w.step();
    try w.step();
    try testing.expectEqual(@as(?u64, null), w.comp.deadline());
    const n = w.mem.scanout.presents;
    for (0..10) |_| try w.step();
    try testing.expectEqual(n, w.mem.scanout.presents);
    // Moving the cursor is not a frame.
    try w.point(300, 300);
    try w.step();
    try testing.expectEqual(n, w.mem.scanout.presents);
    try testing.expectEqual(@as(i32, 300), w.mem.cursor_x);
}

test "flips: no new frame until the last is on screen, and a lost flip is given up on" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
    w.now += 20 * world.ms;
    w.comp.tick(w.now);
    const n = w.mem.scanout.presents;
    try c.show(1, 101, .{ .x = 0, .y = 0, .width = 9, .height = 9 });
    w.now += 100 * world.ms;
    w.comp.tick(w.now);
    try testing.expectEqual(n, w.mem.scanout.presents);
    const at = w.comp.deadline().?;
    try testing.expect(at > w.now and at <= w.now + std.time.ns_per_s);
    w.comp.tick(at);
    try testing.expectEqual(n + 1, w.mem.scanout.presents);
}

test "a busy device: the frame and the cursor are tried again, nothing is lost" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 100, 100, zr.color.rgb(0xff0000));
    w.mem.fail = error.Busy;
    w.mem.cursor_busy = true;
    try w.point(20, 20);
    try w.step();
    try testing.expectEqual(@as(usize, 0), c.count(.frame_done));
    const at = w.comp.deadline().?;
    try testing.expect(at > w.now and at < w.now + 50 * world.ms);
    w.mem.fail = null;
    w.mem.cursor_busy = false;
    w.now = at;
    try w.step();
    try testing.expectEqual(@as(usize, 1), c.count(.frame_done));
    try testing.expectEqual(@as(i32, 20), w.mem.cursor_x);
    try w.expectWhole();
}

test "a revoked device ends the compositor" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    w.mem.fail = error.Lost;
    try w.step();
    try testing.expect(w.comp.lost);
}
