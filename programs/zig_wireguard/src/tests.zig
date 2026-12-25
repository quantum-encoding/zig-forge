//! Anchors first: sessions recorded from wireguard-go, and the kernel's and wireguard-go's own
//! test tables. After them, two devices on a simulated network with a virtual clock, and
//! hostile input.

const std = @import("std");
const wg = @import("root.zig");
const wire = wg.wire;
const testing = std.testing;

fn hexArray(comptime n: usize, s: []const u8) ![n]u8 {
    var out: [n]u8 = undefined;
    if ((try std.fmt.hexToBytes(&out, s)).len != n) return error.BadVector;
    return out;
}

/// Hands out scripted bytes first, then a seeded generator's.
const TestRandom = struct {
    script: []const u8 = "",
    prng: std.Random.DefaultPrng,

    fn random(self: *TestRandom) wg.Random {
        return .{ .context = self, .fillFn = fill };
    }

    fn fill(context: *anyopaque, buf: []u8) error{EntropyUnavailable}!void {
        const self: *TestRandom = @ptrCast(@alignCast(context));
        const n = @min(buf.len, self.script.len);
        @memcpy(buf[0..n], self.script[0..n]);
        self.script = self.script[n..];
        self.prng.random().bytes(buf[n..]);
    }
};

// ---- recorded wireguard-go sessions ----

const Packet = struct { counter: u64, plaintext: []const u8, datagram: []const u8 };
const Session = struct {
    initiator_static: []const u8,
    responder_static: []const u8,
    psk: []const u8,
    initiator_ephemeral: []const u8,
    responder_ephemeral: []const u8,
    timestamp: []const u8,
    initiator_index: u32,
    responder_index: u32,
    initiation: []const u8,
    response: []const u8,
    initiator_send_key: []const u8,
    initiator_recv_key: []const u8,
    from_initiator: []const Packet,
    from_responder: []const Packet,
    cookie_source: []const u8,
    cookie_secret: []const u8,
    cookie_nonce: []const u8,
    cookie_reply: []const u8,
    initiation_with_mac2: []const u8,
};
const Golden = struct { source: []const u8, sessions: []const Session };

const at_responder: wg.Endpoint = .{ .v4 = .{ .addr = .{ 192, 0, 2, 1 }, .port = 1 } };
const at_initiator: wg.Endpoint = .{ .v4 = .{ .addr = .{ 192, 0, 2, 2 }, .port = 2 } };

const GoldenRun = struct {
    arena: std.heap.ArenaAllocator,
    golden: Golden,

    fn init() !GoldenRun {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        return .{ .golden = try std.json.parseFromSliceLeaky(Golden, arena.allocator(), @embedFile("wireguard-go.json"), .{}), .arena = arena };
    }

    fn bytes(self: *GoldenRun, s: []const u8) ![]u8 {
        return std.fmt.hexToBytes(try self.arena.allocator().alloc(u8, s.len / 2), s);
    }
};

/// The wall clock at which wireguard-go made this session's timestamp.
fn nowOf(s: Session) !wg.Now {
    const t = try hexArray(12, s.timestamp);
    return .{
        .mono = 1000 * wire.second,
        .unix_seconds = std.mem.readInt(u64, t[0..8], .big) - 0x400000000000000a,
        .unix_nanos = std.mem.readInt(u32, t[8..12], .big),
    };
}

fn expectTransmit(d: *wg.Device, now: wg.Now, expected: []const u8) !void {
    var out: [2048]u8 = undefined;
    const t = (try d.pollTransmit(now, &out)) orelse return error.NothingToSend;
    try testing.expectEqualSlices(u8, expected, t.bytes);
}

test "wireguard-go: as initiator, every datagram of 4 recorded sessions is reproduced byte for byte" {
    var g = try GoldenRun.init();
    defer g.arena.deinit();
    try testing.expectEqual(4, g.golden.sessions.len);
    for (g.golden.sessions) |s| {
        const now = try nowOf(s);
        var index: [4]u8 = undefined;
        std.mem.writeInt(u32, &index, s.initiator_index, .little);
        const limiter_key: [16]u8 = @splat(0);
        const script = try std.mem.concat(g.arena.allocator(), u8, &.{ &limiter_key, try g.bytes(s.initiator_ephemeral), &index });
        var tr: TestRandom = .{ .script = script, .prng = .init(1) };
        var d = try wg.Device.init(testing.allocator, .{ .private_key = try hexArray(32, s.initiator_static), .random = tr.random() });
        defer d.deinit();
        const resp_pub = std.crypto.dh.X25519.recoverPublicKey(try hexArray(32, s.responder_static));
        // The keepalive makes the first packet of the session the empty one, as recorded.
        const id = try d.addPeer(now, .{ .public_key = resp_pub, .preshared_key = try hexArray(32, s.psk), .endpoint = at_responder, .persistent_keepalive = 25 });
        try d.addAllowedIp(id, .{ .ip = .{ .v4 = .{ 10, 0, 0, 2 } }, .cidr = 32 });

        const initiation = try g.bytes(s.initiation);
        try expectTransmit(&d, now, initiation);

        var out: [2048]u8 = undefined;
        // Its cookie reply is understood, and stamps the same message with the same mac2.
        try testing.expectEqual(.none, try d.receive(now, at_responder, try g.bytes(s.cookie_reply), &out));
        const again = try g.arena.allocator().dupe(u8, initiation);
        d.peers.items[0].?.stamper.stamp(now.mono, again);
        try testing.expectEqualSlices(u8, try g.bytes(s.initiation_with_mac2), again);

        try testing.expectEqual(.none, try d.receive(now, at_responder, try g.bytes(s.response), &out));
        const p = d.peers.items[0].?;
        const session = &p.slots[p.current.?];
        try testing.expectEqual(try hexArray(32, s.initiator_send_key), session.send_key);
        try testing.expectEqual(try hexArray(32, s.initiator_recv_key), session.receive_key);

        try expectTransmit(&d, now, try g.bytes(s.from_initiator[0].datagram));
        for (s.from_initiator[1..]) |m| {
            session.send_counter = m.counter;
            const sent = try d.send(now, try g.bytes(m.plaintext), &out);
            try testing.expectEqualSlices(u8, try g.bytes(m.datagram), sent.transmit.bytes);
        }
        for (s.from_responder) |m| {
            const got = try d.receive(now, at_responder, try g.bytes(m.datagram), &out);
            try testing.expectEqualSlices(u8, try g.bytes(m.plaintext), got.packet.bytes);
        }
    }
}

test "wireguard-go: as responder, every datagram of 4 recorded sessions is reproduced byte for byte" {
    var g = try GoldenRun.init();
    defer g.arena.deinit();
    for (g.golden.sessions) |s| {
        const now = try nowOf(s);
        var index: [4]u8 = undefined;
        std.mem.writeInt(u32, &index, s.responder_index, .little);
        const limiter_key: [16]u8 = @splat(0);
        const script = try std.mem.concat(g.arena.allocator(), u8, &.{ &limiter_key, try g.bytes(s.responder_ephemeral), &index });
        var tr: TestRandom = .{ .script = script, .prng = .init(1) };
        var d = try wg.Device.init(testing.allocator, .{ .private_key = try hexArray(32, s.responder_static), .random = tr.random() });
        defer d.deinit();
        const init_pub = std.crypto.dh.X25519.recoverPublicKey(try hexArray(32, s.initiator_static));
        const id = try d.addPeer(now, .{ .public_key = init_pub, .preshared_key = try hexArray(32, s.psk) });
        try d.addAllowedIp(id, .{ .ip = .{ .v4 = .{ 10, 0, 0, 1 } }, .cidr = 32 });

        var out: [2048]u8 = undefined;
        try testing.expectEqual(.none, try d.receive(now, at_initiator, try g.bytes(s.initiation), &out));
        try expectTransmit(&d, now, try g.bytes(s.response));

        for (s.from_initiator) |m| {
            const got = try d.receive(now, at_initiator, try g.bytes(m.datagram), &out);
            if (m.plaintext.len == 0) {
                try testing.expectEqual(.none, got);
            } else try testing.expectEqualSlices(u8, try g.bytes(m.plaintext), got.packet.bytes);
        }
        const p = d.peers.items[0].?;
        for (s.from_responder) |m| {
            p.slots[p.current.?].send_counter = m.counter;
            const sent = try d.send(now, try g.bytes(m.plaintext), &out);
            try testing.expectEqualSlices(u8, try g.bytes(m.datagram), sent.transmit.bytes);
        }
    }
}

fn parseSource(s: []const u8) !wg.Endpoint {
    // Only the two addresses the recorder uses.
    if (std.mem.eql(u8, s, "192.0.2.7:51820")) return .{ .v4 = .{ .addr = .{ 192, 0, 2, 7 }, .port = 51820 } };
    if (std.mem.eql(u8, s, "[2001:db8::7]:4242")) return .{ .v6 = .{ .addr = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([11]u8, @splat(0)) ++ .{7}, .port = 4242 } };
    return error.BadVector;
}

test "wireguard-go: 4 recorded cookie replies are reproduced, and their mac2 accepted only from that source in time" {
    var g = try GoldenRun.init();
    defer g.arena.deinit();
    for (g.golden.sessions) |s| {
        const script = try std.mem.concat(g.arena.allocator(), u8, &.{ try g.bytes(s.cookie_secret), try g.bytes(s.cookie_nonce) });
        var tr: TestRandom = .{ .script = script, .prng = .init(1) };
        const public = std.crypto.dh.X25519.recoverPublicKey(try hexArray(32, s.responder_static));
        var c: wg.cookie.Checker = .init(&public);
        const from = try parseSource(s.cookie_source);
        const initiation = try g.bytes(s.initiation);
        const stamped = try g.bytes(s.initiation_with_mac2);
        try testing.expect(!c.checkMac2(5, stamped, from));
        var reply: [64]u8 = undefined;
        try c.reply(5, tr.random(), initiation, s.initiator_index, from, &reply);
        try testing.expectEqualSlices(u8, try g.bytes(s.cookie_reply), &reply);

        try testing.expect(c.checkMac1(stamped));
        try testing.expect(c.checkMac2(5, stamped, from));
        try testing.expect(!c.checkMac2(5, initiation, from));
        var moved = from;
        switch (moved) {
            inline else => |*v| v.port += 1,
        }
        try testing.expect(!c.checkMac2(5, stamped, moved));
        try testing.expect(c.checkMac2(5 + wire.cookie_refresh_time - 1, stamped, from));
        try testing.expect(!c.checkMac2(5 + wire.cookie_refresh_time, stamped, from));
    }
}

// ---- tables ported from wireguard-go b3bc704e and the kernel's selftests ----

