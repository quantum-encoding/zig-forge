//! Property, fuzz, transport and end-to-end tests, against the `zwp` module.

const std = @import("std");
const zwp = @import("zwp");
const p = zwp.protocol;

const testing = std.testing;

// ---- random valid messages ----

/// Backing storage for the slices inside one generated message.
const Store = struct {
    strings: [p.max_mime_types + 1][p.max_title_bytes]u8 = undefined,
    slices: [p.max_mime_types][]const u8 = undefined,
    rects: [p.max_damage_rects]p.Rect = undefined,
};

fn randomUtf8(rng: std.Random, out: []u8, max_bytes: usize, allow_controls: bool) []const u8 {
    var n: usize = 0;
    const target = rng.uintAtMost(usize, max_bytes);
    while (true) {
        const cp: u21 = switch (rng.uintLessThan(u8, 6)) {
            0, 1 => rng.intRangeAtMost(u21, 0x20, 0x7E),
            2 => rng.intRangeAtMost(u21, 0xA0, 0x7FF),
            3 => rng.intRangeAtMost(u21, 0x800, 0xD7FF),
            4 => rng.intRangeAtMost(u21, 0x10000, 0x10FFFF),
            else => if (allow_controls) rng.intRangeAtMost(u21, 0, 0x9F) else 'x',
        };
        var tmp: [4]u8 = undefined;
        // The ranges above hold no surrogates, so this never fails; stop if it ever does.
        const len = std.unicode.utf8Encode(cp, &tmp) catch break;
        if (n + len > target) break;
        @memcpy(out[n..][0..len], tmp[0..len]);
        n += len;
    }
    return out[0..n];
}

fn randomAscii(rng: std.Random, out: []u8, min: usize, max: usize, comptime charset: []const u8) []const u8 {
    const n = rng.intRangeAtMost(usize, min, max);
    for (out[0..n]) |*c| c.* = charset[rng.uintLessThan(usize, charset.len)];
    return out[0..n];
}

const name_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.";
const mime_tail = "abcdefghijklmnopqrstuvwxyz0123456789+-.;=";

fn randomMime(rng: std.Random, out: []u8) []const u8 {
    const head = randomAscii(rng, out, 1, 20, name_chars);
    out[head.len] = '/';
    const tail = randomAscii(rng, out[head.len + 1 ..], 1, p.max_mime_bytes - 21, mime_tail);
    return out[0 .. head.len + 1 + tail.len];
}

fn randomName(rng: std.Random, out: []u8) []const u8 {
    while (true) {
        const s = randomUtf8(rng, out, p.max_name_bytes, false);
        if (s.len > 0) return s;
    }
}

fn randomMimeList(rng: std.Random, st: *Store) []const []const u8 {
    const n = rng.uintAtMost(usize, p.max_mime_types);
    for (0..n) |i| st.slices[i] = randomMime(rng, &st.strings[i]);
    return st.slices[0..n];
}

fn rid(rng: std.Random) u32 {
    return rng.intRangeAtMost(u32, 1, zwp.objects.first_server_id - 1);
}

fn randomBuffer(rng: std.Random) p.BufferCreate {
    const w = rng.intRangeAtMost(u32, 1, p.max_dimension);
    return .{
        .new_id = rid(rng),
        .format = if (rng.boolean()) .argb8888 else .xrgb8888,
        .offset = rng.int(u64) & ~@as(u64, 3),
        .width = w,
        .height = rng.intRangeAtMost(u32, 1, p.max_dimension),
        .stride = w * 4 + rng.uintAtMost(u32, 1024) * 4,
    };
}

fn randomRect(rng: std.Random) p.Rect {
    const x = rng.int(i32);
    const y = rng.int(i32);
    return .{
        .x = x,
        .y = y,
        .width = rng.intRangeAtMost(i32, 0, std.math.maxInt(i32) - @max(x, 0)),
        .height = rng.intRangeAtMost(i32, 0, std.math.maxInt(i32) - @max(y, 0)),
    };
}

