//! GUI_SPEC §3.2, rule by rule, through the compositor: what a client sends is encoded, sent
//! over a transport and answered, and what must not happen is checked as well as what must.

const std = @import("std");
const zcomp = @import("zcomp");
const zwp = @import("zwp");
const zr = @import("zraster");
const world = @import("world.zig");
const quick = @import("build_options").quick;
const World = world.World;
const Peer = world.Peer;
const p = zwp.protocol;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const key = zcomp.keymap.key;
const btn_left = zcomp.input.btn_left;

const red = zr.color.rgb(0xff0000);
const blue = zr.color.rgb(0x0000ff);
const key_a: u16 = 30;
const key_b: u16 = 48;

fn setup(w: *World) !void {
    try w.init(.{});
}

/// Two clients with a window each: `a` focused at the left, `b` clear of it to the right.
const Two = struct {
    w: World,
    a: *Peer,
    b: *Peer,
    wa: *zcomp.compositor.Window,
    wb: *zcomp.compositor.Window,

    fn init(t: *Two) !void {
        try t.w.init(.{});
        t.a = try t.w.peer();
        t.b = try t.w.peer();
        t.wa = try t.a.window(1, 200, 150, red);
        t.wb = try t.b.window(1, 200, 150, blue);
        t.wa.x = 40;
        t.wa.y = 60;
        t.wb.x = 340;
        t.wb.y = 60;
        t.w.comp.outputResized();
        try t.w.step();
        t.w.clearLogs();
    }
    fn focusB(t: *Two) !void {
        try t.w.click(t.wb.x + 5, t.wb.y + 5);
        try expect(t.w.comp.focused == t.wb);
        t.w.clearLogs();
    }
    /// The serial of a key the focused client received.
    fn press(t: *Two, c: *Peer) !u32 {
        try t.w.tap(key_a);
        return (try c.last(.key)).serial;
    }
};

// ---- framing ------------------------------------------------------------------------------

/// Send `bytes` from one client; it must be refused with `code`, and the other client and its
/// window must not notice.
fn refused(bytes: []const u8, n_fds: usize, code: zwp.errors.ErrorCode) !void {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    var fds: [4]zwp.Fd = undefined;
    const f = try t.w.plat.file(4096);
    for (fds[0..n_fds]) |*fd| fd.* = try t.w.plat.fdFor(f);
    try t.b.raw(bytes, fds[0..n_fds]);
    try expectEqual(code, try t.b.refusal());
    try expectEqual(@as(usize, 0), t.w.plat.openFds());
    // The other client carries on.
    try expect(!t.a.closed);
    try t.a.show(1, 101, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    try t.w.step();
    try expectEqual(@as(usize, 1), t.a.count(.frame_done));
    try expectEqual(@as(usize, 1), t.w.comp.stack.items.len);
    try t.w.expectWhole();
}

fn commitMessage(buf: *[64]u8, object: u32) ![]u8 {
    return zwp.encodeRequest(buf, object, 9, .commit);
}

test "framing: a length that disagrees with the datagram is refused, that client only" {
    var buf: [64]u8 = undefined;
    const m = try commitMessage(&buf, 1);
    std.mem.writeInt(u32, buf[0..4], 24, .little);
    try refused(m, 0, .length_mismatch);
}

test "framing: a datagram shorter than the header is refused" {
    try refused("zwp", 0, .too_short);
}

test "framing: a datagram over the largest message is refused" {
    const big: [zwp.wire.max_message_size + 8]u8 = @splat(0);
    try refused(&big, 0, .too_long);
}

test "framing: a fd count that disagrees with the descriptors received is refused, none leaked" {
    var buf: [64]u8 = undefined;
    const m = try commitMessage(&buf, 1);
    std.mem.writeInt(u16, buf[6..8], 1, .little);
    try refused(m, 0, .fd_count_mismatch);
    const m2 = try commitMessage(&buf, 1);
    try refused(m2, 3, .fd_count_mismatch);
}

test "framing: descriptors on a message that takes none are refused and closed" {
    var buf: [64]u8 = undefined;
    const m = try commitMessage(&buf, 1);
    std.mem.writeInt(u16, buf[6..8], 1, .little);
    try refused(m, 1, .fd_arity);
}

test "framing: an unknown opcode is refused, an event's included" {
    var buf: [64]u8 = undefined;
    for ([_]u16{ 0, 0x1b, 0x8007, 0xffff }) |op| {
        const m = try commitMessage(&buf, 1);
        std.mem.writeInt(u16, buf[4..6], op, .little);
        try refused(m, 0, .unknown_opcode);
    }
}

test "ownership: an object id the client does not own is refused, another client's included" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    // `a` owns window 2; `b` does not, though the id is live in the compositor.
    try t.a.send(0, .{ .window_create = .{ .new_id = 2 } });
    try t.b.send(2, .{ .set_title = .{ .title = "mine now" } });
    try expectEqual(.not_owned, try t.b.refusal());
    try expect(!t.a.closed);
    try expectEqual(@as(usize, 0), t.a.win(2).title().len);
}

test "ownership: another client's buffer id cannot be attached or set as a cursor" {
    inline for (.{ "attach", "cursor" }) |how| {
        var t: Two = undefined;
        try t.init();
        defer t.w.deinit();
        _ = try t.a.createBuffer(7, 8, 8, .argb8888);
        if (comptime std.mem.eql(u8, how, "attach"))
            try t.b.send(1, .{ .attach = .{ .buffer = 7 } })
        else
            try t.b.send(0, .{ .set_cursor = .{ .buffer = 7, .hot_x = 0, .hot_y = 0 } });
        try expectEqual(.not_owned, try t.b.refusal());
        try expect(!t.a.closed);
    }
}

// ---- access -------------------------------------------------------------------------------

test "access: a connection of any other uid is refused, root's included" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    for ([_]u32{ 0, 999, 1001, 65534 }) |uid| {
        try testing.expectError(error.WrongUser, w.comp.addClient(pair.transport(1), 0, uid, w.now));
    }
    try expectEqual(@as(usize, 0), w.comp.clients.items.len);
}

// ---- handshake ----------------------------------------------------------------------------

test "handshake: hello is answered with the version, the scale and the keymap" {
    var w: World = undefined;
    try w.init(.{ .scale = 2 });
    defer w.deinit();
    const c = try w.connect();
    try c.send(0, .{ .hello = .{ .protocol_version = 77, .client_name = "newer" } });
    const m = try c.last(.welcome);
    try expectEqual(p.version_max, m.version);
    try expectEqual(@as(u32, 2), m.scale);
    try testing.expectEqualStrings("us", m.keymap_name);
}

test "another layout: its name in the handshake, its characters in the keys" {
    const L = struct {
        fn typed(code: u16, state: p.KeyState, held: zcomp.keymap.Layout.Held) ?zcomp.keymap.Layout.Typed {
            _ = held;
            if (code != 39) return null;
            return .{ .keysym = 0xf1, .chars = .{ @intCast('n' + @intFromEnum(state)), 0 }, .len = 1 };
        }
        const l: zcomp.keymap.Layout = .{ .name = "es", .altgr = true, .type = typed };
    };
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    w.comp.setLayout(&L.l);
    const c = try w.connect();
    try c.send(0, .{ .hello = .{ .protocol_version = p.version_max, .client_name = "x" } });
    try testing.expectEqualStrings("es", (try c.last(.welcome)).keymap_name);
    _ = try c.window(10, 100, 80, red);
    try w.key(39, true);
    try testing.expectEqualStrings("o", (try c.last(.key)).utf8);
    try w.key(39, false);
    try testing.expectEqualStrings("", (try c.last(.key)).utf8);
    try expectEqual(@as(u32, 0xf1), (try c.last(.key)).keysym);
    // The right Alt is AltGr in it, and an Alt again when "us" is back.
    try w.key(zcomp.keymap.key.right_alt, true);
    try expect(!(try c.last(.key)).modifiers.alt);
    w.comp.setLayout(null);
    try w.key(39, true);
    try testing.expectEqualStrings(";", (try c.last(.key)).utf8);
    try expect((try c.last(.key)).modifiers.alt);
}

test "handshake: nothing is accepted before hello, and hello only once" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const early = try w.connect();
    try early.send(0, .{ .window_create = .{ .new_id = 1 } });
    try expectEqual(.hello_required, try early.refusal());
    const twice = try w.peer();
    try twice.hello();
    try expectEqual(.duplicate_hello, try twice.refusal());
    const old = try w.connect();
    try old.send(0, .{ .hello = .{ .protocol_version = 0, .client_name = "old" } });
    try expectEqual(.unsupported_version, try old.refusal());
}

// ---- windows ------------------------------------------------------------------------------

test "windows: create and destroy; a destroyed window is off the screen and its id is free" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 100, 80, red);
    try w.step();
    const x: u32 = @intCast(win.x + 10);
    const y: u32 = @intCast(win.y + 10);
    try expectEqual(red, w.mem.scanout.front().get(x, y));
    try c.send(1, .window_destroy);
    try w.step();
    try expectEqual(w.comp.chrome.theme.ground, w.mem.scanout.front().get(x, y));
    try w.expectWhole();
    try c.send(0, .{ .window_create = .{ .new_id = 1 } });
    try expect(!c.closed);
}

test "windows: a title is kept without control characters; over 256 bytes or not UTF-8 is refused" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    try c.send(0, .{ .window_create = .{ .new_id = 1 } });
    try c.send(1, .{ .set_title = .{ .title = "a\x1b[31m\n\xc2\x85é" } });
    try testing.expectEqualStrings("a[31mé", c.win(1).title());
    const long: [256]u8 = @splat('x');
    try c.send(1, .{ .set_title = .{ .title = &long } });
    try expectEqual(@as(usize, 256), c.win(1).title().len);
    // One byte more, forged: the encoder would refuse it.
    var buf: [512]u8 = undefined;
    const m = try zwp.encodeRequest(&buf, 1, 9, .{ .set_title = .{ .title = &long } });
    std.mem.writeInt(u32, buf[16..20], 257, .little);
    try c.raw(m, &.{});
    try expectEqual(.string_too_long, try c.refusal());
    const d = try w.peer();
    try d.send(0, .{ .window_create = .{ .new_id = 1 } });
    const bad = try zwp.encodeRequest(&buf, 1, 9, .{ .set_title = .{ .title = "abc" } });
    buf[21] = 0xff;
    try d.raw(bad, &.{});
    try expectEqual(.bad_utf8, try d.refusal());
}

/// Drag the bottom-right corner by (dx, dy) and release.
fn dragCorner(w: *World, win: *zcomp.compositor.Window, dx: i32, dy: i32) !void {
    const x = win.x + @as(i32, @intCast(win.w)) + 2;
    const y = win.y + @as(i32, @intCast(win.h)) + 2;
    try w.point(x, y);
    try w.key(btn_left, true);
    try w.point(x + dx, y + dy);
    try w.key(btn_left, false);
}

test "windows: a resize stays within the client's minimum and maximum size" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 200, 150, red);
    try c.send(1, .{ .set_min_size = .{ .width = 180, .height = 120 } });
    try c.send(1, .{ .set_max_size = .{ .width = 210, .height = 0 } });
    // Not in force until the commit.
    try expectEqual(@as(u32, 0), win.min.width);
    try c.send(1, .commit);
    try dragCorner(&w, win, -150, -140);
    try c.ackCommit(1, 180, 120);
    try expectEqual(@as(u32, 180), win.w);
    try expectEqual(@as(u32, 120), win.h);
    try c.finishResize(1);
    try dragCorner(&w, win, 100, 100);
    const big = try c.last(.configure);
    try expectEqual(@as(u32, 210), big.width);
    try expectEqual(@as(u32, 220), big.height);
}

// ---- buffers ------------------------------------------------------------------------------

test "buffers: a memfd without F_SEAL_SHRINK is refused, as is a descriptor that is no memfd" {
    inline for (.{ "unsealed", "not a memfd" }) |what| {
        var w: World = undefined;
        try setup(&w);
        defer w.deinit();
        const c = try w.peer();
        const f = try w.plat.file(4096);
        if (comptime std.mem.eql(u8, what, "unsealed")) f.sealed = false else f.memfd = false;
        try c.sendBuffer(.{ .new_id = 1, .format = .argb8888, .offset = 0, .width = 8, .height = 8, .stride = 32 }, f);
        try expectEqual(.buffer_not_sealed, try c.refusal());
        try expectEqual(@as(usize, 0), w.plat.maps);
    }
}

test "buffers: a buffer past the end of its memfd is refused, overflow included" {
    const cases = [_]struct { size: u64, offset: u64, h: u32, stride: u32 }{
        .{ .size = 4095, .offset = 0, .h = 32, .stride = 128 },
        .{ .size = 4096, .offset = 4, .h = 32, .stride = 128 },
        .{ .size = 4096, .offset = 0, .h = 16384, .stride = 0xffff_fffc },
        .{ .size = 4096, .offset = 0xffff_ffff_ffff_fffc, .h = 32, .stride = 128 },
    };
    for (cases) |k| {
        var w: World = undefined;
        try setup(&w);
        defer w.deinit();
        const c = try w.peer();
        const f = try w.plat.file(k.size);
        try c.sendBuffer(.{ .new_id = 1, .format = .argb8888, .offset = k.offset, .width = 32, .height = k.h, .stride = k.stride }, f);
        try expectEqual(.buffer_out_of_bounds, try c.refusal());
    }
}

