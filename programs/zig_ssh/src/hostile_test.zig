//! Peers that break the rules, one rule at a time.

const std = @import("std");
const ssh = @import("zig_ssh");
const helpers = @import("testing.zig");
const Message = ssh.transport.Message;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// One of our transports against bytes made by hand.
const Lone = struct {
    random: helpers.Prng = .{ .seed = 5 },
    host: ssh.keys.PrivateKey,
    t: ssh.Transport,

    fn init(l: *Lone, role: ssh.transport.Role) !void {
        l.random = .{ .seed = 5 };
        l.host = try .fromSeed(@splat(7));
        l.t = try .init(gpa, role, .{ .entropy = l.random.entropy(), .host_key = if (role == .server) l.host.signer() else null });
    }

    fn feed(l: *Lone, bytes: []const u8) void {
        @memcpy(l.t.recvBuffer()[0..bytes.len], bytes);
        l.t.received(bytes.len);
    }

    fn packet(l: *Lone, payload: []const u8) void {
        var buf: [4096]u8 = undefined;
        var padding = 8 - (5 + payload.len) % 8;
        if (padding < 4) padding += 8;
        std.mem.writeInt(u32, buf[0..4], @intCast(1 + payload.len + padding), .big);
        buf[4] = @intCast(padding);
        @memcpy(buf[5..][0..payload.len], payload);
        @memset(buf[5 + payload.len ..][0..padding], 0);
        l.feed(buf[0 .. 5 + payload.len + padding]);
    }
};

const Offer = struct {
    kex: []const u8 = "curve25519-sha256,kex-strict-c-v00@openssh.com,kex-strict-s-v00@openssh.com",
    host_key: []const u8 = "ssh-ed25519",
    cipher: []const u8 = "chacha20-poly1305@openssh.com",
    compression: []const u8 = "none",
    guess: bool = false,

    fn build(o: Offer, buf: []u8) ![]u8 {
        var w: ssh.wire.Writer = .init(buf);
        try w.byte(Message.kexinit);
        try w.bytes(&@as([16]u8, @splat(0)));
        for ([_][]const u8{ o.kex, o.host_key, o.cipher, o.cipher, "", "", o.compression, o.compression, "", "" }) |list| try w.string(list);
        try w.boolean(o.guess);
        try w.int(0);
        return w.written();
    }
};

fn offered(role: ssh.transport.Role, offer: Offer) !void {
    var l: Lone = undefined;
    try l.init(role);
    defer l.t.deinit();
    l.feed("SSH-2.0-x\r\n");
    var buf: [2048]u8 = undefined;
    l.packet(try offer.build(&buf));
    try expectEqual(null, try l.t.next());
}

test "proposals" {
    for ([_]ssh.transport.Role{ .client, .server }) |role| {
        try offered(role, .{});
        try offered(role, .{ .kex = "x,curve25519-sha256@libssh.org,kex-strict-c,kex-strict-s", .cipher = "aes128-ctr,aes256-gcm@openssh.com,chacha20-poly1305@openssh.com" });
        // The counter of AES-GCM does not depend on the start of the connection.
        try offered(role, .{ .kex = "curve25519-sha256", .cipher = "aes256-gcm@openssh.com" });
        try expectError(error.StrictKexRequired, offered(role, .{ .kex = "curve25519-sha256" }));
        try expectError(error.NoCommonAlgorithm, offered(role, .{ .kex = "ext-info-c,ext-info-s,kex-strict-c,kex-strict-s" }));
        try expectError(error.NoCommonAlgorithm, offered(role, .{ .kex = "diffie-hellman-group14-sha1" }));
        try expectError(error.NoCommonAlgorithm, offered(role, .{ .host_key = "ssh-rsa" }));
        try expectError(error.NoCommonAlgorithm, offered(role, .{ .cipher = "aes256-ctr" }));
        try expectError(error.NoCommonAlgorithm, offered(role, .{ .cipher = "" }));
        try expectError(error.NoCommonAlgorithm, offered(role, .{ .compression = "zlib" }));
        try expectError(error.Malformed, offered(role, .{ .kex = "curve25519-sha256,,x" }));
    }
    // Each side's own name is the only one that counts.
    try expectError(error.StrictKexRequired, offered(.client, .{ .kex = "curve25519-sha256,kex-strict-c,kex-strict-c-v00@openssh.com" }));
    try expectError(error.StrictKexRequired, offered(.server, .{ .kex = "curve25519-sha256,kex-strict-s,kex-strict-s-v00@openssh.com" }));
}

