//! One test for each rule that no other test would miss: what is dropped in silence and what
//! closes the connection, limits on time and use, and what has to be counted.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const hostile = @import("hostile_test.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Sim = sim.Sim;
const Connection = quic.Connection;
const ConnId = quic.packet.ConnId;
const h3 = quic.h3;
const connected = hostile.connected;
const inject = hostile.inject;
const seal = hostile.seal;

const elsewhere = sim.address(9, 9999);

/// PING and enough PADDING for an Initial packet.
const full_ping = [_]u8{1} ++ @as([1180]u8, @splat(0));

/// Whether `to` processed the packet that `from` sealed last.
fn processed(from: *Connection, to: *Connection, which: quic.packet.Space) bool {
    const i = @backingInt(which);
    return to.spaces[i].received.contains(from.spaces[i].next_pn - 1);
}

/// A server that has answered the client's first datagram, which has not arrived yet.
fn started(o: sim.Options) !*Sim {
    const s = try Sim.create(gpa, o);
    errdefer s.destroy();
    while (s.server.connections().len == 0) try testing.expect(try s.step());
    return s;
}

fn settle(s: *Sim) !void {
    const until = s.now + 500_000;
    while (try s.stepBefore(until)) {}
}

// ---- before the handshake is over ----

test "a server drops Initial packets that are too small, renamed, or from another address" {
    var buf: [1500]u8 = undefined;
    const s = try started(.{});
    defer s.destroy();
    const c = s.accepted();
    // Section 14.1.
    c.receive(s.now, s.client_addr, try seal(s.client, .initial, full_ping[0..1000], 0, &buf));
    try testing.expect(!processed(s.client, c, .initial));
    // Section 7.2: the Source Connection ID does not change.
    const name = &s.client.local_cids.list[0].cid.buf[0];
    name.* ^= 1;
    c.receive(s.now, s.client_addr, try seal(s.client, .initial, &full_ping, 0, &buf));
    name.* ^= 1;
    try testing.expect(!processed(s.client, c, .initial));
    // Section 9: no migration before the handshake is confirmed.
    c.receive(s.now, elsewhere, try seal(s.client, .initial, &full_ping, 0, &buf));
    try testing.expect(!processed(s.client, c, .initial));

    c.receive(s.now, s.client_addr, try seal(s.client, .initial, &full_ping, 0, &buf));
    try testing.expect(processed(s.client, c, .initial));
}

test "section 12.2: a coalesced packet for another connection ID is ignored" {
    for ([_]bool{ true, false }) |same| {
        const s = try started(.{});
        defer s.destroy();
        var buf: [3000]u8 = undefined;
        const first = try seal(s.client, .initial, &full_ping, 0, &buf);
        const id = &s.client.remote_cids.list[s.client.remote_cids.active].cid.buf[0];
        if (!same) id.* ^= 1;
        const second = try seal(s.client, .initial, &full_ping, 0, buf[first.len..]);
        s.accepted().receive(s.now, s.client_addr, buf[0 .. first.len + second.len]);
        try testing.expectEqual(same, processed(s.client, s.accepted(), .initial));
    }
}

test "section 14.1: a server's datagram that asks for an acknowledgment in an Initial is full size" {
    // HelloRetryRequest leaves it with little to say.
    const s = try Sim.create(gpa, .{ .server_groups = &.{.secp256r1} });
    defer s.destroy();
    s.tap = struct {
        fn f(x: *Sim, to_server: bool, bytes: []u8) bool {
            if (!to_server and x.tap_state == 0) x.tap_state = bytes.len;
            return true;
        }
    }.f;
    while (s.tap_state == 0) try testing.expect(try s.step());
    try testing.expect(s.tap_state >= 1200);
}

test "section 7.3: the server's parameters name the connection ID its packets came from" {
    const s = try started(.{});
    defer s.destroy();
    // The parameters were written when the connection was made; its packets say another name.
    s.accepted().local_cids.list[0].cid.buf[0] ^= 1;
    while (s.client.closed == null) try testing.expect(try s.step());
    try testing.expectEqual(.local, s.client.closed.?.reason);
    try testing.expectEqual(0x08, s.client.closed.?.code);
}