test "buffers: an offset inside a page and a wide stride read the right pixels" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    try c.send(0, .{ .window_create = .{ .new_id = 1 } });
    const f = try w.plat.file(4096 * 3);
    const px = f.pixels();
    // 20x10 at byte 5000 (pixel 1250), 25 pixels a row.
    for (0..10) |y| for (0..20) |x| {
        px[1250 + y * 25 + x] = @intCast(0x1000 * y + x);
    };
    try c.sendBuffer(.{ .new_id = 2, .format = .xrgb8888, .offset = 5000, .width = 20, .height = 10, .stride = 100 }, f);
    try c.ack(1);
    try c.show(1, 2, .{ .x = 0, .y = 0, .width = 20, .height = 10 });
    try w.step();
    const win = c.win(1);
    const s = w.mem.scanout.front();
    for (0..10) |y| for (0..20) |x| {
        // XR24: the fourth byte is not alpha, so the pixel is opaque whatever it holds.
        try expectEqual(@as(u32, @intCast(0xff00_0000 + 0x1000 * y + x)), s.get(@intCast(win.x + @as(i32, @intCast(x))), @intCast(win.y + @as(i32, @intCast(y)))));
    };
}

test "buffers: zcomp keeps no descriptor open once a buffer is mapped" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    _ = try c.createBuffer(1, 16, 16, .argb8888);
    try expectEqual(@as(usize, 1), w.plat.maps);
    try expectEqual(@as(usize, 0), w.plat.openFds());
    try c.send(1, .buffer_destroy);
    try expectEqual(@as(usize, 0), w.plat.maps);
}

test "buffers: buffer_release comes when zcomp is done reading, not before" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 100, 80, red);
    _ = try c.createBuffer(5, 100, 80, .xrgb8888);
    try w.step();
    try expectEqual(@as(usize, 0), c.count(.buffer_release));
    try c.send(1, .{ .attach = .{ .buffer = 5 } });
    // Attached, not committed: the first buffer is still what is shown.
    try expectEqual(@as(usize, 0), c.count(.buffer_release));
    try c.send(1, .commit);
    try expectEqual(@as(usize, 1), c.count(.buffer_release));
    try expectEqual(@as(u32, 101), c.log.items[c.log.items.len - 1].object);
    // An attach replaced before its commit gives the buffer back too.
    try c.send(1, .{ .attach = .{ .buffer = 101 } });
    try c.send(1, .{ .attach = .{ .buffer = 5 } });
    try expectEqual(@as(usize, 2), c.count(.buffer_release));
}

test "buffers: a destroyed buffer stays on screen, mapped and counted, until replaced" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 100, 80, red);
    const bytes = c.client.?.mapped_bytes;
    try c.send(101, .buffer_destroy);
    try expectEqual(@as(usize, 1), w.plat.maps);
    try expectEqual(bytes, c.client.?.mapped_bytes);
    w.comp.outputResized();
    try w.step();
    try expectEqual(red, w.mem.scanout.front().get(@intCast(win.x), @intCast(win.y)));
    // The id is free, and no release names it.
    _ = try c.createBuffer(101, 100, 80, .xrgb8888);
    try c.show(1, 101, .{ .x = 0, .y = 0, .width = 100, .height = 80 });
    try expectEqual(@as(usize, 1), w.plat.maps);
    try expectEqual(@as(usize, 0), c.count(.buffer_release));
}

// ---- frames -------------------------------------------------------------------------------

test "frames: nothing pending shows before the commit, and then all of it does" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 100, 80, red);
    const f = try c.createBuffer(5, 100, 80, .xrgb8888);
    @memset(f.pixels(), blue);
    try w.step();
    const before = w.comp.frames;
    try c.send(1, .{ .attach = .{ .buffer = 5 } });
    try c.send(1, .{ .damage = .{ .rects = &.{.{ .x = 0, .y = 0, .width = 100, .height = 80 }} } });
    try w.step();
    try expectEqual(before, w.comp.frames);
    try expectEqual(red, w.mem.scanout.front().get(@intCast(win.x), @intCast(win.y)));
    // Another window's commit does not apply this one's state.
    _ = try c.window(2, 60, 60, blue);
    try w.step();
    try expect(win.current.?.id == 101);
    try c.send(1, .commit);
    try w.step();
    try expectEqual(blue, w.mem.scanout.front().get(@intCast(win.x), @intCast(win.y)));
    try w.expectWhole();
}

test "frames: frame_done comes once per commit, when the frame is on screen, with its time" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 100, 80, red);
    w.now += 20 * world.ms;
    w.comp.tick(w.now);
    try w.settle();
    try expect(w.comp.flipPending());
    try expectEqual(@as(usize, 0), c.count(.frame_done));
    w.comp.flipDone(123_456_789);
    try w.settle();
    try expectEqual(@as(u64, 123_456_789), (try c.last(.frame_done)).timestamp_ns);
    try w.step();
    try expectEqual(@as(usize, 1), c.count(.frame_done));
}

test "frames: commits are paced, and one that changes nothing is paced too" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 100, 80, red);
    try w.step();
    const frames = w.comp.frames;
    const start = w.now;
    var done: usize = 0;
    // A client that commits again the moment it hears frame_done, for a second.
    while (w.now < start + std.time.ns_per_s) {
        try c.send(1, .commit);
        const n = c.count(.frame_done);
        w.now = @max(w.now + 1, w.comp.deadline().?);
        w.comp.tick(w.now);
        try w.settle();
        done += c.count(.frame_done) - n;
    }
    try expect(done >= 59 and done <= 62);
    try expectEqual(frames, w.comp.frames);
}

// ---- resize -------------------------------------------------------------------------------

test "resize: the first configure leaves the size to the client; no buffer before its ack" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    try c.send(0, .{ .window_create = .{ .new_id = 1 } });
    const m = try c.last(.configure);
    try expect(m.width == 0 and m.height == 0);
    _ = try c.createBuffer(2, 50, 50, .argb8888);
    try c.show(1, 2, .{ .x = 0, .y = 0, .width = 50, .height = 50 });
    try expectEqual(.not_configured, try c.refusal());
}

test "resize: configure, ack, and the next commit at that size; the opposite corner stays" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 200, 150, red);
    win.x = 150;
    win.y = 150;
    w.comp.outputResized();
    const x = win.x;
    const y = win.y;
    // From the top-left corner, outwards: the bottom-right corner must not move.
    try w.point(x - 2, y - w.comp.chrome.metrics.title - 2);
    try w.key(btn_left, true);
    try w.point(x - 2 - 30, y - w.comp.chrome.metrics.title - 2 - 20);
    const m = try c.last(.configure);
    try expectEqual(@as(u32, 230), m.width);
    try expectEqual(@as(u32, 170), m.height);
    try expect(m.states.resizing and m.states.activated);
    // Nothing changes until the client commits.
    try expectEqual(@as(u32, 200), win.w);
    try c.ackCommit(1, 230, 170);
    try expect(win.x == x - 30 and win.y == y - 20);
    try expect(win.w == 230 and win.h == 170);
    try w.key(btn_left, false);
    try expect(!(try c.last(.configure)).states.resizing);
    try w.step();
    try w.expectWhole();
}

test "resize: one configure is outstanding at a time, and the last size asked for wins" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 200, 150, red);
    c.clear();
    const x = win.x + 200 + 2;
    const y = win.y + 60;
    try w.point(x, y);
    try w.key(btn_left, true);
    for (1..50) |i| try w.point(x + @as(i32, @intCast(i)), y);
    try expectEqual(@as(usize, 1), c.count(.configure));
    try c.ackCommit(1, 201, 150);
    try expectEqual(@as(usize, 2), c.count(.configure));
    try expectEqual(@as(u32, 249), (try c.last(.configure)).width);
    try w.key(btn_left, false);
}

test "resize: a commit whose buffer is not the acknowledged size is refused" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 200, 150, red);
    try dragCorner(&w, win, 10, 10);
    try c.ack(1);
    // Still the old size.
    try c.send(1, .commit);
    try expectEqual(.configure_size_mismatch, try c.refusal());
}

test "resize: a client cannot change its size without a configure" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 200, 150, red);
    _ = try c.createBuffer(9, 640, 480, .argb8888);
    try c.show(1, 9, .{ .x = 0, .y = 0, .width = 640, .height = 480 });
    try expectEqual(.configure_size_mismatch, try c.refusal());
}

test "resize: an ack of a serial zcomp did not send, or of one already acknowledged, is refused" {
    inline for (.{ false, true }) |twice| {
        var w: World = undefined;
        try setup(&w);
        defer w.deinit();
        const c = try w.peer();
        try c.send(0, .{ .window_create = .{ .new_id = 1 } });
        const serial = (try c.last(.configure)).serial;
        if (twice) try c.ack(1);
        try c.send(1, .{ .ack_configure = .{ .serial = if (twice) serial else serial + 1 } });
        try expectEqual(.bad_configure_serial, try c.refusal());
    }
}

// ---- focus and z-order ----------------------------------------------------------------------

test "focus: a click focuses and raises, and each side is told" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.click(t.wb.x + 5, t.wb.y + 5);
    try expect(t.w.comp.focused == t.wb);
    try expect(t.w.comp.stack.items[1] == t.wb);
    try expectEqual(@as(usize, 1), t.a.count(.focus_out));
    try expectEqual(@as(usize, 1), t.b.count(.focus_in));
    try t.w.step();
    try t.w.expectWhole();
}

test "focus: a new window takes neither the focus nor the top from another client" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    _ = try t.b.window(2, 100, 100, blue);
    try expect(t.w.comp.focused == t.wa);
    try expect(t.w.comp.stack.items[t.w.comp.stack.items.len - 1] == t.wa);
    try expectEqual(@as(usize, 0), t.b.count(.focus_in));
    // The focused client's own new window gets both.
    const mine = try t.a.window(2, 100, 100, red);
    try expect(t.w.comp.focused == mine);
    try expect(t.w.comp.stack.items[t.w.comp.stack.items.len - 1] == mine);
}

test "focus: a client may ask to be raised, and only a recent input event of its own counts" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const other = try t.a.window(2, 100, 100, red);
    try t.w.click(t.wa.x + 5, t.wa.y + 100);
    try expect(t.w.comp.focused == t.wa);
    const mine = try t.press(t.a);
    // A background client, with no serial, a made-up one, or the focused client's.
    for ([_]u32{ 0, 1, mine, mine + 1 }) |s| try t.b.send(1, .{ .request_raise = .{ .serial = s } });
    try expect(t.w.comp.focused == t.wa);
    try expect(t.w.comp.stack.items[2] == t.wa);
    try expect(!t.b.closed);
    // The focused client, for its other window.
    try t.a.send(2, .{ .request_raise = .{ .serial = mine } });
    try expect(t.w.comp.focused == other);
    try expect(t.w.comp.stack.items[2] == other);
    // An old serial no longer counts.
    try t.w.click(t.wa.x + 5, t.wa.y + 100);
    const stale = try t.press(t.a);
    t.w.now += 6 * std.time.ns_per_s;
    try t.a.send(2, .{ .request_raise = .{ .serial = stale } });
    try expect(t.w.comp.focused == t.wa);
}

test "focus: when the focused window goes, the next one down gets it" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.a.send(1, .window_destroy);
    try expect(t.w.comp.focused == t.wb);
    try expectEqual(@as(usize, 1), t.b.count(.focus_in));
    // A detach unmaps, and an unmapped window has no focus.
    try t.b.send(1, .{ .attach = .{ .buffer = 0 } });
    try t.b.send(1, .commit);
    try expect(t.w.comp.focused == null);
}

// ---- keyboard -----------------------------------------------------------------------------

test "keyboard: keys go to the focused window and to no other" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    // The pointer over the other window makes no difference.
    try t.w.point(t.wb.x + 5, t.wb.y + 5);
    for ([_]u16{ key_a, key_b, key.left_shift, 28 }) |k| try t.w.tap(k);
    try expectEqual(@as(usize, 8), t.a.count(.key));
    try expectEqual(@as(usize, 0), t.b.count(.key));
    try t.focusB();
    try t.w.tap(key_a);
    try expectEqual(@as(usize, 0), t.a.count(.key));
    try expectEqual(@as(usize, 2), t.b.count(.key));
}

test "keyboard: with no focused window a key goes nowhere" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.a.send(1, .window_destroy);
    try t.b.send(1, .window_destroy);
    t.w.clearLogs();
    try t.w.tap(key_a);
    try expectEqual(@as(usize, 0), t.a.count(.key) + t.b.count(.key));
}