fn randomRequest(rng: std.Random, st: *Store, op: p.RequestOp) p.Request {
    return switch (op) {
        .hello => .{ .hello = .{ .protocol_version = rng.int(u32), .client_name = randomName(rng, &st.strings[0]) } },
        .window_create => .{ .window_create = .{ .new_id = rid(rng) } },
        .window_destroy => .window_destroy,
        .set_title => .{ .set_title = .{ .title = randomUtf8(rng, &st.strings[0], p.max_title_bytes, false) } },
        .set_min_size => .{ .set_min_size = .{ .width = rng.uintAtMost(u32, p.max_dimension), .height = rng.uintAtMost(u32, p.max_dimension) } },
        .set_max_size => .{ .set_max_size = .{ .width = rng.uintAtMost(u32, p.max_dimension), .height = rng.uintAtMost(u32, p.max_dimension) } },
        .buffer_create => .{ .buffer_create = randomBuffer(rng) },
        .buffer_destroy => .buffer_destroy,
        .attach => .{ .attach = .{ .buffer = rng.int(u32) } },
        .damage => blk: {
            const n = rng.uintAtMost(usize, p.max_damage_rects);
            for (st.rects[0..n]) |*r| r.* = randomRect(rng);
            break :blk .{ .damage = .{ .rects = st.rects[0..n] } };
        },
        .commit => .commit,
        .ack_configure => .{ .ack_configure = .{ .serial = rng.int(u32) } },
        .request_raise => .{ .request_raise = .{ .serial = rng.int(u32) } },
        .clipboard_offer => .{ .clipboard_offer = .{ .serial = rng.int(u32), .mime_types = randomMimeList(rng, st) } },
        .clipboard_request => .{ .clipboard_request = .{ .serial = rng.int(u32), .mime = randomMime(rng, &st.strings[0]) } },
        .set_cursor => .{ .set_cursor = .{ .buffer = rng.int(u32), .hot_x = rng.int(i32), .hot_y = rng.int(i32) } },
        .ack_close => .{ .ack_close = .{ .serial = rng.int(u32) } },
        .panel_dock => blk: {
            const reserve = rng.intRangeAtMost(u32, 1, p.max_dimension);
            break :blk .{ .panel_dock = .{ .reserve = reserve, .height = if (rng.boolean()) 0 else rng.intRangeAtMost(u32, reserve, p.max_dimension) } };
        },
        .panel_activate => .{ .panel_activate = .{ .window = rng.int(u32), .serial = rng.int(u32) } },
        .panel_launch => .{ .panel_launch = .{ .pid = rng.int(u32), .serial = rng.int(u32) } },
        .launch => .{ .launch = .{ .pid = rng.int(u32), .serial = rng.int(u32) } },
        .panel_shape => .{ .panel_shape = .{ .x = rng.uintAtMost(u32, p.max_dimension), .y = rng.uintAtMost(u32, p.max_dimension), .width = rng.uintAtMost(u32, p.max_dimension), .height = rng.uintAtMost(u32, p.max_dimension) } },
        .close_state => .{ .close_state = .{ .serial = rng.int(u32), .state = rng.enumValue(p.CloseAnswer) } },
        .panel_close_all => .{ .panel_close_all = .{ .serial = rng.int(u32) } },
        .panel_keep => .panel_keep,
        .panel_end_window => .{ .panel_end_window = .{ .window = rng.int(u32), .serial = rng.int(u32) } },
    };
}