test "RFC 9001 section 4.9.1: a client forgets the Initial keys once it sent a Handshake packet" {
    const s = try Sim.create(gpa, .{});
    defer s.destroy();
    var buf: [quic.Config.max_datagram_limit]u8 = undefined;
    while (s.client.spaces[1].next_pn == 0) {
        try testing.expect(try s.step());
        while (s.client.poll(s.now, &buf)) |d| try s.send(true, s.client_addr, d.to, d.bytes);
    }
    try testing.expect(s.client.spaces[0].discarded);
}

/// The client's first datagram, and what its header said.
fn firstFlight(s: *Sim, buf: []u8) !quic.packet.Long {
    const d = s.client.poll(s.now, buf).?;
    return (try quic.packet.parse(d.bytes, 0)).header.long;
}

test "section 17.2.5.2: one Retry is believed, and only before anything else arrived" {
    const s = try Sim.create(gpa, .{});
    defer s.destroy();
    var buf: [1500]u8 = undefined;
    const h = try firstFlight(s, &buf);
    for ([_][]const u8{ "first", "other" }) |token| {
        var out: [200]u8 = undefined;
        var w: quic.wire.Writer = .init(&out);
        const scid = ConnId.from(&.{ token[0], 2, 3, 4, 5, 6, 7, 8 }).?;
        try quic.protection.writeRetry(&w, h.dcid.slice(), h.scid, scid, token);
        s.client.receive(s.now, s.server_addr, out[0..w.pos]);
        try testing.expectEqualStrings("first", s.client.token);
    }

    const late = try Sim.create(gpa, .{});
    defer late.destroy();
    const l = try firstFlight(late, &buf);
    const dcid = l.dcid;
    const scid = l.scid;
    while (!late.client.got_packet) try testing.expect(try late.step());
    var out: [200]u8 = undefined;
    var w: quic.wire.Writer = .init(&out);
    try quic.protection.writeRetry(&w, dcid.slice(), scid, ConnId.from("retried!").?, "token");
    late.client.receive(late.now, late.server_addr, out[0..w.pos]);
    try testing.expectEqual(null, late.client.retry_scid);
    // Section 6.2: nor Version Negotiation.
    w = .init(&out);
    try quic.packet.writeVersionNegotiation(&w, dcid.slice(), scid.slice(), 0, 0);
    out[w.pos - 8 ..][0..8].* = .{ 0, 0, 0, 2, 0, 0, 0, 3 };
    late.client.receive(late.now, late.server_addr, out[0..w.pos]);
    try testing.expect(late.client.closed == null);
}

/// An Initial packet with a PING, as any client could make it, `size` bytes long.
fn clientInitial(buf: []u8, dcid: ConnId, scid: ConnId, token: []const u8, size: usize) ![]u8 {
    const secrets = quic.protection.initialSecrets(dcid.slice());
    const keys: quic.protection.Keys = .derive(.aes_128_gcm_sha256, &secrets.client);
    var w: quic.wire.Writer = .init(buf);
    const at = try quic.packet.writeLong(&w, .initial, dcid, scid, token, 0, 4);
    const start = w.pos;
    try w.bytes(&.{1});
    try w.splat(0, size - 16 - w.pos);
    const len = w.pos - start;
    quic.packet.patchLength(buf, at, 4 + len + 16);
    return buf[0..quic.protection.protect(&keys, 0, buf, at.pn_offset, 4, len)];
}