test "strict key exchange: nothing but the exchange" {
    var buf: [2048]u8 = undefined;
    const kexinit = try (Offer{}).build(&buf);
    const ignore = "\x02\x00\x00\x00\x00";
    const debug = "\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    const unimplemented = "\x03\x00\x00\x00\x00";
    for ([_][]const u8{ ignore, debug, unimplemented }) |extra| for ([_]bool{ true, false }) |before| {
        var l: Lone = undefined;
        try l.init(.server);
        defer l.t.deinit();
        l.feed("SSH-2.0-x\r\n");
        if (before) l.packet(extra);
        l.packet(kexinit);
        if (!before) l.packet(extra);
        try expectError(error.ProtocolError, l.t.next());
    };
    // Without it, and with a cipher that does not mind, they are allowed.
    var buf2: [2048]u8 = undefined;
    var l: Lone = undefined;
    try l.init(.server);
    defer l.t.deinit();
    l.feed("SSH-2.0-x\r\n");
    l.packet(ignore);
    l.packet(try (Offer{ .kex = "curve25519-sha256", .cipher = "aes256-gcm@openssh.com" }).build(&buf2));
    l.packet(ignore);
    try expectEqual(null, try l.t.next());
}

test "messages out of place before there are keys" {
    var buf: [2048]u8 = undefined;
    const kexinit = try (Offer{}).build(&buf);
    for ([_][]const []const u8{
        &.{"\x15"}, // NEWKEYS
        &.{ kexinit, "\x15" },
        &.{ kexinit, kexinit },
        &.{"\x05\x00\x00\x00\x0cssh-userauth"},
        &.{ kexinit, "\x05\x00\x00\x00\x0cssh-userauth" },
        &.{"\x32"},
        &.{ kexinit, "\x5e\x00\x00\x00\x00\x00\x00\x00\x00" },
        &.{ kexinit, "\x07\x00\x00\x00\x00" },
        &.{ kexinit, "\xc0\x00\x00\x00\x00" },
        &.{ kexinit, "\x1f" }, // the server's message
        &.{"\x1e\x00\x00\x00\x00"},
        &.{ kexinit, "\xff" },
    }) |messages| {
        var l: Lone = undefined;
        try l.init(.server);
        defer l.t.deinit();
        l.feed("SSH-2.0-x\r\n");
        for (messages) |m| l.packet(m);
        try expectError(error.ProtocolError, l.t.next());
        try expect(l.t.pendingOutput().len != 0);
        try expectError(error.Closed, l.t.next());
    }
}

test "a wrong guess is skipped, a right one is used" {
    var random: helpers.Prng = .{ .seed = 8 };
    var x: ssh.kex.Client = undefined;
    try x.start(.curve25519_sha256, random.entropy());
    var init: [37]u8 = undefined;
    var w: ssh.wire.Writer = .init(&init);
    try w.byte(Message.kex_init);
    try w.string(x.initMessage());
    const strict = ",kex-strict-c";
    for ([_]struct { []const u8, bool, usize, ?ssh.transport.Error }{
        // Our first choice is the hybrid, so a guess at curve25519 is wrong even where it is chosen.
        .{ "curve25519-sha256" ++ strict, true, 2, null },
        .{ "curve25519-sha256" ++ strict, true, 1, null },
        .{ "curve25519-sha256" ++ strict, false, 1, null },
        .{ "curve25519-sha256" ++ strict, false, 2, error.ProtocolError },
        // A right guess at the hybrid, with a value that does not fit it.
        .{ "mlkem768x25519-sha256,curve25519-sha256" ++ strict, true, 1, error.KeyExchangeFailed },
    }, 0..) |c, i| {
        var l: Lone = undefined;
        try l.init(.server);
        defer l.t.deinit();
        l.feed("SSH-2.0-x\r\n");
        var buf: [2048]u8 = undefined;
        l.packet(try (Offer{ .kex = c[0], .guess = c[1] }).build(&buf));
        for (0..c[2]) |_| l.packet(&init);
        if (c[3]) |e| {
            try expectError(e, l.t.next());
        } else {
            try expectEqual(null, try l.t.next());
            // The second case skipped the only value it was given.
            try expectEqual(i != 1, l.t.pending != null);
        }
    }
}

