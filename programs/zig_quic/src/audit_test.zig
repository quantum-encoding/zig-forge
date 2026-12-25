//! What a peer, or time, can do to state that outlives one packet: bounds on what is
//! remembered, timers that must move on, keys and connection IDs kept or dropped at the right
//! moment, and HTTP/3 streams that end while something still waits to be sent.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const hostile = @import("hostile_test.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Sim = sim.Sim;
const h3 = quic.h3;
const Field = h3.Field;
const connected = hostile.connected;
const inject = hostile.inject;
const seal = hostile.seal;

fn drainPoll(s: *Sim, server: bool) !usize {
    var buf: [quic.Config.max_datagram_limit]u8 = undefined;
    var n: usize = 0;
    if (server) {
        while (s.server.poll(s.now, &buf)) |_| n += 1;
    } else while (s.client.poll(s.now, &buf)) |_| {
        n += 1;
    }
    return n;
}

/// Run until nothing is on the wire and no timer is near.
fn settle(s: *Sim) !void {
    const until = s.now + 500_000;
    while (try s.stepBefore(until)) {}
}

test "a peer that never acknowledges leaves a bounded record of what was sent" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    for (0..20_000) |_| {
        try testing.expectEqual(null, try inject(s, true, &.{0x01}));
        _ = try drainPoll(s, true);
    }
    const sp = &c.spaces[2];
    try testing.expect(sp.sent.items.len - sp.sent_head < 2_000);
}

test "path probes from elsewhere are answered without remembering each" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    var buf: [1500]u8 = undefined;
    var answered: usize = 0;
    for (0..20_000) |_| {
        const pkt = try seal(s.client, .application, &.{ 0x1a, 1, 2, 3, 4, 5, 6, 7, 8 }, 0, &buf);
        c.receive(s.now, sim.address(66, 6), pkt);
        answered += try drainPoll(s, true);
    }
    try testing.expect(c.closed == null and answered >= 20_000);
    const sp = &c.spaces[2];
    try testing.expect(sp.sent.items.len - sp.sent_head < 2_000);
}

test "section 19.16: a connection ID that was not sent yet cannot be retired" {
    const s = try connected(.{});
    defer s.destroy();
    try settle(s);
    // 0 to 3 were sent. Retiring 1 makes number 4, which is still to be sent.
    try testing.expectEqual(0x0a, try inject(s, true, &.{ 0x19, 1, 0x19, 4 }));
}

test "connection IDs retired one after another leave nothing behind" {
    const s = try connected(.{});
    defer s.destroy();
    try settle(s);
    for (1..1000) |seq| {
        var f: [9]u8 = undefined;
        var w: quic.wire.Writer = .init(&f);
        try quic.frame.write(&w, .{ .retire_connection_id = seq });
        for ([_]bool{ true, false }) |to_server| {
            try testing.expectEqual(null, try inject(s, to_server, w.written()));
            // What it issues instead has to be sent before it can be retired; the congestion
            // window sees it acknowledged.
            (if (to_server) s.accepted() else s.client).cc.in_flight = 0;
            _ = try drainPoll(s, to_server);
        }
        s.now += 1000;
    }
    try testing.expect(s.server.routes.count() <= quic.cids.limit + 1);
    try testing.expect(s.client.cid_changes.items.len <= 2 * quic.cids.limit);
}

test "RFC 9001 section 6.1: old read keys stay until the peer has used the new ones" {
    const s = try connected(.{});
    defer s.destroy();
    try settle(s);
    try testing.expect(s.client.updateKeys());
    // The packets that would tell the server are lost; it goes on with the old keys.
    s.now += 5_000_000;
    s.client.onTimeout(s.now);
    const before = s.client.spaces[2].received.last().?.end;
    try testing.expectEqual(null, try inject(s, false, &.{0x01}));
    try testing.expect(s.client.spaces[2].received.last().?.end > before);
    // Once it has, they go after three probe timeouts.
    s.accepted().rotateKeysForTest();
    try testing.expectEqual(null, try inject(s, false, &.{0x01}));
    try testing.expect(s.client.keys.prev_recv != null);
    s.now += 5_000_000;
    s.client.onTimeout(s.now);
    try testing.expect(s.client.keys.prev_recv == null);
}