test "replay window: wireguard-go replay_test.go / kernel selftest/counter.c" {
    const limit = wire.reject_after_messages;
    const W = wg.replay.Window;
    try testing.expectEqual(8128, W.size);
    const t = W.size + 1;
    var w: W = .{};
    const table = [_]struct { u64, bool }{
        .{ 0, true },               .{ 1, true },              .{ 1, false },
        .{ 9, true },               .{ 8, true },              .{ 7, true },
        .{ 7, false },              .{ t, true },              .{ t - 1, true },
        .{ t - 1, false },          .{ t - 2, true },          .{ 2, true },
        .{ 2, false },              .{ t + 16, true },         .{ 3, false },
        .{ t + 16, false },         .{ t * 4, true },          .{ t * 4 - (t - 1), true },
        .{ 10, false },             .{ t * 4 - t, false },     .{ t * 4 - (t + 1), false },
        .{ t * 4 - (t - 2), true }, .{ t * 4 + 1 - t, false }, .{ 0, false },
        .{ limit, false },          .{ limit - 1, true },      .{ limit, false },
        .{ limit - 1, false },      .{ limit - 2, true },      .{ limit + 1, false },
        .{ limit + 2, false },      .{ limit - 2, false },     .{ limit - 3, true },
        .{ 0, false },
    };
    for (table, 1..) |row, i| if (w.accept(row[0], limit) != row[1]) {
        std.debug.print("row {d}\n", .{i});
        return error.TestUnexpectedResult;
    };

    // Bulk tests 1 to 6.
    w = .{};
    for (1..W.size + 1) |i| try testing.expect(w.accept(i, limit));
    try testing.expect(w.accept(0, limit));
    try testing.expect(!w.accept(0, limit));
    w = .{};
    for (2..W.size + 2) |i| try testing.expect(w.accept(i, limit));
    try testing.expect(w.accept(1, limit));
    try testing.expect(!w.accept(0, limit));
    w = .{};
    for (0..W.size + 1) |i| try testing.expect(w.accept(W.size + 1 - i, limit));
    w = .{};
    for (0..W.size + 1) |i| try testing.expect(w.accept(W.size + 2 - i, limit));
    try testing.expect(!w.accept(0, limit));
    w = .{};
    for (0..W.size) |i| try testing.expect(w.accept(W.size - i, limit));
    try testing.expect(w.accept(W.size + 1, limit));
    try testing.expect(!w.accept(0, limit));
    w = .{};
    for (0..W.size) |i| try testing.expect(w.accept(W.size - i, limit));
    try testing.expect(w.accept(0, limit));
    try testing.expect(w.accept(W.size + 1, limit));
}

test "replay window: a jump clears every block it skips, whatever was marked before" {
    for ([_]u64{ 1, 63, 64, 65, 8191, 8192, 8193, 3 * 8192 + 5 }) |jump| {
        var w: wg.replay.Window = .{};
        for (0..8192) |i| try testing.expect(w.accept(i, wire.reject_after_messages));
        const top = 8191 + jump;
        try testing.expect(w.accept(top, wire.reject_after_messages));
        for (top - wg.replay.Window.size..top) |i| {
            try testing.expectEqual(i > 8191, w.accept(i, wire.reject_after_messages));
        }
    }
}

const Trie = struct {
    t: wg.allowed_ips.AllowedIps = .{},

    fn id(c: u8) wg.PeerId {
        return @fromBackingInt(@intCast(c));
    }
    fn v6(w: [4]u32) wg.Ip {
        var out: [16]u8 = undefined;
        for (w, 0..) |x, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], x, .big);
        return .{ .v6 = out };
    }
    fn insert(self: *Trie, p: u8, ip: wg.Ip, cidr: u8) !void {
        try self.t.insert(testing.allocator, .{ .ip = ip, .cidr = cidr }, id(p));
    }
    fn remove(self: *Trie, p: u8, ip: wg.Ip, cidr: u8) void {
        _ = self.t.remove(testing.allocator, .{ .ip = ip, .cidr = cidr }, id(p));
    }
    fn eq(self: *Trie, p: u8, ip: wg.Ip) !void {
        try testing.expectEqual(@as(?wg.PeerId, id(p)), self.t.lookup(ip));
    }
    fn ne(self: *Trie, p: u8, ip: wg.Ip) !void {
        try testing.expect(self.t.lookup(ip) != id(p));
    }
};

test "allowed IPs, IPv4: wireguard-go allowedips_test.go / kernel selftest/allowedips.c" {
    var t: Trie = .{};
    defer t.t.deinit(testing.allocator);
    const Row = struct { u8, [4]u8, u8 };
    for ([_]Row{
        .{ 'a', .{ 192, 168, 4, 0 }, 24 }, .{ 'b', .{ 192, 168, 4, 4 }, 32 },
        .{ 'c', .{ 192, 168, 0, 0 }, 16 }, .{ 'd', .{ 192, 95, 5, 64 }, 27 },
        .{ 'c', .{ 192, 95, 5, 65 }, 27 }, .{ 'e', .{ 0, 0, 0, 0 }, 0 },
        .{ 'g', .{ 64, 15, 112, 0 }, 20 }, .{ 'h', .{ 64, 15, 123, 211 }, 25 },
        .{ 'a', .{ 10, 0, 0, 0 }, 25 },    .{ 'b', .{ 10, 0, 0, 128 }, 25 },
        .{ 'a', .{ 10, 1, 0, 0 }, 30 },    .{ 'b', .{ 10, 1, 0, 4 }, 30 },
        .{ 'c', .{ 10, 1, 0, 8 }, 29 },    .{ 'd', .{ 10, 1, 0, 16 }, 29 },
    }) |r| try t.insert(r[0], .{ .v4 = r[1] }, r[2]);
    const Look = struct { u8, [4]u8 };
    for ([_]Look{
        .{ 'a', .{ 192, 168, 4, 20 } },    .{ 'a', .{ 192, 168, 4, 0 } }, .{ 'b', .{ 192, 168, 4, 4 } },
        .{ 'c', .{ 192, 168, 200, 182 } }, .{ 'c', .{ 192, 95, 5, 68 } }, .{ 'e', .{ 192, 95, 5, 96 } },
        .{ 'g', .{ 64, 15, 116, 26 } },    .{ 'g', .{ 64, 15, 127, 3 } },
    }) |r| try t.eq(r[0], .{ .v4 = r[1] });
    const firsts = [_]u8{ 1, 64, 128, 192, 255 };
    for (firsts) |f| try t.insert('a', .{ .v4 = .{ f, 0, 0, 0 } }, 32);
    for (firsts) |f| try t.eq('a', .{ .v4 = .{ f, 0, 0, 0 } });
    t.t.removePeer(testing.allocator, Trie.id('a'));
    for (firsts) |f| try t.ne('a', .{ .v4 = .{ f, 0, 0, 0 } });
    for ("abcdegh") |p| t.t.removePeer(testing.allocator, Trie.id(p));
    try testing.expectEqual(0, t.t.count);
    try testing.expectEqual(std.math.maxInt(u32), t.t.root4);
    try testing.expectEqual(t.t.nodes.items.len, t.t.free.items.len);

    try t.insert('a', .{ .v4 = .{ 192, 168, 0, 0 } }, 16);
    try t.insert('a', .{ .v4 = .{ 192, 168, 0, 0 } }, 24);
    t.t.removePeer(testing.allocator, Trie.id('a'));
    try t.ne('a', .{ .v4 = .{ 192, 168, 0, 1 } });
    try t.insert('a', .{ .v4 = .{ 1, 0, 0, 0 } }, 32);
    try t.insert('a', .{ .v4 = .{ 192, 0, 0, 0 } }, 24);
    try t.eq('a', .{ .v4 = .{ 1, 0, 0, 0 } });
    try t.eq('a', .{ .v4 = .{ 192, 0, 0, 1 } });
    t.remove('a', .{ .v4 = .{ 192, 0, 0, 0 } }, 32);
    try t.eq('a', .{ .v4 = .{ 192, 0, 0, 1 } });
    t.remove('b', .{ .v4 = .{ 192, 0, 0, 0 } }, 24);
    try t.eq('a', .{ .v4 = .{ 192, 0, 0, 1 } });
    t.remove('a', .{ .v4 = .{ 192, 0, 0, 0 } }, 24);
    try t.ne('a', .{ .v4 = .{ 192, 0, 0, 1 } });
    t.remove('a', .{ .v4 = .{ 1, 0, 0, 0 } }, 32);
    try t.ne('a', .{ .v4 = .{ 1, 0, 0, 0 } });
}

test "allowed IPs, IPv6: wireguard-go allowedips_test.go / kernel selftest/allowedips.c" {
    var t: Trie = .{};
    defer t.t.deinit(testing.allocator);
    const v6 = Trie.v6;
    const Row = struct { u8, [4]u32, u8 };
    for ([_]Row{
        .{ 'd', .{ 0x26075300, 0x60006b00, 0, 0xc05f0543 }, 128 },
        .{ 'c', .{ 0x26075300, 0x60006b00, 0, 0 }, 64 },
        .{ 'e', .{ 0, 0, 0, 0 }, 0 },
        .{ 'f', .{ 0, 0, 0, 0 }, 0 },
        .{ 'g', .{ 0x24046800, 0, 0, 0 }, 32 },
        .{ 'h', .{ 0x24046800, 0x40040800, 0xdeadbeef, 0xdeadbeef }, 64 },
        .{ 'a', .{ 0x24046800, 0x40040800, 0xdeadbeef, 0xdeadbeef }, 128 },
        .{ 'c', .{ 0x24446800, 0x40e40800, 0xdeaebeef, 0xdefbeef }, 128 },
        .{ 'b', .{ 0x24446800, 0xf0e40800, 0xeeaebeef, 0 }, 98 },
    }) |r| try t.insert(r[0], v6(r[1]), r[2]);
    const Look = struct { u8, [4]u32 };
    for ([_]Look{
        .{ 'd', .{ 0x26075300, 0x60006b00, 0, 0xc05f0543 } },          .{ 'c', .{ 0x26075300, 0x60006b00, 0, 0xc02e01ee } },
        .{ 'f', .{ 0x26075300, 0x60006b01, 0, 0 } },                   .{ 'g', .{ 0x24046800, 0x40040806, 0, 0x1006 } },
        .{ 'g', .{ 0x24046800, 0x40040806, 0x1234, 0x5678 } },         .{ 'f', .{ 0x240467ff, 0x40040806, 0x1234, 0x5678 } },
        .{ 'f', .{ 0x24046801, 0x40040806, 0x1234, 0x5678 } },         .{ 'h', .{ 0x24046800, 0x40040800, 0x1234, 0x5678 } },
        .{ 'h', .{ 0x24046800, 0x40040800, 0, 0 } },                   .{ 'h', .{ 0x24046800, 0x40040800, 0x10101010, 0x10101010 } },
        .{ 'a', .{ 0x24046800, 0x40040800, 0xdeadbeef, 0xdeadbeef } },
    }) |r| try t.eq(r[0], v6(r[1]));
    const x = v6(.{ 0x24446801, 0x40e40800, 0xdeaebeef, 0xdefbeef });
    const y = v6(.{ 0x24446800, 0xf0e40800, 0xeeaebeef, 0 });
    const y1 = v6(.{ 0x24446800, 0xf0e40800, 0xeeaebeef, 0x10101010 });
    try t.insert('a', x, 128);
    try t.insert('a', y, 98);
    try t.eq('a', x);
    try t.eq('a', y1);
    t.remove('a', x, 96);
    try t.eq('a', x);
    t.remove('b', x, 128);
    try t.eq('a', x);
    t.remove('a', x, 128);
    try t.ne('a', x);
    t.remove('b', y, 98);
    try t.eq('a', y1);
    t.remove('a', y, 98);
    try t.ne('a', y1);
}

