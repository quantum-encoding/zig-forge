//! Whole connections over the virtual network of sim.zig.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const certs = @import("test_certs.zig");
const testing = std.testing;
const Sim = sim.Sim;

/// Drives a simulation where the server echoes every stream and the client checks the echo.
const Echo = struct {
    s: *Sim,
    client_connected: bool = false,
    server_connected: bool = false,
    client_closed: ?quic.connection.Closed = null,
    server_closed: ?quic.connection.Closed = null,
    /// Per client stream: bytes got back, and whether it ended.
    got: std.AutoHashMapUnmanaged(u64, Got) = .empty,
    ended: usize = 0,

    const Got = struct { hash: std.crypto.hash.sha2.Sha256 = .init(.{}), len: u64 = 0 };

    fn deinit(e: *Echo) void {
        e.got.deinit(testing.allocator);
    }

    fn events(e: *Echo) !void {
        var buf: [16 * 1024]u8 = undefined;
        while (e.s.server.nextEvent()) |x| switch (x.event) {
            .connected => e.server_connected = true,
            .closed => |c| e.server_closed = c,
            .readable => |id| while (true) switch (try x.connection.read(id, &buf)) {
                .data => |n| {
                    if (n == 0) break;
                    if (quic.stream.direction(id) == .bidi) {
                        try testing.expectEqual(n, try x.connection.write(id, buf[0..n]));
                    }
                },
                .end => {
                    if (quic.stream.direction(id) == .bidi) try x.connection.finishStream(id);
                    break;
                },
                .reset => break,
            },
            else => {},
        };
        while (e.s.client.nextEvent()) |ev| switch (ev) {
            .connected => e.client_connected = true,
            .closed => |c| e.client_closed = c,
            .readable => |id| while (true) switch (try e.s.client.read(id, &buf)) {
                .data => |n| {
                    if (n == 0) break;
                    const g = try e.got.getOrPutValue(testing.allocator, id, .{});
                    g.value_ptr.hash.update(buf[0..n]);
                    g.value_ptr.len += n;
                },
                .end => {
                    e.ended += 1;
                    break;
                },
                .reset => break,
            },
            else => {},
        };
    }

    fn connect(e: *Echo) !void {
        while (!(e.client_connected and e.server_connected)) {
            if (e.client_closed) |c| {
                std.debug.print("client closed: {t} {x} {s}\n", .{ c.reason, c.code, c.text() });
                return error.ConnectionClosed;
            }
            try testing.expect(try e.s.step());
            try e.events();
        }
    }

    fn sendAll(e: *Echo, count: usize, size: usize) !void {
        const data = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(data);
        var want: std.AutoHashMapUnmanaged(u64, [32]u8) = .empty;
        defer want.deinit(testing.allocator);
        const already = e.ended;
        for (0..count) |_| {
            const id = try e.s.client.open(.bidi);
            e.s.prng.random().bytes(data);
            try testing.expectEqual(size, try e.s.client.write(id, data));
            try e.s.client.finishStream(id);
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &h, .{});
            try want.put(testing.allocator, id, h);
        }
        while (e.ended < already + count) {
            if (e.client_closed) |c| {
                std.debug.print("client closed: {t} {x} {s}\n", .{ c.reason, c.code, c.text() });
                return error.ConnectionClosed;
            }
            try testing.expect(try e.s.step());
            try e.events();
        }
        var it = want.iterator();
        while (it.next()) |w| {
            const g = e.got.getPtr(w.key_ptr.*) orelse {
                try testing.expectEqual(0, size);
                continue;
            };
            try testing.expectEqual(size, g.len);
            try testing.expectEqualSlices(u8, w.value_ptr, &g.hash.finalResult());
        }
    }

    fn until(e: *Echo, comptime done: fn (*Echo) bool) !void {
        while (!done(e)) {
            try testing.expect(try e.s.step());
            try e.events();
        }
    }
};

test "handshake and echo on a clean link" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    const start = s.now;
    try e.connect();
    // One round trip each way for the server's flight and the client's Finished.
    try testing.expectEqual(3 * s.link.delay_us, s.now - start);
    try testing.expectEqualStrings("test", s.client.alpn().?);
    try testing.expectEqualStrings("test", s.accepted().alpn().?);
    try e.sendAll(10, 50_000);
    try testing.expect(s.client.isConfirmed());
}