test "version lines" {
    const long = "SSH-2.0-" ++ comptime @as([245]u8, @splat('x'));
    const cases = [_]struct { ssh.transport.Role, []const u8, bool }{
        .{ .client, "SSH-2.0-x\r\n", true },
        .{ .client, "SSH-2.0-x y z\n", true },
        .{ .client, "SSH-1.99-x\r\n", true },
        .{ .client, "hello\r\n\r\nSSH-2.0-x\r\n", true },
        .{ .client, long ++ "\r\n", true },
        .{ .client, long ++ "x\r\n", false },
        .{ .client, "SSH-1.5-x\r\n", false },
        .{ .client, "SSH-2.0-x\x00\r\n", false },
        .{ .client, "SSH-2.0-\x1b[2J\r\n", false },
        .{ .server, "SSH-2.0-x\r\n", true },
        .{ .server, "SSH-1.99-x\r\n", false },
        .{ .server, "GET / HTTP/1.1\r\n", false },
        .{ .server, "hello\r\nSSH-2.0-x\r\n", false },
    };
    for (cases) |c| {
        var l: Lone = undefined;
        try l.init(c[0]);
        defer l.t.deinit();
        l.feed(c[1]);
        if (c[2]) try expectEqual(null, try l.t.next()) else try expectError(error.NotSsh, l.t.next());
        if (c[2]) try expect(l.t.peerVersion().len >= 9);
    }
    // A server that never comes to the point.
    for ([_][]const u8{ "x", "xxxxxxx\n" }) |text| {
        var l: Lone = undefined;
        try l.init(.client);
        defer l.t.deinit();
        const result = for (0..100_000) |_| {
            l.feed(text);
            _ = l.t.next() catch |e| break e;
        } else error.NoLimit;
        try expectEqual(error.NotSsh, result);
    }
}

test "packet lengths" {
    for ([_]struct { [5]u8, ssh.transport.Error }{
        .{ .{ 0xff, 0xff, 0xff, 0xfc, 4 }, error.PacketTooLong },
        .{ .{ 0, 0, 0x88, 0xbc, 4 }, error.PacketTooLong },
        .{ .{ 0, 0, 0, 0, 4 }, error.Malformed },
        .{ .{ 0, 0, 0, 13, 4 }, error.Malformed }, // no whole blocks
        .{ .{ 0, 0, 0, 12, 3 }, error.Malformed },
        .{ .{ 0, 0, 0, 12, 11 }, error.Malformed }, // no payload
        .{ .{ 0, 0, 0, 12, 255 }, error.Malformed },
    }) |c| {
        var l: Lone = undefined;
        try l.init(.server);
        defer l.t.deinit();
        l.feed("SSH-2.0-x\r\n");
        l.feed(&(c[0] ++ @as([11]u8, @splat(0x02))));
        try expectError(c[1], l.t.next());
    }
}

/// Two transports with keys, of which the client says what it should not.
const Pair = struct {
    client: Lone,
    server: Lone,

    fn init(p: *Pair) !void {
        try p.client.init(.client);
        try p.server.init(.server);
        for (0..20) |_| {
            _ = helpers.move(&p.client.t, &p.server.t, 1 << 20);
            _ = helpers.move(&p.server.t, &p.client.t, 1 << 20);
            while (try p.client.t.next()) |e| if (e == .host_key) try p.client.t.acceptHostKey();
            while (try p.server.t.next()) |_| {}
        }
    }

    fn deinit(p: *Pair) void {
        p.client.t.deinit();
        p.server.t.deinit();
    }

    fn say(from: *Lone, to: *Lone, payload: []const u8) !?ssh.transport.Event {
        try from.t.send(payload);
        _ = helpers.move(&from.t, &to.t, 1 << 20);
        return to.t.next();
    }
};

test "messages out of place after there are keys" {
    for ([_][]const []const u8{
        &.{"\x1e\x00\x00\x00\x00"},
        &.{"\x15"},
        &.{ "\x32", "\x07\x00\x00\x00\x00" }, // EXT_INFO not first
        &.{ "\x07\x00\x00\x00\x00", "\x07\x00\x00\x00\x00" },
        &.{"\x14"}, // KEXINIT before there is a user
    }) |messages| {
        var p: Pair = undefined;
        try p.init();
        defer p.deinit();
        for (messages, 0..) |m, i| {
            const r = Pair.say(&p.client, &p.server, m);
            if (i + 1 < messages.len) _ = try r else try expectError(error.ProtocolError, r);
        }
    }
    for ([_][]const u8{ "\x07\x00\x00\x00\x01", "\x07\xff\xff\xff\xff", "\x07\x00\x00\x00\x00\x00", "\x01", "\xc0\x00\x00\x00\x02x" }) |m| {
        var p: Pair = undefined;
        try p.init();
        defer p.deinit();
        try expectError(error.Malformed, Pair.say(&p.client, &p.server, m));
    }
}

