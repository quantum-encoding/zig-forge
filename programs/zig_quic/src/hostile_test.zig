//! What a peer that breaks the rules can do, and random input at every layer. A hostile peer
//! here holds the real keys: `inject` seals any payload the way the peer would.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const testing = std.testing;
const Sim = sim.Sim;
const Connection = quic.Connection;

fn connected(o: sim.Options) !*Sim {
    const s = try Sim.create(testing.allocator, o);
    errdefer s.destroy();
    while (!s.client.isConfirmed()) try testing.expect(try s.step());
    while (s.client.nextEvent()) |_| {}
    while (s.server.nextEvent()) |_| {}
    try testing.expect(s.client.isConfirmed() and s.accepted().isConfirmed());
    return s;
}

/// Seal `payload` with `from`'s keys as its next packet; `first_xor` spoils the first byte.
fn seal(from: *Connection, which: quic.packet.Space, payload: []const u8, first_xor: u8, buf: []u8) ![]u8 {
    const sp = &from.spaces[@backingInt(which)];
    var w: quic.wire.Writer = .init(buf);
    const pn = sp.next_pn;
    sp.next_pn += 1;
    const dcid = from.remote_cids.current();
    var long: ?quic.packet.LongWritten = null;
    const at = if (which == .application)
        try quic.packet.writeShort(&w, dcid, from.keys.phase, pn, 4)
    else blk: {
        long = try quic.packet.writeLong(&w, if (which == .initial) .initial else .handshake, dcid, from.local_cids.list[0].cid, "", pn, 4);
        break :blk long.?.pn_offset;
    };
    buf[0] ^= first_xor;
    try w.bytes(payload);
    if (long) |l| quic.packet.patchLength(buf, l, 4 + payload.len + 16);
    return buf[0..quic.protection.protect(&sp.send_keys.?, pn, buf, at, 4, payload.len)];
}

/// Send the server, or the client, one 1-RTT packet of the other's making; the error code it
/// closed with, or null.
fn inject(s: *Sim, to_server: bool, payload: []const u8) !?u64 {
    var buf: [2000]u8 = undefined;
    const from, const to = if (to_server) .{ s.client, s.accepted() } else .{ s.accepted(), s.client };
    const pkt = try seal(from, .application, payload, 0, &buf);
    to.receive(s.now, if (to_server) s.client_addr else s.server_addr, pkt);
    return if (to.closed) |c| c.code else null;
}

const Case = struct { what: []const u8, frames: []const u8, code: ?u64, to_server: bool = true };

const flow_control = 0x03;
const stream_limit = 0x04;
const stream_state = 0x05;
const final_size = 0x06;
const frame_encoding = 0x07;
const cid_limit = 0x09;
const violation = 0x0a;
const crypto_exceeded = 0x0d;

const token: [16]u8 = @splat(0);