test "allowed IPs agree with a linear search over 2000 random inserts, removals and lookups" {
    const Rule = struct { v6: bool, net: u128, cidr: u8, peer: wg.PeerId };
    const maskOf = struct {
        fn f(cidr: u8) u128 {
            return if (cidr == 0) 0 else ~@as(u128, 0) << @intCast(128 - @as(u32, cidr));
        }
    }.f;
    var prng = std.Random.DefaultPrng.init(0x7769726567);
    const rng = prng.random();
    var t: wg.allowed_ips.AllowedIps = .{};
    defer t.deinit(testing.allocator);
    var rules: std.ArrayList(Rule) = .empty;
    defer rules.deinit(testing.allocator);
    for (0..2000) |step| {
        const v6 = rng.boolean();
        // Few distinct bits, so prefixes nest and collide often.
        const addr = (@as(u128, rng.int(u8) & 0x93) << 120) | (@as(u128, rng.int(u8) & 0x81) << 100) | if (v6) @as(u128, rng.int(u4)) else 0;
        var raw: [16]u8 = undefined;
        std.mem.writeInt(u128, &raw, addr, .big);
        const ip: wg.Ip = if (v6) .{ .v6 = raw } else .{ .v4 = raw[0..4].* };
        const cidr = rng.uintAtMost(u8, if (v6) 128 else 32);
        const peer: wg.PeerId = @fromBackingInt(@intCast(rng.uintLessThan(u32, 5)));
        const net = addr & maskOf(cidr);
        const found = for (rules.items, 0..) |r, i| {
            if (r.v6 == v6 and r.net == net and r.cidr == cidr) break i;
        } else null;
        switch (rng.uintLessThan(u8, 8)) {
            0...4 => {
                try t.insert(testing.allocator, .{ .ip = ip, .cidr = cidr }, peer);
                const rule: Rule = .{ .v6 = v6, .net = net, .cidr = cidr, .peer = peer };
                if (found) |i| rules.items[i] = rule else try rules.append(testing.allocator, rule);
            },
            5, 6 => {
                const owned = if (found) |i| rules.items[i].peer == peer else false;
                try testing.expectEqual(owned, t.remove(testing.allocator, .{ .ip = ip, .cidr = cidr }, peer));
                if (owned) _ = rules.swapRemove(found.?);
            },
            else => if (step % 40 == 0) {
                t.removePeer(testing.allocator, peer);
                var i: usize = 0;
                while (i < rules.items.len) if (rules.items[i].peer == peer) {
                    _ = rules.swapRemove(i);
                } else {
                    i += 1;
                };
            },
        }
        var best: ?Rule = null;
        for (rules.items) |r| if (r.v6 == v6 and addr & maskOf(r.cidr) == r.net and (best == null or r.cidr > best.?.cidr)) {
            best = r;
        };
        try testing.expectEqual(if (best) |b| b.peer else null, t.lookup(ip));
        try testing.expectEqual(rules.items.len, t.count);
    }
}

test "rate limiter: wireguard-go ratelimiter_test.go" {
    var r = try wg.ratelimit.RateLimiter.init(testing.allocator, 4096, @splat(9));
    defer r.deinit(testing.allocator);
    const step = wire.second / 20;
    const rows = [_]struct { wait: u64, allowed: bool }{
        .{ .wait = 0, .allowed = true },        .{ .wait = 0, .allowed = true },
        .{ .wait = 0, .allowed = true },        .{ .wait = 0, .allowed = true },
        .{ .wait = 0, .allowed = true },        .{ .wait = 0, .allowed = false },
        .{ .wait = step, .allowed = true },     .{ .wait = 0, .allowed = false },
        .{ .wait = 2 * step, .allowed = true }, .{ .wait = 0, .allowed = true },
        .{ .wait = 0, .allowed = false },
    };
    const v4s = [_][4]u8{ .{ 127, 0, 0, 1 }, .{ 192, 168, 1, 1 }, .{ 172, 167, 2, 3 }, .{ 97, 231, 252, 215 }, .{ 248, 97, 91, 167 }, .{ 188, 208, 233, 47 }, .{ 104, 2, 183, 179 }, .{ 72, 129, 46, 120 } };
    const v6s = [_][]const u8{
        "20010db80a0b12f00000000000000001", "f5c2818fc052655a9860b136689425f0", "b2d715ab48a7b07ca541f144a9fe54fc",
        "a47b786e1671a22bd6f94ab0abc7c918", "ea1ed1557f7a98fb2bf5948380f65445", "3f0e54a2f5b4cd19a21d58e1374684c4",
    };
    var now: u64 = 50 * wire.second;
    for (rows) |row| {
        now += row.wait + 1;
        for (v4s) |a| try testing.expectEqual(row.allowed, r.allow(now, .{ .v4 = .{ .addr = a, .port = 5 } }));
        for (v6s) |h| try testing.expectEqual(row.allowed, r.allow(now, .{ .v6 = .{ .addr = try hexArray(16, h), .port = 5 } }));
    }
}

test "TAI64N timestamps: base, whitening and order" {
    // https://cr.yp.to/libtai/tai64.html: 2^62 + 10 is 1970-01-01 00:00:00 UTC.
    try testing.expectEqual(try hexArray(12, "400000000000000a00000000"), wire.timestamp(.{ .mono = 0, .unix_seconds = 0 }));
    const a = wire.timestamp(.{ .mono = 0, .unix_seconds = 5, .unix_nanos = 0x12ffffff });
    try testing.expectEqual(try hexArray(12, "400000000000000f12000000"), a);
    const b = wire.timestamp(.{ .mono = 0, .unix_seconds = 6 });
    try testing.expect(wire.timestampAfter(b, a));
    try testing.expect(!wire.timestampAfter(a, a));
    try testing.expect(!wire.timestampAfter(a, b));
}

test "message parser: exact sizes, reserved bytes, unknown types" {
    var buf: [200]u8 = @splat(0);
    const sizes = [_]struct { u8, usize }{ .{ 1, 148 }, .{ 2, 92 }, .{ 3, 64 } };
    for (sizes) |s| for (0..buf.len) |n| {
        buf[0] = s[0];
        try testing.expectEqual(n == s[1], wire.Message.parse(buf[0..n]) != null);
    };
    buf[0] = 4;
    for (0..buf.len) |n| try testing.expectEqual(n >= 32, wire.Message.parse(buf[0..n]) != null);
    buf[2] = 1;
    try testing.expect(wire.Message.parse(buf[0..64]) == null);
    buf[2] = 0;
    for ([_]u8{ 0, 5, 255 }) |t| {
        buf[0] = t;
        try testing.expect(wire.Message.parse(buf[0..64]) == null);
    }
}

// ---- two devices on a simulated network ----

fn innerPacket(buf: []u8, from: [4]u8, to: [4]u8, len: usize) []u8 {
    const p = buf[0..len];
    @memset(p, 0xa5);
    p[0] = 0x45;
    std.mem.writeInt(u16, p[2..4], @intCast(len), .big);
    p[12..16].* = from;
    p[16..20].* = to;
    return p;
}

const Side = enum { a, b };
const addresses = [2]wg.Endpoint{
    .{ .v4 = .{ .addr = .{ 198, 51, 100, 1 }, .port = 1000 } },
    .{ .v4 = .{ .addr = .{ 198, 51, 100, 2 }, .port = 2000 } },
};
const inner_ip = [2][4]u8{ .{ 10, 9, 0, 1 }, .{ 10, 9, 0, 2 } };

const Net = struct {
    random: [2]TestRandom,
    dev: [2]wg.Device,
    peer: [2]wg.PeerId,
    /// Where each side's datagrams appear to come from.
    from: [2]wg.Endpoint = addresses,
    now: wg.Now = .{ .mono = 5000 * wire.second, .unix_seconds = 1_800_000_000 },
    link: [2]bool = .{ true, true },
    /// Datagrams each side sent, by message type; and packets it delivered to its tunnel.
    sent: [2][5]usize = .{ @splat(0), @splat(0) },
    delivered: [2]usize = .{ 0, 0 },
    last_initiation: ?u64 = null,

    fn init(self: *Net, options: struct { load_threshold: u32 = 1000, keepalive: u16 = 0, gpa: std.mem.Allocator = testing.allocator }) !void {
        self.* = .{ .random = .{ .{ .prng = .init(11) }, .{ .prng = .init(22) } }, .dev = undefined, .peer = undefined };
        const secret = [2]wg.device.Key{ @splat(0x21), @splat(0x42) };
        var made: usize = 0;
        errdefer for (self.dev[0..made]) |*d| d.deinit();
        for (0..2) |i| {
            self.dev[i] = try .init(options.gpa, .{ .private_key = secret[i], .random = self.random[i].random(), .load_threshold = options.load_threshold, .max_staged = 4 });
            made += 1;
        }
        for (0..2) |i| {
            const o = 1 - i;
            self.peer[i] = try self.dev[i].addPeer(self.now, .{
                .public_key = self.dev[o].publicKey(),
                .preshared_key = @splat(0x77),
                // Only side a knows where the other is.
                .endpoint = if (i == 0) addresses[1] else null,
                .persistent_keepalive = if (i == 0) options.keepalive else 0,
            });
            try self.dev[i].addAllowedIp(self.peer[i], .{ .ip = .{ .v4 = inner_ip[o] }, .cidr = 32 });
        }
    }

    fn deinit(self: *Net) void {
        for (&self.dev) |*d| d.deinit();
    }

    fn deliver(self: *Net, to: usize, bytes: []const u8) !wg.device.Received {
        var out: [2048]u8 = undefined;
        const r = try self.dev[to].receive(self.now, self.from[1 - to], bytes, &out);
        if (r == .packet) self.delivered[to] += 1;
        return r;
    }

    fn carry(self: *Net, side: usize, bytes: []const u8) !void {
        self.sent[side][bytes[0]] += 1;
        if (bytes[0] == 1) self.last_initiation = self.now.mono;
        if (self.link[side]) _ = try self.deliver(1 - side, bytes);
    }

    fn settle(self: *Net) !void {
        var out: [2048]u8 = undefined;
        for (0..100) |_| {
            var quiet = true;
            for (0..2) |i| while (try self.dev[i].pollTransmit(self.now, &out)) |t| {
                quiet = false;
                try self.carry(i, t.bytes);
            };
            if (quiet) return;
        }
        return error.NeverSettles;
    }

    fn sendFrom(self: *Net, side: Side) !void {
        const i = @backingInt(side);
        var buf: [100]u8 = undefined;
        var out: [2048]u8 = undefined;
        switch (try self.dev[i].send(self.now, innerPacket(&buf, inner_ip[i], inner_ip[1 - i], 100), &out)) {
            .transmit => |t| try self.carry(i, t.bytes),
            .queued => {},
            .dropped => return error.Dropped,
        }
        try self.settle();
    }

    /// Runs the clock forward, stopping at every deadline on the way.
    fn advance(self: *Net, seconds: u64) !void {
        const end = self.now.mono + seconds * wire.second;
        while (true) {
            var next = end;
            for (&self.dev) |*d| if (d.nextDeadline()) |t| {
                next = @min(next, @max(t, self.now.mono));
            };
            self.setTime(next);
            for (&self.dev) |*d| try d.tick(self.now);
            try self.settle();
            if (next == end) return;
        }
    }

    fn setTime(self: *Net, mono: u64) void {
        self.now.mono = mono;
        const wall = mono + 1_800_000_000 * wire.second;
        self.now.unix_seconds = wall / wire.second;
        self.now.unix_nanos = @intCast(wall % wire.second);
    }

    fn at(self: *Net, side: Side) *std.meta.Child(@TypeOf(self.dev[0].peers.items[0].?)) {
        return self.dev[@backingInt(side)].peers.items[0].?;
    }
};