test "keyboard: a key held across a focus change shows the new window nothing of it" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.key(key_a, true);
    try t.focusB();
    // Still held, past the repeat delay: no repeats. Then its release.
    t.w.now += 2 * std.time.ns_per_s;
    t.w.comp.tick(t.w.now);
    try t.w.settle();
    try expectEqual(@as(usize, 0), t.b.count(.key));
    try t.w.key(key_a, false);
    try expectEqual(@as(usize, 0), t.b.count(.key));
    try expectEqual(@as(usize, 0), t.a.count(.key));
}

test "keyboard: a key carries its code, keysym, text and modifiers" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.key(key.left_shift, true);
    try t.w.key(key_a, true);
    const k = try t.a.last(.key);
    try expectEqual(@as(u32, key_a), k.keycode);
    try expectEqual(@as(u32, 'A'), k.keysym);
    try testing.expectEqualStrings("A", k.utf8);
    try expect(k.modifiers.shift and !k.modifiers.ctrl);
    try expect(k.state == .pressed);
    try t.w.key(key_a, false);
    try expect((try t.a.last(.key)).state == .released);
    try testing.expectEqualStrings("", (try t.a.last(.key)).utf8);
}

test "keyboard: a held key repeats until released; modifiers do not" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.key(key_a, true);
    try expectEqual(t.w.now + 500 * world.ms, t.w.comp.deadline().?);
    for (0..100) |_| {
        t.w.now += 10 * world.ms;
        t.w.comp.tick(t.w.now);
        if (t.w.comp.flipPending()) t.w.comp.flipDone(t.w.now);
    }
    try t.w.settle();
    // 500 ms of delay, then one each 40 ms.
    try expectEqual(@as(usize, 1 + 13), t.a.count(.key));
    try expect((try t.a.last(.key)).state == .repeated);
    try t.w.key(key_a, false);
    try t.w.key(key.left_ctrl, true);
    try expectEqual(@as(?u64, null), t.w.comp.deadline());
}

// ---- pointer ------------------------------------------------------------------------------

test "pointer: events go only to the window under the pointer, in its own coordinates" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    // `b` is not focused; it still gets the pointer, and `a` nothing.
    try t.w.point(t.wb.x + 7, t.wb.y + 9);
    const e = try t.b.last(.pointer_enter);
    try expect(e.x >> 8 == 7 and e.y >> 8 == 9);
    try t.w.point(t.wb.x + 8, t.wb.y + 9);
    try expect((try t.b.last(.pointer_motion)).x >> 8 == 8);
    try t.w.input(.{ .wheel = .{ .vertical = -1, .horizontal = 0 } });
    try expectEqual(@as(i32, 15 * 256), (try t.b.last(.pointer_axis)).value);
    try expectEqual(@as(usize, 0), t.a.log.items.len);
    try t.w.point(t.wb.x - 30, t.wb.y + 9);
    try expectEqual(@as(usize, 1), t.b.count(.pointer_leave));
    const n = t.b.log.items.len;
    try t.w.input(.{ .wheel = .{ .vertical = 1, .horizontal = 0 } });
    try t.w.point(t.wb.x - 31, t.wb.y + 9);
    try expectEqual(n, t.b.log.items.len);
}

test "pointer: a covered window gets nothing through the one above it" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    t.wb.x = t.wa.x;
    t.wb.y = t.wa.y;
    try t.w.click(t.wa.x + 50, t.wa.y + 50);
    try expect(t.a.count(.pointer_button) == 2);
    try expectEqual(@as(usize, 0), t.b.log.items.len);
}

test "pointer: a press holds the pointer for its window until every button is up" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.point(t.wa.x + 5, t.wa.y + 5);
    try t.w.key(btn_left, true);
    try t.w.key(btn_left + 1, true);
    try t.w.point(t.wb.x + 5, t.wb.y + 5);
    try t.w.key(btn_left, false);
    try expectEqual(@as(usize, 0), t.b.log.items.len);
    try expect((try t.a.last(.pointer_motion)).x >> 8 == t.wb.x + 5 - t.wa.x);
    try expect(t.a.count(.pointer_leave) == 0);
    try t.w.key(btn_left + 1, false);
    try expect(t.a.count(.pointer_leave) == 1);
    try expect(t.b.count(.pointer_enter) == 1);
    try expect(t.b.count(.pointer_button) == 0);
}

test "pointer: a title bar drag moves the window and tells the client nothing" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const x = t.wa.x;
    const y = t.wa.y;
    try t.w.point(x + 20, y - 10);
    try t.w.key(btn_left, true);
    try t.w.point(x + 60, y + 30);
    try t.w.key(btn_left, false);
    try expect(t.wa.x == x + 40 and t.wa.y == y + 40);
    try expectEqual(@as(usize, 0), t.a.log.items.len);
    try t.w.step();
    try t.w.expectWhole();
    // However far it is dragged, the title bar can be reached again.
    try t.w.point(x + 60, y + 30);
    try t.w.key(btn_left, true);
    try t.w.point(639, 0);
    try t.w.key(btn_left, false);
    try expect(t.wa.y >= t.w.comp.chrome.metrics.title);
    try expect(t.wa.x <= 640 - 48);
}

// ---- closing ------------------------------------------------------------------------------

/// The middle of a window's close button.
fn overButton(t: *Two, win: *zcomp.compositor.Window) !void {
    const r = t.w.comp.chrome.closeButton(win.content());
    try t.w.point(r.x + @divTrunc(r.w, 2), r.y + @divTrunc(r.h, 2));
}

fn clickClose(t: *Two, win: *zcomp.compositor.Window) !void {
    try overButton(t, win);
    try t.w.tap(btn_left);
}

fn wait(t: *Two, ns: u64) !void {
    const end = t.w.now + ns;
    var stuck: usize = 0;
    while (t.w.now < end) {
        t.w.now = @min(end, t.w.comp.deadline() orelse end);
        t.w.comp.tick(t.w.now);
        t.w.comp.flipDone(t.w.now);
        try t.w.settle();
        const d = t.w.comp.deadline() orelse continue;
        if (d > t.w.now) {
            stuck = 0;
            continue;
        }
        // A deadline that stays in the past would have the process spin.
        stuck += 1;
        if (stuck > 100) return error.DeadlineInThePast;
        t.w.now += world.ms;
    }
}

const s_ns = std.time.ns_per_s;

test "close: the button asks the window's own client, which decides; no other client hears of it" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try clickClose(&t, t.wb);
    const first = (try t.b.last(.close)).serial;
    try expectEqual(@as(u32, 1), t.b.log.items[t.b.log.items.len - 1].object);
    try expectEqual(@as(usize, 0), t.a.count(.close));
    try expect(t.w.comp.focused == t.wb);
    // Unanswered, more clicks do not ask again; answered, the next one does.
    try t.w.tap(btn_left);
    try expectEqual(@as(usize, 1), t.b.count(.close));
    try t.b.send(1, .{ .ack_close = .{ .serial = first } });
    try t.w.tap(btn_left);
    try expectEqual(@as(usize, 2), t.b.count(.close));
    try expect((try t.b.last(.close)).serial != first);
    // The client closes when it is ready.
    try expect(t.wb.mapped());
    try t.b.send(1, .{ .ack_close = .{ .serial = (try t.b.last(.close)).serial } });
    try t.b.send(1, .window_destroy);
    try expect(!t.b.closed);
    try expect(t.w.comp.focused == t.wa);
    try t.w.step();
    try t.w.expectWhole();
}

test "close: only a press and a release on the button count" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try overButton(&t, t.wa);
    try t.w.key(btn_left, true);
    try t.w.point(t.wa.x + 20, t.wa.y + 20);
    try t.w.key(btn_left, false);
    // Pressed in the content, released on the button.
    try t.w.key(btn_left, true);
    try overButton(&t, t.wa);
    try t.w.key(btn_left, false);
    // Pressed on one window's button, released on another's.
    try t.w.key(btn_left, true);
    try overButton(&t, t.wb);
    try t.w.key(btn_left, false);
    // Another mouse button.
    try t.w.tap(btn_left + 1);
    try expectEqual(@as(usize, 0), t.a.count(.close) + t.b.count(.close));
}

test "close: a client that does not answer is marked, and the next click ends it alone" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try clickClose(&t, t.wb);
    try wait(&t, 5 * s_ns - 1);
    try expect(!t.wb.unresponsive);
    try wait(&t, 2);
    try expect(t.wb.unresponsive);
    try t.w.step();
    try t.w.expectWhole();
    // Marking it is all time does: ending it is the user's decision.
    try wait(&t, 3600 * s_ns);
    try expect(!t.b.closed);
    try t.w.tap(btn_left);
    try expectEqual(.closed_by_user, try t.b.refusal());
    try expect(!t.a.closed and t.wa.mapped());
    try expect(t.w.comp.focused == t.wa);
    try t.w.step();
    try t.w.expectWhole();
}

test "close: a late answer clears the mark, and the next click asks again" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try clickClose(&t, t.wb);
    try wait(&t, 6 * s_ns);
    try expect(t.wb.unresponsive);
    try t.b.send(1, .{ .ack_close = .{ .serial = (try t.b.last(.close)).serial } });
    try expect(!t.wb.unresponsive);
    try t.w.tap(btn_left);
    try expect(!t.b.closed);
    try expectEqual(@as(usize, 2), t.b.count(.close));
}

test "close: a client that answered is never ended for staying open" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    for (0..5) |_| {
        try clickClose(&t, t.wb);
        try t.b.send(1, .{ .ack_close = .{ .serial = (try t.b.last(.close)).serial } });
        try wait(&t, 600 * s_ns);
    }
    try expect(!t.b.closed and !t.wb.unresponsive);
}

test "close: holding the button ends even a client that answers, after a warning" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try overButton(&t, t.wb);
    // Sliding off starts the count again.
    try t.w.key(btn_left, true);
    try wait(&t, 2 * s_ns);
    try expect(t.w.comp.grab.close.warned);
    try t.w.point(t.wb.x + 9, t.wb.y + 9);
    try wait(&t, 10 * s_ns);
    try expect(!t.b.closed);
    try overButton(&t, t.wb);
    try wait(&t, 3 * s_ns - 1);
    try expect(!t.b.closed);
    try t.w.expectWhole();
    try wait(&t, 1);
    try expectEqual(.closed_by_user, try t.b.refusal());
    try t.w.key(btn_left, false);
    try expect(!t.a.closed);
}

test "close: one client can neither close another's window nor answer for it" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const third = try t.w.peer();
    _ = try t.a.window(2, 60, 60, red);
    try clickClose(&t, t.wa);
    const serial = (try t.a.last(.close)).serial;
    // Window 2 exists, but it is `a`'s.
    try t.b.send(2, .window_destroy);
    try expectEqual(.not_owned, try t.b.refusal());
    try third.send(0, .{ .window_create = .{ .new_id = 1 } });
    // Its own window 1, `a`'s serial.
    try third.send(1, .{ .ack_close = .{ .serial = serial } });
    try expectEqual(.bad_close_serial, try third.refusal());
    try expect(t.wa.mapped() and !t.a.closed);
    try expectEqual(serial, t.wa.close_serial);
}

test "close: an answer nobody asked for, or given twice, is refused" {
    inline for (.{ false, true }) |twice| {
        var t: Two = undefined;
        try t.init();
        defer t.w.deinit();
        var serial: u32 = 0;
        if (twice) {
            try clickClose(&t, t.wb);
            serial = (try t.b.last(.close)).serial;
            try t.b.send(1, .{ .ack_close = .{ .serial = serial } });
            try expect(!t.b.closed);
        }
        try t.b.send(1, .{ .ack_close = .{ .serial = serial } });
        try expectEqual(.bad_close_serial, try t.b.refusal());
    }
}

test "close: a version 1 client is sent nothing it does not know; a second click ends it" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const old = try t.w.connect();
    try old.send(0, .{ .hello = .{ .protocol_version = 1, .client_name = "old" } });
    const win = try old.window(1, 100, 80, blue);
    try t.w.step();
    const n = old.log.items.len;
    win.x = 100;
    win.y = 300;
    t.w.comp.outputResized();
    try clickClose(&t, win);
    for (old.log.items[n..]) |e| try expect(e.op != .close);
    try expect(win.unresponsive and !old.closed);
    try t.w.tap(btn_left);
    try expectEqual(.closed_by_user, try old.refusal());
}

test "close: a window that goes while its button is held leaves nothing behind" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try overButton(&t, t.wb);
    try t.w.key(btn_left, true);
    try t.b.send(1, .window_destroy);
    try wait(&t, 10 * s_ns);
    try expect(!t.b.closed);
    try t.w.key(btn_left, false);
    try expectEqual(@as(usize, 0), t.b.count(.close));
    try t.w.step();
    try expectEqual(@as(?u64, null), t.w.comp.deadline());
}

// ---- clipboard ----------------------------------------------------------------------------

const text_plain = [_][]const u8{"text/plain"};