const cases = [_]Case{
    .{ .what = "a PING is fine", .frames = &.{0x01}, .code = null },
    .{ .what = "no frames at all", .frames = &.{}, .code = violation },
    .{ .what = "unknown frame", .frames = &.{ 0x21, 0, 0 }, .code = frame_encoding },
    .{ .what = "ACK of a packet never sent", .frames = &.{ 0x02, 0x7f, 0xff, 0, 0, 0 }, .code = violation },
    .{ .what = "STREAM on the receiver's own unidirectional stream", .frames = &.{ 0x0a, 3, 1, 'x' }, .code = stream_state },
    .{ .what = "STREAM on a bidirectional stream the receiver never opened", .frames = &.{ 0x0a, 1, 1, 'x' }, .code = stream_state },
    .{ .what = "STREAM over the stream limit", .frames = &.{ 0x0a, 0x41, 0x90, 1, 'x' }, .code = stream_limit },
    .{ .what = "STREAM at the stream limit", .frames = &.{ 0x0a, 0x41, 0x8c, 1, 'x' }, .code = null },
    .{ .what = "data past the final size", .frames = &.{ 0x0b, 0, 1, 'x', 0x0e, 0, 1, 1, 'y' }, .code = final_size },
    .{ .what = "a second, different final size", .frames = &.{ 0x0b, 0, 2, 'x', 'x', 0x0b, 0, 1, 'x' }, .code = final_size },
    .{ .what = "a final size below data received", .frames = &.{ 0x0e, 0, 5, 1, 'x', 0x0b, 0, 1, 'x' }, .code = final_size },
    .{ .what = "RESET_STREAM that contradicts the final size", .frames = &.{ 0x0b, 0, 2, 'x', 'x', 0x04, 0, 0, 1 }, .code = final_size },
    .{ .what = "the same final size twice", .frames = &.{ 0x0b, 0, 1, 'x', 0x0b, 0, 1, 'x', 0x04, 0, 0, 1 }, .code = null },
    .{ .what = "data past the stream window", .frames = &.{ 0x0e, 0, 0x80, 0x10, 0, 0, 1, 'x' }, .code = flow_control },
    .{ .what = "data at the end of the stream window", .frames = &.{ 0x0e, 0, 0x80, 0x0f, 0xff, 0xff, 1, 'x' }, .code = null },
    .{ .what = "RESET_STREAM with a final size past the window", .frames = &.{ 0x04, 0, 0, 0x80, 0x10, 0, 1 }, .code = flow_control },
    .{ .what = "RESET_STREAM on a send-only stream", .frames = &.{ 0x04, 3, 0, 0 }, .code = stream_state },
    .{ .what = "STREAM_DATA_BLOCKED on a send-only stream", .frames = &.{ 0x15, 3, 0 }, .code = stream_state },
    .{ .what = "STOP_SENDING on a receive-only stream", .frames = &.{ 0x05, 2, 0 }, .code = stream_state },
    .{ .what = "STOP_SENDING on a stream never opened", .frames = &.{ 0x05, 1, 0 }, .code = stream_state },
    .{ .what = "MAX_STREAM_DATA on a receive-only stream", .frames = &.{ 0x11, 2, 0 }, .code = stream_state },
    .{ .what = "MAX_STREAM_DATA on a stream never opened", .frames = &.{ 0x11, 1, 0 }, .code = stream_state },
    .{ .what = "NEW_TOKEN from a client", .frames = &.{ 0x07, 1, 0 }, .code = violation },
    .{ .what = "NEW_TOKEN from a server", .frames = &.{ 0x07, 1, 0 }, .code = null, .to_server = false },
    .{ .what = "HANDSHAKE_DONE from a client", .frames = &.{0x1e}, .code = violation },
    .{ .what = "CRYPTO far ahead", .frames = &.{ 0x06, 0x80, 0x01, 0, 0x01, 1, 'x' }, .code = crypto_exceeded },
    .{ .what = "a TLS KeyUpdate from the client", .frames = &.{ 0x06, 0, 5, 24, 0, 0, 1, 0 }, .code = 0x100 + 10 },
    .{ .what = "a TLS Finished again from the client", .frames = &.{ 0x06, 0, 4, 20, 0, 0, 32 }, .code = 0x100 + 10 },
    .{ .what = "retiring a connection ID never issued", .frames = &.{ 0x19, 9 }, .code = violation },
    .{ .what = "retiring the connection ID in use", .frames = &.{ 0x19, 0 }, .code = violation },
    .{ .what = "a connection ID with two sequence numbers", .frames = &(.{ 0x18, 7, 7, 1, 1 } ++ token ++ .{ 0x18, 8, 7, 1, 1 } ++ token), .code = violation },
    .{ .what = "a sequence number with two connection IDs", .frames = &(.{ 0x18, 7, 7, 1, 1 } ++ token ++ .{ 0x18, 7, 7, 1, 2 } ++ token), .code = violation },
    .{ .what = "more connection IDs than allowed", .frames = &(.{ 0x18, 7, 0, 1, 1 } ++ token), .code = cid_limit },
    .{ .what = "a connection ID after retiring the others", .frames = &(.{ 0x18, 7, 7, 1, 1 } ++ token), .code = null },
};

test "every violation closes the connection with the code the RFC gives" {
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.what});
        const s = try connected(.{});
        defer s.destroy();
        try testing.expectEqual(c.code, try inject(s, c.to_server, c.frames));
    }
}

test "the connection window is enforced over all streams together" {
    const s = try connected(.{});
    defer s.destroy();
    // Five streams at 1 MiB each against a 4 MiB window.
    for (0..4) |i| {
        try testing.expectEqual(null, try inject(s, true, &.{ 0x0e, @intCast(i * 4), 0x80, 0x0f, 0xff, 0xff, 1, 'x' }));
    }
    try testing.expectEqual(null, try inject(s, true, &.{ 0x08, 16 }));
    try testing.expectEqual(flow_control, try inject(s, true, &.{ 0x0a, 16, 1, 'x' }));
}