test "network: first packet brings the tunnel up; replies flow; padding is removed" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    try testing.expectEqual(.{ 0, 1 }, .{ n.delivered[0], n.delivered[1] });
    try testing.expectEqual(1, n.sent[0][1]);
    try testing.expectEqual(1, n.sent[1][2]);
    // b learned a's address from the handshake.
    try n.sendFrom(.b);
    try testing.expectEqual(1, n.delivered[0]);
    try testing.expectEqual(1, n.sent[0][1] + n.sent[1][1]);
}

test "network: ten minutes of traffic lose nothing, and the initiator renews every 120 s" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    for (0..600) |_| {
        try n.sendFrom(.a);
        try n.sendFrom(.b);
        try n.advance(1);
    }
    try testing.expectEqual(.{ 600, 600 }, .{ n.delivered[0], n.delivered[1] });
    // One at the start, then one each time a session turned 120 s old.
    try testing.expectEqual(5, n.sent[0][1]);
    try testing.expectEqual(0, n.sent[1][1]);
}

test "network: an initiator that only receives renews before the session would expire" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    for (0..170) |_| {
        try n.advance(1);
        // Without a's keepalives, which would count as sending, and without b's reaction to
        // missing them.
        n.at(.a).send_keepalive_at = null;
        n.at(.b).new_handshake_at = null;
        try n.sendFrom(.b);
    }
    try testing.expectEqual(170, n.delivered[0]);
    try testing.expectEqual(2, n.sent[0][1]);
}

test "network: unanswered initiations repeat every 5 s, stop after 90 s, and start again with new traffic" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.link = .{ false, false };
    const start = n.now.mono;
    try n.sendFrom(.a);
    try n.advance(300);
    // wireguard-go: MaxTimerHandshakes = 90 / 5, and gives up "after MaxTimerHandshakes + 2 attempts".
    try testing.expectEqual(20, n.sent[0][1]);
    const last = n.last_initiation.? - start;
    try testing.expect(last >= 95 * wire.second and last <= 95 * wire.second + 19 * 334 * std.time.ns_per_ms);
    try testing.expectEqual(0, n.at(.a).staged.items.len);
    n.link = .{ true, true };
    try n.sendFrom(.a);
    try testing.expectEqual(1, n.delivered[1]);
}

test "network: a keepalive answers received data after 10 s of silence, once" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    const before = n.sent[1][4];
    try n.advance(9);
    try testing.expectEqual(before, n.sent[1][4]);
    try n.advance(2);
    try testing.expectEqual(before + 1, n.sent[1][4]);
    try n.advance(60);
    try testing.expectEqual(before + 1, n.sent[1][4]);
}

test "network: data unanswered for 15 s starts a new handshake" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    try n.advance(20);
    n.link = .{ false, false };
    try n.sendFrom(.a);
    const before = n.sent[0][1];
    try n.advance(14);
    try testing.expectEqual(before, n.sent[0][1]);
    try n.advance(2);
    try testing.expectEqual(before + 1, n.sent[0][1]);
}

test "network: keys are erased 540 s after the last handshake" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    try n.advance(539);
    try testing.expect(n.at(.a).current != null);
    try n.advance(1);
    inline for (.{ Side.a, Side.b }) |s| {
        const p = n.at(s);
        try testing.expect(p.current == null and p.previous == null and p.next == null and p.pending == null);
        for (p.slots[0..1]) |slot| try testing.expectEqual(@as(wg.device.Key, @splat(0)), slot.send_key);
        try testing.expectEqual(0, n.dev[@backingInt(s)].indices.count());
    }
}

test "network: persistent keepalive brings the tunnel up by itself and holds it" {
    var n: Net = undefined;
    try n.init(.{ .keepalive = 25 });
    defer n.deinit();
    try n.settle();
    try testing.expect(n.dev[1].status(n.peer[1], n.now).?.has_session);
    const before = n.sent[0][4];
    try n.advance(101);
    try testing.expectEqual(before + 4, n.sent[0][4]);
}

test "network: an expired session neither sends nor receives" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    var buf: [100]u8 = undefined;
    var out: [2048]u8 = undefined;
    const t = (try n.dev[1].send(n.now, innerPacket(&buf, inner_ip[1], inner_ip[0], 100), &out)).transmit;
    n.setTime(n.now.mono + 180 * wire.second);
    try testing.expectEqual(wg.device.Received{ .dropped = .expired_key }, try n.deliver(0, t.bytes));
    var out2: [2048]u8 = undefined;
    try testing.expectEqual(.queued, try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 100), &out2));
}

test "network: roaming follows authenticated packets only" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    const moved: wg.Endpoint = .{ .v6 = .{ .addr = @splat(3), .port = 9 } };
    var buf: [100]u8 = undefined;
    var out: [2048]u8 = undefined;
    const t = (try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 100), &out)).transmit;
    n.from[0] = moved;
    var forged: [2048]u8 = undefined;
    @memcpy(forged[0..t.bytes.len], t.bytes);
    forged[t.bytes.len - 1] ^= 1;
    try testing.expectEqual(wg.device.Received{ .dropped = .bad_data }, try n.deliver(1, forged[0..t.bytes.len]));
    try testing.expect(n.at(.b).endpoint.?.eql(addresses[0]));
    _ = try n.deliver(1, t.bytes);
    try testing.expect(n.at(.b).endpoint.?.eql(moved));
    // A replay from yet another address moves nothing.
    n.from[0] = addresses[0];
    try testing.expectEqual(wg.device.Received{ .dropped = .replayed_data }, try n.deliver(1, t.bytes));
    try testing.expect(n.at(.b).endpoint.?.eql(moved));
}

test "network: a packet with a source outside the peer's allowed IPs is dropped" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    var buf: [100]u8 = undefined;
    var out: [2048]u8 = undefined;
    const t = (try n.dev[0].send(n.now, innerPacket(&buf, .{ 10, 9, 0, 77 }, inner_ip[1], 100), &out)).transmit;
    try testing.expectEqual(wg.device.Received{ .dropped = .source_not_allowed }, try n.deliver(1, t.bytes));
    try testing.expectEqual(wg.device.Sent{ .dropped = .no_route }, try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], .{ 10, 9, 0, 77 }, 100), &out));
}

test "network: replayed, stale and too frequent initiations are refused" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    var buf: [100]u8 = undefined;
    var out: [2048]u8 = undefined;
    _ = try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 100), &out);
    var first: [148]u8 = undefined;
    @memcpy(&first, (try n.dev[0].pollTransmit(n.now, &out)).?.bytes);
    try testing.expectEqual(.none, try n.deliver(1, &first));
    n.setTime(n.now.mono + 60 * wire.second);
    try testing.expectEqual(wg.device.Received{ .dropped = .replayed_handshake }, try n.deliver(1, &first));
    // A new one, honest but 19 ms after the last.
    n.at(.b).last_initiation_received = n.now.mono - 19 * std.time.ns_per_ms;
    try n.dev[0].tick(n.now);
    const second_one = (try n.dev[0].pollTransmit(n.now, &out)).?;
    try testing.expectEqual(1, second_one.bytes[0]);
    try testing.expectEqual(wg.device.Received{ .dropped = .handshake_too_soon }, try n.deliver(1, second_one.bytes));
}

test "network: initiation timestamps rise even when the wall clock goes back" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    n.now.mono += 200 * wire.second;
    n.now.unix_seconds -= 100000;
    try n.sendFrom(.a);
    try testing.expectEqual(2, n.delivered[1]);
}

test "network: under load a cookie is demanded, then honoured, and the source rate limited" {
    var n: Net = undefined;
    try n.init(.{ .load_threshold = 0 });
    defer n.deinit();
    try n.sendFrom(.a);
    // a's initiation met a cookie reply, and no handshake state was made for it.
    try testing.expectEqual(1, n.sent[1][3]);
    try testing.expectEqual(0, n.sent[1][2]);
    try testing.expectEqual(0, n.dev[1].indices.count());
    try testing.expectEqual(1, n.dev[1].drops.get(.cookie_required));
    // a tries again after the rekey timeout with a mac2 and b answers; a, under load too,
    // demands a cookie for that response, so the third round completes.
    try n.advance(13);
    try testing.expectEqual(1, n.delivered[1]);
    try testing.expectEqual(1, n.sent[1][3]);
    try testing.expectEqual(1, n.sent[0][3]);
}