fn randomEvent(rng: std.Random, st: *Store, op: p.EventOp) p.Event {
    return switch (op) {
        .welcome => .{ .welcome = .{ .version = rng.int(u32), .scale = rng.int(u32), .keymap_name = randomAscii(rng, &st.strings[0], 1, p.max_name_bytes, name_chars) } },
        .configure => .{ .configure = .{ .serial = rng.int(u32), .width = rng.int(u32), .height = rng.int(u32), .states = .{
            .maximized = rng.boolean(),
            .fullscreen = rng.boolean(),
            .activated = rng.boolean(),
            .resizing = rng.boolean(),
        } } },
        .frame_done => .{ .frame_done = .{ .timestamp_ns = rng.int(u64) } },
        .buffer_release => .buffer_release,
        .focus_in => .focus_in,
        .focus_out => .focus_out,
        .key => .{ .key = .{
            .serial = rng.int(u32),
            .keycode = rng.int(u32),
            .state = @enumFromInt(rng.uintAtMost(u32, 2)),
            .keysym = rng.int(u32),
            .modifiers = .{ .shift = rng.boolean(), .ctrl = rng.boolean(), .alt = rng.boolean(), .super = rng.boolean(), .caps_lock = rng.boolean(), .num_lock = rng.boolean() },
            .utf8 = randomUtf8(rng, &st.strings[0], p.max_key_utf8_bytes, true),
        } },
        .pointer_enter => .{ .pointer_enter = .{ .serial = rng.int(u32), .x = rng.int(i32), .y = rng.int(i32) } },
        .pointer_leave => .{ .pointer_leave = .{ .serial = rng.int(u32) } },
        .pointer_motion => .{ .pointer_motion = .{ .x = rng.int(i32), .y = rng.int(i32) } },
        .pointer_button => .{ .pointer_button = .{ .serial = rng.int(u32), .button = rng.int(u32), .state = if (rng.boolean()) .pressed else .released } },
        .pointer_axis => .{ .pointer_axis = .{ .axis = if (rng.boolean()) .vertical else .horizontal, .value = rng.int(i32) } },
        .clipboard_send => .{ .clipboard_send = .{ .mime = randomMime(rng, &st.strings[0]) } },
        .selection => .{ .selection = .{ .mime_types = randomMimeList(rng, st) } },
        .protocol_error => .{ .protocol_error = .{ .code = rng.int(u32), .object_id = rng.int(u32), .message_serial = rng.int(u32) } },
        .close => .{ .close = .{ .serial = rng.int(u32) } },
        .panel_window => .{ .panel_window = .{
            .window = rng.int(u32),
            .flags = .{ .focused = rng.boolean(), .minimised = rng.boolean() },
            .title = randomUtf8(rng, &st.strings[0], p.max_title_bytes, false),
        } },
        .panel_window_gone => .{ .panel_window_gone = .{ .window = rng.int(u32) } },
        .panel_menu => .{ .panel_menu = .{ .serial = rng.int(u32) } },
        .describe => .describe,
        .theme => .{ .theme = .{ .name = randomAscii(rng, &st.strings[0], 1, p.max_name_bytes, name_chars) } },
        .panel_program => .{ .panel_program = .{ .window = rng.int(u32), .name = randomName(rng, &st.strings[0]) } },
        .panel_closing => .{ .panel_closing = .{ .window = rng.int(u32), .state = rng.enumValue(p.ClosingState) } },
    };
}

fn anyRequestOp(rng: std.Random) p.RequestOp {
    return @enumFromInt(rng.intRangeAtMost(u16, @intFromEnum(p.RequestOp.hello), @intFromEnum(p.RequestOp.panel_end_window)));
}

fn anyEventOp(rng: std.Random) p.EventOp {
    return @enumFromInt(rng.intRangeAtMost(u16, @intFromEnum(p.EventOp.welcome), @intFromEnum(p.EventOp.panel_closing)));
}

// ---- property: round trip ----

test "property: every request round-trips through encode and decode (20000 random, every opcode)" {
    var prng = std.Random.DefaultPrng.init(0x7a77_0001);
    const rng = prng.random();
    var seen = std.EnumArray(p.RequestOp, u32).initFill(0);
    var st: Store = .{};
    var buf: [zwp.wire.max_message_size]u8 = undefined;
    var buf2: [zwp.wire.max_message_size]u8 = undefined;
    for (0..20000) |_| {
        const op = anyRequestOp(rng);
        const req = randomRequest(rng, &st, op);
        const object_id = rng.int(u32);
        const serial = rng.int(u32);
        const bytes = try zwp.encodeRequest(&buf, object_id, serial, req);
        var scratch: zwp.Scratch = .{};
        const d = try zwp.decodeRequest(bytes, p.requestFds(op), &scratch);
        try testing.expectEqual(object_id, d.header.object_id);
        try testing.expectEqual(serial, d.header.serial);
        try testing.expectEqual(@as(u32, @intCast(bytes.len)), d.header.length);
        try testing.expectEqualDeep(req, d.body);
        try testing.expectEqualSlices(u8, bytes, try zwp.encodeRequest(&buf2, object_id, serial, d.body));
        seen.getPtr(op).* += 1;
    }
    for (std.enums.values(p.RequestOp)) |op| try testing.expect(seen.get(op) > 0);
}