test "clipboard: the focused client copies and another pastes through a pipe" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const mimes = [_][]const u8{ "text/plain", "text/html" };
    try t.a.send(0, .{ .clipboard_offer = .{ .serial = try t.press(t.a), .mime_types = &mimes } });
    // The background client is not told.
    try expectEqual(@as(usize, 0), t.b.count(.selection));
    try t.w.click(t.wb.x + 5, t.wb.y + 5);
    try expectEqual(@as(usize, 2), (try t.b.last(.selection)).mime_types.len);
    const pipe = try t.w.plat.file(1);
    const fd = try t.w.plat.fdFor(pipe);
    try t.b.sendFd(0, .{ .clipboard_request = .{ .serial = try pastes(&t, t.b), .mime = "text/html" } }, &.{fd});
    try testing.expectEqualStrings("text/html", (try t.a.last(.clipboard_send)).mime);
    try expectEqual(@as(usize, 0), t.b.count(.clipboard_send));
}

/// Ctrl+V in `c`'s window: the serial it got with it.
fn pastes(t: *Two, c: *Peer) !u32 {
    try t.w.key(zcomp.keymap.key.left_ctrl, true);
    try t.w.key(47, true);
    const serial = (try c.last(.key)).serial;
    try t.w.key(47, false);
    try t.w.key(zcomp.keymap.key.left_ctrl, false);
    return serial;
}

/// `c` asks for the clipboard with `serial`; whether the owner was asked for it. Either way
/// zcomp keeps no copy of the pipe, so a refused reader sees the end of it at once.
fn asks(t: *Two, c: *Peer, owner: *Peer, serial: u32, mime: []const u8) !bool {
    const n = owner.count(.clipboard_send);
    const pipe = try t.w.plat.file(1);
    try c.sendFd(0, .{ .clipboard_request = .{ .serial = serial, .mime = mime } }, &.{try t.w.plat.fdFor(pipe)});
    try expectEqual(@as(usize, 0), t.w.plat.openFds());
    return owner.count(.clipboard_send) > n;
}

test "clipboard: a background client can neither read nor set it, whatever serial it gives" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    // `b` had the focus once, and still knows its own serial.
    try t.focusB();
    const old = try t.press(t.b);
    try t.w.click(t.wa.x + 5, t.wa.y + 5);
    const mine = try t.press(t.a);
    try t.a.send(0, .{ .clipboard_offer = .{ .serial = mine, .mime_types = &text_plain } });
    for ([_]u32{ 0, old, mine, mine + 1 }) |s| {
        try expect(!try asks(&t, t.b, t.a, s, "text/plain"));
        try t.b.send(0, .{ .clipboard_offer = .{ .serial = s, .mime_types = &.{"text/evil"} } });
        try expect(t.w.comp.clip_owner == t.a.client);
    }
    try expect(!t.b.closed);
}

test "clipboard: the focused client too needs the serial of a recent key or button of its own" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const good = try t.press(t.a);
    try t.w.point(t.wa.x + 5, t.wa.y + 5);
    const hover = (try t.a.last(.pointer_enter)).serial;
    for ([_]u32{ 0, hover, good + 1000 }) |s| {
        try t.a.send(0, .{ .clipboard_offer = .{ .serial = s, .mime_types = &text_plain } });
        try expect(t.w.comp.clip_owner == null);
    }
    t.w.now += 6 * std.time.ns_per_s;
    try t.a.send(0, .{ .clipboard_offer = .{ .serial = good, .mime_types = &text_plain } });
    try expect(t.w.comp.clip_owner == null);
    const fresh = try t.press(t.a);
    try t.a.send(0, .{ .clipboard_offer = .{ .serial = fresh, .mime_types = &text_plain } });
    try expect(t.w.comp.clip_owner == t.a.client);
    // A type that is not on offer is not asked for.
    const paste = try pastes(&t, t.a);
    try expect(!try asks(&t, t.a, t.a, paste, "text/html"));
    try expect(try asks(&t, t.a, t.a, paste, "text/plain"));
}

test "clipboard: it is read only when the user pastes, once, and only by whom they paste into" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.a.send(0, .{ .clipboard_offer = .{ .serial = try t.press(t.a), .mime_types = &text_plain } });
    try t.focusB();
    const k = zcomp.keymap.key;
    const v = 47;
    const insert = 110;
    const c = 46;
    // What the user holds, the key, and whether that is pasting.
    const Case = struct { []const u16, u16, bool };
    for ([_]Case{
        .{ &.{}, v, false },
        .{ &.{}, insert, false },
        .{ &.{k.left_shift}, v, false },
        .{ &.{k.left_ctrl}, c, false },
        .{ &.{ k.left_ctrl, k.left_alt }, v, false },
        .{ &.{ k.left_ctrl, k.left_meta }, v, false },
        .{ &.{ k.left_ctrl, k.left_shift }, insert, false },
        .{ &.{k.left_ctrl}, v, true },
        .{ &.{k.right_ctrl}, v, true },
        .{ &.{ k.left_ctrl, k.left_shift }, v, true },
        .{ &.{k.left_shift}, insert, true },
    }) |case| {
        for (case[0]) |held| try t.w.key(held, true);
        try t.w.key(case[1], true);
        const serial = (try t.b.last(.key)).serial;
        try expectEqual(case[2], try asks(&t, t.b, t.a, serial, "text/plain"));
        // Once.
        try expect(!try asks(&t, t.b, t.a, serial, "text/plain"));
        try t.w.key(case[1], false);
        for (case[0]) |held| try t.w.key(held, false);
    }
    // A button is no paste, nor is another serial than that of the key.
    try t.w.click(t.wb.x + 5, t.wb.y + 5);
    try expect(!try asks(&t, t.b, t.a, (try t.b.last(.pointer_button)).serial, "text/plain"));
    const s = try pastes(&t, t.b);
    try expect(!try asks(&t, t.b, t.a, (try t.b.last(.key)).serial, "text/plain"));
    try expect(!try asks(&t, t.b, t.a, s + 1, "text/plain"));
    // Another client with that serial; the right one after the focus has gone; too late.
    try expect(!try asks(&t, t.a, t.a, s, "text/plain"));
    try t.w.click(t.wa.x + 5, t.wa.y + 5);
    try expect(!try asks(&t, t.b, t.a, s, "text/plain"));
    try t.focusB();
    const late = try pastes(&t, t.b);
    t.w.now += t.w.comp.opts.serial_lifetime_ns + 1;
    try expect(!try asks(&t, t.b, t.a, late, "text/plain"));
    // Nor the serial that nobody has.
    t.w.comp.paste = 0;
    try expect(!try asks(&t, t.b, t.a, 0, "text/plain"));
}

test "clipboard: it goes with its owner" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    try t.a.send(0, .{ .clipboard_offer = .{ .serial = try t.press(t.a), .mime_types = &text_plain } });
    try t.focusB();
    try t.a.raw("bye", &.{});
    try expect(t.a.closed);
    try expectEqual(@as(usize, 0), (try t.b.last(.selection)).mime_types.len);
    const pipe = try t.w.plat.file(1);
    try t.b.sendFd(0, .{ .clipboard_request = .{ .serial = try pastes(&t, t.b), .mime = "text/plain" } }, &.{try t.w.plat.fdFor(pipe)});
    try expectEqual(@as(usize, 0), t.w.plat.openFds());
}

// ---- cursor -------------------------------------------------------------------------------

test "cursor: a client sets it only while the pointer is over its window, and it reverts" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    const f = try t.b.createBuffer(9, 16, 16, .argb8888);
    @memset(f.pixels(), blue);
    const arrow = t.w.mem.cursor.?.pixels[0];
    // The pointer is not over `b`; its focus would not matter either.
    try t.w.point(t.wa.x + 5, t.wa.y + 5);
    try t.b.send(0, .{ .set_cursor = .{ .buffer = 9, .hot_x = 3, .hot_y = 4 } });
    try t.w.step();
    try expectEqual(arrow, t.w.mem.cursor.?.pixels[0]);
    try t.w.point(t.wb.x + 5, t.wb.y + 5);
    try t.b.send(0, .{ .set_cursor = .{ .buffer = 9, .hot_x = 3, .hot_y = 4 } });
    const frames = t.w.comp.frames;
    try t.w.step();
    try expectEqual(blue, t.w.mem.cursor.?.pixels[0]);
    try expect(t.w.mem.cursor.?.hot_x == 3 and t.w.mem.cursor.?.hot_y == 4);
    try expect(t.w.mem.cursor_x == t.wb.x + 5);
    // The image was copied, so the buffer is free; and no window was repainted.
    try expectEqual(@as(usize, 1), t.b.count(.buffer_release));
    try expectEqual(frames, t.w.comp.frames);
    try t.b.send(0, .{ .set_cursor = .{ .buffer = 0, .hot_x = 0, .hot_y = 0 } });
    try t.w.step();
    try expect(t.w.mem.cursor == null);
    try t.w.point(t.wa.x + 5, t.wa.y + 5);
    try t.w.step();
    try expectEqual(arrow, t.w.mem.cursor.?.pixels[0]);
}

test "cursor: an image over 64x64 or a hotspot outside it is refused" {
    const cases = [_]struct { dim: u32, hot: i32 }{ .{ .dim = 65, .hot = 0 }, .{ .dim = 16, .hot = 16 }, .{ .dim = 16, .hot = -1 } };
    for (cases) |k| {
        var t: Two = undefined;
        try t.init();
        defer t.w.deinit();
        _ = try t.b.createBuffer(9, k.dim, k.dim, .argb8888);
        try t.w.point(t.wb.x + 5, t.wb.y + 5);
        try t.b.send(0, .{ .set_cursor = .{ .buffer = 9, .hot_x = k.hot, .hot_y = 0 } });
        try expectEqual(.size_too_large, try t.b.refusal());
    }
}

// ---- limits -------------------------------------------------------------------------------

test "limits: too many windows or buffers disconnects" {
    var w: World = undefined;
    try w.init(.{ .limits = .{ .objects = .{ .max_windows = 3, .max_buffers = 3 } } });
    defer w.deinit();
    const c = try w.peer();
    for (1..4) |i| try c.send(0, .{ .window_create = .{ .new_id = @intCast(i) } });
    try expect(!c.closed);
    try c.send(0, .{ .window_create = .{ .new_id = 4 } });
    try expectEqual(.limit_exceeded, try c.refusal());
    try expectEqual(@as(usize, 0), w.comp.stack.items.len);
    const d = try w.peer();
    for (1..4) |i| _ = try d.createBuffer(@intCast(i), 8, 8, .argb8888);
    try expect(!d.closed);
    _ = try d.createBuffer(4, 8, 8, .argb8888);
    try expectEqual(.limit_exceeded, try d.refusal());
    try expectEqual(@as(usize, 0), w.plat.maps);
}

test "limits: mapped bytes are counted in whole pages, per client, and given back" {
    var w: World = undefined;
    try w.init(.{ .limits = .{ .mapped_bytes = 4 * 4096 } });
    defer w.deinit();
    const c = try w.peer();
    // 4 bytes that straddle nothing still map a page.
    for (1..4) |i| _ = try c.createBuffer(@intCast(i), 1, 1, .argb8888);
    try c.send(1, .buffer_destroy);
    _ = try c.createBuffer(5, 32, 64, .argb8888); // two pages
    try expect(!c.closed);
    const other = try w.peer();
    _ = try other.createBuffer(1, 64, 64, .argb8888); // four pages, its own allowance
    try expect(!other.closed);
    _ = try c.createBuffer(6, 1, 1, .argb8888);
    try expectEqual(.mapped_bytes_exceeded, try c.refusal());
    try expect(!other.closed);
}

test "limits: destroying a buffer that is still shown does not free its allowance" {
    var w: World = undefined;
    try w.init(.{ .limits = .{ .mapped_bytes = 12 * 4096 } });
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 64, 64, red); // four pages
    try c.send(101, .buffer_destroy);
    _ = try c.window(2, 64, 64, red);
    try c.send(102, .buffer_destroy);
    _ = try c.window(3, 64, 64, red);
    try c.send(103, .buffer_destroy);
    try expect(!c.closed);
    _ = try c.createBuffer(9, 1, 1, .argb8888);
    try expectEqual(.mapped_bytes_exceeded, try c.refusal());
}

test "limits: the message rate disconnects a flood and leaves a steady client alone" {
    var w: World = undefined;
    try w.init(.{ .limits = .{ .message_rate = 100, .message_burst = 50 } });
    defer w.deinit();
    const steady = try w.peer();
    try steady.send(0, .{ .window_create = .{ .new_id = 1 } });
    for (0..500) |_| {
        w.now += 10 * world.ms;
        try steady.send(1, .{ .set_title = .{ .title = "t" } });
    }
    try expect(!steady.closed);
    const flood = try w.peer();
    try flood.send(0, .{ .window_create = .{ .new_id = 1 } });
    for (0..48) |_| try flood.send(1, .{ .set_title = .{ .title = "t" } });
    try expect(!flood.closed);
    try flood.send(1, .{ .set_title = .{ .title = "t" } });
    try expectEqual(.message_rate_exceeded, try flood.refusal());
    try expect(!steady.closed);
}