test "reserved header bits: PROTOCOL_VIOLATION, but only once authenticated" {
    for ([_]u8{ 0x08, 0x10 }) |bit| {
        const s = try connected(.{});
        defer s.destroy();
        var buf: [100]u8 = undefined;
        const pkt = try seal(s.client, .application, &.{ 0x01, 0, 0, 0 }, bit, &buf);
        s.accepted().receive(s.now, s.client_addr, pkt);
        try testing.expectEqual(violation, s.accepted().closed.?.code);
    }
}

test "an acknowledgment of a packet number that was skipped is an attack" {
    const s = try connected(.{});
    defer s.destroy();
    const sp = &s.accepted().spaces[2];
    sp.next_pn += 5;
    sp.skipped_pn = sp.next_pn - 3;
    var frames: [8]u8 = undefined;
    var w: quic.wire.Writer = .init(&frames);
    try quic.frame.writeAck(&w, &.{.{ .smallest = 0, .largest = sp.next_pn - 1 }}, 0, null);
    try testing.expectEqual(violation, try inject(s, true, w.written()));
}

test "a repeated packet number is processed once" {
    const s = try connected(.{});
    defer s.destroy();
    var buf: [100]u8 = undefined;
    var again: [100]u8 = undefined;
    const pkt = try seal(s.client, .application, &.{ 0x05, 0, 9 }, 0, &buf);
    @memcpy(again[0..pkt.len], pkt);
    s.accepted().receive(s.now, s.client_addr, pkt);
    try testing.expect(s.accepted().closed == null);
    const unacked = s.accepted().spaces[2].unacked;
    s.accepted().receive(s.now, s.client_addr, again[0..pkt.len]);
    try testing.expectEqual(unacked, s.accepted().spaces[2].unacked);
}