test "device: a flood past the threshold turns cookies on for a second and never asks unknown keys for one" {
    var n: Net = undefined;
    try n.init(.{ .load_threshold = 3 });
    defer n.deinit();
    var msg: [148]u8 = @splat(0);
    msg[0] = 1;
    try testing.expectEqual(wg.device.Received{ .dropped = .bad_mac1 }, try n.deliver(1, &msg));
    // Garbage with a valid mac1 is all an attacker who knows the public key can make.
    var stamper: wg.cookie.Stamper = .init(&n.dev[1].publicKey());
    stamper.stamp(0, &msg);
    for (0..3) |_| try testing.expectEqual(wg.device.Received{ .dropped = .bad_handshake }, try n.deliver(1, &msg));
    for (0..3) |_| try testing.expectEqual(wg.device.Received{ .dropped = .cookie_required }, try n.deliver(1, &msg));
    n.setTime(n.now.mono + 1 * wire.second);
    try testing.expectEqual(wg.device.Received{ .dropped = .bad_handshake }, try n.deliver(1, &msg));
    // The queue of replies is bounded.
    n.dev[1].options.load_threshold = 0;
    for (0..100) |_| _ = try n.deliver(1, &msg);
    try testing.expectEqual(64, n.dev[1].outbox_len);
    try testing.expect(n.dev[1].drops.get(.outbox_full) > 0);
}

test "device: a source with a cookie still gets only 5 handshakes in a burst" {
    var n: Net = undefined;
    try n.init(.{ .load_threshold = 0 });
    defer n.deinit();
    var msg: [148]u8 = @splat(0);
    msg[0] = 1;
    var stamper: wg.cookie.Stamper = .init(&n.dev[1].publicKey());
    stamper.stamp(n.now.mono, &msg);
    _ = try n.deliver(1, &msg);
    var out: [2048]u8 = undefined;
    const reply = (try n.dev[1].pollTransmit(n.now, &out)).?;
    try testing.expect(stamper.consume(n.now.mono, reply.bytes[0..64]));
    // The same reply cannot be used twice.
    try testing.expect(!stamper.consume(n.now.mono, reply.bytes[0..64]));
    stamper.stamp(n.now.mono, &msg);
    for (0..5) |_| try testing.expectEqual(wg.device.Received{ .dropped = .bad_handshake }, try n.deliver(1, &msg));
    try testing.expectEqual(wg.device.Received{ .dropped = .rate_limited }, try n.deliver(1, &msg));
}

test "network: simultaneous initiations both complete" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.dev[1].setEndpoint(n.peer[1], addresses[0]);
    var buf: [100]u8 = undefined;
    var out: [2][2048]u8 = undefined;
    var t: [2][]u8 = undefined;
    for (0..2) |i| {
        _ = try n.dev[i].send(n.now, innerPacket(&buf, inner_ip[i], inner_ip[1 - i], 100), &out[i]);
        t[i] = (try n.dev[i].pollTransmit(n.now, &out[i])).?.bytes;
    }
    for (0..2) |i| try testing.expectEqual(.none, try n.deliver(1 - i, t[i]));
    try n.settle();
    try testing.expectEqual(.{ 1, 1 }, .{ n.delivered[0], n.delivered[1] });
    for (0..5) |_| {
        try n.sendFrom(.a);
        try n.sendFrom(.b);
    }
    try testing.expectEqual(.{ 6, 6 }, .{ n.delivered[0], n.delivered[1] });
}

test "network: packets reordered across a rekey still arrive" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    var buf: [100]u8 = undefined;
    var late: [2048]u8 = undefined;
    const held = (try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 100), &late)).transmit.bytes;
    n.setTime(n.now.mono + 121 * wire.second);
    try n.sendFrom(.a);
    try testing.expectEqual(2, n.sent[0][1]);
    try testing.expect((try n.deliver(1, held)) == .packet);
    // And towards the initiator, whose old session the response has just replaced.
    const from_b = (try n.dev[1].send(n.now, innerPacket(&buf, inner_ip[1], inner_ip[0], 100), &late)).transmit.bytes;
    n.setTime(n.now.mono + 121 * wire.second);
    try n.sendFrom(.a);
    try testing.expectEqual(3, n.sent[0][1]);
    try testing.expect((try n.deliver(0, from_b)) == .packet);
}

test "network: however much is sent, at most one initiation leaves in 5 s" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.link = .{ false, false };
    for (0..4) |_| {
        for (0..5) |_| try n.sendFrom(.a);
        try n.advance(1);
    }
    try testing.expectEqual(1, n.sent[0][1]);
}

test "device: the oldest staged packet goes when the queue is full" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    var out: [2048]u8 = undefined;
    for (0..6) |i| {
        var buf: [100]u8 = undefined;
        const p = innerPacket(&buf, inner_ip[0], inner_ip[1], 100);
        p[99] = @intCast(i);
        try testing.expectEqual(.queued, try n.dev[0].send(n.now, p, &out));
    }
    const staged = n.at(.a).staged.items;
    try testing.expectEqual(4, staged.len);
    try testing.expectEqual(2, staged[0][99]);
    try testing.expectEqual(5, staged[3][99]);
}

test "device: the message counter stops at the limit" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    const p = n.at(.a);
    p.slots[p.current.?].send_counter = wire.reject_after_messages - 1;
    const before = n.sent[0][1];
    n.setTime(n.now.mono + 6 * wire.second);
    try n.sendFrom(.a);
    // The last allowed counter was used, and use past 2^60 asked for a new session.
    try testing.expectEqual(2, n.delivered[1]);
    try testing.expectEqual(before + 1, n.sent[0][1]);
    p.slots[p.current.?].send_counter = wire.reject_after_messages;
    var buf: [100]u8 = undefined;
    var out: [2048]u8 = undefined;
    try testing.expectEqual(.queued, try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 100), &out));
}

test "device: peers that could never work are refused, limits hold, removal leaves nothing" {
    var tr: TestRandom = .{ .prng = .init(3) };
    var d = try wg.Device.init(testing.allocator, .{ .private_key = @splat(5), .random = tr.random(), .max_peers = 2, .max_allowed_ips = 1 });
    defer d.deinit();
    const now: wg.Now = .{ .mono = 0, .unix_seconds = 0 };
    try testing.expectError(error.OwnPublicKey, d.addPeer(now, .{ .public_key = d.publicKey() }));
    try testing.expectError(error.InvalidPublicKey, d.addPeer(now, .{ .public_key = @splat(0) }));
    const one = try d.addPeer(now, .{ .public_key = std.crypto.dh.X25519.recoverPublicKey(@splat(6)), .persistent_keepalive = 5 });
    try testing.expectError(error.DuplicatePeer, d.addPeer(now, .{ .public_key = std.crypto.dh.X25519.recoverPublicKey(@splat(6)) }));
    _ = try d.addPeer(now, .{ .public_key = std.crypto.dh.X25519.recoverPublicKey(@splat(7)) });
    try testing.expectError(error.TooManyPeers, d.addPeer(now, .{ .public_key = std.crypto.dh.X25519.recoverPublicKey(@splat(8)) }));
    const net: wg.Prefix = .{ .ip = .{ .v4 = .{ 10, 0, 0, 0 } }, .cidr = 8 };
    try testing.expectError(error.InvalidPrefix, d.addAllowedIp(one, .{ .ip = .{ .v4 = @splat(0) }, .cidr = 33 }));
    try d.addAllowedIp(one, net);
    try testing.expectError(error.TooManyAllowedIps, d.addAllowedIp(one, .{ .ip = .{ .v4 = @splat(1) }, .cidr = 32 }));
    d.removePeer(one);
    try testing.expectEqual(null, d.status(one, now));
    try testing.expectError(error.UnknownPeer, d.addAllowedIp(one, net));
    try testing.expectEqual(0, d.routes.count);
    try testing.expectEqual(null, d.nextDeadline());
    try testing.expectEqual(one, try d.addPeer(now, .{ .public_key = std.crypto.dh.X25519.recoverPublicKey(@splat(9)) }));
}

fn allocationScenario(gpa: std.mem.Allocator) !void {
    var n: Net = undefined;
    try n.init(.{ .gpa = gpa });
    defer n.deinit();
    try n.sendFrom(.a);
    try n.sendFrom(.b);
}

test "device: every allocation failure is returned, and nothing leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationScenario, .{});
}

// ---- the audit's additions: rules nothing above depended on ----

fn dropped(reason: wg.device.DropReason) wg.device.Received {
    return .{ .dropped = reason };
}

/// One side's next datagram, copied out, without delivering it.
fn take(n: *Net, side: Side, buf: *[2048]u8) ![]u8 {
    return ((try n.dev[@backingInt(side)].pollTransmit(n.now, buf)) orelse return error.NothingToSend).bytes;
}

/// One side's data packet, sealed but not delivered.
fn sealFrom(n: *Net, side: Side, buf: *[2048]u8) ![]u8 {
    const i = @backingInt(side);
    var packet: [100]u8 = undefined;
    return (try n.dev[i].send(n.now, innerPacket(&packet, inner_ip[i], inner_ip[1 - i], 100), buf)).transmit.bytes;
}

test "network: handshake messages move the endpoint, refused ones do not" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    const moved = [2]wg.Endpoint{ .{ .v4 = .{ .addr = @splat(7), .port = 7 } }, .{ .v4 = .{ .addr = @splat(8), .port = 8 } } };
    var a: [2048]u8 = undefined;
    var b: [2048]u8 = undefined;
    var packet: [100]u8 = undefined;
    _ = try n.dev[0].send(n.now, innerPacket(&packet, inner_ip[0], inner_ip[1], 100), &a);
    const initiation = try take(&n, .a, &a);
    n.from = moved;
    try testing.expectEqual(.none, try n.deliver(1, initiation));
    try testing.expect(n.at(.b).endpoint.?.eql(moved[0]));
    n.from[0] = addresses[0];
    try testing.expectEqual(dropped(.replayed_handshake), try n.deliver(1, initiation));
    try testing.expect(n.at(.b).endpoint.?.eql(moved[0]));

    const response = try take(&n, .b, &b);
    try testing.expectEqual(.none, try n.deliver(0, response));
    try testing.expect(n.at(.a).endpoint.?.eql(moved[1]));
    n.from[1] = addresses[1];
    try testing.expectEqual(dropped(.unknown_index), try n.deliver(0, response));
    try testing.expect(n.at(.a).endpoint.?.eql(moved[1]));
}

test "network: when both renew at once, the newest two sessions stay and the old one goes" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    var old: [2][2048]u8 = undefined;
    const late = [2][]u8{ try sealFrom(&n, .a, &old[0]), try sealFrom(&n, .b, &old[1]) };
    n.setTime(n.now.mono + 181 * wire.second);
    var bufs: [2][2048]u8 = undefined;
    var messages: [2][]u8 = undefined;
    for (0..2) |i| {
        var packet: [100]u8 = undefined;
        try testing.expectEqual(.queued, try n.dev[i].send(n.now, innerPacket(&packet, inner_ip[i], inner_ip[1 - i], 100), &bufs[i]));
        messages[i] = try take(&n, @fromBackingInt(@intCast(i)), &bufs[i]);
    }
    for (0..2) |i| try testing.expectEqual(.none, try n.deliver(1 - i, messages[i]));
    for (0..2) |i| messages[i] = try take(&n, @fromBackingInt(@intCast(i)), &bufs[i]);
    for (0..2) |i| try testing.expectEqual(.none, try n.deliver(1 - i, messages[i]));
    for (0..2) |i| {
        const p = n.dev[i].peers.items[0].?;
        try testing.expect(p.current != null and p.previous != null and p.next == null and p.pending == null);
        try testing.expect(p.slots[p.current.?].initiator and !p.slots[p.previous.?].initiator);
        try testing.expectEqual(2, n.dev[i].indices.count());
        // The session both had before is gone, not merely expired.
        try testing.expectEqual(dropped(.unknown_index), try n.deliver(i, late[1 - i]));
    }
    try n.settle();
    try testing.expectEqual(.{ 1, 2 }, .{ n.delivered[0], n.delivered[1] });
}