test "section 14.1 and 7.2: which first Initial packets make a connection" {
    const scid = ConnId.from("client").?;
    for ([_]struct { []const u8, usize, usize }{ .{ "12345678", 1200, 1 }, .{ "12345678", 1199, 0 }, .{ "1234567", 1200, 0 } }) |c| {
        const s = try Sim.create(gpa, .{});
        defer s.destroy();
        var buf: [1500]u8 = undefined;
        s.server.receive(s.now, s.client_addr, try clientInitial(&buf, ConnId.from(c[0]).?, scid, "", c[1]));
        try testing.expectEqual(c[2], s.server.connections().len);
    }
}

test "section 8.1.4: a Retry token holds for one address, port and connection ID" {
    const Case = enum { right, port, id };
    for ([_]Case{ .right, .port, .id }) |case| {
        const s = try Sim.create(gpa, .{ .retry_above = 0 });
        defer s.destroy();
        while (s.client.token.len == 0) try testing.expect(try s.step());
        var dcid = s.client.remote_cids.current();
        var from = s.client_addr;
        if (case == .port) from.port += 1;
        if (case == .id) dcid.buf[0] ^= 1;
        var buf: [1500]u8 = undefined;
        s.server.receive(s.now, from, try clientInitial(&buf, dcid, s.client.local_cids.list[0].cid, s.client.token, 1200));
        try testing.expectEqual(@as(usize, @intFromBool(case == .right)), s.server.connections().len);
    }
}

test "section 10.2.3: closing during the handshake does not show the application's reason" {
    const s = try started(.{});
    defer s.destroy();
    s.client.close(s.now, 77, "secret");
    while (s.accepted().closed == null) try testing.expect(try s.step());
    const c = s.accepted().closed.?;
    try testing.expectEqual(0x0c, c.code);
    try testing.expect(!c.application);
    try testing.expectEqualStrings("", c.text());
}

test "RFC 9002 section 6.2.1: 1-RTT packets start no probe before the handshake is confirmed" {
    const s = try Sim.create(gpa, .{});
    defer s.destroy();
    while (!s.client.complete) try testing.expect(try s.step());
    try testing.expect(!s.client.isConfirmed());
    s.client.ping();
    try s.flush();
    const c = s.client;
    try testing.expect(c.spaces[2].eliciting_in_flight > 0);
    // Only the 1-RTT packet is outstanding.
    c.spaces[1].eliciting_in_flight = 0;
    for (&c.spaces) |*x| x.ack_at = null;
    try testing.expect(c.deadline(s.now).? > s.now + 5_000_000);
}