test "every cipher suite carries data" {
    for ([_]quic.tls.CipherSuite{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 }) |suite| {
        const s = try Sim.create(testing.allocator, .{ .suites = &.{suite} });
        defer s.destroy();
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.connect();
        try e.sendAll(2, 20_000);
    }
}

test "loss, reordering, duplication and jitter: every byte arrives, over many seeds" {
    for (0..60) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const s = try Sim.create(testing.allocator, .{
            .seed = seed,
            .link = .{ .loss = 100, .duplicate = 50, .reorder = 100, .jitter_us = 5_000 },
        });
        defer s.destroy();
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.connect();
        try e.sendAll(5, 60_000);
        try testing.expect(s.dropped > 0);
    }
}

// ---- timing and limits ----

test "a transfer through small windows and few streams completes" {
    const small: quic.Config = .{
        .entropy = undefined,
        .reset_key = @splat(9),
        .receive_window = 8_000,
        .stream_receive_window = 3_000,
        .max_streams_bidi = 2,
        .max_streams_uni = 1,
    };
    const s = try Sim.create(testing.allocator, .{ .client = small, .server = small, .link = .{ .loss = 50 } });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    for (0..6) |_| {
        while (s.client.may_open[0] < s.client.opened[0] + 2) {
            try testing.expect(try s.step());
            try e.events();
        }
        try e.sendAll(2, 40_000);
    }
    while (s.client.may_open[0] < s.client.opened[0] + 2) {
        try testing.expect(try s.step());
        try e.events();
    }
    _ = try s.client.open(.bidi);
    _ = try s.client.open(.bidi);
    try testing.expectError(error.StreamLimit, s.client.open(.bidi));
}

fn dropFromClientAfterFirst(s: *Sim, to_server: bool, _: []u8) bool {
    if (!to_server) return true;
    s.tap_state += 1;
    return s.tap_state == 1;
}

test "section 8.1: at most three times what an unvalidated client sent" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    s.tap = dropFromClientAfterFirst;
    var most: u64 = 0;
    while (try s.step()) {
        while (s.server.nextEvent()) |_| {}
        while (s.client.nextEvent()) |_| {}
        most = @max(most, s.server_sent);
        if (s.server.connections().len == 0 and s.server_received > 0) break;
        try testing.expect(s.server_sent <= 3 * s.server_received);
    }
    try testing.expect(most > 0);
}

test "section 8.1: a server blocked by the limit is freed by the client's probe" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    const Tap = struct {
        // Lose the server's whole first flight: it may then send nothing until it hears more.
        fn f(x: *Sim, to_server: bool, _: []u8) bool {
            if (to_server) return true;
            x.tap_state += 1;
            return x.tap_state > 3;
        }
    };
    s.tap = Tap.f;
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
}

test "Retry proves the address, and its token is bound to it" {
    const s = try Sim.create(testing.allocator, .{ .retry_above = 0 });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    const start = s.now;
    try e.connect();
    try testing.expectEqual(5 * s.link.delay_us, s.now - start);
    try testing.expect(s.client.retry_scid != null);
    try e.sendAll(1, 10_000);
}

test "a Retry token from another address, or too old, is refused with INVALID_TOKEN" {
    for ([_]bool{ true, false }) |other_address| {
        const s = try Sim.create(testing.allocator, .{ .retry_above = 0 });
        defer s.destroy();
        var e: Echo = .{ .s = s };
        defer e.deinit();
        while (s.client.token.len == 0) try testing.expect(try s.step());
        if (other_address) {
            s.client_addr = sim.address(9, 40_000);
        } else {
            s.server.o.retry_lifetime_ms = 1;
            s.now += 2_000;
        }
        while (e.client_closed == null) {
            try testing.expect(try s.step());
            try e.events();
        }
        try testing.expectEqual(.peer, e.client_closed.?.reason);
        try testing.expectEqual(0x0b, e.client_closed.?.code);
        try testing.expectEqual(0, s.server.connections().len);
    }
}

test "connections over the maximum are refused" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    s.server.o.max_connections = 0;
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.until(isClientClosed);
    try testing.expectEqual(0x02, e.client_closed.?.code);
}

fn isClientClosed(e: *Echo) bool {
    return e.client_closed != null;
}

fn isServerClosed(e: *Echo) bool {
    return e.server_closed != null;
}