test "the peer updating keys twice without hearing from us is an error" {
    const s = try connected(.{});
    defer s.destroy();
    var buf: [100]u8 = undefined;
    // Each update is legitimate-looking on its own: the client derives the next keys twice.
    s.client.rotateKeysForTest(s.now);
    s.accepted().receive(s.now, s.client_addr, try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    try testing.expect(s.accepted().closed == null);
    try testing.expectEqual(1, s.accepted().keys.phase);
    s.client.rotateKeysForTest(s.now);
    s.accepted().receive(s.now, s.client_addr, try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    try testing.expectEqual(0x0e, s.accepted().closed.?.code);
}

test "a stream cut into more pieces than any sender makes is refused, not buffered" {
    const s = try connected(.{});
    defer s.destroy();
    var i: u32 = 1;
    while (i < 2 * quic.stream_buffer.max_pieces + 2) : (i += 2) {
        const o: [4]u8 = @bitCast(std.mem.nativeToBig(u32, i | 0x8000_0000));
        if (try inject(s, true, &(.{ 0x0e, 0 } ++ o ++ .{ 1, 'x' }))) |code| {
            try testing.expectEqual(0x01, code);
            return;
        }
    }
    return error.TestExpectedError;
}

test "a flood of PATH_CHALLENGE and connection ID churn leaves bounded state" {
    const s = try connected(.{});
    defer s.destroy();
    for (0..500) |_| {
        try testing.expectEqual(null, try inject(s, true, &.{ 0x1a, 1, 2, 3, 4, 5, 6, 7, 8 }));
    }
    var seq: u32 = 10;
    const refused = while (seq < 100) : (seq += 1) {
        const b: u8 = @intCast(seq);
        if (try inject(s, true, &(.{ 0x18, 0x40, b, 0x40, b, 1, b } ++ token))) |code| break code;
    } else return error.TestExpectedError;
    // It owes too many RETIRE_CONNECTION_ID frames by then.
    try testing.expectEqual(cid_limit, refused);
}

test "transport parameters that do not match the packets are refused" {
    const Which = enum { original, initial, retry };
    for ([_]Which{ .original, .initial, .retry }) |which| {
        const s = try Sim.create(testing.allocator, .{});
        defer s.destroy();
        const c = s.client;
        // The client remembers something other than what the server will confirm.
        switch (which) {
            .original => c.original_dcid.buf[0] ^= 1,
            .initial => {},
            .retry => c.retry_scid = c.original_dcid,
        }
        if (which == .initial) {
            // Another server identity in the parameters than in the header.
            _ = try s.step();
            const a = s.accepted();
            const at = std.mem.find(u8, a.hs.server.options.transport.quic.transport_parameters.?, a.local_cids.list[0].cid.slice()).?;
            a.tp_buf[at] ^= 1;
        }
        while (c.closed == null) try testing.expect(try s.step());
        // The TLS transcript is intact in the first and last cases; in the middle one the
        // server's own message was changed before it was sent, or was sent already.
        if (which == .initial and c.closed.?.reason != .local) continue;
        try testing.expectEqual(0x08, c.closed.?.code);
    }
}

// ---- random input ----

test "random payloads under valid keys, to either side, never crash" {
    var prng: std.Random.DefaultPrng = .init(0x6a5);
    const rng = prng.random();
    for (0..400) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const s = try connected(.{ .seed = round });
        defer s.destroy();
        const to_server = rng.boolean();
        for (0..60) |_| {
            var payload: [300]u8 = undefined;
            const n = rng.intRangeAtMost(usize, 1, payload.len);
            rng.bytes(payload[0..n]);
            // Mostly plausible frames with small fields, or the first byte ends it at once.
            var i: usize = 0;
            while (i < n) : (i += rng.intRangeAtMost(usize, 1, 6)) payload[i] = rng.uintLessThan(u8, 0x20);
            if (try inject(s, to_server, payload[0..n])) |_| break;
            if (rng.uintLessThan(u8, 4) == 0) for (0..5) |_| {
                _ = try s.step();
            };
            var buf: [100]u8 = undefined;
            while (s.client.nextEvent()) |e| if (e == .readable) {
                _ = s.client.read(e.readable, &buf) catch {};
            };
            while (s.server.nextEvent()) |e| if (e.event == .readable) {
                _ = e.connection.read(e.event.readable, &buf) catch {};
            };
            if (s.server.connections().len == 0) break;
        }
    }
}

fn corrupt(s: *Sim, _: bool, bytes: []u8) bool {
    const rng = s.prng.random();
    if (rng.uintLessThan(u8, 5) == 0) {
        for (0..rng.intRangeAtMost(usize, 1, 4)) |_| bytes[rng.uintLessThan(usize, bytes.len)] ^= rng.int(u8);
    }
    return true;
}

test "a link that corrupts one datagram in five only looks lossy" {
    for (0..40) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const s = try Sim.create(testing.allocator, .{ .seed = seed });
        defer s.destroy();
        s.tap = corrupt;
        var sent = false;
        var done = false;
        var buf: [4096]u8 = undefined;
        while (!done) {
            try testing.expect(try s.step());
            while (s.client.nextEvent()) |e| switch (e) {
                .connected => {
                    const id = try s.client.open(.uni);
                    _ = try s.client.write(id, &@as([20_000]u8, @splat(7)));
                    try s.client.finishStream(id);
                    sent = true;
                },
                .closed => return error.TestUnexpectedResult,
                else => {},
            };
            while (s.server.nextEvent()) |e| switch (e.event) {
                .readable => |id| while (true) switch (try e.connection.read(id, &buf)) {
                    .data => |n| if (n == 0) break else try testing.expect(std.mem.allEqual(u8, buf[0..n], 7)),
                    .end => {
                        done = true;
                        break;
                    },
                    .reset => return error.TestUnexpectedResult,
                },
                else => {},
            };
        }
    }
}

test "random datagrams at an endpoint make no connection and little noise" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var prng: std.Random.DefaultPrng = .init(5);
    const rng = prng.random();
    var buf: [1500]u8 = undefined;
    var in: usize = 0;
    var out: usize = 0;
    for (0..20_000) |i| {
        var pkt: [1300]u8 = undefined;
        const n = rng.uintAtMost(usize, pkt.len);
        rng.bytes(&pkt);
        if (i % 2 == 0) pkt[0..7].* = .{ 0xc0, 0, 0, 0, 1, 8, pkt[6] };
        in += n;
        s.now += 100;
        s.server.receive(s.now, s.client_addr, pkt[0..n]);
        while (s.server.poll(s.now, &buf)) |d| out += d.bytes.len;
    }
    try testing.expectEqual(0, s.server.connections().len);
    try testing.expect(out < in / 10);
}