test "limits: connections are bounded" {
    var w: World = undefined;
    try w.init(.{ .limits = .{ .max_clients = 2 } });
    defer w.deinit();
    const c = try w.peer();
    _ = try w.peer();
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    try testing.expectError(error.TooManyClients, w.comp.addClient(pair.transport(1), 9, world.uid, w.now));
    try c.raw("x", &.{});
    try expect(c.closed);
    _ = try w.peer();
}

test "limits: one client's messages are handled a turn at a time" {
    var w: World = undefined;
    try setup(&w);
    defer w.deinit();
    const c = try w.peer();
    try c.send(0, .{ .window_create = .{ .new_id = 1 } });
    var buf: [64]u8 = undefined;
    const m = try commitMessage(&buf, 1);
    for (0..100) |_| try c.pair.transport(0).send(m, &.{});
    w.comp.clientReadable(c.client.?, w.now);
    try expectEqual(@as(usize, 36), c.pair.ends[1].inbox.items.len);
}

/// A transport that takes nothing until told to.
const Stuck = struct {
    inner: zwp.Transport,
    open: bool = false,

    fn transport(s: *Stuck) zwp.Transport {
        return .{ .ptr = s, .vtable = &.{ .send = send, .recv = recv } };
    }
    fn send(ptr: *anyopaque, bytes: []const u8, fds: []const zwp.Fd) zwp.transport.SendError!void {
        const s: *Stuck = @ptrCast(@alignCast(ptr));
        if (!s.open) return error.WouldBlock;
        return s.inner.send(bytes, fds);
    }
    fn recv(ptr: *anyopaque, buf: []u8, fds: []zwp.Fd) zwp.transport.RecvError!zwp.transport.Received {
        const s: *Stuck = @ptrCast(@alignCast(ptr));
        return s.inner.recv(buf, fds);
    }
};

test "limits: a client that does not read is queued for, motion merged, then disconnected" {
    var t: Two = undefined;
    try t.init();
    defer t.w.deinit();
    var stuck = Stuck{ .inner = t.a.client.?.conn };
    t.a.client.?.conn = stuck.transport();
    try t.w.point(t.wa.x + 1, t.wa.y + 1);
    for (0..2000) |i| try t.w.point(t.wa.x + 1 + @as(i32, @intCast(i % 100)), t.wa.y + 20);
    try expect(!t.a.closed);
    try expectEqual(@as(usize, 2), t.a.client.?.out.items.len);
    try expect(zcomp.compositor.Compositor.wantsWrite(t.a.client.?));
    // Room again: what waited arrives, in order, the newest position last.
    stuck.open = true;
    t.w.comp.clientWritable(t.a.client.?);
    try t.w.settle();
    try expectEqual(@as(usize, 2), t.a.log.items.len);
    try expect(t.a.log.items[0].op == .pointer_enter);
    try expectEqual(@as(i32, 100), (try t.a.last(.pointer_motion)).x >> 8);
    stuck.open = false;
    for (0..300) |_| try t.w.tap(key_a);
    try expect(t.a.closed);
    try expect(t.w.comp.focused == t.wb);
}

// ---- what is not provided -------------------------------------------------------------------

test "not provided: no request reads the screen, grabs keys or names another client's window" {
    // The whole request set. A new opcode must be weighed against §3.2 here first.
    // `panel_activate` does name another client's window: only the panel may, by a number the
    // compositor told it, right after the user clicked there ("panel:" below).
    const allowed = [_][]const u8{
        "hello",        "window_create", "window_destroy",  "set_title",       "set_min_size",      "set_max_size",
        "buffer_create", "buffer_destroy", "attach",        "damage",          "commit",            "ack_configure",
        "request_raise", "clipboard_offer", "clipboard_request", "set_cursor", "ack_close",
        "panel_dock",    "panel_activate", "panel_launch",  "launch",
        // Closing is asked of the windows, for the panel alone; one is ended only when the compositor has just said that it
        // does not answer ("leaving:" below).
        "panel_shape",   "close_state",    "panel_close_all", "panel_keep", "panel_end_window",
    };
    var n: usize = 0;
    var v: u32 = 0;
    while (v <= 0xffff) : (v += 1) {
        const op = p.requestOp(@intCast(v)) orelse continue;
        try testing.expectEqualStrings(allowed[n], @tagName(op));
        n += 1;
    }
    try expectEqual(allowed.len, n);
}

// ---- the panel -----------------------------------------------------------------------------

pub const bar = 30;

/// A panel, docked, and two ordinary clients with a window each; `b`'s has the keyboard.
pub const Desk = struct {
    w: World,
    panel: *Peer,
    a: *Peer,
    b: *Peer,

    pub fn init(t: *Desk) !void {
        try t.w.init(.{});
        t.panel = try t.w.panelPeer();
        try t.panel.hello();
        try t.panel.send(0, .{ .window_create = .{ .new_id = 1 } });
        try expectEqual(@as(usize, 0), t.panel.count(.configure));
        try t.dock(bar);
        try t.panel.ackCommit(1, 640, bar);
        t.a = try t.w.peer();
        _ = try t.a.window(1, 200, 100, red);
        t.b = try t.w.peer();
        _ = try t.b.window(1, 200, 100, red);
        try t.a.send(1, .{ .set_title = .{ .title = "A" } });
        try t.b.send(1, .{ .set_title = .{ .title = "B" } });
        try t.click(t.b);
        for (0..8) |_| try t.w.step();
    }

    pub fn dock(t: *Desk, height: u32) !void {
        try t.panel.send(1, .{ .panel_dock = .{ .reserve = bar, .height = height } });
    }

    fn click(t: *Desk, c: *Peer) !void {
        const win = c.win(1);
        try t.w.click(win.x + 5, win.y + 5);
    }

    /// The number the panel was told for the window with this title.
    pub fn number(t: *Desk, title: []const u8) !u32 {
        var i = t.panel.log.items.len;
        while (i > 0) {
            i -= 1;
            const e = t.panel.log.items[i];
            if (e.op != .panel_window) continue;
            const d = try zwp.decodeEvent(e.bytes, 0, &t.panel.scratch);
            if (std.mem.eql(u8, d.body.panel_window.title, title)) return d.body.panel_window.window;
        }
        return error.NotTold;
    }

    /// The panel's own click: its serial, as it reached the panel.
    pub fn clickBar(t: *Desk) !u32 {
        try t.w.click(320, 480 - bar / 2);
        return (try t.panel.last(.pointer_button)).serial;
    }
};

test "panel: anybody else who asks for its place or names another's window is refused" {
    for ([_]bool{ true, false }) |docks| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        // With a click of its own, just now, and a number that is right.
        const serial = (try t.b.last(.pointer_button)).serial;
        if (docks) try t.b.send(1, .{ .panel_dock = .{ .reserve = bar, .height = 0 } }) else try t.b.send(0, .{ .panel_activate = .{ .window = try t.number("A"), .serial = serial } });
        try expectEqual(.not_panel, try t.b.refusal());
        try expect(!t.panel.closed and !t.a.closed);
        try expectEqual(@as(usize, 0), t.a.count(.panel_window) + t.a.count(.panel_window_gone) + t.b.count(.panel_window) + t.b.count(.panel_window_gone));
    }
}

test "panel: where there is none, nobody can make themselves it" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    try c.send(0, .{ .window_create = .{ .new_id = 1 } });
    try c.send(1, .{ .panel_dock = .{ .reserve = bar, .height = 0 } });
    try expectEqual(.not_panel, try c.refusal());
    try expect(w.comp.dock == null);
}

test "activate: a window by its number, but no panel and none that shows nothing" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const comp = &t.w.comp;
    const a = t.a.win(1);
    const b = t.b.win(1);
    try expect(comp.focused == b);
    t.a.clear();
    t.b.clear();
    try expect(comp.activate(a.number));
    try t.w.step();
    try expect(comp.focused == a);
    // Above the other, and under the panel.
    try expectEqual(a, comp.stack.items[comp.stack.items.len - 2]);
    try expect(t.a.count(.focus_in) == 1 and t.b.count(.focus_out) == 1);
    try t.w.expectWhole();
    // Once more changes nothing.
    try expect(comp.activate(a.number));
    try t.w.step();
    try expect(comp.focused == a and t.a.count(.focus_in) == 1);

    try t.b.send(0, .{ .window_create = .{ .new_id = 9 } });
    for ([_]u32{ 0, t.panel.win(1).number, t.b.win(9).number, 99999 }) |n| try expect(!comp.activate(n));
    try expect(comp.focused == a);
}

test "activate: the number of a window that has ended is no other window's" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const comp = &t.w.comp;
    const ended = t.a.win(1).number;
    try t.a.send(1, .window_destroy);
    _ = try t.a.window(2, 40, 40, red);
    try t.click(t.b);
    try expect(t.a.win(2).number != ended);
    try expect(!comp.activate(ended));
    try expect(comp.focused == t.b.win(1));
    // After the last number there is no 0, and none that is taken.
    comp.numbers = std.math.maxInt(u32);
    const c = try t.w.peer();
    _ = try c.window(1, 40, 40, red);
    const n = c.win(1).number;
    try expect(n != 0);
    for (comp.stack.items) |w| try expect(w == c.win(1) or w.number != n);
}

test "describe: a program writes what its window shows, and nobody waits for it" {
    const zui = @import("zui");
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    var notes: @import("zcomp_demo").Notes = undefined;
    try notes.init(testing.allocator);
    defer notes.deinit();
    const quit = false;
    const g = try w.launch(&notes.ui, notes.options(), &quit);
    const number = g.client.windows.get(1).?.number;
    const fds = w.plat.openFds();

    const f = try w.plat.file(zui.elements.size);
    const h: *const zui.elements.Header = @ptrCast(f.bytes);
    try expect(w.comp.describe(number, try w.plat.fdFor(f)));
    // The compositor has sent it on, and that is all it does.
    try expectEqual(.asked, h.state);
    try w.run();
    const r = try zui.elements.Reader.init(f.bytes[0..zui.elements.size]);
    var found = false;
    for (0..r.count) |i| {
        const e = try r.get(@intCast(i), 360, 260);
        found = found or (e.role == .field and std.mem.eql(u8, e.name, "New note"));
    }
    try expect(found);
    // Memory that can still shrink, or of another size, is left alone.
    for ([_]bool{ true, false }) |sealed| {
        const bad = try w.plat.file(if (sealed) 4096 else zui.elements.size);
        bad.sealed = sealed;
        try expect(w.comp.describe(number, try w.plat.fdFor(bad)));
        try w.run();
        try expectEqual(0, std.mem.bytesToValue(u32, bad.bytes[0..4]));
        try expect(!g.exited);
    }
    try expect(!w.comp.describe(99999, try w.plat.fdFor(f)));
    try expectEqual(fds, w.plat.openFds());

    // While a frame is on its way what changed is not drawn, and not told: only after it is.
    // Two who ask are both answered.
    const one = try w.plat.file(zui.elements.size);
    const two = try w.plat.file(zui.elements.size);
    try expect(notes.ui.dirty.isEmpty());
    g.app.frame_pending = true;
    notes.ui.relayout();
    for ([_]@TypeOf(one){ one, two }) |x| try expect(w.comp.describe(number, try w.plat.fdFor(x)));
    try g.app.turn();
    for ([_]@TypeOf(one){ one, two }) |x| try expectEqual(0, std.mem.bytesToValue(u32, x.bytes[0..4]));
    g.app.frame_pending = false;
    try w.run();
    for ([_]@TypeOf(one){ one, two }) |x| _ = try zui.elements.Reader.init(x.bytes[0..zui.elements.size]);
    // More than are kept at once: closed, not lost.
    g.app.frame_pending = true;
    notes.ui.relayout();
    for (0..6) |_| try expect(w.comp.describe(number, try w.plat.fdFor(one)));
    try g.app.turn();
    g.app.frame_pending = false;
    try w.run();
    try expectEqual(fds, w.plat.openFds());
}

test "describe: only a client whose version has it, and a window that shows something" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const f = try w.plat.file(4096);
    for ([_]u32{ 5, 6 }) |version| {
        const c = try w.connect();
        try c.send(0, .{ .hello = .{ .protocol_version = version, .client_name = "x" } });
        try c.send(0, .{ .window_create = .{ .new_id = 9 } });
        try expect(!w.comp.describe(c.win(9).number, try w.plat.fdFor(f)));
        const win = try c.window(1, 40, 40, red);
        try expectEqual(version == 6, win.tells());
        try expectEqual(version == 6, w.comp.describe(win.number, try w.plat.fdFor(f)));
        try w.step();
        try expectEqual(@as(usize, version - 5), c.count(.describe));
        // Minimised it shows nobody anything, until it is back.
        try expect(w.comp.activate(win.number));
        try w.key(key.left_meta, true);
        try w.tap(key.down);
        try w.key(key.left_meta, false);
        try expect(win.hidden);
        try expect(!w.comp.describe(win.number, try w.plat.fdFor(f)));
        try w.step();
        try expectEqual(@as(usize, version - 5), c.count(.describe));
        try expect(w.comp.activate(win.number));
        try expectEqual(version == 6, w.comp.describe(win.number, try w.plat.fdFor(f)));
        try expect(!c.closed);
    }
}