test "HelloRetryRequest: a server that only does P-256" {
    const s = try Sim.create(testing.allocator, .{ .server_groups = &.{.secp256r1}, .link = .{ .loss = 100 } });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    try testing.expect(s.client.hs.client.retried);
    try e.sendAll(1, 10_000);
}

test "the client refuses a server it cannot authenticate, with the right alert" {
    const cases = [_]struct { o: sim.Options, roots: bool, unix: i64, alert: u8 }{
        .{ .o = .{ .server_name = "other.test" }, .roots = true, .unix = sim.unix_now, .alert = 42 },
        .{ .o = .{ .server_name = "10.0.0.1" }, .roots = true, .unix = sim.unix_now, .alert = 42 },
        .{ .o = .{}, .roots = false, .unix = sim.unix_now, .alert = 48 },
        // Before the certificate was made, and long after it ends.
        .{ .o = .{}, .roots = true, .unix = 1_000_000_000, .alert = 45 },
        .{ .o = .{}, .roots = true, .unix = 9_000_000_000, .alert = 45 },
    };
    for (cases) |c| {
        const s = try Sim.create(testing.allocator, c.o);
        defer s.destroy();
        var none: std.crypto.Certificate.Bundle = .empty;
        if (!c.roots) s.tls_client.trust = .{ .roots = &none };
        s.tls_client.now = c.unix;
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.until(isServerClosed);
        try testing.expect(!e.client_connected);
        try testing.expectEqual(0x100 + @as(u64, c.alert), e.client_closed.?.code);
        try testing.expectEqual(.peer, e.server_closed.?.reason);
        try testing.expectEqual(0x100 + @as(u64, c.alert), e.server_closed.?.code);
    }
    // An IP address the certificate names is fine.
    const s = try Sim.create(testing.allocator, .{ .server_name = "127.0.0.1" });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
}

test "an issuer that may not sign, or not that deep a chain, is refused" {
    const cases = [_]struct { issuers: []const u8, fine: bool }{
        .{ .issuers = certs.inter, .fine = true },
        .{ .issuers = certs.inter_not_ca, .fine = false },
        .{ .issuers = certs.inter_no_sign, .fine = false },
        .{ .issuers = certs.inter_of_upper ++ "\n" ++ certs.upper_1, .fine = true },
        .{ .issuers = certs.inter_of_upper ++ "\n" ++ certs.upper_0, .fine = false },
    };
    inline for (cases) |c| {
        const s = try Sim.create(testing.allocator, .{});
        defer s.destroy();
        const chain = try quic.tls.Credential.fromPem(testing.allocator, certs.inter_leaf ++ "\n" ++ c.issuers, certs.quick_leaf_key);
        s.credential[0].deinit(testing.allocator);
        s.credential[0] = chain;
        var e: Echo = .{ .s = s };
        defer e.deinit();
        if (c.fine) {
            try e.connect();
        } else {
            try e.until(isServerClosed);
            try testing.expect(!e.client_connected);
            try testing.expectEqual(0x100 + 42, e.client_closed.?.code);
        }
    }
}

test "an impostor with the server's certificate but not its key is refused" {
    // The whole handshake is consistent; only the signature is not the certificate's.
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    s.credential[0].key = .{ .ed25519 = try .generateDeterministic(@splat(5)) };
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.until(isClientClosed);
    try testing.expect(!e.client_connected);
    try testing.expectEqual(0x100 + 51, e.client_closed.?.code);
}

test "no common ALPN protocol: alert 120" {
    const s = try Sim.create(testing.allocator, .{ .client_alpn = &.{"nope"} });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.until(isClientClosed);
    try testing.expectEqual(0x100 + 120, e.client_closed.?.code);
}

test "key updates, by packet count, under loss and reordering" {
    for (0..10) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const s = try Sim.create(testing.allocator, .{ .seed = seed, .link = .{ .loss = 50, .reorder = 100 } });
        defer s.destroy();
        s.client_config.key_update_after = 40;
        s.server_config.key_update_after = 55;
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.connect();
        for (0..8) |_| {
            try e.sendAll(3, 60_000);
            // Let the old keys go, which the next update waits for.
            const until = s.now + 2_000_000;
            while (try s.stepBefore(until)) try e.events();
        }
        try testing.expect(s.client.keys.updates >= 4);
        try testing.expect(s.accepted().keys.updates >= 4);
        try testing.expectEqual(0, s.client.failed_opens);
        try testing.expectEqual(0, s.accepted().failed_opens);
    }
}