test "network: a new initiation ends the responder's previous session" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    var first: [2048]u8 = undefined;
    const late = try sealFrom(&n, .a, &first);
    for (0..2) |_| {
        n.setTime(n.now.mono + 60 * wire.second);
        n.at(.a).wanted = .fresh;
        try n.dev[0].ready.put(testing.allocator, n.peer[0], {});
        var buf: [2048]u8 = undefined;
        try testing.expectEqual(.none, try n.deliver(1, try take(&n, .a, &buf)));
        // Session section 6.2: whatever was `previous` or unconfirmed is dropped at once.
        try testing.expect(n.at(.b).previous == null and n.at(.b).next != null);
        try n.settle();
    }
    try testing.expectEqual(dropped(.unknown_index), try n.deliver(1, late));
}

test "device: a response counts only at the index of a handshake" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    n.setTime(n.now.mono + 121 * wire.second);
    var a: [2048]u8 = undefined;
    var b: [2048]u8 = undefined;
    _ = try sealFrom(&n, .a, &a);
    try testing.expectEqual(.none, try n.deliver(1, try take(&n, .a, &a)));
    const response = try take(&n, .b, &b);
    const p = n.at(.a);
    // Only mac1, which anybody can compute, covers the receiver index.
    std.mem.writeInt(u32, response[8..12], p.slots[p.current.?].local_index, .little);
    var stamper: wg.cookie.Stamper = .init(&n.dev[0].publicKey());
    stamper.stamp(n.now.mono, response);
    try testing.expectEqual(dropped(.unknown_index), try n.deliver(0, response));
    std.mem.writeInt(u32, response[8..12], p.pending.?.local_index, .little);
    stamper.stamp(n.now.mono, response);
    try testing.expectEqual(.none, try n.deliver(0, response));
}

test "device: a random index already in use is not given out again" {
    const e1: [32]u8 = @splat(0xe1);
    const e2: [32]u8 = @splat(0xe2);
    const script = @as([16]u8, @splat(0)) ++ e1 ++ "same" ++ "jitt" ++ e2 ++ "same" ++ "next" ++ "jitt";
    var tr: TestRandom = .{ .script = script, .prng = .init(1) };
    var d = try wg.Device.init(testing.allocator, .{ .private_key = @splat(5), .random = tr.random() });
    defer d.deinit();
    const now: wg.Now = .{ .mono = 0, .unix_seconds = 0 };
    for ([_]u8{ 6, 7 }) |k| _ = try d.addPeer(now, .{
        .public_key = std.crypto.dh.X25519.recoverPublicKey(@splat(k)),
        .endpoint = addresses[1],
        .persistent_keepalive = 9,
    });
    var out: [2048]u8 = undefined;
    for ([_][]const u8{ "same", "next" }) |index| {
        const t = (try d.pollTransmit(now, &out)).?;
        try testing.expectEqualStrings(index, t.bytes[4..8]);
    }
    try testing.expectEqual(2, d.indices.count());
}

test "network: removing a peer in mid-session and mid-handshake frees its indices" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    n.setTime(n.now.mono + 121 * wire.second);
    var buf: [2048]u8 = undefined;
    var other: [2048]u8 = undefined;
    const late = try sealFrom(&n, .b, &other);
    _ = try sealFrom(&n, .a, &buf);
    _ = try take(&n, .a, &buf);
    try testing.expectEqual(2, n.dev[0].indices.count());
    n.dev[0].removePeer(n.peer[0]);
    try testing.expectEqual(0, n.dev[0].indices.count());
    try testing.expectEqual(dropped(.unknown_index), try n.deliver(0, late));
}

/// Looks for known secrets in every block that is given back.
const Inspector = struct {
    child: std.mem.Allocator,
    secrets: []const [32]u8 = &.{},
    found: usize = 0,

    fn allocator(self: *Inspector) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Inspector = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Inspector = @ptrCast(@alignCast(ctx));
        for (self.secrets) |*x| if (std.mem.find(u8, m, x) != null) {
            self.found += 1;
        };
        self.child.rawFree(m, a, ra);
    }
};

test "device: a spent handshake, a replaced session and a removed peer leave no key behind" {
    var inspector: Inspector = .{ .child = testing.allocator };
    var n: Net = undefined;
    try n.init(.{ .gpa = inspector.allocator() });
    defer n.deinit();
    var buf: [2048]u8 = undefined;
    var packet: [100]u8 = undefined;
    _ = try n.dev[0].send(n.now, innerPacket(&packet, inner_ip[0], inner_ip[1], 100), &buf);
    const initiation = try take(&n, .a, &buf);
    const p = n.at(.a);
    const spent = [_][32]u8{ p.pending.?.hs.e, p.pending.?.hs.symmetric.ck, p.pending.?.hs.symmetric.cipher.?.key };
    try testing.expectEqual(.none, try n.deliver(1, initiation));
    try n.settle();
    try testing.expect(p.current != null and p.pending == null);
    for (&spent) |*x| try testing.expectEqual(null, std.mem.find(u8, std.mem.asBytes(p), x));

    // An initiation that a newer one replaces.
    n.link = .{ false, false };
    n.setTime(n.now.mono + 121 * wire.second);
    _ = try sealFrom(&n, .a, &buf);
    _ = try take(&n, .a, &buf);
    const replaced = p.pending.?.hs.e;
    try n.advance(6);
    try testing.expect(!std.mem.eql(u8, &replaced, &p.pending.?.hs.e));
    try testing.expectEqual(null, std.mem.find(u8, std.mem.asBytes(p), &replaced));

    const live = p.slots[p.current.?];
    inspector.secrets = &.{ p.psk, live.send_key, live.receive_key, p.pending.?.hs.e };
    n.dev[0].removePeer(n.peer[0]);
    try testing.expectEqual(0, inspector.found);
    inspector.secrets = &.{};
}

test "network: an unanswered handshake is forgotten after 90 s, though sessions the peer starts go on" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.link[0] = false;
    try n.sendFrom(.a);
    const e = n.at(.a).pending.?.hs.e;
    n.link[0] = true;
    n.dev[1].setEndpoint(n.peer[1], addresses[0]);
    for (0..30) |_| {
        try n.sendFrom(.b);
        try n.advance(10);
    }
    try testing.expectEqual(1, n.sent[0][1]);
    try testing.expect(n.at(.a).current != null);
    try testing.expectEqual(null, n.at(.a).pending);
    try testing.expectEqual(null, std.mem.find(u8, std.mem.asBytes(n.at(.a)), &e));
}

test "network: erasing old sessions leaves a handshake under way alone" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    try n.advance(539);
    var a: [2048]u8 = undefined;
    var b: [2048]u8 = undefined;
    var packet: [100]u8 = undefined;
    try testing.expectEqual(.queued, try n.dev[0].send(n.now, innerPacket(&packet, inner_ip[0], inner_ip[1], 100), &a));
    try testing.expectEqual(.none, try n.deliver(1, try take(&n, .a, &a)));
    const response = try take(&n, .b, &b);
    n.setTime(n.now.mono + 2 * wire.second);
    try n.dev[0].tick(n.now);
    try testing.expectEqual(.none, try n.deliver(0, response));
    try n.settle();
    try testing.expectEqual(2, n.delivered[1]);
}

test "network: a peer with a persistent keepalive connects as soon as it is given an endpoint" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.dev[1].setPersistentKeepalive(n.now, n.peer[1], 25);
    try n.advance(100);
    try testing.expectEqual(0, n.sent[1][1]);
    n.dev[1].setEndpoint(n.peer[1], addresses[0]);
    try n.settle();
    try testing.expect(n.dev[1].status(n.peer[1], n.now).?.has_session);
    const before = n.sent[1][4];
    try n.advance(26);
    try testing.expectEqual(before + 1, n.sent[1][4]);
    try n.dev[1].setPersistentKeepalive(n.now, n.peer[1], 0);
    try n.advance(100);
    try testing.expectEqual(before + 1, n.sent[1][4]);
}

test "network: a peer without an endpoint that is contacted first does not start a handshake of its own" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.dev[1].setPersistentKeepalive(n.now, n.peer[1], 25);
    try n.settle();
    try n.sendFrom(.a);
    try testing.expect(n.dev[1].status(n.peer[1], n.now).?.has_session);
    try n.advance(100);
    try testing.expectEqual(1, n.sent[0][1]);
    try testing.expectEqual(0, n.sent[1][1]);
}

test "network: timers need no memory" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var n: Net = undefined;
    try n.init(.{ .gpa = failing.allocator() });
    defer n.deinit();
    try n.sendFrom(.a);
    // From here on: b's first keepalive, handshakes, retries, giving up, erasure.
    failing.fail_index = failing.alloc_index;
    try n.advance(11);
    try n.dev[0].setPersistentKeepalive(n.now, n.peer[0], 5);
    try n.settle();
    try n.advance(400);
    n.link = .{ false, false };
    try n.advance(800);
    n.link = .{ true, true };
    try n.advance(10);
    try testing.expect(n.dev[0].status(n.peer[0], n.now).?.has_session);
    try testing.expect(!failing.has_induced_failure);
}

test "network: an initiator that only receives renews each session, not just the first" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    for (0..340) |_| {
        try n.advance(1);
        n.at(.a).send_keepalive_at = null;
        n.at(.b).new_handshake_at = null;
        try n.sendFrom(.b);
    }
    try testing.expectEqual(340, n.delivered[0]);
    try testing.expectEqual(3, n.sent[0][1]);
    try testing.expectEqual(0, n.sent[1][1]);
}

test "network: a responder does not renew a session because it is old" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    n.setTime(n.now.mono + 170 * wire.second);
    var buf: [2048]u8 = undefined;
    try testing.expect((try n.deliver(1, try sealFrom(&n, .a, &buf))) == .packet);
    try testing.expectEqual(null, try n.dev[1].pollTransmit(n.now, &buf));
    try testing.expectEqual(.nothing, n.at(.b).wanted);
}

test "network: one keepalive answers all the data that arrived before it" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    try n.advance(5);
    try n.sendFrom(.a);
    const before = n.sent[1][4];
    try n.advance(6);
    try testing.expectEqual(before + 1, n.sent[1][4]);
    try n.advance(80);
    try testing.expectEqual(before + 1, n.sent[1][4]);
}