test "RFC 9001 section 5.7: a server processes no 1-RTT packet before the client's Finished" {
    const s = try Sim.create(gpa, .{});
    defer s.destroy();
    while (!s.client.complete) try testing.expect(try s.step());
    try testing.expect(!s.accepted().complete);
    var buf: [200]u8 = undefined;
    s.server.receive(s.now, s.client_addr, try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    try testing.expect(!processed(s.client, s.accepted(), .application));
}

// ---- once connected ----

test "section 9: a client takes nothing from another address" {
    const s = try connected(.{});
    defer s.destroy();
    var buf: [200]u8 = undefined;
    s.client.receive(s.now, elsewhere, try seal(s.accepted(), .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    try testing.expect(!processed(s.accepted(), s.client, .application));
    try testing.expect(s.client.path.addr.eql(s.server_addr));
}

test "section 13.2.3: a packet older than what is still remembered is not processed again" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    const old = s.client.spaces[2].next_pn;
    var first: [100]u8 = undefined;
    const pkt = try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &first);
    var copy: [100]u8 = undefined;
    @memcpy(copy[0..pkt.len], pkt);
    c.receive(s.now, s.client_addr, pkt);
    // Gaps, until the first packets have been forgotten.
    while (c.spaces[2].recv_floor <= old + 4) {
        s.client.spaces[2].next_pn += 1;
        try testing.expectEqual(null, try inject(s, true, &.{ 1, 0, 0, 0 }));
    }
    const floor = c.spaces[2].recv_floor;
    c.receive(s.now, s.client_addr, copy[0..pkt.len]);
    // Taking it would put it below all the others, where it is the next to be forgotten.
    try testing.expectEqual(floor, c.spaces[2].recv_floor);
}

test "section 10.2.1: a closing server answers less and less" {
    const s = try connected(.{});
    defer s.destroy();
    var buf: [200]u8 = undefined;
    var out: [1500]u8 = undefined;
    const c = s.accepted();
    c.close(s.now, 0, "");
    var answers: usize = 0;
    for (0..64) |_| {
        while (c.poll(s.now, &out)) |_| answers += 1;
        c.receive(s.now, s.client_addr, try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    }
    try testing.expect(answers > 1 and answers <= 8);
}

test "RFC 9001 section 6.6: limits on the use of one key" {
    const aead_limit = 0x0f;
    {
        const s = try connected(.{});
        defer s.destroy();
        const c = s.accepted();
        c.failed_opens = c.keys.suite.integrityLimit() - 1;
        var buf: [200]u8 = undefined;
        const pkt = try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf);
        pkt[pkt.len - 1] ^= 1;
        c.receive(s.now, s.client_addr, pkt);
        try testing.expectEqual(aead_limit, c.closed.?.code);
    }
    for ([_]bool{ true, false }) |at_limit| {
        const s = try connected(.{});
        defer s.destroy();
        const c = s.client;
        c.ping();
        try settle(s);
        const phase = c.keys.phase;
        const limit = c.keys.suite.confidentialityLimit();
        c.keys.sealed = if (at_limit) limit else limit / 2;
        c.ping();
        var out: [1500]u8 = undefined;
        while (c.poll(s.now, &out)) |_| {}
        if (at_limit) {
            try testing.expectEqual(aead_limit, c.closed.?.code);
        } else {
            // New keys in good time, though the configuration never asks for them.
            try testing.expect(c.closed == null and c.keys.phase != phase);
        }
    }
}

test "section 4.1: a stream given up returns all its credit to the connection" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    try testing.expectEqual(null, try inject(s, true, &.{ 0x0a, 0, 2, 'x', 'x' }));
    const before = c.data_consumed;
    // Reset with a final size of 100.
    try testing.expectEqual(null, try inject(s, true, &.{ 0x04, 0, 0, 0x40, 100 }));
    try testing.expectEqual(before + 100, c.data_consumed);
    // Ten bytes that nobody reads, then five more that nobody wants.
    try testing.expectEqual(null, try inject(s, true, &(.{ 0x0a, 4, 10 } ++ @as([10]u8, @splat('x')))));
    try c.stopSending(4, 0);
    try testing.expectEqual(before + 110, c.data_consumed);
    try testing.expectEqual(null, try inject(s, true, &(.{ 0x0e, 4, 10, 5 } ++ @as([5]u8, @splat('x')))));
    try testing.expectEqual(before + 115, c.data_consumed);
}

test "sections 8.2.1 and 9.3: the challenge to a new address is full size, an answer elsewhere at most three times the question" {
    const s = try connected(.{});
    defer s.destroy();
    var buf: [1500]u8 = undefined;
    var out: [1500]u8 = undefined;
    const small = try seal(s.client, .application, &(.{0x1a} ++ @as([8]u8, @splat(7))), 0, &buf);
    s.server.receive(s.now, elsewhere, small);
    var sent: usize = 0;
    while (s.server.poll(s.now, &out)) |d| if (d.to.eql(elsewhere)) {
        sent += d.bytes.len;
    };
    try testing.expect(sent > 0 and sent <= 3 * small.len);

    s.server.receive(s.now, elsewhere, try seal(s.client, .application, &full_ping, 0, &buf));
    var largest: usize = 0;
    while (s.server.poll(s.now, &out)) |d| if (d.to.eql(elsewhere)) {
        largest = @max(largest, d.bytes.len);
    };
    try testing.expect(largest >= 1200);
}