test "activate: a program that was being started does not take the keyboard from it" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try t.panel.send(0, .{ .panel_launch = .{ .pid = 77, .serial = try choose(&t) } });
    try expect(t.w.comp.launch != null);
    try expect(t.w.comp.activate(t.a.win(1).number));
    _ = try program(&t, 77);
    try expect(t.w.comp.focused == t.a.win(1));
}

test "panel: one at a time, none in a kiosk, and one window" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try testing.expectError(error.NoPanelHere, t.w.panelPeer());
    try t.panel.send(0, .{ .window_create = .{ .new_id = 2 } });
    try t.panel.send(2, .{ .panel_dock = .{ .reserve = bar, .height = 0 } });
    try expectEqual(.not_panel, try t.panel.refusal());
    // The screen is whole again, and another may take the place.
    try expect(t.w.comp.dock == null and t.w.comp.panel == null);
    try t.w.step();
    try t.w.expectWhole();
    const again = try t.w.panelPeer();
    try again.hello();
    try t.w.step();
    try expectEqual(@as(usize, 2), again.count(.panel_window));

    var k: World = undefined;
    try k.init(.{ .kiosk = true });
    defer k.deinit();
    try testing.expectError(error.NoPanelHere, k.panelPeer());
}

test "panel: along the bottom, as wide as the output, over the others, with no frame" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const c = try t.panel.last(.configure);
    try expect(c.width == 640 and c.height == bar);
    const win = t.panel.win(1);
    try expect(win.x == 0 and win.y == 480 - bar);
    // Raising another does not cover it, nor does a window dragged down.
    const a = t.a.win(1);
    try t.w.point(a.x + 20, a.y - 10);
    try t.w.key(btn_left, true);
    try t.w.point(320, 479);
    try t.w.key(btn_left, false);
    try t.w.step();
    try expectEqual(win, t.w.comp.stack.items[t.w.comp.stack.items.len - 1]);
    // Its title bar is still there to be grabbed.
    try expect(a.y <= 480 - bar);
    try t.w.expectWhole();
    // Nothing around the panel to resize it by, and no close button on it.
    t.panel.clear();
    for ([_]i32{ 480 - bar - 2, 480 - bar }) |y| for ([_]i32{ 300, 600 }) |x| {
        try t.w.point(x, y);
        try t.w.key(btn_left, true);
        try t.w.point(x, 300);
        try t.w.key(btn_left, false);
    };
    try expect(win.y == 480 - bar and win.want == null);
    try expectEqual(@as(usize, 0), t.panel.count(.configure) + t.panel.count(.close));
    // A smaller output takes it along.
    try t.w.mem.scanout.resize(400, 300);
    t.w.comp.outputResized();
    try t.w.settle();
    const less = try t.panel.last(.configure);
    try expect(less.width == 400 and less.height == bar);
    try t.panel.ackCommit(1, 400, bar);
    try expect(win.y == 300 - bar);
    try t.w.step();
    try t.w.expectWhole();
}

test "panel: a click on it leaves the keyboard where it is, and brings forward what it names" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const a = try t.number("A");
    try expectEqual(t.b.win(1), t.w.comp.focused.?);
    const serial = try t.clickBar();
    try expectEqual(t.b.win(1), t.w.comp.focused.?);
    try t.panel.send(0, .{ .panel_activate = .{ .window = a, .serial = serial } });
    try expectEqual(t.a.win(1), t.w.comp.focused.?);
    try expectEqual(t.a.win(1), t.w.comp.stack.items[1]);
    // Without a click behind it, with an old one, or for a number that is nobody's: nothing.
    const b = try t.number("B");
    for ([_][2]u32{ .{ b, 0 }, .{ b, serial +% 1000 }, .{ 9999, serial }, .{ 0, serial } }) |m| {
        try t.panel.send(0, .{ .panel_activate = .{ .window = m[0], .serial = m[1] } });
        try expectEqual(t.a.win(1), t.w.comp.focused.?);
    }
    t.w.now += 6 * std.time.ns_per_s;
    try t.panel.send(0, .{ .panel_activate = .{ .window = b, .serial = serial } });
    try expectEqual(t.a.win(1), t.w.comp.focused.?);
    try expect(!t.panel.closed);
}

test "panel: with a menu open it has the keyboard, and gives it back" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try t.dock(0);
    const c = try t.panel.last(.configure);
    try expect(c.width == 640 and c.height == 480);
    try t.panel.ackCommit(1, 640, 480);
    try expectEqual(t.panel.win(1), t.w.comp.focused.?);
    // Clicks and keys are the panel's, wherever the pointer is.
    t.w.clearLogs();
    try t.click(t.a);
    try t.w.tap(30);
    try expectEqual(@as(usize, 2), t.panel.count(.pointer_button));
    try expectEqual(@as(usize, 2), t.panel.count(.key));
    try expectEqual(@as(usize, 0), t.a.count(.pointer_button) + t.a.count(.key) + t.b.count(.key));
    // A window that appears meanwhile takes nothing, and is not over it.
    const n = try t.w.peer();
    _ = try n.window(1, 50, 50, red);
    try expectEqual(t.panel.win(1), t.w.comp.focused.?);
    try expectEqual(t.panel.win(1), t.w.comp.stack.items[t.w.comp.stack.items.len - 1]);
    try t.dock(bar);
    try t.panel.ackCommit(1, 640, bar);
    // The one that had it gets it back, and is still over the newcomer.
    try expectEqual(t.b.win(1), t.w.comp.focused.?);
    const stack = t.w.comp.stack.items;
    try expectEqual(t.b.win(1), stack[stack.len - 2]);
    try t.w.step();
    try t.w.expectWhole();
}

test "panel: what a menu borrowed goes back to its owner, however many windows come and go meanwhile" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const open = struct {
        fn f(d: *Desk) !void {
            try d.dock(0);
            try d.panel.ackCommit(1, 640, 480);
        }
    }.f;
    const close = struct {
        fn f(d: *Desk) !void {
            try d.dock(bar);
            try d.panel.ackCommit(1, 640, bar);
        }
    }.f;
    // Its owner's own new window takes it over, as it does without a menu.
    try open(&t);
    _ = try t.b.window(2, 60, 60, red);
    try close(&t);
    try expectEqual(t.b.win(2), t.w.comp.focused.?);
    // The owner goes: the next in line has it, and no newcomer.
    try open(&t);
    try t.b.send(2, .window_destroy);
    const n = try t.w.peer();
    _ = try n.window(1, 50, 50, red);
    try close(&t);
    try expectEqual(t.b.win(1), t.w.comp.focused.?);
    // One that had it, hid and shows itself again is a newcomer too: with a menu open or not.
    try t.click(t.a);
    for ([_]bool{ true, false }) |menu| {
        try t.click(t.b);
        try t.b.send(1, .{ .attach = .{ .buffer = 0 } });
        try t.b.send(1, .commit);
        try expectEqual(t.a.win(1), t.w.comp.focused.?);
        if (menu) try open(&t);
        try t.b.show(1, 101, .{ .x = 0, .y = 0, .width = 200, .height = 100 });
        try expect(t.b.win(1).mapped());
        if (menu) try close(&t);
        try expectEqual(t.a.win(1), t.w.comp.focused.?);
        const order = t.w.comp.stack.items;
        try expectEqual(t.a.win(1), order[order.len - 2]);
        try t.w.step();
        try t.w.expectWhole();
    }
    // Nobody had it: then the first to come does.
    for ([_]*Peer{ t.a, t.b, n }) |c| try c.send(1, .window_destroy);
    try expectEqual(@as(?*zcomp.compositor.Window, null), t.w.comp.focused);
    try open(&t);
    const first = try t.w.peer();
    _ = try first.window(1, 50, 50, red);
    try expectEqual(t.panel.win(1), t.w.comp.focused.?);
    // The panel itself goes, its menu open.
    const late = try t.w.peer();
    _ = try late.window(1, 50, 50, red);
    try t.panel.send(1, .window_destroy);
    try expectEqual(first.win(1), t.w.comp.focused.?);
}

/// A menu's choice by click, as the panel sees it: the serial of the release.
fn choose(t: *Desk) !u32 {
    try t.dock(0);
    try t.panel.ackCommit(1, 640, 480);
    try t.w.click(30, 300);
    const serial = (try t.panel.last(.pointer_button)).serial;
    try t.dock(bar);
    try t.panel.ackCommit(1, 640, bar);
    return serial;
}

/// A program that is process `pid` and shows a window.
fn program(t: *Desk, pid: u32) !*Peer {
    const c = try t.w.connect();
    c.client.?.pid = pid;
    try c.hello();
    _ = try c.window(1, 50, 50, red);
    return c;
}

test "launch: the program the user chose in the panel gets the keyboard, once, and no other does" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const b = t.b.win(1);
    // Nobody said anything of it.
    _ = try program(&t, 70);
    try expectEqual(b, t.w.comp.focused.?);
    try t.panel.send(0, .{ .panel_launch = .{ .pid = 77, .serial = try choose(&t) } });
    // Others meanwhile: another process, one that is not known, and an old one's new window.
    _ = try program(&t, 78);
    _ = try program(&t, 0);
    _ = try t.a.window(2, 40, 40, red);
    try expectEqual(b, t.w.comp.focused.?);
    const c = try program(&t, 77);
    try expectEqual(c.win(1), t.w.comp.focused.?);
    const stack = t.w.comp.stack.items;
    try expectEqual(c.win(1), stack[stack.len - 2]);
    // Used up, though the user has pressed nothing since: the same process has no second one, with
    // another connection or by coming back.
    _ = try program(&t, 77);
    try expectEqual(c.win(1), t.w.comp.focused.?);
    try c.send(1, .{ .attach = .{ .buffer = 0 } });
    try c.send(1, .commit);
    const next = t.w.comp.focused.?;
    try c.show(1, 101, .{ .x = 0, .y = 0, .width = 50, .height = 50 });
    try expect(c.win(1).mapped());
    try expectEqual(next, t.w.comp.focused.?);
    try t.w.step();
    try t.w.expectWhole();
}

test "launch: other windows that open at the same moment, before it, after it or around it, get nothing" {
    for ([_]bool{ false, true }) |menu_open| for (0..3) |order| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        try t.dock(0);
        try t.panel.ackCommit(1, 640, 480);
        try t.w.click(30, 300);
        const serial = (try t.panel.last(.pointer_button)).serial;
        const close = struct {
            fn f(d: *Desk) !void {
                try d.dock(bar);
                try d.panel.ackCommit(1, 640, bar);
            }
        }.f;
        if (!menu_open) try close(&t);
        // Everybody is connected and has a window ready to show before the word is given.
        var peers: [3]*Peer = undefined;
        for (&peers, 0..) |*q, i| {
            q.* = try t.w.connect();
            q.*.client.?.pid = if (i == order) 77 else @intCast(100 + i);
            try q.*.hello();
            try q.*.send(0, .{ .window_create = .{ .new_id = 1 } });
            const f = try q.*.createBuffer(101, 50, 50, .xrgb8888);
            @memset(f.pixels(), red);
            try q.*.ack(1);
        }
        try t.panel.send(0, .{ .panel_launch = .{ .pid = 77, .serial = serial } });
        // All in one go, with no frame in between.
        for (peers) |q| try q.show(1, 101, .{ .x = 0, .y = 0, .width = 50, .height = 50 });
        const chosen = peers[order].win(1);
        if (menu_open) {
            try expectEqual(t.panel.win(1), t.w.comp.focused.?);
            // One more, as the menu closes.
            const last = try program(&t, 200);
            try close(&t);
            try expect(last.win(1).mapped());
        }
        try expectEqual(chosen, t.w.comp.focused.?);
        const stack = t.w.comp.stack.items;
        try expectEqual(chosen, stack[stack.len - 2]);
        for (peers, 0..) |q, i| try expectEqual(@as(usize, if (i == order) 1 else 0), q.count(.focus_in));
        try t.w.step();
        try t.w.expectWhole();
    };
}

test "launch: with the menu still open the keyboard goes to the new program as it closes" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try t.dock(0);
    try t.panel.ackCommit(1, 640, 480);
    try t.w.click(30, 300);
    try t.panel.send(0, .{ .panel_launch = .{ .pid = 77, .serial = (try t.panel.last(.pointer_button)).serial } });
    const c = try program(&t, 77);
    try expectEqual(t.panel.win(1), t.w.comp.focused.?);
    try t.dock(bar);
    try t.panel.ackCommit(1, 640, bar);
    try expectEqual(c.win(1), t.w.comp.focused.?);
}