test "idle timeout closes both sides without a word" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    s.server_config.max_idle_timeout_ms = 5_000;
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    try e.sendAll(1, 1000);
    const from = s.now;
    while (e.client_closed == null or e.server_closed == null) {
        try testing.expect(try s.step());
        try e.events();
    }
    try testing.expectEqual(.idle_timeout, e.client_closed.?.reason);
    try testing.expectEqual(.idle_timeout, e.server_closed.?.reason);
    // The server's shorter value, which it announced, applies to both.
    try testing.expect(s.now - from >= 4_900_000 and s.now - from <= 5_200_000);
    try testing.expectEqual(0, s.server.connections().len);
}

test "a handshake that gets nowhere is given up" {
    const s = try Sim.create(testing.allocator, .{ .link = .{ .loss = 1000 } });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    const from = s.now;
    try e.until(isClientClosed);
    try testing.expectEqual(.handshake_timeout, e.client_closed.?.reason);
    try testing.expectEqual(10_000_000, s.now - from);
    // Exponential backoff: 1, 2, 4 seconds and so on, not a flood.
    try testing.expect(s.dropped < 10);
}

test "close reaches the peer with its code and reason, then both sides end" {
    const s = try Sim.create(testing.allocator, .{ .link = .{ .loss = 100 } });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    try e.sendAll(1, 100);
    s.client.close(s.now, 0x1234, "bye");
    // Keep the server talking, so that a lost CONNECTION_CLOSE is repeated.
    _ = try s.accepted().open(.uni);
    while (e.server_closed == null) {
        if (s.server.connections().len > 0) s.accepted().ping();
        try testing.expect(try s.step());
        try e.events();
    }
    try testing.expectEqual(.peer, e.server_closed.?.reason);
    try testing.expectEqual(0x1234, e.server_closed.?.code);
    try testing.expect(e.server_closed.?.application);
    try testing.expectEqualStrings("bye", e.server_closed.?.text());
    while (!s.client.isDone() or s.server.connections().len > 0) {
        try testing.expect(try s.step());
        try e.events();
    }
}

test "a server that lost its state resets the connection" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    try e.sendAll(1, 1000);
    s.server.deinit();
    s.server = .init(testing.allocator, .{ .config = &s.server_config, .tls = &s.tls_server, .token_key = @splat(4) });
    _ = try s.client.write(try s.client.open(.bidi), "anyone there? this is long enough to be answered");
    try e.until(isClientClosed);
    try testing.expectEqual(.stateless_reset, e.client_closed.?.reason);

    // With another key the token is not the one the client was given: ignored.
    const t = try Sim.create(testing.allocator, .{});
    defer t.destroy();
    var f: Echo = .{ .s = t };
    defer f.deinit();
    try f.connect();
    try f.sendAll(1, 1000);
    t.server_config.reset_key = @splat(77);
    t.server.deinit();
    t.server = .init(testing.allocator, .{ .config = &t.server_config, .tls = &t.tls_server, .token_key = @splat(4) });
    _ = try t.client.write(try t.client.open(.bidi), "anyone there? this is long enough to be answered");
    try f.until(isClientClosed);
    try testing.expectEqual(.idle_timeout, f.client_closed.?.reason);
}

test "stateless resets are smaller than their cause, bounded in number, and not for tiny packets" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var buf: [1500]u8 = undefined;
    for (29..1200) |len| {
        var pkt: [1200]u8 = @splat(0x55);
        s.server.receive(s.now, s.client_addr, pkt[0..len]);
        while (s.server.poll(s.now, &buf)) |d| try testing.expect(d.bytes.len < len and d.bytes.len >= 21);
        s.now += 10_000;
    }
    var sent: usize = 0;
    for (0..1000) |_| {
        var pkt: [100]u8 = @splat(0x55);
        s.server.receive(s.now, s.client_addr, &pkt);
        while (s.server.poll(s.now, &buf)) |_| sent += 1;
    }
    try testing.expect(sent <= 200);
}