test "property: every event round-trips through encode and decode (20000 random, every opcode)" {
    var prng = std.Random.DefaultPrng.init(0x7a77_0002);
    const rng = prng.random();
    var seen = std.EnumArray(p.EventOp, u32).initFill(0);
    var st: Store = .{};
    var buf: [zwp.wire.max_message_size]u8 = undefined;
    var buf2: [zwp.wire.max_message_size]u8 = undefined;
    for (0..20000) |_| {
        const op = anyEventOp(rng);
        const ev = randomEvent(rng, &st, op);
        const object_id = rng.int(u32);
        const serial = rng.int(u32);
        const bytes = try zwp.encodeEvent(&buf, object_id, serial, ev);
        var scratch: zwp.Scratch = .{};
        const d = try zwp.decodeEvent(bytes, p.eventFds(op), &scratch);
        try testing.expectEqual(object_id, d.header.object_id);
        try testing.expectEqualDeep(ev, d.body);
        try testing.expectEqualSlices(u8, bytes, try zwp.encodeEvent(&buf2, object_id, serial, d.body));
        seen.getPtr(op).* += 1;
    }
    for (std.enums.values(p.EventOp)) |op| try testing.expect(seen.get(op) > 0);
}

test "property: every message is a multiple of 8 bytes and within the maximum" {
    var prng = std.Random.DefaultPrng.init(0x7a77_0003);
    const rng = prng.random();
    var st: Store = .{};
    var buf: [zwp.wire.max_message_size]u8 = undefined;
    for (0..5000) |_| {
        const bytes = try zwp.encodeRequest(&buf, 0, 0, randomRequest(rng, &st, anyRequestOp(rng)));
        try testing.expect(bytes.len % 8 == 0 and bytes.len >= 16 and bytes.len <= zwp.wire.max_message_size);
        const ev = try zwp.encodeEvent(&buf, 0, 0, randomEvent(rng, &st, anyEventOp(rng)));
        try testing.expect(ev.len % 8 == 0 and ev.len >= 16 and ev.len <= zwp.wire.max_message_size);
    }
}

// ---- property: the decoder never crashes ----

const Accepted = struct { req: bool, ev: bool };

/// Feed one datagram to every decoder. Anything accepted must re-encode to a message that
/// decodes to the same thing (titles are sanitised once, so compare decoded forms).
fn decodeEverything(server: *zwp.ServerSession, client: *zwp.ClientSession, bytes: []const u8, fds: usize) !Accepted {
    var s1: zwp.Scratch = .{};
    var s2: zwp.Scratch = .{};
    var out: [zwp.wire.max_message_size]u8 = undefined;
    var acc: Accepted = .{ .req = false, .ev = false };
    if (zwp.decodeRequest(bytes, fds, &s1)) |d| {
        acc.req = true;
        const again = try zwp.encodeRequest(&out, d.header.object_id, d.header.serial, d.body);
        const d2 = try zwp.decodeRequest(again, fds, &s2);
        try testing.expectEqualDeep(d.body, d2.body);
    } else |_| {}
    if (zwp.decodeEvent(bytes, fds, &s1)) |d| {
        acc.ev = true;
        const again = try zwp.encodeEvent(&out, d.header.object_id, d.header.serial, d.body);
        const d2 = try zwp.decodeEvent(again, fds, &s2);
        try testing.expectEqualDeep(d.body, d2.body);
    } else |_| {}
    _ = server.receive(bytes, fds, &s1) catch {};
    _ = client.receive(bytes, fds, &s1) catch {};
    return acc;
}

fn mutate(rng: std.Random, buf: []u8, len: usize) usize {
    var n = len;
    const rounds = rng.intRangeAtMost(u8, 1, 4);
    for (0..rounds) |_| {
        switch (rng.uintLessThan(u8, 7)) {
            0 => if (n > 0) {
                buf[rng.uintLessThan(usize, n)] ^= @as(u8, 1) << rng.int(u3);
            },
            1 => if (n > 0) {
                buf[rng.uintLessThan(usize, n)] = rng.int(u8);
            },
            2 => n = rng.uintAtMost(usize, n),
            3 => {
                const extra = @min(rng.uintAtMost(usize, 24), buf.len - n);
                rng.bytes(buf[n..][0..extra]);
                n += extra;
            },
            4 => if (n >= 4) std.mem.writeInt(u32, buf[0..4], @intCast(n), .little),
            5 => if (n >= 24) {
                // a string or list length
                const at = rng.uintLessThan(usize, (n - 16) / 4) * 4 + 16;
                if (at + 4 <= n) std.mem.writeInt(u32, buf[at..][0..4], rng.int(u32) >> rng.int(u5), .little);
            },
            else => if (n >= 8) std.mem.writeInt(u16, buf[6..8], rng.uintAtMost(u16, 2), .little),
        }
    }
    return n;
}