test "an acknowledgment that may not be sent yet does not keep the timer in the past" {
    const s = try connected(.{});
    defer s.destroy();
    try settle(s);
    const c = s.accepted();
    var buf: [1500]u8 = undefined;
    c.receive(s.now, sim.address(66, 6), try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    _ = try drainPoll(s, true);
    try testing.expect(!c.path.validated);
    c.receive(s.now, sim.address(66, 6), try seal(s.client, .application, &.{ 1, 0, 0, 0 }, 0, &buf));
    c.path.sent = 3 * c.path.received;
    s.now += 26_000;
    c.onTimeout(s.now);
    try testing.expectEqual(0, try drainPoll(s, true));
    try testing.expect(c.deadline(s.now).? > s.now);
}

test "a stream that was read keeps no large buffer" {
    const s = try connected(.{});
    defer s.destroy();
    const c = s.accepted();
    const id = try s.client.open(.bidi);
    const data: [300_000]u8 = @splat('q');
    try testing.expectEqual(data.len, try s.client.write(id, &data));
    var got: usize = 0;
    var buf: [10_000]u8 = undefined;
    while (c.map.get(id) == null or c.map.get(id).?.recv.?.buf.readable().len < data.len) try testing.expect(try s.step());
    try testing.expect(c.map.get(id).?.recv.?.buf.data.capacity > 64 * 1024);
    while (got < data.len) {
        got += (try c.read(id, &buf)).data;
    }
    try testing.expect(c.map.get(id).?.recv.?.buf.data.capacity <= 64 * 1024);
}

test "a stateless reset is recognised down to 21 bytes, and only for an ID in use" {
    for ([_]usize{ 21, 28, 29, 43 }) |len| {
        for ([_]bool{ true, false }) |used| {
            const s = try connected(.{});
            defer s.destroy();
            try settle(s);
            const r = &s.client.remote_cids;
            try testing.expect(r.len > 1);
            const e = for (r.entries(), 0..) |e, i| {
                if ((i == r.active) == used) break e;
            } else unreachable;
            var pkt: [43]u8 = @splat(0x5a);
            pkt[len - 16 ..][0..16].* = e.token.?;
            s.client.receive(s.now, s.server_addr, pkt[0..len]);
            try testing.expectEqual(used, s.client.isDone());
            if (used) try testing.expectEqual(.stateless_reset, s.client.closed.?.reason);
        }
    }
}

test "section 17.2.2: a client drops a server's Initial packet that has a token" {
    for ([_][]const u8{ "", "token" }) |token| {
        const s = try Sim.create(gpa, .{});
        defer s.destroy();
        var out: [1500]u8 = undefined;
        const hello = s.client.poll(s.now, &out).?;
        const l = (try quic.packet.parse(hello.bytes, 0)).header.long;
        const keys: quic.protection.Keys = .derive(.aes_128_gcm_sha256, &quic.protection.initialSecrets(l.dcid.slice()).server);
        var buf: [100]u8 = undefined;
        var w: quic.wire.Writer = .init(&buf);
        const at = try quic.packet.writeLong(&w, .initial, l.scid, l.dcid, token, 0, 1);
        try w.bytes(&.{ 1, 0, 0, 0 });
        quic.packet.patchLength(&buf, at, 1 + 4 + 16);
        const n = quic.protection.protect(&keys, 0, &buf, at.pn_offset, 1, 4);
        s.client.receive(s.now, s.server_addr, buf[0..n]);
        try testing.expectEqual(token.len == 0, s.client.got_packet);
    }
}

test "RFC 8999: Version Negotiation echoes connection IDs of any length" {
    const s = try Sim.create(gpa, .{});
    defer s.destroy();
    var pkt: [1200]u8 = @splat(7);
    pkt[0..6].* = .{ 0xc0, 0xfa, 0xce, 0xb0, 0x0c, 255 };
    pkt[6 + 255] = 255;
    var buf: [1500]u8 = undefined;
    s.server.receive(s.now, s.client_addr, &pkt);
    const d = s.server.poll(s.now, &buf) orelse return error.TestExpectedAnswer;
    const vn = (try quic.packet.parse(d.bytes, 0)).header.version_negotiation;
    try testing.expectEqualSlices(u8, pkt[6 + 256 ..][0..255], vn.dcid);
    try testing.expectEqualSlices(u8, pkt[6..][0..255], vn.scid);
}

test "a connection ID the peer sends again after its retirement is not used again" {
    var r: quic.cids.Remote = .init(quic.packet.ConnId.from("zero").?);
    const id = struct {
        fn f(seq: u64, prior: u64) quic.frame.NewConnectionId {
            return .{ .seq = seq, .retire_prior_to = prior, .cid = quic.packet.ConnId.from(&.{ 1, 2, 3, @intCast(seq) }).?, .reset_token = @splat(@intCast(seq)) };
        }
    }.f;
    try r.add(id(7, 5));
    try r.add(id(5, 5));
    const first = r.list[r.active].seq;
    try r.rotate();
    try r.add(id(first, 5));
    for (r.entries()) |e| try testing.expect(e.seq != first);
}

// ---- HTTP/3 ----

/// Keeps every freed block, zeroed, to the end; a write to one after its release is found then.
const Quarantine = struct {
    held: std.ArrayList(Block) = .empty,

    const Block = struct { mem: []u8, alignment: std.mem.Alignment };

    fn allocator(q: *Quarantine) std.mem.Allocator {
        return .{ .ptr = q, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(_: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        return gpa.rawAlloc(len, a, ra);
    }

    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, _: usize) void {
        const q: *Quarantine = @ptrCast(@alignCast(ctx));
        @memset(mem, 0);
        q.held.append(gpa, .{ .mem = mem, .alignment = a }) catch @panic("out of memory");
    }

    /// Whether every released block was left alone.
    fn finish(q: *Quarantine) bool {
        var clean = true;
        for (q.held.items) |b| {
            if (!std.mem.allEqual(u8, b.mem, 0)) clean = false;
            gpa.rawFree(b.mem, b.alignment, @returnAddress());
        }
        q.held.deinit(gpa);
        return clean;
    }
};

const get = [_]Field{
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":authority", .value = "quic.test" },
    .{ .name = ":path", .value = "/" },
};
const ok = [_]Field{.{ .name = ":status", .value = "200" }};

/// HTTP/3 at both ends, with the events left to the test.
const Web = struct {
    s: *Sim,
    client: h3.Connection,
    server: h3.Connection,

    fn create(server_gpa: std.mem.Allocator) !*Web {
        const w = try gpa.create(Web);
        errdefer gpa.destroy(w);
        const s = try Sim.create(gpa, .{});
        errdefer s.destroy();
        while (s.server.connections().len == 0) try testing.expect(try s.step());
        w.* = .{ .s = s, .client = .init(gpa, s.client, .{}), .server = .init(server_gpa, s.accepted(), .{}) };
        return w;
    }

    fn destroy(w: *Web) void {
        w.client.deinit();
        w.server.deinit();
        w.s.destroy();
        gpa.destroy(w);
    }

    fn step(w: *Web) !void {
        try testing.expect(try w.s.step());
        while (w.s.server.nextEvent()) |x| w.server.onQuic(w.s.now, x.event);
        while (w.s.client.nextEvent()) |x| w.client.onQuic(w.s.now, x);
    }
};

test "HTTP/3: trailers that wait for room end the exchange, and nothing touches it afterwards" {
    var q: Quarantine = .{};
    var clean = false;
    {
        defer clean = q.finish();
        const w = try Web.create(q.allocator());
        defer w.destroy();
        while (w.client.nextEvent() == null) try w.step();
        const id = try w.client.sendRequest(&get, true);
        var over = false;
        while (!over) {
            try w.step();
            while (w.server.nextEvent()) |ev| if (ev == .finished) {
                over = true;
            };
        }
        try w.server.sendResponse(id, &ok, false);
        const chunk: [10_000]u8 = @splat('b');
        var sent: usize = 0;
        while (true) {
            const n = try w.server.sendBody(id, &chunk);
            if (n == 0) break;
            sent += n;
        }
        try w.server.sendTrailers(id, &.{.{ .name = "a-trailer", .value = "whose name and value need more room than there is" }});
        try testing.expect(w.server.active() == 1);
        var got: usize = 0;
        var trailers = false;
        var done = false;
        while (!done) {
            try w.step();
            while (w.server.nextEvent()) |_| {}
            while (w.client.nextEvent()) |ev| switch (ev) {
                .body => {
                    var buf: [5000]u8 = undefined;
                    while (true) {
                        const n = try w.client.readBody(id, &buf);
                        if (n == 0) break;
                        got += n;
                    }
                },
                .trailers => trailers = true,
                .finished => done = true,
                else => {},
            };
        }
        try testing.expectEqual(sent, got);
        try testing.expect(trailers);
        try testing.expectEqual(0, w.server.active());
    }
    try testing.expect(clean);
}

test "HTTP/3: a server says nothing before its response headers" {
    const w = try Web.create(gpa);
    defer w.destroy();
    while (w.client.nextEvent() == null) try w.step();
    const id = try w.client.sendRequest(&get, true);
    while (w.server.active() == 0) try w.step();
    try testing.expectError(error.InvalidMessage, w.server.sendBody(id, "x"));
    try testing.expectError(error.InvalidMessage, w.server.sendTrailers(id, &.{}));
    try testing.expectError(error.InvalidMessage, w.server.finish(id));
    try w.server.sendResponse(id, &ok, false);
    try testing.expectEqual(1, try w.server.sendBody(id, "x"));
}

test "RFC 9204 section 4.4.2: giving a stream up is told to the encoder" {
    const w = try Web.create(gpa);
    defer w.destroy();
    while (w.client.nextEvent() == null) try w.step();
    // The server saw only a part of the request when it was reset.
    const id = try w.s.client.open(.bidi);
    _ = try w.s.client.write(id, &.{ 0x01, 20, 0, 0 });
    while (w.server.active() == 0) try w.step();
    // As if a section on that stream referred to the table.
    var used: std.ArrayList(u64) = .empty;
    errdefer used.deinit(gpa);
    try w.client.encoder.outstanding.append(gpa, .{ .stream = id, .required = 0, .used = used });
    try w.s.client.resetStream(id, 0x10c);
    const until = w.s.now + 500_000;
    while (w.s.now < until and w.client.encoder.outstanding.items.len > 0) {
        if (!try w.s.stepBefore(until)) break;
        while (w.s.server.nextEvent()) |x| w.server.onQuic(w.s.now, x.event);
        while (w.s.client.nextEvent()) |x| w.client.onQuic(w.s.now, x);
        while (w.server.nextEvent()) |_| {}
    }
    try testing.expectEqual(0, w.client.encoder.outstanding.items.len);
}

test "HTTP/3: running out of memory in a send never leaves half a frame" {
    var index: usize = 0;
    var refused: usize = 0;
    while (true) : (index += 1) {
        errdefer std.debug.print("allocation {d}\n", .{index});
        var failing: std.testing.FailingAllocator = .init(gpa, .{});
        const w = try Web.create(failing.allocator());
        defer w.destroy();
        const quic_gpa = w.s.accepted().gpa;
        while (w.client.nextEvent() == null) try w.step();
        const id = try w.client.sendRequest(&get, true);
        while (w.server.active() == 0) try w.step();
        while (w.server.nextEvent()) |_| {}
        // Only what the sends allocate, in both layers.
        failing.fail_index = failing.alloc_index + index;
        w.s.accepted().gpa = failing.allocator();
        const extra = [_]Field{ ok[0], .{ .name = "x-long", .value = "0123456789012345678901234567890123456789" } };
        var tries: usize = 0;
        while (tries < 3) : (tries += 1) if (w.server.sendResponse(id, &extra, false)) |_| break else |_| {
            failing.fail_index = std.math.maxInt(usize);
        };
        tries = 0;
        while (tries < 3) : (tries += 1) if (w.server.sendBody(id, "0123456789")) |_| break else |_| {
            failing.fail_index = std.math.maxInt(usize);
        };
        tries = 0;
        while (tries < 3) : (tries += 1) if (w.server.finish(id)) |_| break else |_| {
            failing.fail_index = std.math.maxInt(usize);
        };
        failing.fail_index = std.math.maxInt(usize);
        w.s.accepted().gpa = quic_gpa;
        if (failing.has_induced_failure) refused += 1;

        var body: usize = 0;
        var closed = false;
        var done = false;
        const until = w.s.now + 1_000_000;
        while (!done and !closed and try w.s.stepBefore(until)) {
            while (w.s.server.nextEvent()) |x| w.server.onQuic(w.s.now, x.event);
            while (w.server.nextEvent()) |_| {}
            while (w.s.client.nextEvent()) |x| w.client.onQuic(w.s.now, x);
            while (w.client.nextEvent()) |ev| switch (ev) {
                .body => {
                    var buf: [100]u8 = undefined;
                    body += try w.client.readBody(id, &buf);
                },
                .finished => done = true,
                // The server may give the connection up, but the client must not have to.
                .closed => |c| {
                    try testing.expectEqual(.peer, c.reason);
                    closed = true;
                },
                else => {},
            };
        }
        try testing.expect(done or closed);
        if (done) try testing.expectEqual(10, body);
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(refused >= 4);
}

test "HTTP/3: a request or a GOAWAY that ran out of memory closes the connection or was sent" {
    for ([_]bool{ true, false }) |away| {
        var index: usize = 0;
        while (true) : (index += 1) {
            errdefer std.debug.print("allocation {d}\n", .{index});
            var failing: std.testing.FailingAllocator = .init(gpa, .{});
            const w = try Web.create(failing.allocator());
            defer w.destroy();
            const quic_gpa = w.s.client.gpa;
            while (w.client.nextEvent() == null) try w.step();
            failing.fail_index = failing.alloc_index + index;
            w.s.client.gpa = failing.allocator();
            const h = &w.client;
            h.gpa = failing.allocator();
            if (h.control.unsent.items.len == 0) h.control.unsent.clearAndFree(gpa);
            const failed = if (away) std.meta.isError(h.goaway()) else std.meta.isError(h.sendRequest(&get, true));
            failing.fail_index = std.math.maxInt(usize);
            w.s.client.gpa = quic_gpa;
            // Nothing in between: a stream opened for nobody, or a GOAWAY that never leaves.
            if (failed) try testing.expect(w.s.client.closed != null or (h.our_goaway == null and w.s.client.opened[0] == 0));
            if (!failing.has_induced_failure) break;
        }
        try testing.expect(index >= 1);
    }
}

test "RFC 9110 section 9.3.6 and RFC 9114 section 4.4: a CONNECT tunnel" {
    const Checker = quic.h3_message.Checker;
    var c: Checker = .initResponse(.{ .is_head = false, .is_connect = true });
    // Content-Length in a successful answer is ignored, in a refusal it counts.
    _ = try c.onHeaders(&.{ ok[0], .{ .name = "content-length", .value = "0" } });
    try c.onData(5);
    try c.finish();
    try testing.expect(c.tunnel);
    c = .initResponse(.{ .is_head = false, .is_connect = true });
    _ = try c.onHeaders(&.{ .{ .name = ":status", .value = "403" }, .{ .name = "content-length", .value = "1" } });
    try testing.expectError(error.Malformed, c.onData(5));
    try testing.expect(!c.tunnel);
    c = .init(.request);
    _ = try c.onHeaders(&.{ .{ .name = ":method", .value = "CONNECT" }, .{ .name = ":authority", .value = "a:1" } });
    try testing.expect(c.tunnel);
}

test "no blank or control byte in the parts of a request target" {
    for ([_][]const u8{ "/a b", "/a HTTP/1.1", "/\x01", "/\x7f" }) |path| {
        var f = get;
        f[3].value = path;
        try testing.expectError(error.Malformed, quic.h3_message.checkRequest(&f));
    }
    for ([_]usize{ 1, 2 }) |i| {
        var f = get;
        f[i].value = "a b";
        try testing.expectError(error.Malformed, quic.h3_message.checkRequest(&f));
    }
    var f = get;
    f[3].value = "/a%20b?c=d";
    _ = try quic.h3_message.checkRequest(&f);
}