test "between KEXINIT and NEWKEYS a peer sends nothing else" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    p.client.t.setAuthenticated();
    p.server.t.setAuthenticated();
    var buf: [2048]u8 = undefined;
    // Sent as ordinary messages, so that our own client does not take part.
    try expectEqual(null, try Pair.say(&p.client, &p.server, try (Offer{}).build(&buf)));
    try expectEqual(null, try Pair.say(&p.client, &p.server, "\x02\x00\x00\x00\x00"));
    try expectError(error.ProtocolError, Pair.say(&p.client, &p.server, "\x5e"));
}

test "ping is answered, the unknown refused" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try expectEqual(null, try Pair.say(&p.client, &p.server, "\xc0\x00\x00\x00\x02hi"));
    try expect(p.server.t.pendingOutput().len != 0);
    _ = helpers.move(&p.server.t, &p.client.t, 1 << 20);
    try expectEqual(null, try Pair.say(&p.client, &p.server, "\xc9"));
    const before = p.client.t.rx.packets;
    _ = helpers.move(&p.server.t, &p.client.t, 1 << 20);
    try expectEqual(null, try p.client.t.next());
    try expectEqual(before + 2, p.client.t.rx.packets);
}

test "a peer that does not read its answers" {
    // Without a user it gets much less room.
    try expect(try unread(false) <= ssh.transport.max_output_before_login + ssh.transport.max_packet);
    try expect(try unread(true) > 4 << 20);
}

fn unread(known: bool) !usize {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    if (known) p.server.t.setAuthenticated();
    var ping: [30_000]u8 = @splat(0);
    ping[0] = Message.ping;
    std.mem.writeInt(u32, ping[1..5], ping.len - 5, .big);
    const result = for (0..1000) |_| {
        _ = Pair.say(&p.client, &p.server, &ping) catch |e| break e;
    } else error.NoLimit;
    try expectEqual(error.OutputFull, result);
    return p.server.t.pendingOutput().len;
}

test "the host key may not change during a connection" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    p.client.t.setAuthenticated();
    p.server.t.setAuthenticated();
    var other: ssh.keys.PrivateKey = try .fromSeed(@splat(8));
    p.server.t.config.host_key = other.signer();
    try p.client.t.rekey();
    const result = for (0..10) |_| {
        _ = helpers.move(&p.client.t, &p.server.t, 1 << 20);
        _ = try p.server.t.next();
        _ = helpers.move(&p.server.t, &p.client.t, 1 << 20);
        _ = p.client.t.next() catch |e| break e;
    } else error.NotNoticed;
    try expectEqual(error.HostKeyChanged, result);
}

test "a host key that the server only claims to have" {
    var victim: ssh.keys.PrivateKey = try .fromSeed(@splat(9));
    var client: Lone = undefined;
    var server: Lone = undefined;
    try client.init(.client);
    defer client.t.deinit();
    try server.init(.server);
    defer server.t.deinit();
    server.t.config.host_key.?.public = victim.publicKey();
    const result = for (0..10) |_| {
        _ = helpers.move(&client.t, &server.t, 1 << 20);
        _ = try server.t.next();
        _ = helpers.move(&server.t, &client.t, 1 << 20);
        const event = client.t.next() catch |e| break e;
        try expectEqual(null, event);
    } else error.NotNoticed;
    try expectEqual(error.BadSignature, result);
}

test "too many packets under one key" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    p.client.t.tx.packets = std.math.maxInt(u32);
    try expectError(error.KeysExhausted, p.client.t.send("\x50"));
    p.client.t.tx.packets = 5;
    p.server.t.rx.packets = std.math.maxInt(u32);
    try expectError(error.KeysExhausted, Pair.say(&p.client, &p.server, "\x50"));
}

test "no memory" {
    const S = struct {
        fn run(a: std.mem.Allocator) !void {
            var random: helpers.Prng = .{ .seed = 5 };
            const host: ssh.keys.PrivateKey = try .fromSeed(@splat(7));
            var client: ssh.Transport = try .init(a, .client, .{ .entropy = random.entropy() });
            defer client.deinit();
            var server: ssh.Transport = try .init(a, .server, .{ .entropy = random.entropy(), .host_key = host.signer() });
            defer server.deinit();
            for (0..8) |_| {
                _ = helpers.move(&client, &server, 1 << 20);
                _ = helpers.move(&server, &client, 1 << 20);
                while (try client.next()) |e| if (e == .host_key) try client.acceptHostKey();
                while (try server.next()) |_| {}
            }
            try expect(client.open and server.open);
        }
    };
    try helpers.everyAllocationFails(S.run);
}