test "property: the decoders never crash on random bytes or mutated messages (120000 datagrams)" {
    var server = try zwp.ServerSession.init(testing.allocator, .{ .max_windows = 8, .max_buffers = 8 });
    defer server.deinit(testing.allocator);
    var client = try zwp.ClientSession.init(testing.allocator, .{ .max_windows = 8, .max_buffers = 8 });
    defer client.deinit(testing.allocator);
    var buf: [zwp.wire.max_message_size + 64]u8 = undefined;
    var scratch: zwp.Scratch = .{};
    // Past the handshake, so requests reach the object checks.
    _ = try server.receive(try zwp.encodeRequest(&buf, 0, 1, .{ .hello = .{ .protocol_version = 1, .client_name = "fuzz" } }), 0, &scratch);
    _ = try client.receive(try zwp.encodeEvent(&buf, 0, 1, .{ .welcome = .{ .version = 1, .scale = 1, .keymap_name = "us" } }), 0, &scratch);
    _ = try server.receive(try zwp.encodeRequest(&buf, 0, 2, .{ .window_create = .{ .new_id = 1 } }), 0, &scratch);
    try client.sent(0, .{ .window_create = .{ .new_id = 1 } });

    var prng = std.Random.DefaultPrng.init(0x7a77_0004);
    const rng = prng.random();
    var st: Store = .{};
    var accepted_mutants: usize = 0;
    var random_accepted: usize = 0;
    for (0..60000) |_| {
        // Random bytes with a plausible header half the time.
        const n = if (rng.boolean()) rng.uintAtMost(usize, 96) else rng.uintAtMost(usize, 12) * 8;
        rng.bytes(buf[0..n]);
        if (n >= 16 and rng.boolean()) {
            std.mem.writeInt(u32, buf[0..4], @intCast(n), .little);
            const op: u16 = if (rng.boolean()) @intFromEnum(anyRequestOp(rng)) else @intFromEnum(anyEventOp(rng));
            std.mem.writeInt(u16, buf[4..6], op, .little);
            std.mem.writeInt(u16, buf[6..8], rng.uintAtMost(u16, 1), .little);
            std.mem.writeInt(u32, buf[8..12], rng.uintAtMost(u32, 2), .little);
            if (rng.boolean()) @memset(buf[16..n], 0);
        }
        const r = try decodeEverything(&server, &client, buf[0..n], rng.uintAtMost(usize, 1));
        random_accepted += @intFromBool(r.req or r.ev);
    }
    for (0..60000) |_| {
        var len: usize = undefined;
        var arity: usize = undefined;
        if (rng.boolean()) {
            const op = anyRequestOp(rng);
            len = (try zwp.encodeRequest(&buf, rng.uintAtMost(u32, 2), 1, randomRequest(rng, &st, op))).len;
            arity = p.requestFds(op);
        } else {
            const op = anyEventOp(rng);
            len = (try zwp.encodeEvent(&buf, rng.uintAtMost(u32, 2), 1, randomEvent(rng, &st, op))).len;
            arity = p.eventFds(op);
        }
        const n = mutate(rng, &buf, len);
        const fds = if (rng.uintLessThan(u8, 8) == 0) rng.uintAtMost(usize, 2) else arity;
        const r = try decodeEverything(&server, &client, buf[0..n], fds);
        accepted_mutants += @intFromBool(r.req or r.ev);
    }
    // The mutants must reach deep into the decoder, not stop at the header.
    try testing.expect(accepted_mutants > 5000);
    try testing.expect(random_accepted > 0);
}

// ---- fuzzing: Zig's fuzzer under `zig build test --fuzz`; otherwise the corpus ----

const FuzzCtx = struct {};

fn fuzzOne(_: FuzzCtx, smith: *std.testing.Smith) anyerror!void {
    var server = try zwp.ServerSession.init(testing.allocator, .{ .max_windows = 4, .max_buffers = 4 });
    defer server.deinit(testing.allocator);
    var client = try zwp.ClientSession.init(testing.allocator, .{ .max_windows = 4, .max_buffers = 4 });
    defer client.deinit(testing.allocator);
    var buf: [zwp.wire.max_message_size + 64]u8 = undefined;
    // A short conversation: each datagram goes to every decoder.
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        const n = smith.slice(&buf);
        const fds: usize = smith.value(u8) & 3;
        _ = try decodeEverything(&server, &client, buf[0..n], fds);
        if (smith.eos()) break;
    }
}