test "section 8: an answer that waited while its address was in use has no budget of its own" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    var buf: [200]u8 = undefined;
    var out: [1500]u8 = undefined;
    // No room in the congestion window, so that the answer has to wait.
    c.cc.in_flight = 1 << 30;
    const question = try seal(s.client, .application, &(.{ 0x01, 0x1a } ++ @as([8]u8, @splat(7))), 0, &buf);
    const asked = question.len;
    s.server.receive(s.now, elsewhere, question);
    try testing.expect(c.path.addr.eql(elsewhere));
    c.spaces[2].ack_now = true;
    var sent: usize = 0;
    for (0..2) |_| {
        while (s.server.poll(s.now, &out)) |d| if (d.to.eql(elsewhere)) {
            sent += d.bytes.len;
        };
        try testing.expectEqual(null, try inject(s, true, &.{ 1, 0, 0, 0 }));
        try testing.expect(c.path.addr.eql(s.client_addr));
    }
    try testing.expect(sent > 0 and sent <= 3 * asked);
}

test "section 9.3.2: an address that never answers is left for the one before, unasked" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    var buf: [200]u8 = undefined;
    var out: [1500]u8 = undefined;
    s.server.receive(s.now, elsewhere, try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    try testing.expect(c.path.addr.eql(elsewhere));
    const until = c.path.validate_by.?;
    while (s.now < until) {
        while (s.server.poll(s.now, &out)) |_| {}
        s.now = @max(s.now + 1, @min(until, s.server.deadline(s.now).?));
        s.server.onTimeout(s.now);
    }
    try testing.expect(c.closed == null and c.path.addr.eql(s.client_addr));
}

test "section 9.3: an older packet from another address does not move the connection" {
    const s = try connected(.{});
    defer s.destroy();
    var old: [200]u8 = undefined;
    const late = try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &old);
    try testing.expectEqual(null, try inject(s, true, &.{ 1, 0, 0, 0 }));
    s.server.receive(s.now, elsewhere, late);
    try testing.expect(s.accepted().path.addr.eql(s.client_addr));
}

test "RFC 9002 section 5.3: the peer's word on its delay counts up to its max_ack_delay" {
    const s = try connected(.{});
    defer s.destroy();
    try settle(s);
    const c = s.accepted();
    c.ping();
    var out: [1500]u8 = undefined;
    while (c.poll(s.now, &out)) |_| {}
    const before = c.rtt.smoothed;
    s.now += 200_000;
    const pn: u8 = @intCast(c.spaces[2].next_pn - 1);
    // A delay of 2^20 units of 8 microseconds.
    try testing.expectEqual(null, try inject(s, true, &.{ 0x02, pn, 0x80, 0x10, 0, 0, 0, 0 }));
    try testing.expectEqual((7 * before + 200_000 - 25_000) / 8, c.rtt.smoothed);
}

test "RFC 9002 section 6.1.1: a packet is lost once one three later is acknowledged, not two" {
    const s = try connected(.{});
    defer s.destroy();
    try settle(s);
    const c = s.accepted();
    const first = c.spaces[2].next_pn;
    var out: [1500]u8 = undefined;
    for (0..4) |_| {
        c.ping();
        try testing.expect(c.poll(s.now, &out) != null);
        // The peer has not said a word, but there must be room for all four.
        c.cc.in_flight = 0;
    }
    const State = enum { waiting, lost };
    for ([_]struct { u8, State }{ .{ 2, .waiting }, .{ 3, .lost } }) |x| {
        try testing.expectEqual(null, try inject(s, true, &.{ 0x02, @intCast(first + x[0]), 0, 0, 0 }));
        const waiting = for (c.spaces[2].sent.items[c.spaces[2].sent_head..]) |p| {
            if (p.pn == first) break p.state == .outstanding;
        } else false;
        try testing.expectEqual(x[1] == .waiting, waiting);
    }
}

test "section 18.2: a stateless reset token is 16 bytes" {
    const Params = quic.transport_params.Params;
    const bytes = [_]u8{ 0x02, 17 } ++ @as([17]u8, @splat(1));
    try testing.expectError(error.TransportParameterError, Params.parse(&bytes, .server));
    _ = try Params.parse(&([_]u8{ 0x02, 16 } ++ @as([16]u8, @splat(1))), .server);
}