test "a client that speaks another version gets Version Negotiation, if it sent enough" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var pkt: [1200]u8 = @splat(0);
    pkt[0..15].* = .{ 0xc0, 0xfa, 0xce, 0xb0, 0x0c, 3, 'd', 's', 't', 5, 's', 'r', 'c', 'i', 'd' };
    var buf: [1500]u8 = undefined;
    s.server.receive(s.now, s.client_addr, pkt[0..1199]);
    try testing.expectEqual(null, s.server.poll(s.now, &buf));
    s.server.receive(s.now, s.client_addr, &pkt);
    const vn = (try quic.packet.parse(s.server.poll(s.now, &buf).?.bytes, 0)).header.version_negotiation;
    try testing.expectEqualStrings("srcid", vn.dcid);
    try testing.expect(vn.contains(quic.packet.version_1));
}

test "the client believes Version Negotiation only when it echoes its IDs and lacks version 1" {
    for (0..4) |case| {
        const s = try Sim.create(testing.allocator, .{});
        defer s.destroy();
        var buf: [1500]u8 = undefined;
        const d = s.client.poll(s.now, &buf).?;
        const h = (try quic.packet.parse(d.bytes, 0)).header.long;
        var out: [100]u8 = undefined;
        var w: quic.wire.Writer = .init(&out);
        try quic.packet.writeVersionNegotiation(&w, h.dcid.slice(), h.scid.slice(), 0, 0);
        const v = out[w.pos - 8 ..][0..8];
        if (case != 1) v.* = .{ 0, 0, 0, 2, 0, 0, 0, 3 };
        if (case == 2) out[6] ^= 1;
        if (case == 3) out[15] ^= 1;
        s.client.receive(s.now, s.server_addr, w.written());
        try testing.expectEqual(case == 0, s.client.isDone());
    }
}

test "streams: reset and stop_sending carry their codes, and finished streams are forgotten" {
    const s = try Sim.create(testing.allocator, .{ .link = .{ .loss = 100 } });
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    const c = s.client;
    const a = try c.open(.uni);
    _ = try c.write(a, "never finished");
    var code: ?u64 = null;
    var stopped: ?u64 = null;
    const b = try c.open(.uni);
    _ = try c.write(b, "not wanted");
    while (code == null or stopped == null) {
        try testing.expect(try s.step());
        while (s.server.nextEvent()) |x| switch (x.event) {
            .readable => |id| {
                if (id == b) {
                    try x.connection.stopSending(id, 77);
                    continue;
                }
                var buf: [100]u8 = undefined;
                while (true) switch (try x.connection.read(id, &buf)) {
                    .data => |n| if (n == 0) break,
                    .end => return error.TestUnexpectedResult,
                    .reset => |v| {
                        code = v;
                        break;
                    },
                };
                if (code == null) try c.resetStream(a, 55);
            },
            else => {},
        };
        while (c.nextEvent()) |x| switch (x) {
            .stopped => |v| {
                try testing.expectEqual(b, v.id);
                stopped = v.code;
            },
            else => {},
        };
    }
    try testing.expectEqual(55, code.?);
    try testing.expectEqual(77, stopped.?);
    while (c.map.count() > 0 or s.accepted().map.count() > 0) {
        try testing.expect(try s.step());
        try e.events();
        try testing.expect(e.client_closed == null);
    }
    try testing.expectError(error.UnknownStream, c.write(a, "x"));
}

test "the client's address changes: the server follows once it is proven, and the transfer goes on" {
    for (0..10) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const s = try Sim.create(testing.allocator, .{ .seed = seed, .link = .{ .loss = 50 } });
        defer s.destroy();
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.connect();
        try e.sendAll(2, 30_000);
        const cid = s.accepted().remote_cids.current();
        s.client_addr = sim.address(7, 1234);
        try e.sendAll(3, 100_000);
        const p = &s.accepted().path;
        errdefer std.debug.print("found {any} {any}\n", .{ p.*, s.accepted().old_path });
        try testing.expect(p.addr.eql(s.client_addr) and p.validated);
        // Section 9.5: another connection ID on the new path.
        try testing.expect(!cid.eql(&s.accepted().remote_cids.current()));
    }
}