test "fuzz: decoders, sessions and re-encoding" {
    var corpus: [8][]const u8 = undefined;
    var storage: [8][256]u8 = undefined;
    const msgs = [_]p.Request{
        .{ .hello = .{ .protocol_version = 1, .client_name = "zterm" } },
        .{ .window_create = .{ .new_id = 1 } },
        .{ .set_title = .{ .title = "a\x1btitle" } },
        .{ .buffer_create = .{ .new_id = 2, .format = .argb8888, .offset = 0, .width = 4, .height = 4, .stride = 16 } },
        .{ .damage = .{ .rects = &.{.{ .x = 1, .y = 2, .width = 3, .height = 4 }} } },
        .{ .clipboard_offer = .{ .serial = 3, .mime_types = &.{ "text/plain", "text/html" } } },
    };
    for (msgs, 0..) |m, k| corpus[k] = try zwp.encodeRequest(&storage[k], if (k == 2 or k == 4) 1 else 0, @intCast(k), m);
    corpus[6] = try zwp.encodeEvent(&storage[6], 0, 1, .{ .welcome = .{ .version = 1, .scale = 2, .keymap_name = "us" } });
    corpus[7] = try zwp.encodeEvent(&storage[7], 1, 1, .{ .key = .{ .serial = 1, .keycode = 30, .state = .pressed, .keysym = 0x61, .modifiers = .{}, .utf8 = "a" } });
    try std.testing.fuzz(FuzzCtx{}, fuzzOne, .{ .corpus = &corpus });
}

// ---- transport ----

test "fake transport keeps message boundaries" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    const a = pair.transport(0);
    const b = pair.transport(1);
    try a.send("one.....", &.{});
    try a.send("two.............", &.{});
    try a.send("", &.{});
    var buf: [64]u8 = undefined;
    var fds: [4]zwp.Fd = undefined;
    const r1 = try b.recv(&buf, &fds);
    try testing.expectEqualStrings("one.....", buf[0..r1.len]);
    const r2 = try b.recv(&buf, &fds);
    try testing.expectEqualStrings("two.............", buf[0..r2.len]);
    const r3 = try b.recv(&buf, &fds);
    try testing.expectEqual(@as(usize, 0), r3.len);
    try testing.expectError(error.WouldBlock, b.recv(&buf, &fds));
    try testing.expectError(error.WouldBlock, a.recv(&buf, &fds));
}

test "fake transport: a short buffer truncates one datagram (MSG_TRUNC), the next is whole" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    try pair.transport(0).send("0123456789", &.{});
    try pair.transport(0).send("ab", &.{});
    var small: [4]u8 = undefined;
    var fds: [1]zwp.Fd = undefined;
    const r = try pair.transport(1).recv(&small, &fds);
    try testing.expect(r.truncated);
    try testing.expectEqualStrings("0123", small[0..r.len]);
    const r2 = try pair.transport(1).recv(&small, &fds);
    try testing.expect(!r2.truncated);
    try testing.expectEqualStrings("ab", small[0..r2.len]);
}

test "fake transport: too many descriptors for the fd buffer closes the excess (MSG_CTRUNC)" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    try pair.transport(0).send("x", &.{ 10, 11, 12 });
    var buf: [8]u8 = undefined;
    var fds: [1]zwp.Fd = undefined;
    const r = try pair.transport(1).recv(&buf, &fds);
    try testing.expect(r.fds_truncated);
    try testing.expectEqual(@as(usize, 1), r.fd_count);
    try testing.expectEqual(@as(zwp.Fd, 10), fds[0]);
    try testing.expectEqualSlices(zwp.Fd, &.{ 11, 12 }, pair.ends[1].closed_fds.items);
}

test "fake transport: hang-up" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    try pair.transport(0).send("last", &.{});
    pair.close(0);
    try testing.expectError(error.Closed, pair.transport(1).send("x", &.{}));
    var buf: [8]u8 = undefined;
    var fds: [1]zwp.Fd = undefined;
    const r = try pair.transport(1).recv(&buf, &fds);
    try testing.expectEqualStrings("last", buf[0..r.len]);
    try testing.expectError(error.Closed, pair.transport(1).recv(&buf, &fds));
}