test "launch: whatever the user presses first ends it, wherever; moving the pointer does not" {
    const Act = enum { key, modifier, menu_key, click_other, click_nothing, click_title, move, late, early_press, unknown_pid, replaced };
    for (std.enums.values(Act)) |act| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        const serial = try choose(&t);
        // Pressed after the choice, before the panel had said it: too late as well.
        if (act == .early_press) try t.w.tap(30);
        try t.panel.send(0, .{ .panel_launch = .{ .pid = if (act == .unknown_pid) 0 else 77, .serial = serial } });
        const b = t.b.win(1);
        switch (act) {
            .key => try t.w.tap(30),
            .modifier => try t.w.tap(zcomp.keymap.key.left_shift),
            .menu_key => try t.w.tap(zcomp.keymap.key.left_meta),
            .click_other => try t.click(t.b),
            .click_nothing => try t.w.click(639, 5),
            .click_title => try t.w.click(b.x + 5, b.y - 5),
            .move => try t.w.point(300, 200),
            .late => t.w.now += t.w.comp.opts.launch_ns + 1,
            .replaced => try t.panel.send(0, .{ .panel_launch = .{ .pid = 79, .serial = serial } }),
            .early_press, .unknown_pid => {},
        }
        const c = try program(&t, if (act == .unknown_pid) 0 else 77);
        try expectEqual(if (act == .move) c.win(1) else b, t.w.comp.focused.?);
        try expect(!t.panel.closed);
    }
}

test "launch: only the panel can say so, and only for what the user did in it just now" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    // For itself, with a serial of its own that is good for other things.
    const own = try program(&t, 70);
    try t.w.click(own.win(1).x + 5, own.win(1).y + 5);
    const serial = (try own.last(.pointer_button)).serial;
    try own.send(0, .{ .panel_launch = .{ .pid = 70, .serial = serial } });
    try expectEqual(zwp.errors.ErrorCode.not_panel, try own.refusal());
    try expect(t.w.comp.launch == null);
    try t.click(t.b);
    const chosen = try choose(&t);
    for ([_]u32{ 0, serial, chosen +% 1, chosen -% 100, chosen +% (1 << 31) }) |s| {
        try t.panel.send(0, .{ .panel_launch = .{ .pid = 77, .serial = s } });
        try expect(t.w.comp.launch == null);
    }
    t.w.now += t.w.comp.opts.serial_lifetime_ns + 1;
    try t.panel.send(0, .{ .panel_launch = .{ .pid = 77, .serial = chosen } });
    try expect(t.w.comp.launch == null);
}

/// `b`, which has the keyboard, is process 60; the serial of the key it just got.
fn chosenIn(t: *Desk) !u32 {
    t.b.client.?.pid = 60;
    try t.click(t.b);
    try t.w.tap(30);
    return (try t.b.last(.key)).serial;
}

/// A program that is process `pid`, a child of `parent`, and shows a window.
fn childOf(t: *Desk, pid: u32, parent: u32) !*Peer {
    const c = try t.w.connect();
    c.client.?.pid = pid;
    c.client.?.parent = parent;
    try c.hello();
    _ = try c.window(1, 50, 50, red);
    return c;
}

test "launch: a child of the window in use gets the keyboard, for its first window alone" {
    for ([_]bool{ true, false }) |by_key| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        var serial = try chosenIn(&t);
        if (!by_key) {
            try t.click(t.b);
            serial = (try t.b.last(.pointer_button)).serial;
        }
        // Without a word it does not.
        _ = try childOf(&t, 70, 60);
        try expectEqual(t.b.win(1), t.w.comp.focused.?);
        try t.b.send(0, .{ .launch = .{ .pid = 77, .serial = serial } });
        // Another child, which was not named.
        _ = try childOf(&t, 78, 60);
        try expectEqual(t.b.win(1), t.w.comp.focused.?);
        const c = try childOf(&t, 77, 60);
        try expectEqual(c.win(1), t.w.comp.focused.?);
        const stack = t.w.comp.stack.items;
        try expectEqual(c.win(1), stack[stack.len - 2]);
        // Used up: with another connection it gets nothing.
        try t.click(t.b);
        _ = try childOf(&t, 77, 60);
        try expectEqual(t.b.win(1), t.w.comp.focused.?);
        try t.w.step();
        try t.w.expectWhole();
    }
}

test "launch: a child that is not one, or not any more, or named wrongly, gets nothing" {
    const Row = enum { named_twice, second_name, strangers_pid, number_reused, key_between, lost_keyboard, closed, late, own_serial_old, others_serial, no_serial, no_focus, no_focus_then, unknown_self, unknown_pid, shown_before };
    for (std.enums.values(Row)) |row| {
        var t: Desk = undefined;
        try t.init();
        defer t.w.deinit();
        const serial = try chosenIn(&t);
        const say = struct {
            fn f(who: *Peer, pid: u32, s: u32) !void {
                try who.send(0, .{ .launch = .{ .pid = pid, .serial = s } });
            }
        }.f;
        var pid: u32 = 77;
        var parent: u32 = 60;
        var old: ?*Peer = null;
        switch (row) {
            .named_twice => {
                // The same child for the same key, after its window has come.
                try say(t.b, 77, serial);
                const first = try childOf(&t, 77, 60);
                try expectEqual(first.win(1), t.w.comp.focused.?);
                try first.send(1, .window_destroy);
                try expectEqual(t.b.win(1), t.w.comp.focused.?);
                try say(t.b, 77, serial);
            },
            .second_name => {
                try say(t.b, 76, serial);
                try say(t.b, 77, serial);
            },
            .strangers_pid => {
                try say(t.b, 77, serial);
                parent = 1;
            },
            .number_reused => {
                // The child is gone, and its number somebody else's child's.
                try say(t.b, 77, serial);
                parent = 61;
            },
            .key_between => {
                try say(t.b, 77, serial);
                try t.w.tap(30);
            },
            .lost_keyboard => {
                try say(t.b, 77, serial);
                try t.b.send(1, .{ .attach = .{ .buffer = 0 } });
                try t.b.send(1, .commit);
            },
            .closed => {
                try say(t.b, 77, serial);
                try t.b.send(0, .{ .panel_activate = .{ .window = 1, .serial = 1 } });
                try expect(t.b.closed);
                try expect(t.w.comp.launch == null);
            },
            .late => {
                try say(t.b, 77, serial);
                t.w.now += t.w.comp.opts.launch_ns + 1;
            },
            .own_serial_old => {
                try t.w.tap(31);
                try say(t.b, 77, serial);
            },
            .others_serial => {
                try t.click(t.a);
                const s = (try t.a.last(.pointer_button)).serial;
                try say(t.b, 77, s);
            },
            .no_serial => try say(t.b, 77, 0),
            .no_focus => {
                // Its own click, but another has the keyboard since, by no press of the user's.
                try t.b.send(1, .{ .attach = .{ .buffer = 0 } });
                try t.b.send(1, .commit);
                try say(t.b, 77, serial);
            },
            .no_focus_then => {
                // Named without the keyboard, which comes back before the child has its window.
                try t.b.send(1, .{ .attach = .{ .buffer = 0 } });
                try t.b.send(1, .commit);
                try t.b.show(1, 101, .{ .x = 0, .y = 0, .width = 200, .height = 100 });
                try expectEqual(t.a.win(1), t.w.comp.focused.?);
                try say(t.b, 77, serial);
                try t.a.send(1, .{ .attach = .{ .buffer = 0 } });
                try t.a.send(1, .commit);
                try expectEqual(t.b.win(1), t.w.comp.focused.?);
            },
            .unknown_self => {
                t.b.client.?.pid = 0;
                parent = 0;
                try say(t.b, 77, serial);
            },
            .unknown_pid => {
                pid = 0;
                try say(t.b, 0, serial);
            },
            .shown_before => {
                old = try childOf(&t, 77, 60);
                try say(t.b, 77, serial);
            },
        }
        const had = t.w.comp.focused.?;
        if (old) |o| _ = try o.window(2, 40, 40, red) else _ = try childOf(&t, pid, parent);
        errdefer std.debug.print("row {s}\n", .{@tagName(row)});
        try expectEqual(had, t.w.comp.focused.?);
        if (row == .second_name) {
            // The first name stands.
            const c = try childOf(&t, 76, 60);
            try expectEqual(c.win(1), t.w.comp.focused.?);
        }
    }
}

test "menu key: tapped by itself it is the panel's; no window sees it; with another key it is a modifier" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const meta = zcomp.keymap.key.left_meta;
    const a = try t.number("A");
    t.w.clearLogs();
    try t.w.tap(meta);
    try expectEqual(@as(usize, 1), t.panel.count(.panel_menu));
    try expectEqual(@as(usize, 0), t.b.count(.key));
    // The serial is an act of the user's in the panel.
    try t.panel.send(0, .{ .panel_activate = .{ .window = a, .serial = (try t.panel.last(.panel_menu)).serial } });
    try expectEqual(t.a.win(1), t.w.comp.focused.?);
    // With another key, or a click, in between.
    t.w.clearLogs();
    try t.w.key(meta, true);
    try t.w.tap(30);
    try expect((try t.a.last(.key)).modifiers.super);
    try t.w.key(meta, false);
    try t.w.key(meta, true);
    try t.click(t.b);
    try t.w.key(meta, false);
    try t.w.key(zcomp.input.btn_left, true);
    try t.w.tap(meta);
    try t.w.key(zcomp.input.btn_left, false);
    // Held for long it does not repeat.
    try t.w.key(meta, true);
    try t.w.tap(30);
    for (0..100) |_| try t.w.step();
    try t.w.key(meta, false);
    try expectEqual(@as(usize, 0), t.panel.count(.panel_menu));
    try expect(!t.w.comp.keys_told.isSet(meta));
    // Where there is no panel it is a key like the others.
    var two: Two = undefined;
    try two.init();
    defer two.w.deinit();
    two.w.clearLogs();
    try two.w.tap(meta);
    try expectEqual(@as(usize, 2), two.a.count(.key) + two.b.count(.key));
}

test "panel: it hears of windows, titles and the keyboard's place, and nobody else does" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try expect((try t.number("A")) != (try t.number("B")));
    // The panel's own window is not on its list.
    try expectEqual(@as(usize, 2), t.w.comp.listed);
    try expect((try t.panel.last(.panel_window)).flags.focused);
    t.w.clearLogs();
    try t.click(t.a);
    for (0..8) |_| try t.w.step();
    // Both changed: one has it, one lost it.
    try expectEqual(@as(usize, 2), t.panel.count(.panel_window));
    // Opening a menu is no change of the keyboard's place.
    t.w.clearLogs();
    try t.dock(0);
    try t.panel.ackCommit(1, 640, 480);
    for (0..8) |_| try t.w.step();
    try expectEqual(@as(usize, 0), t.panel.count(.panel_window));
    const b = t.b.win(1).number;
    try t.b.send(1, .window_destroy);
    for (0..8) |_| try t.w.step();
    try expectEqual(b, (try t.panel.last(.panel_window_gone)).window);
    try expectEqual(@as(usize, 1), t.panel.count(.panel_window_gone));
    // Hidden and shown again is gone and new.
    t.w.clearLogs();
    try t.a.send(1, .{ .attach = .{ .buffer = 0 } });
    try t.a.send(1, .commit);
    for (0..8) |_| try t.w.step();
    try expectEqual(@as(usize, 1), t.panel.count(.panel_window_gone));
    try expectEqual(@as(?u64, null), t.w.comp.deadline());
}

test "panel: a program that does nothing but change its title is told of a few times a second" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    t.w.clearLogs();
    var buf: [16]u8 = undefined;
    const from = t.w.now;
    for (0..200) |i| {
        for (0..10) |j| try t.a.send(1, .{ .set_title = .{ .title = try std.fmt.bufPrint(&buf, "{d}.{d}", .{ i, j }) } });
        try t.w.step();
    }
    const most = (t.w.now - from) / (50 * world.ms) + 1;
    const told = t.panel.count(.panel_window);
    try expect(told > 10 and told <= most);
    for (0..8) |_| try t.w.step();
    try testing.expectEqualStrings("199.9", (try t.panel.last(.panel_window)).title);
}

test "panel: hundreds of windows that come and go do not drown one that is slow to read" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    var stuck = Stuck{ .inner = t.panel.client.?.conn };
    t.panel.client.?.conn = stuck.transport();
    const many = try t.w.peer();
    for (0..40) |round| {
        for (1..31) |i| {
            const id: u32 = @intCast(round * 1000 + i);
            _ = try many.window(id, 8, 8, red);
        }
        for (0..8) |_| try t.w.step();
        for (1..31) |i| {
            try many.send(@intCast(round * 1000 + i), .window_destroy);
            try many.send(@intCast(round * 1000 + i + 100), .buffer_destroy);
        }
        try expect(t.panel.client.?.out.items.len <= 40);
    }
    stuck.open = true;
    for (0..200) |_| {
        t.w.comp.clientWritable(t.panel.client.?);
        try t.w.step();
    }
    try expect(!t.panel.closed);
    try expectEqual(@as(usize, 2), t.w.comp.listed);
    try expectEqual(@as(usize, 0), t.w.comp.gone.items.len);
}