test "running out of memory anywhere closes cleanly and leaks nothing" {
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
        const s = Sim.create(testing.allocator, .{ .connection_gpa = failing.allocator() }) catch |e| {
            if (e == error.OutOfMemory) continue;
            return e;
        };
        defer s.destroy();
        for (0..60) |_| if (!(s.step() catch false)) break;
        while (s.client.nextEvent()) |e| if (e == .connected) {
            const id = s.client.open(.bidi) catch continue;
            _ = s.client.write(id, "hello") catch {};
        };
        for (0..20) |_| if (!(s.step() catch false)) break;
        if (!failing.has_induced_failure) break;
    }
    errdefer std.debug.print("found {d}\n", .{index});
    try testing.expect(index > 30);
}

// ---- the TLS client alone ----

/// The TLS client and zig_tls's server joined without QUIC. `change` may alter each piece the
/// server sends; `cut` is how many bytes are handed over at a time.
const TlsPair = struct {
    s: *Sim,
    client: quic.tls_client.Handshake,
    server: quic.tls.Handshake,
    tp: [64]u8 = undefined,

    const Piece = struct { level: quic.tls.Level, from: usize, to: usize };
    const Pieces = struct {
        buf: [8192]u8 = undefined,
        used: usize = 0,
        list: [8]Piece = undefined,
        len: usize = 0,

        /// Take every event `hs` has, keeping what it wants sent.
        fn drain(x: *Pieces, hs: anytype) void {
            while (hs.nextEvent()) |ev| if (ev == .write) {
                const w = ev.write;
                @memcpy(x.buf[x.used..][0..w.bytes.len], w.bytes);
                x.list[x.len] = .{ .level = w.level, .from = x.used, .to = x.used + w.bytes.len };
                x.used += w.bytes.len;
                x.len += 1;
            };
        }
    };

    /// Returns how many bytes the server sent.
    fn run(p: *TlsPair, change_at: ?usize, change_xor: u8, cut: usize) !usize {
        var seen: usize = 0;
        try p.client.start();
        while (true) {
            var up: Pieces = .{};
            up.drain(&p.client);
            var down: Pieces = .{};
            for (up.list[0..up.len]) |x| {
                p.server.feed(x.level, up.buf[x.from..x.to]) catch return error.ServerFailed;
                down.drain(&p.server);
            }
            if (down.len == 0) return seen;
            var answer: Pieces = .{};
            for (down.list[0..down.len]) |x| {
                const bytes = down.buf[x.from..x.to];
                if (change_at) |at| if (at >= seen and at < seen + bytes.len) {
                    bytes[at - seen] ^= change_xor;
                };
                seen += bytes.len;
                var i: usize = 0;
                while (i < bytes.len) {
                    const m = @min(cut, bytes.len - i);
                    try p.client.feed(x.level, bytes[i..][0..m]);
                    answer.drain(&p.client);
                    i += m;
                }
            }
            for (answer.list[0..answer.len]) |x| {
                p.server.feed(x.level, answer.buf[x.from..x.to]) catch return error.ServerFailed;
                while (p.server.nextEvent()) |_| {}
            }
        }
    }
};

fn tlsPair(s: *Sim) TlsPair {
    return .{
        .s = s,
        .client = .init(testing.allocator, &s.tls_client, &.{ 0x0f, 0 }),
        .server = .init(testing.allocator, &s.tls_server, .{ .transport = .{ .quic = .{ .transport_parameters = &.{ 0x0f, 0 } } } }),
    };
}

test "TLS client: a handshake cut into single bytes completes" {
    for ([_]usize{ 1, 7, 4096 }) |cut| {
        const s = try Sim.create(testing.allocator, .{});
        defer s.destroy();
        var p = tlsPair(s);
        defer p.client.deinit();
        defer p.server.deinit();
        _ = try p.run(null, 0, cut);
        try testing.expect(p.client.isComplete() and p.server.isComplete());
    }
}

test "TLS client: no changed byte of the server's flight goes unnoticed" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    const total = blk: {
        var p = tlsPair(s);
        defer p.client.deinit();
        defer p.server.deinit();
        break :blk try p.run(null, 0, 4096);
    };
    try testing.expect(total > 600);
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..total) |at| {
        errdefer std.debug.print("found byte {d}\n", .{at});
        var p = tlsPair(s);
        defer p.client.deinit();
        defer p.server.deinit();
        const result = p.run(at, prng.random().intRangeAtMost(u8, 1, 255), 4096);
        // A longer length field just waits for the rest; everything else is an error.
        if (result) |_| {} else |e| try testing.expect(e == error.HandshakeFailed or e == error.ServerFailed);
        try testing.expect(!p.server.isComplete());
        try testing.expect(!p.client.isComplete());
    }
}