test "sendRequest refuses descriptors that do not match the message, and sends nothing" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    var buf: [256]u8 = undefined;
    const bc: p.Request = .{ .buffer_create = .{ .new_id = 2, .format = .argb8888, .offset = 0, .width = 1, .height = 1, .stride = 4 } };
    try testing.expectError(error.FdArity, zwp.transport.sendRequest(pair.transport(0), &buf, 0, 1, bc, &.{}));
    try testing.expectError(error.FdArity, zwp.transport.sendRequest(pair.transport(0), &buf, 1, 1, .commit, &.{3}));
    try testing.expectError(error.FdArity, zwp.transport.sendEvent(pair.transport(0), &buf, 0, 1, .{ .clipboard_send = .{ .mime = "text/plain" } }, &.{}));
    try testing.expectEqual(@as(usize, 0), pair.ends[1].inbox.items.len);
    try zwp.transport.sendRequest(pair.transport(0), &buf, 0, 1, bc, &.{3});
    try testing.expectEqual(@as(usize, 1), pair.ends[1].inbox.items.len);
}

// ---- end to end ----

const Peer = struct {
    t: zwp.Transport,
    buf: [zwp.wire.max_message_size]u8 = undefined,
    fds: [zwp.transport.max_fds_per_datagram]zwp.Fd = undefined,
    scratch: zwp.Scratch = .{},
    serial: u32 = 0,
};

fn serverRecv(peer: *Peer, s: *zwp.ServerSession) !zwp.codec.Decoded(p.Request) {
    const r = try peer.t.recv(&peer.buf, &peer.fds);
    if (r.truncated or r.fds_truncated) return error.LengthMismatch;
    return s.receive(peer.buf[0..r.len], r.fd_count, &peer.scratch);
}

fn clientSend(peer: *Peer, c: *zwp.ClientSession, object_id: u32, req: p.Request, fds: []const zwp.Fd) !void {
    var out: [zwp.wire.max_message_size]u8 = undefined;
    peer.serial += 1;
    try c.sent(object_id, req);
    try zwp.transport.sendRequest(peer.t, &out, object_id, peer.serial, req, fds);
}

test "end to end: handshake, a window, a buffer with its memfd, a frame" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    var cs = try zwp.ClientSession.init(testing.allocator, .{});
    defer cs.deinit(testing.allocator);
    var ss = try zwp.ServerSession.init(testing.allocator, .{});
    defer ss.deinit(testing.allocator);
    var cp: Peer = .{ .t = pair.transport(0) };
    var sp: Peer = .{ .t = pair.transport(1) };

    try clientSend(&cp, &cs, 0, .{ .hello = .{ .protocol_version = 1, .client_name = "demo" } }, &.{});
    _ = try serverRecv(&sp, &ss);
    var out: [256]u8 = undefined;
    try zwp.transport.sendEvent(sp.t, &out, 0, 1, ss.welcome(2, "us"), &.{});
    const r = try cp.t.recv(&cp.buf, &cp.fds);
    const w = try cs.receive(cp.buf[0..r.len], r.fd_count, &cp.scratch);
    try testing.expectEqual(@as(u32, 2), w.body.welcome.scale);

    try clientSend(&cp, &cs, 0, .{ .window_create = .{ .new_id = 1 } }, &.{});
    const bcr: p.Request = .{ .buffer_create = .{ .new_id = 2, .format = .argb8888, .offset = 0, .width = 64, .height = 32, .stride = 256 } };
    try clientSend(&cp, &cs, 0, bcr, &.{42});
    try clientSend(&cp, &cs, 1, .{ .attach = .{ .buffer = 2 } }, &.{});
    try clientSend(&cp, &cs, 1, .{ .damage = .{ .rects = &.{.{ .x = 0, .y = 0, .width = 64, .height = 32 }} } }, &.{});
    try clientSend(&cp, &cs, 1, .commit, &.{});

    _ = try serverRecv(&sp, &ss);
    const got_bc = try serverRecv(&sp, &ss);
    try testing.expectEqual(@as(zwp.Fd, 42), sp.fds[0]);
    try zwp.validateBufferLayout(got_bc.body.buffer_create, 64 * 1024);
    try testing.expectError(error.BufferOutOfBounds, zwp.validateBufferLayout(got_bc.body.buffer_create, 256 * 32 - 1));
    try testing.expectEqual(p.RequestOp.attach, std.meta.activeTag((try serverRecv(&sp, &ss)).body));
    try testing.expectEqual(@as(usize, 1), (try serverRecv(&sp, &ss)).body.damage.rects.len);
    try testing.expectEqual(p.RequestOp.commit, std.meta.activeTag((try serverRecv(&sp, &ss)).body));
}