test "panel: one that speaks an older version is told nothing" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const old = try w.panelPeer();
    try old.send(0, .{ .hello = .{ .protocol_version = 2, .client_name = "old" } });
    const a = try w.peer();
    _ = try a.window(1, 50, 50, red);
    for (0..8) |_| try w.step();
    try expectEqual(@as(usize, 0), old.count(.panel_window));
    try expectEqual(@as(?u64, null), w.comp.deadline());
}

test "panel: it hears once whose a window is, and each time one is minimised or comes back" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try expectEqual(@as(usize, 2), t.panel.count(.panel_program));
    const said = try t.panel.last(.panel_program);
    try testing.expectEqualStrings("peer", said.name);
    try expectEqual(t.b.win(1).number, said.window);
    try expectEqual(@as(usize, 0), t.a.count(.panel_program) + t.b.count(.panel_program));
    t.w.clearLogs();
    try t.w.key(key.left_meta, true);
    try t.w.tap(key.down);
    try t.w.key(key.left_meta, false);
    for (0..8) |_| try t.w.step();
    var told = [2]bool{ false, false };
    for (t.panel.log.items) |e| if (e.op == .panel_window) {
        const m = (try zwp.decodeEvent(e.bytes, 0, &t.panel.scratch)).body.panel_window;
        told[@intFromBool(m.window == t.b.win(1).number)] = m.flags.minimised;
    };
    try expect(!told[0] and told[1]);
    try expect(t.w.comp.activate(t.b.win(1).number));
    for (0..8) |_| try t.w.step();
    for (t.panel.log.items) |e| if (e.op == .panel_window) {
        const m = (try zwp.decodeEvent(e.bytes, 0, &t.panel.scratch)).body.panel_window;
        if (m.window == t.b.win(1).number) told[1] = m.flags.minimised;
    };
    try expect(!told[1]);
    try expectEqual(@as(usize, 0), t.panel.count(.panel_program));
}

test "panel: one of version 6 hears neither of programs nor of minimising" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const old = try w.panelPeer();
    try old.send(0, .{ .hello = .{ .protocol_version = 6, .client_name = "old" } });
    try old.send(0, .{ .window_create = .{ .new_id = 1 } });
    const a = try w.peer();
    _ = try a.window(1, 50, 50, red);
    try w.key(key.left_meta, true);
    try w.tap(key.down);
    try w.key(key.left_meta, false);
    for (0..8) |_| try w.step();
    try expect(!a.win(1).shown() and !old.closed);
    try expect(old.count(.panel_window) > 0 and old.count(.panel_program) == 0);
    try expect(!(try old.last(.panel_window)).flags.minimised);
    try expectEqual(@as(?u64, null), w.comp.deadline());
}

test "panel: beside a bar that is smaller than its window, clicks are for what is below, and that is seen" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    const below = t.a.win(1);
    below.x = 0;
    below.y = 480 - 60;
    // Put there by hand: nothing says that it was elsewhere.
    t.w.comp.outputResized();
    try t.click(t.b);
    // Blue all over, so that what is drawn beside the bar would show.
    const f = try t.panel.createBuffer(900, 640, bar, .argb8888);
    @memset(f.pixels(), zr.color.rgb(0x0000ff));
    try t.panel.send(1, .{ .panel_shape = .{ .x = 100, .y = 5, .width = 300, .height = 20 } });
    // Not before the picture that goes with it.
    try expect(t.panel.win(1).shape == null);
    try t.panel.show(1, 900, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    for (0..3) |_| try t.w.step();
    try t.w.expectWhole();
    const front = t.w.mem.scanout.front();
    try expectEqual(zr.color.rgb(0x0000ff), front.get(100, 480 - bar + 5));
    try expectEqual(red, front.get(99, 480 - bar + 5));
    try expectEqual(red, front.get(100, 480 - bar + 4));
    t.w.clearLogs();
    try t.w.click(150, 480 - 15);
    try expectEqual(@as(usize, 0), t.a.count(.pointer_button));
    try t.w.click(50, 480 - 15);
    try expectEqual(@as(usize, 2), t.panel.count(.pointer_button));
    try expectEqual(@as(usize, 2), t.a.count(.pointer_button));
    try expectEqual(below, t.w.comp.focused.?);
    // With a menu open it is all the panel's again.
    try t.dock(0);
    try t.panel.ackCommit(1, 640, 480);
    try t.w.click(50, 480 - 15);
    try expectEqual(@as(usize, 2), t.a.count(.pointer_button));
    try t.dock(bar);
    try t.panel.ackCommit(1, 640, bar);
    try t.panel.send(1, .{ .panel_shape = .{ .x = 0, .y = 0, .width = 0, .height = 0 } });
    try t.panel.show(1, 900, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    for (0..3) |_| try t.w.step();
    try t.w.expectWhole();
    try t.w.click(50, 480 - 15);
    try expectEqual(@as(usize, 2), t.a.count(.pointer_button));
    // Nobody else has one.
    try t.b.send(1, .{ .panel_shape = .{ .x = 0, .y = 0, .width = 1, .height = 1 } });
    try expectEqual(.not_panel, try t.b.refusal());
}

test "panel: a bar that needs more room moves what is maximised, and one that needs less gives it back" {
    var t: Desk = undefined;
    try t.init();
    defer t.w.deinit();
    try t.w.key(key.left_meta, true);
    try t.w.tap(key.up);
    try t.w.key(key.left_meta, false);
    const win = t.b.win(1);
    try t.b.ackCommit(1, win.sent.?.w, win.sent.?.h);
    for ([_]u32{ 92, bar }) |high| {
        try t.panel.send(1, .{ .panel_dock = .{ .reserve = high, .height = high } });
        try t.panel.ackCommit(1, 640, high);
        try t.b.ackCommit(1, win.sent.?.w, win.sent.?.h);
        try expectEqual(@as(i64, 480 - high), t.w.comp.chrome.outer(win.content()).bottom());
        for (0..3) |_| try t.w.step();
        try t.w.expectWhole();
    }
}

// ---- the login screen's mode ---------------------------------------------------------------

test "the locks are what whoever runs it says, and a number pad types digits then" {
    var w: World = undefined;
    try w.init(.{});
    defer w.deinit();
    const c = try w.peer();
    _ = try c.window(1, 200, 100, red);
    for ([_]struct { bool, bool, []const u8, []const u8 }{ .{ false, true, "1", "a" }, .{ true, false, "", "A" } }) |x| {
        w.comp.setLocks(x[0], x[1]);
        c.clear();
        try w.tap(79); // 1 on the pad
        try expectEqual(x[0], (try c.last(.key)).modifiers.caps_lock);
        try expectEqual(x[1], (try c.last(.key)).modifiers.num_lock);
        try testing.expectEqualStrings(x[2], zcomp.keymap.resolve(79, w.comp.keys.modifiers()).text());
        try testing.expectEqualStrings(x[3], zcomp.keymap.resolve(30, w.comp.keys.modifiers()).text());
    }
}

test "kiosk: the first frame has the window, or comes after its time without one" {
    var w: World = undefined;
    try w.init(.{ .kiosk = true });
    defer w.deinit();
    // Nothing is presented before it, and nobody is woken for nothing.
    for (0..50) |_| {
        w.now += 100 * std.time.ns_per_ms;
        w.comp.tick(w.now);
        try expect(w.comp.frames == 0);
        try expect(w.comp.deadline().? > w.now + 10 * std.time.ns_per_s);
    }
    const c = try w.peer();
    _ = try c.window(1, 200, 100, red);
    w.now += std.time.ns_per_s;
    w.comp.tick(w.now);
    try expectEqual(1, w.comp.frames);
    try expectEqual(red, w.mem.scanout.front().get(320, 240));
    // None that is there in time.
    var x: World = undefined;
    try x.init(.{ .kiosk = true });
    defer x.deinit();
    x.comp.tick(x.now);
    try expectEqual(x.now + x.comp.opts.first_window_ns, x.comp.deadline().?);
    x.now = x.comp.deadline().?;
    x.comp.tick(x.now);
    try expectEqual(1, x.comp.frames);
    // A desktop waits for nobody.
    var d: World = undefined;
    try d.init(.{});
    defer d.deinit();
    d.now += std.time.ns_per_s;
    d.comp.tick(d.now);
    try expect(d.comp.frames >= 1);
}

test "kiosk: one client, one window, in the middle, with nothing to move, resize or close" {
    var w: World = undefined;
    try w.init(.{ .kiosk = true });
    defer w.deinit();
    const c = try w.peer();
    const win = try c.window(1, 200, 100, red);
    try expect(win.x == 220 and win.y == 190);
    try w.step();
    c.clear();
    // Drags from just outside every edge, and where a title bar and its button would be.
    for ([_][2]i32{ .{ 219, 240 }, .{ 421, 240 }, .{ 320, 189 }, .{ 320, 291 }, .{ 320, 176 }, .{ 406, 176 } }) |at| {
        try w.point(at[0], at[1]);
        try w.key(btn_left, true);
        try w.point(at[0] + 60, at[1] + 60);
        try w.key(btn_left, false);
    }
    try expect(win.x == 220 and win.y == 190 and win.w == 200 and win.h == 100);
    try expectEqual(@as(usize, 0), c.count(.close) + c.count(.configure));
    // No second client, and no second window.
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    try testing.expectError(error.TooManyClients, w.comp.addClient(pair.transport(1), 9, world.uid, w.now));
    try w.mem.scanout.resize(300, 200);
    w.comp.outputResized();
    try expect(win.x == 50 and win.y == 50);
    try c.send(0, .{ .window_create = .{ .new_id = 2 } });
    try expectEqual(.limit_exceeded, try c.refusal());
}

// ---- hostile input --------------------------------------------------------------------------

test "hostile: random and mutated datagrams never crash zcomp, leak, or disturb the other client" {
    var prng = std.Random.DefaultPrng.init(0x7a63);
    const r = prng.random();
    for (0..if (quick) 12 else 60) |_| {
        var t: Two = undefined;
        try t.init();
        defer t.w.deinit();
        _ = try t.b.createBuffer(5, 200, 150, .argb8888);
        for (0..200) |_| {
            if (t.b.closed) break;
            var buf: [zwp.wire.max_message_size]u8 = undefined;
            const id = r.intRangeAtMost(u32, 0, 6);
            const small = r.intRangeAtMost(i32, -300, 300);
            const req: zwp.Request = switch (r.uintLessThan(u8, 15)) {
                0 => .{ .window_create = .{ .new_id = id + 1 } },
                1 => .window_destroy,
                2 => .{ .set_title = .{ .title = "x\ny" } },
                3 => .{ .set_min_size = .{ .width = r.uintLessThan(u32, 500), .height = 9 } },
                4 => .{ .buffer_create = .{ .new_id = id + 1, .format = .argb8888, .offset = 0, .width = 16, .height = 16, .stride = 64 } },
                5 => .buffer_destroy,
                6, 7 => .{ .attach = .{ .buffer = ([_]u32{ 0, 5, 101, id })[r.uintLessThan(usize, 4)] } },
                8 => .{ .damage = .{ .rects = &.{.{ .x = small *% 7_000_000, .y = small, .width = 5, .height = 0x3fff_ffff }} } },
                9, 10 => .commit,
                11 => .{ .request_raise = .{ .serial = t.w.comp.serial } },
                12 => .{ .clipboard_offer = .{ .serial = t.w.comp.serial, .mime_types = &text_plain } },
                13 => .{ .set_cursor = .{ .buffer = 5, .hot_x = 0, .hot_y = 0 } },
                else => .{ .clipboard_request = .{ .serial = t.w.comp.serial, .mime = "text/plain" } },
            };
            const target: u32 = switch (p.requestTarget(req)) {
                .connection => 0,
                .window => 1,
                .buffer => if (r.boolean()) 5 else 101,
            };
            const bytes = try zwp.encodeRequest(&buf, target, 1, req);
            if (r.uintLessThan(u8, 40) == 0) bytes[r.uintLessThan(usize, bytes.len)] ^= @as(u8, 1) << r.int(u3);
            var fds: [1]zwp.Fd = undefined;
            const n = p.requestFds(req);
            if (n == 1) fds[0] = try t.w.plat.fdFor(try t.w.plat.file(4096));
            try t.b.raw(bytes, fds[0..n]);
            if (r.uintLessThan(u8, 4) == 0) try t.w.point(r.uintLessThan(u16, 640), r.uintLessThan(u16, 480));
            if (r.uintLessThan(u8, 8) == 0) try t.w.key(btn_left, r.boolean());
            // Not `expectWhole`: this client swaps buffers without saying what changed.
            if (r.uintLessThan(u8, 4) == 0) try t.w.step();
        }
        try expect(!t.a.closed);
        t.a.clear();
        try t.a.send(1, .commit);
        try t.w.step();
        try t.w.step();
        try expect(t.a.count(.frame_done) >= 1);
    }
}