// ---- for `zig build test --fuzz` ----

test "fuzz: packet, frame and transport parameter parsers" {
    try testing.fuzz({}, fuzzParsers, .{ .corpus = &.{ "\xc0\x00\x00\x00\x01\x08", "\x02\x05\x00\x01\x00\x00\x00", "\x01\x01\x05" } });
}

fn fuzzParsers(_: void, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const b = buf[0..smith.slice(&buf)];
    if (quic.packet.parse(b, 8)) |p| try testing.expect(p.len > 0 and p.len <= b.len) else |_| {}
    _ = quic.transport_params.Params.parse(b, .server) catch {};
    var it: quic.frame.Iterator = .init(b, .application);
    while (it.next() catch null) |f| if (f == .ack) {
        var r = f.ack.iterator();
        while (r.next()) |x| try testing.expect(x.smallest <= x.largest);
    };
}

test "TLS client: what EncryptedExtensions must and must not hold" {
    const alpn = [_]u8{ 0, 16, 0, 7, 0, 5, 4, 't', 'e', 's', 't' };
    const params = [_]u8{ 0, 0x39, 0, 2, 0x0f, 0 };
    const variants = [_]struct { ext: []const u8, alert: ?u8 }{
        .{ .ext = &(alpn ++ params), .alert = null },
        .{ .ext = &params, .alert = 120 },
        .{ .ext = &alpn, .alert = 109 },
        .{ .ext = &(alpn ++ params ++ params), .alert = 47 },
        .{ .ext = &(alpn ++ params ++ .{ 0, 42, 0, 0 }), .alert = 110 }, // early_data
        .{ .ext = &(params ++ .{ 0, 16, 0, 5, 0, 3, 2, 'h', '9' }), .alert = 47 }, // never offered
        .{ .ext = &(params ++ .{ 0, 16, 0, 12, 0, 10, 4, 't', 'e', 's', 't', 4, 't', 'e', 's', 't' }), .alert = 50 }, // two
        .{ .ext = &(alpn ++ .{ 0, 0x39, 0, 9, 1 }), .alert = 50 }, // cut short
    };
    for (variants, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const s = try Sim.create(testing.allocator, .{});
        defer s.destroy();
        var p = tlsPair(s);
        defer p.client.deinit();
        defer p.server.deinit();
        try p.client.start();
        var up: TlsPair.Pieces = .{};
        up.drain(&p.client);
        try p.server.feed(.initial, up.buf[0..up.used]);
        var down: TlsPair.Pieces = .{};
        down.drain(&p.server);
        try testing.expectEqual(.initial, down.list[0].level);
        try p.client.feed(.initial, down.buf[0..down.list[0].to]);
        while (p.client.nextEvent()) |_| {}
        var msg: [80]u8 = undefined;
        msg[0..6].* = .{ 8, 0, 0, @intCast(c.ext.len + 2), 0, @intCast(c.ext.len) };
        @memcpy(msg[6..][0..c.ext.len], c.ext);
        if (c.alert) |a| {
            try testing.expectError(error.HandshakeFailed, p.client.feed(.handshake, msg[0 .. 6 + c.ext.len]));
            try testing.expectEqual(a, p.client.alert().?);
        } else try p.client.feed(.handshake, msg[0 .. 6 + c.ext.len]);
    }
}

test "a PATH_RESPONSE that does not echo the challenge proves nothing" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    var buf: [1500]u8 = undefined;
    const elsewhere = sim.address(66, 6);
    c.receive(s.now, elsewhere, try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    try testing.expect(c.path.addr.eql(elsewhere) and !c.path.validated);
    c.receive(s.now, elsewhere, try seal(s.client, .application, &.{ 0x1b, 1, 2, 3, 4, 5, 6, 7, 8 }, 0, &buf));
    try testing.expect(!c.path.validated);
    c.receive(s.now, elsewhere, try seal(s.client, .application, &(.{0x1b} ++ c.path.challenge), 0, &buf));
    try testing.expect(c.path.validated);
}