test "section 19.15: NEW_CONNECTION_ID to someone who sends to an empty ID" {
    var r: quic.cids.Remote = .init(.{ .buf = @splat(0), .len = 0 });
    try testing.expectError(error.ProtocolViolation, r.add(.{ .seq = 1, .retire_prior_to = 0, .cid = ConnId.from("abcd").?, .reset_token = @splat(0) }));
}

test "section 19.15: one connection ID has one reset token" {
    const id = struct {
        fn f(token: u8) quic.frame.NewConnectionId {
            return .{ .seq = 1, .retire_prior_to = 0, .cid = ConnId.from("abcd").?, .reset_token = @splat(token) };
        }
    }.f;
    var r: quic.cids.Remote = .init(ConnId.from("zero").?);
    try r.add(id(1));
    try r.add(id(1));
    try testing.expectError(error.ProtocolViolation, r.add(id(2)));
}

// ---- HTTP/3 ----

/// Our HTTP/3 on one side; the other writes `streams`, each on a stream of its own.
const Raw = struct { dir: quic.stream.Dir, bytes: []const u8 };

fn codeFor(victim_is_client: bool, config: h3.Config, list: []const Raw, stop_control: bool) !?u64 {
    const s = try connected(.{});
    defer s.destroy();
    const victim, const peer = if (victim_is_client) .{ s.client, s.accepted() } else .{ s.accepted(), s.client };
    var h: h3.Connection = .init(gpa, victim, config);
    defer h.deinit();
    h.onQuic(s.now, .connected);
    for (list) |x| _ = try peer.write(try peer.open(x.dir), x.bytes);
    const until = s.now + 300_000;
    var stopped = !stop_control;
    while (try s.stepBefore(until)) {
        while (victim.nextEvent()) |ev| h.onQuic(s.now, ev);
        while (h.nextEvent()) |_| {}
        while (peer.nextEvent()) |ev| if (ev == .readable and !stopped) {
            stopped = true;
            try peer.stopSending(ev.readable, 0);
        };
    }
    return if (victim.closed) |c| c.code else null;
}

test "RFC 9114 sections 4.6, 5.2, 6.1 and 6.2: streams and IDs that a peer may not use" {
    const settings = [_]u8{ 0, 4, 0 };
    const Case = struct { what: []const u8, client: bool, list: []const Raw, code: ?h3.Code, stop: bool = false };
    // Refers to an entry that has not been inserted yet.
    const waiting = [_]u8{ 1, 3, 2, 0, 0x80 };
    for ([_]Case{
        .{ .what = "settings alone", .client = true, .list = &.{.{ .dir = .uni, .bytes = &settings }}, .code = null },
        .{ .what = "GOAWAY that names no request", .client = true, .list = &.{.{ .dir = .uni, .bytes = &(settings ++ .{ 7, 1, 1 }) }}, .code = .id_error },
        .{ .what = "push without permission", .client = true, .list = &.{.{ .dir = .uni, .bytes = &.{ 1, 0 } }}, .code = .id_error },
        .{ .what = "a request stream from a server", .client = true, .list = &.{.{ .dir = .bidi, .bytes = &.{ 0x21, 0 } }}, .code = .stream_creation_error },
        .{ .what = "two control streams", .client = false, .list = &.{ .{ .dir = .uni, .bytes = &settings }, .{ .dir = .uni, .bytes = &settings } }, .code = .stream_creation_error },
        .{ .what = "our control stream refused", .client = false, .list = &.{}, .code = .closed_critical_stream, .stop = true },
        .{ .what = "one blocked stream", .client = false, .list = &.{.{ .dir = .bidi, .bytes = &waiting }}, .code = null },
        .{ .what = "one blocked stream too many", .client = false, .list = &.{ .{ .dir = .bidi, .bytes = &waiting }, .{ .dir = .bidi, .bytes = &waiting } }, .code = .qpack_decompression_failed },
    }) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.what});
        const got = try codeFor(c.client, .{ .qpack_blocked_streams = 1 }, c.list, c.stop);
        try testing.expectEqual(if (c.code) |x| @as(?u64, @backingInt(x)) else null, got);
    }
}