test "network: after giving up, new traffic gets the full 20 attempts again, 5 to 5.334 s apart" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.link = .{ false, false };
    var lowest: u64 = std.math.maxInt(u64);
    var highest: u64 = 0;
    for (1..3) |round| {
        n.last_initiation = null;
        try n.sendFrom(.a);
        var last = n.last_initiation.?;
        for (0..2400) |_| {
            const end = n.now.mono + wire.second / 20;
            n.setTime(end);
            if (n.dev[0].nextDeadline()) |t| if (t <= end) try n.dev[0].tick(n.now);
            try n.settle();
            if (n.last_initiation.? != last) {
                lowest = @min(lowest, n.last_initiation.? - last);
                highest = @max(highest, n.last_initiation.? - last);
                last = n.last_initiation.?;
            }
        }
        try testing.expectEqual(20 * round, n.sent[0][1]);
    }
    try testing.expect(lowest >= 5 * wire.second and highest < 5400 * std.time.ns_per_ms);
    try testing.expect(highest - lowest >= 100 * std.time.ns_per_ms);
}

test "network: a responder waits 5 s for its answer to be used before it initiates" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.link[1] = false;
    try n.sendFrom(.a);
    try testing.expectEqual(1, n.sent[1][2]);
    n.link[0] = false;
    try n.sendFrom(.b);
    try n.advance(4);
    try testing.expectEqual(0, n.sent[1][1]);
    try n.advance(2);
    try testing.expectEqual(1, n.sent[1][1]);
}

test "network: confirming a session flushes the responder's queue and ends its own attempts" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    n.dev[1].setEndpoint(n.peer[1], addresses[0]);
    n.link[1] = false;
    try n.sendFrom(.b);
    n.link[1] = true;
    const now = n.now.mono;
    try testing.expectEqual(null, n.dev[1].status(n.peer[1], n.now).?.last_handshake);
    try n.sendFrom(.a);
    try testing.expectEqual(now, n.now.mono);
    try testing.expectEqual(.{ 1, 1 }, .{ n.delivered[0], n.delivered[1] });
    try testing.expectEqual(n.now.unix_seconds, n.dev[1].status(n.peer[1], n.now).?.last_handshake.?);
    try n.advance(9);
    try testing.expectEqual(1, n.sent[1][1]);
}

test "device: queued packets go before later ones, and packets over the MTU do not go" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    var out: [2048]u8 = undefined;
    var buf: [1421]u8 = undefined;
    const packet = innerPacket(&buf, inner_ip[0], inner_ip[1], 60);
    packet[59] = 1;
    try testing.expectEqual(.queued, try n.dev[0].send(n.now, packet, &out));
    try testing.expectEqual(.none, try n.deliver(1, try take(&n, .a, &out)));
    try testing.expectEqual(.none, try n.deliver(0, try take(&n, .b, &out)));
    packet[59] = 2;
    // The session is up, but the first packet has not left yet.
    try testing.expectEqual(.queued, try n.dev[0].send(n.now, packet, &out));
    for (1..3) |i| {
        const got = try n.deliver(1, try take(&n, .a, &out));
        _ = got;
        try testing.expectEqual(i, n.delivered[1]);
    }
    try testing.expectEqual(wg.device.Sent{ .dropped = .too_big }, try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 1421), &out));
    try testing.expect((try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 1420), &out)) == .transmit);
}

test "inner packets: every wrong length is refused, padding is allowed" {
    const parse = wire.InnerPacket.parse;
    var buf: [100]u8 = @splat(0);
    buf[0] = 0x45;
    for (0..buf.len) |have| for (0..buf.len + 3) |claimed| {
        std.mem.writeInt(u16, buf[2..4], @intCast(claimed), .big);
        const p = parse(buf[0..have]);
        try testing.expectEqual(claimed >= 20 and claimed <= have, p != null);
        if (p) |x| try testing.expectEqual(claimed, x.len);
    };
    buf = @splat(0);
    buf[0] = 0x60;
    for (0..buf.len) |have| for (0..buf.len) |payload| {
        std.mem.writeInt(u16, buf[4..6], @intCast(payload), .big);
        const p = parse(buf[0..have]);
        try testing.expectEqual(payload + 40 <= have, p != null);
        if (p) |x| try testing.expectEqual(payload + 40, x.len);
    };
    for (0..16) |version| if (version != 4 and version != 6) {
        buf[0] = @intCast(version << 4 | 5);
        try testing.expectEqual(null, parse(&buf));
    };
}

test "network: a packet that lies about its length is authenticated and still not delivered" {
    var n: Net = undefined;
    try n.init(.{});
    defer n.deinit();
    try n.sendFrom(.a);
    // `send` refuses such a packet, so put it in the queue behind its back.
    var buf: [100]u8 = undefined;
    var out: [2048]u8 = undefined;
    const packet = innerPacket(&buf, inner_ip[0], inner_ip[1], 100);
    std.mem.writeInt(u16, packet[2..4], 113, .big);
    try testing.expectEqual(wg.device.Sent{ .dropped = .not_ip }, try n.dev[0].send(n.now, packet, &out));
    const p = n.at(.a);
    try p.staged.append(testing.allocator, try testing.allocator.dupe(u8, packet));
    try n.dev[0].ready.put(testing.allocator, p.id, {});
    try testing.expectEqual(dropped(.not_ip), try n.deliver(1, try take(&n, .a, &out)));
}

test "cookies: a sender stops using one, and a receiver changes its secret, after 120 s" {
    var tr: TestRandom = .{ .prng = .init(4) };
    const public = std.crypto.dh.X25519.recoverPublicKey(@splat(9));
    var c: wg.cookie.Checker = .init(&public);
    var s: wg.cookie.Stamper = .init(&public);
    var msg: [148]u8 = @splat(1);
    const none: [16]u8 = @splat(0);
    const start = 1000 * wire.second;
    s.stamp(start, &msg);
    try testing.expectEqual(none, msg[132..148].*);
    var reply: [64]u8 = undefined;
    try c.reply(start, tr.random(), &msg, 1, addresses[0], &reply);
    try testing.expect(s.consume(start, &reply));
    const later = start + wire.cookie_refresh_time;
    s.stamp(later - 1, &msg);
    try testing.expect(c.checkMac2(later - 1, &msg, addresses[0]));
    const stamped = msg;
    // A new secret: what the old one proved no longer counts.
    try c.reply(later, tr.random(), &msg, 1, addresses[0], &reply);
    try testing.expect(!c.checkMac2(later, &stamped, addresses[0]));
    s.stamp(later, &msg);
    try testing.expectEqual(none, msg[132..148].*);
}

test "rate limiter: one slot is held until its source is silent for a second, and tokens stop at five" {
    var r = try wg.ratelimit.RateLimiter.init(testing.allocator, 1, @splat(9));
    defer r.deinit(testing.allocator);
    const one: wg.Endpoint = .{ .v4 = .{ .addr = .{ 32, 1, 13, 184 }, .port = 1 } };
    // Its first eight bytes are the same as the IPv4 source's.
    const other: wg.Endpoint = .{ .v6 = .{ .addr = [4]u8{ 32, 1, 13, 184 } ++ @as([12]u8, @splat(0)), .port = 1 } };
    var now: u64 = 5 * wire.second;
    try testing.expect(r.allow(now, one));
    try testing.expect(!r.allow(now + wire.second - 1, other));
    now += wire.second;
    try testing.expect(r.allow(now, other));
    // Another host of the same /64 spends the same tokens.
    var neighbour = other;
    neighbour.v6.addr[15] = 1;
    now += 10 * wire.second;
    for (0..5) |i| try testing.expect(r.allow(now, if (i % 2 == 0) neighbour else other));
    try testing.expect(!r.allow(now, other));
    try testing.expect(!r.allow(now, neighbour));
}

// ---- hostile input ----

/// Both sides mid-session, with one of each genuine message between them.
const Hostile = struct {
    n: Net,
    genuine: [4][200]u8 = undefined,
    lengths: [4]usize = undefined,

    fn init(self: *Hostile) !void {
        // The clock stands still here, so any lower threshold would sooner or later put the
        // devices under load, and the forgeries would meet the cookie check and nothing else.
        try self.n.init(.{ .load_threshold = std.math.maxInt(u32) });
        try self.n.sendFrom(.a);
        self.n.setTime(self.n.now.mono + 121 * wire.second);
        var buf: [100]u8 = undefined;
        var out: [2048]u8 = undefined;
        const n = &self.n;
        // An aged session: the packet goes out, and an initiation follows it.
        self.keep(3, (try n.dev[0].send(n.now, innerPacket(&buf, inner_ip[0], inner_ip[1], 100), &out)).transmit.bytes);
        const initiation = (try n.dev[0].pollTransmit(n.now, &out)).?.bytes;
        self.keep(0, initiation);
        try n.dev[1].checker.reply(n.now.mono, n.random[1].random(), initiation, std.mem.readInt(u32, initiation[4..8], .little), addresses[0], self.genuine[2][0..64]);
        self.lengths[2] = 64;
        _ = try n.deliver(1, initiation);
        self.keep(1, (try n.dev[1].pollTransmit(n.now, &out)).?.bytes);
    }

    fn keep(self: *Hostile, i: usize, bytes: []const u8) void {
        @memcpy(self.genuine[i][0..bytes.len], bytes);
        self.lengths[i] = bytes.len;
    }

    fn sessionKeys(self: *Hostile) [6]?wg.device.Key {
        var out: [6]?wg.device.Key = undefined;
        for (0..2) |i| {
            const p = self.n.dev[i].peers.items[0].?;
            for ([_]?u2{ p.current, p.previous, p.next }, 0..) |s, j| out[i * 3 + j] = if (s) |x| p.slots[x].send_key else null;
        }
        return out;
    }

    /// Anything but a genuine message must change no session, move no endpoint and deliver nothing.
    fn feed(self: *Hostile, bytes: []const u8) !void {
        for (0..4) |i| if (std.mem.eql(u8, bytes, self.genuine[i][0..self.lengths[i]])) return;
        const keys = self.sessionKeys();
        for (0..2) |to| {
            const p = self.n.dev[to].peers.items[0].?;
            const endpoint = p.endpoint;
            self.n.from[1 - to] = .{ .v4 = .{ .addr = .{ 6, 6, 6, 6 }, .port = 6 } };
            const r = try self.n.deliver(to, bytes);
            if (r != .dropped) return error.ForgeryAccepted;
            try testing.expect(std.meta.eql(endpoint, p.endpoint));
        }
        try testing.expectEqual(keys, self.sessionKeys());
        for (&self.n.dev) |*d| d.outbox_len = 0;
    }

    /// Forgeries must not have used up the handshake or the packet they imitated.
    fn genuineStillWork(self: *Hostile) !void {
        try testing.expect((try self.n.deliver(1, self.genuine[3][0..self.lengths[3]])) == .packet);
        try testing.expectEqual(.none, try self.n.deliver(0, self.genuine[2][0..64]));
        try testing.expectEqual(.none, try self.n.deliver(0, self.genuine[1][0..92]));
    }
};