test "end to end: a lying sender's fd count, length or descriptors are refused" {
    var pair: zwp.FakePair = undefined;
    pair.init(testing.allocator);
    defer pair.deinit();
    var cs = try zwp.ClientSession.init(testing.allocator, .{});
    defer cs.deinit(testing.allocator);
    var ss = try zwp.ServerSession.init(testing.allocator, .{});
    defer ss.deinit(testing.allocator);
    var cp: Peer = .{ .t = pair.transport(0) };
    var sp: Peer = .{ .t = pair.transport(1) };
    try clientSend(&cp, &cs, 0, .{ .hello = .{ .protocol_version = 1, .client_name = "demo" } }, &.{});
    _ = try serverRecv(&sp, &ss);
    const bcr: p.Request = .{ .buffer_create = .{ .new_id = 2, .format = .argb8888, .offset = 0, .width = 1, .height = 1, .stride = 4 } };
    var out: [256]u8 = undefined;

    pair.ends[1].faults = .{ .drop_fds = true };
    try zwp.transport.sendRequest(cp.t, &out, 0, 1, bcr, &.{7});
    try testing.expectError(error.FdCountMismatch, serverRecv(&sp, &ss));

    pair.ends[1].faults = .{ .extra_fd = 9 };
    try zwp.transport.sendRequest(cp.t, &out, 1, 1, .commit, &.{});
    try testing.expectError(error.FdCountMismatch, serverRecv(&sp, &ss));

    pair.ends[1].faults = .{ .truncate_to = 24 };
    try zwp.transport.sendRequest(cp.t, &out, 0, 1, .{ .hello = .{ .protocol_version = 1, .client_name = "a longer name" } }, &.{});
    try testing.expectError(error.LengthMismatch, serverRecv(&sp, &ss));

    // A fault applies to one datagram only.
    try zwp.transport.sendRequest(cp.t, &out, 0, 1, bcr, &.{7});
    _ = try serverRecv(&sp, &ss);
}

test "end to end: a protocol error disconnects that client only" {
    var pairs: [2]zwp.FakePair = undefined;
    var sessions: [2]zwp.ServerSession = undefined;
    var clients: [2]zwp.ClientSession = undefined;
    var peers: [2]Peer = undefined;
    var cpeers: [2]Peer = undefined;
    var connected = [2]bool{ true, true };
    for (0..2) |i| {
        pairs[i].init(testing.allocator);
        sessions[i] = try zwp.ServerSession.init(testing.allocator, .{});
        clients[i] = try zwp.ClientSession.init(testing.allocator, .{});
        peers[i] = .{ .t = pairs[i].transport(1) };
        cpeers[i] = .{ .t = pairs[i].transport(0) };
    }
    defer for (0..2) |i| {
        pairs[i].deinit();
        sessions[i].deinit(testing.allocator);
        clients[i].deinit(testing.allocator);
    };
    for (0..2) |i| try clientSend(&cpeers[i], &clients[i], 0, .{ .hello = .{ .protocol_version = 1, .client_name = "c" } }, &.{});
    // Client 1 targets a window it never created.
    var out: [64]u8 = undefined;
    try zwp.transport.sendRequest(cpeers[1].t, &out, 77, 1, .commit, &.{});
    try clientSend(&cpeers[0], &clients[0], 0, .{ .window_create = .{ .new_id = 1 } }, &.{});
    // The compositor's loop: a protocol error closes that client's socket and nothing else.
    var handled = [2]usize{ 0, 0 };
    for (0..3) |_| {
        for (0..2) |i| {
            if (!connected[i]) continue;
            if (serverRecv(&peers[i], &sessions[i])) |_| {
                handled[i] += 1;
            } else |err| switch (err) {
                error.WouldBlock => {},
                else => {
                    connected[i] = false;
                    pairs[i].close(1);
                },
            }
        }
    }
    try testing.expectEqual([2]bool{ true, false }, connected);
    try testing.expectEqual([2]usize{ 2, 1 }, handled);
    try testing.expectEqual(p.ObjectKind.window, sessions[0].objects.kindOf(1).?);
    try testing.expectError(error.Closed, cpeers[1].t.send("x", &.{}));
}