test "HTTP/3: after a connection error nothing more is read from its streams" {
    const s = try connected(.{});
    defer s.destroy();
    var h: h3.Connection = .init(gpa, s.accepted(), .{});
    defer h.deinit();
    h.onQuic(s.now, .connected);
    // GET https://a/ from the static table and one literal; trailers whose second line refers to
    // nothing; and trailers again.
    const request = [_]u8{ 1, 8, 0, 0, 0xd1, 0xd7, 0xc1, 0x50, 1, 'a' };
    const broken = [_]u8{ 1, 7, 0, 0, 0x21, 'x', 1, 'y', 0x80 };
    const fine = [_]u8{ 1, 6, 0, 0, 0x21, 'x', 1, 'y' };
    const id = try s.client.open(.bidi);
    _ = try s.client.write(id, &(request ++ broken ++ fine));
    try settle(s);
    while (s.accepted().nextEvent()) |ev| h.onQuic(s.now, ev);
    while (h.nextEvent()) |ev| if (ev == .headers) break;
    var buf: [100]u8 = undefined;
    for (0..3) |_| try testing.expectEqual(0, try h.readBody(id, &buf));
    try testing.expectEqual(@backingInt(h3.Code.qpack_decompression_failed), s.accepted().closed.?.code);
}

test "RFC 9114 section 4.3.1: a request has one Host" {
    const m = quic.h3_message;
    const request = [_]h3.Field{
        .{ .name = ":method", .value = "GET" }, .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/" },     .{ .name = "host", .value = "a" },
    };
    _ = try m.checkRequest(&request);
    try testing.expectError(error.Malformed, m.checkRequest(&(request ++ .{request[3]})));
}

test "RFC 9204 section 4.5.1.1: Required Insert Counts no encoder would write" {
    // Capacity 256: at most 8 entries, so counts are coded modulo 16. Nothing was inserted.
    for ([_][]const u8{
        &.{ 17, 0, 0xd1 }, // over twice the maximum
        &.{ 18, 0, 0xd1 }, // the same, and it would wrap to 1
        &.{ 1, 0, 0xd1 }, // means 0, which has a code of its own
    }) |bytes| {
        var d: quic.qpack.Decoder = .init(gpa, 256, 1000);
        defer d.deinit();
        var s: quic.qpack.Section = .{};
        defer s.deinit(gpa);
        try testing.expectError(error.QpackDecompressionFailed, d.decode(0, bytes, &s));
    }
}

test "RFC 9204 section 4.1.1: integers of up to 62 bits" {
    const zeros: [8]u8 = @splat(0x80);
    // Stream Cancellation for a stream of 2^61 + 63, then of 2^62 + 63.
    for ([_]struct { u8, bool }{ .{ 0x20, true }, .{ 0x40, false } }) |x| {
        var e: quic.qpack.Encoder = .init(gpa);
        defer e.deinit();
        const got = e.onDecoderStream(&([_]u8{0x7f} ++ zeros ++ [_]u8{x[0]}));
        if (x[1]) try got else try testing.expectError(error.QpackDecoderStreamError, got);
    }
}

test "the encoder remembers a bounded number of sections that were not acknowledged" {
    var e: quic.qpack.Encoder = .init(gpa);
    defer e.deinit();
    try e.setCapacity(256, 256);
    e.may_block = true;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (0..5000) |i| {
        out.clearRetainingCapacity();
        try e.encode(i * 4, &.{.{ .name = "x-a", .value = "b" }}, &out);
    }
    try testing.expect(e.outstanding.items.len > 0 and e.outstanding.items.len <= 2000);
}