test "section 9.3: a packet replayed from a spoofed address draws little, and the old path comes back" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    try e.sendAll(1, 1000);
    // An attacker on the path delays a packet and sends it on from the victim's address.
    var buf: [1500]u8 = undefined;
    s.client.ping();
    const d = s.client.poll(s.now, &buf).?;
    const victim = sim.address(66, 6);
    const len = d.bytes.len;
    s.server.receive(s.now, victim, d.bytes);
    try testing.expect(s.accepted().path.addr.eql(victim));
    _ = try s.accepted().write(try s.accepted().open(.uni), &@as([50_000]u8, @splat(1)));
    var to_victim: usize = 0;
    while (s.server.poll(s.now, &buf)) |x| {
        if (x.to.eql(victim)) to_victim += x.bytes.len;
    }
    try testing.expect(to_victim <= 3 * len);
    const until = s.now + 5_000_000;
    while (try s.stepBefore(until)) try e.events();
    try testing.expect(s.accepted().path.addr.eql(s.client_addr) and s.accepted().path.validated);
    try testing.expect(e.server_closed == null);
}

test "recovery: a tail loss is probed after about one PTO, not after a timeout of seconds" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    try e.connect();
    try e.sendAll(5, 20_000);
    s.link.loss = 1000;
    const id = try s.client.open(.bidi);
    _ = try s.client.write(id, "lost once");
    try s.client.finishStream(id);
    try s.flush();
    s.link.loss = 0;
    const from = s.now;
    const ended = e.ended;
    while (e.ended == ended) {
        try testing.expect(try s.step());
        try e.events();
    }
    // smoothed 20 ms, small variance, 25 ms max_ack_delay, then a round trip.
    try testing.expect(s.now - from < 150_000);
}

test "congestion: the window halves on loss, once per round trip, and persistent congestion floors it" {
    var cc: quic.recovery.Congestion = .init(1200);
    // RFC 9002 section 7.2: min(10 * 1200, max(2 * 1200, 14720)).
    try testing.expectEqual(12_000, cc.window);
    for (0..10) |_| cc.onSent(1200);
    try testing.expect(!cc.hasRoom());
    cc.onAcked(1200, 100, false);
    try testing.expectEqual(13_200, cc.window); // slow start: by the bytes acknowledged
    cc.onCongestion(200, 150);
    try testing.expectEqual(6_600, cc.window);
    cc.onCongestion(210, 160); // sent before the reduction
    try testing.expectEqual(6_600, cc.window);
    cc.onAcked(1200, 199, false); // sent before the reduction: no growth
    try testing.expectEqual(6_600, cc.window);
    cc.onAcked(1200, 201, false); // congestion avoidance: 1200 * 1200 / 6600
    try testing.expectEqual(6_818, cc.window);
    cc.onAcked(1200, 202, true); // not using the window
    try testing.expectEqual(6_818, cc.window);
    cc.onPersistentCongestion();
    try testing.expectEqual(2_400, cc.window);
}

test "round-trip time: the arithmetic of RFC 9002 section 5.3 and 6.2.1" {
    var r: quic.recovery.Rtt = .{};
    // Before any sample: 333 ms + 4 * 166.5 ms.
    try testing.expectEqual(999_000, r.pto(0));
    r.update(1, 100_000, 50_000); // the first sample ignores the delay
    try testing.expectEqual(100_000, r.smoothed);
    try testing.expectEqual(50_000, r.variance);
    r.update(2, 140_000, 20_000);
    // adjusted 120000: variance 3/4 * 50000 + 1/4 * 20000, smoothed 7/8 * 100000 + 1/8 * 120000.
    try testing.expectEqual(42_500, r.variance);
    try testing.expectEqual(102_500, r.smoothed);
    r.update(3, 105_000, 20_000); // would go below the minimum: the delay is not subtracted
    try testing.expectEqual(100_000, r.min);
    try testing.expectEqual((7 * 102_500 + 105_000) / 8, r.smoothed);
    r.smoothed = 80_000;
    r.latest = 100_000;
    try testing.expectEqual(112_500, r.lossDelay());
    r = .{ .smoothed = 10, .variance = 0 };
    try testing.expectEqual(10 + 1000 + 25_000, r.pto(25_000));
}

test "pacing: a window goes out over most of a round trip after the initial burst" {
    var cc: quic.recovery.Congestion = .init(1000);
    cc.window = 100_000;
    var now: u64 = 1_000_000;
    cc.tokens_at = now;
    const from = now;
    for (0..100) |_| {
        now = cc.paceAt(now, 100_000);
        try testing.expectEqual(now, cc.paceAt(now, 100_000));
        cc.onSent(1000);
    }
    errdefer std.debug.print("found {d}\n", .{now - from});
    // 90 packets at 1.25 windows per 100 ms.
    try testing.expect(now - from >= 71_000 and now - from <= 75_000);
}