test "hostile: every single-bit change of every genuine message is refused and changes nothing" {
    var h: Hostile = undefined;
    try h.init();
    defer h.n.deinit();
    for (0..4) |i| for (0..h.lengths[i]) |byte| {
        var m = h.genuine[i];
        m[byte] ^= @as(u8, 1) << @truncate(byte);
        // mac2 is not checked when the device is not under load.
        if (i < 2 and byte >= h.lengths[i] - 16) continue;
        try h.feed(m[0..h.lengths[i]]);
    };
    try h.genuineStillWork();
}

test "hostile: random bytes, and random damage to genuine messages (3000 in Debug, 200000 optimised)" {
    var h: Hostile = undefined;
    try h.init();
    defer h.n.deinit();
    var prng = std.Random.DefaultPrng.init(0x686f7374);
    const rng = prng.random();
    const rounds: usize = if (@import("builtin").mode == .debug) 3000 else 200000;
    for (0..rounds) |i| {
        var buf: [400]u8 = undefined;
        var len = rng.uintAtMost(usize, 300);
        if (i % 2 == 0) {
            rng.bytes(buf[0..len]);
            if (len >= 4 and rng.boolean()) std.mem.writeInt(u32, buf[0..4], rng.uintAtMost(u32, 5), .little);
        } else {
            const g = rng.uintLessThan(usize, 4);
            len = h.lengths[g];
            @memcpy(buf[0..len], h.genuine[g][0..len]);
            const body = if (g < 2) len - 16 else len;
            // A handshake's sender index is covered only by mac1, which anyone who knows the
            // public key can make again; changing it is not a forgery the protocol can see.
            const first: usize = if (g < 2) 8 else 0;
            for (0..rng.intRangeAtMost(usize, 1, 4)) |_| buf[rng.intRangeLessThan(usize, first, body)] = rng.int(u8);
            // Give half of the damaged handshakes a valid mac1, so they get past the first gate.
            if (g < 2 and rng.boolean()) {
                var s: wg.cookie.Stamper = .init(&h.n.dev[if (g == 0) 1 else 0].publicKey());
                s.stamp(0, buf[0..len]);
            }
            if (rng.uintLessThan(u8, 4) == 0) len = rng.uintLessThan(usize, len);
        }
        try h.feed(buf[0..len]);
    }
    try h.genuineStillWork();
}

fn fuzzOne(h: *Hostile, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    // Raw bytes hardly ever get past the first checks, so mostly start from a genuine message:
    // damage some fields, make its mac1 good again, and cut or extend it.
    const base = smith.valueRangeAtMost(u8, 0, 4);
    if (base == 4) {
        const n = smith.slice(&buf);
        return h.feed(buf[0..n]);
    }
    var n = h.lengths[base];
    @memcpy(buf[0..n], h.genuine[base][0..n]);
    // The sender index of a handshake is covered by mac1 alone, and mac2 is not checked here.
    const first: usize = if (base < 2) 8 else 0;
    const end = if (base < 2) n - 32 else n;
    for (0..smith.valueRangeAtMost(u8, 1, 6)) |_| {
        const at = first + smith.valueRangeAtMost(u16, 0, @intCast(end - first - 1));
        buf[at] ^= smith.value(u8);
    }
    if (base < 2 and smith.value(bool)) {
        var s: wg.cookie.Stamper = .init(&h.n.dev[1 - base].publicKey());
        s.stamp(0, buf[0..n]);
    }
    if (smith.value(bool)) n = smith.valueRangeAtMost(u16, 0, @intCast(n));
    if (base < 2 and std.mem.eql(u8, buf[8 .. @max(n, 40) - 32], h.genuine[base][8 .. @max(n, 40) - 32]) and n == h.lengths[base]) return;
    try h.feed(buf[0..n]);
}

test "fuzz: datagrams" {
    var h: Hostile = undefined;
    try h.init();
    defer h.n.deinit();
    try testing.fuzz(&h, fuzzOne, .{});
}

// ---- configuration files ----

const config = wg.config;

const example_config =
    \\# from wg-quick(8), with numeric endpoints
    \\[Interface]
    \\Address = 10.200.100.8/24, fd00::8/64
    \\PrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQM=
    \\ListenPort=51820
    \\FwMark = 0xca6c
    \\MTU = 1380
    \\table = off
    \\
    \\[peer]
    \\publickey = GtL7fZc/bLnqZldpVofMCD6hDjrK28SsdLxevJ+qtKU=   # hub
    \\PresharedKey = /UwcSPg38hW/D9Y3tcS1FOV0K1wuURMbS0sesJEP5ak=
    \\AllowedIPs = 0.0.0.0/0
    \\AllowedIPs = ::/0, 10.1.2.3
    \\Endpoint = [2001:db8::5]:51820
    \\PersistentKeepalive = 25
;

test "config: every supported key, comments, spacing and case" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diag: config.Diagnostic = .{};
    const c = try config.parse(arena.allocator(), example_config, &diag);
    try testing.expectEqual(51820, c.listen_port);
    try testing.expectEqual(0xca6c, c.fwmark);
    try testing.expectEqual(1380, c.mtu.?);
    try testing.expectEqual(.off, c.table);
    try testing.expectEqual(2, c.addresses.len);
    try testing.expectEqual(1, c.peers.len);
    const p = c.peers[0];
    try testing.expectEqual(25, p.persistent_keepalive);
    try testing.expectEqual(3, p.allowed_ips.len);
    try testing.expectEqual(32, p.allowed_ips[2].cidr);
    try testing.expect(p.endpoint.?.eql(.{ .v6 = .{ .addr = try hexArray(16, "20010db8000000000000000000000005"), .port = 51820 } }));
}

test "config: what is wrong, and on which line" {
    const key = "PrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQM=\n";
    const pub_key = "PublicKey = GtL7fZc/bLnqZldpVofMCD6hDjrK28SsdLxevJ+qtKU=\n";
    const cases = [_]struct { []const u8, config.Error, usize }{
        .{ "", error.MissingPrivateKey, 1 },
        .{ "[Interface]\nListenPort = 1\n", error.MissingPrivateKey, 3 },
        .{ key, error.KeyOutsideSection, 1 },
        .{ "[Interfaces]\n", error.UnknownSection, 1 },
        .{ "[Interface]\n[Interface]\n", error.DuplicateSection, 2 },
        .{ "[Interface]\n" ++ key ++ key, error.DuplicateKey, 3 },
        .{ "[Interface]\nPostUp = iptables -A x\n", error.UnsupportedKey, 2 },
        .{ "[Interface]\nDNS = 1.1.1.1\n", error.UnsupportedKey, 2 },
        .{ "[Interface]\nTable = 1234\n", error.UnsupportedKey, 2 },
        .{ "[Interface]\nPublicKey = x\n", error.UnknownKey, 2 },
        .{ "[Interface]\nPrivateKey\n", error.MissingValue, 2 },
        .{ "[Interface]\nPrivateKey =\n", error.MissingValue, 2 },
        .{ "[Interface]\nPrivateKey = oK56DE9Ue9zK76rAc8pBl6opph+1v36lm7cXXsQKrQN=\n", error.InvalidKey, 2 },
        .{ "[Interface]\nListenPort = 65536\n", error.InvalidPort, 2 },
        .{ "[Interface]\nListenPort = +1\n", error.InvalidPort, 2 },
        .{ "[Interface]\nMTU = 100\n", error.InvalidNumber, 2 },
        .{ "[Interface]\nAddress = 10.0.0.1/33\n", error.InvalidAddress, 2 },
        .{ "[Interface]\nAddress = 10.0.0.01\n", error.InvalidAddress, 2 },
        .{ "[Interface]\n" ++ key ++ "[Peer]\nAllowedIPs = ::/0\n", error.MissingPublicKey, 5 },
        .{ "[Interface]\n" ++ key ++ "[Peer]\n" ++ pub_key ++ "Endpoint = example.com:1\n", error.InvalidEndpoint, 5 },
        .{ "[Interface]\n" ++ key ++ "[Peer]\n" ++ pub_key ++ "[Peer]\n" ++ pub_key, error.DuplicatePeer, 7 },
        .{ "[Interface]\n" ++ key ++ "[Peer]\n" ++ pub_key ++ "PersistentKeepalive = 1_0\n", error.InvalidNumber, 5 },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var diag: config.Diagnostic = .{};
        testing.expectError(c[1], config.parse(arena.allocator(), c[0], &diag)) catch |e| {
            std.debug.print("config: {s}\n", .{c[0]});
            return e;
        };
        try testing.expectEqual(c[2], diag.line);
    }
}

fn fuzzConfig(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [2048]u8 = undefined;
    const n = smith.slice(&buf);
    try parseWhatever(buf[0..n]);
}

/// Whatever is accepted must print as something that parses to the same thing.
fn parseWhatever(text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: config.Diagnostic = .{};
    const c = config.parse(a, text, &diag) catch |e| return if (e == error.OutOfMemory) e;
    var one: std.Io.Writer.Allocating = .init(a);
    try config.write(&one.writer, &c);
    const again = try config.parse(a, one.written(), &diag);
    var two: std.Io.Writer.Allocating = .init(a);
    try config.write(&two.writer, &again);
    try testing.expectEqualStrings(one.written(), two.written());
}

test "fuzz: configuration files" {
    try testing.fuzz({}, fuzzConfig, .{ .corpus = &.{example_config} });
}

test "hostile: damaged configuration files and addresses never crash the parser" {
    var prng = std.Random.DefaultPrng.init(0x636f6e66);
    const rng = prng.random();
    const alphabet = "0123456789abcdef:.:/[],= #\n-+_%x";
    for (0..5000) |_| {
        var buf: [example_config.len]u8 = example_config.*;
        for (0..rng.intRangeAtMost(usize, 1, 6)) |_| {
            const at = rng.uintLessThan(usize, buf.len);
            buf[at] = if (rng.boolean()) alphabet[rng.uintLessThan(usize, alphabet.len)] else rng.int(u8);
        }
        try parseWhatever(buf[0..rng.uintAtMost(usize, buf.len)]);
        var addr: [50]u8 = undefined;
        const n = rng.uintAtMost(usize, addr.len);
        for (addr[0..n]) |*c| c.* = alphabet[rng.uintLessThan(usize, 21)];
        _ = config.parsePrefix(addr[0..n]) catch {};
        _ = config.parseEndpoint(addr[0..n]) catch {};
    }
}
