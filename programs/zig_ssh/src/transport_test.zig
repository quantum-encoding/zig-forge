const std = @import("std");
const ssh = @import("zig_ssh");
const helpers = @import("testing.zig");
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const Message = ssh.transport.Message;

const Pair = struct {
    client_random: helpers.Prng,
    server_random: helpers.Prng,
    host: ssh.keys.PrivateKey,
    client: ssh.Transport,
    server: ssh.Transport,

    fn init(p: *Pair, client: Overrides, server: Overrides) !void {
        p.client_random = .{ .seed = 1 };
        p.server_random = .{ .seed = 2 };
        p.host = try .fromSeed(@splat(7));
        p.client = try .init(gpa, .client, client.config(p.client_random.entropy(), null));
        p.server = try .init(gpa, .server, server.config(p.server_random.entropy(), p.host.signer()));
    }

    fn deinit(p: *Pair) void {
        p.client.deinit();
        p.server.deinit();
    }

    /// Until both sides are open.
    fn connect(p: *Pair, most: usize) !void {
        var open: u8 = 0;
        for (0..200_000) |_| {
            _ = helpers.move(&p.client, &p.server, most);
            _ = helpers.move(&p.server, &p.client, most);
            if (try p.client.next()) |e| switch (e) {
                .host_key => |k| {
                    try expect(k.eql(p.host.publicKey()));
                    try expectEqual(null, try p.client.next());
                    try p.client.acceptHostKey();
                },
                .ready => open += 1,
                else => return error.Unexpected,
            };
            if (try p.server.next()) |e| switch (e) {
                .ready => open += 1,
                else => return error.Unexpected,
            };
            if (open == 2) return;
        }
        return error.Stuck;
    }

    fn authenticated(p: *Pair) void {
        p.client.setAuthenticated();
        p.server.setAuthenticated();
    }

    /// Everything goes across, and exactly these messages arrive.
    fn settle(p: *Pair, to_server: []const []const u8, to_client: []const []const u8) !void {
        var s: usize = 0;
        var c: usize = 0;
        while (true) {
            var moved = helpers.move(&p.client, &p.server, 1 << 20);
            while (try p.server.next()) |e| : (s += 1) {
                if (s == to_server.len) return error.TooMany;
                try std.testing.expectEqualSlices(u8, to_server[s], e.message);
            }
            moved += helpers.move(&p.server, &p.client, 1 << 20);
            while (try p.client.next()) |e| : (c += 1) {
                if (c == to_client.len) return error.TooMany;
                try std.testing.expectEqualSlices(u8, to_client[c], e.message);
            }
            if (moved == 0) break;
        }
        try expectEqual(to_server.len, s);
        try expectEqual(to_client.len, c);
    }
};

const Overrides = struct {
    methods: []const ssh.kex.Method = ssh.kex.Method.default_order,
    ciphers: []const ssh.cipher.Cipher = &.{ .chacha20_poly1305, .aes256_gcm },
    rekey_bytes: u64 = 1 << 30,
    rekey_packets: u32 = 1 << 31,

    fn config(o: Overrides, entropy: ssh.Entropy, host: ?ssh.keys.Signer) ssh.transport.Config {
        return .{ .entropy = entropy, .host_key = host, .methods = o.methods, .ciphers = o.ciphers, .rekey_bytes = o.rekey_bytes, .rekey_packets = o.rekey_packets };
    }
};

test "every method with every cipher, byte by byte and at once" {
    for (ssh.kex.Method.default_order) |m| for ([_]ssh.cipher.Cipher{ .chacha20_poly1305, .aes256_gcm }) |c| for ([_]usize{ 1, 1 << 20 }) |most| {
        var p: Pair = undefined;
        try p.init(.{ .methods = &.{m}, .ciphers = &.{c} }, .{});
        defer p.deinit();
        try p.connect(most);
        try expect(p.client.strict and p.server.strict);
        try expectEqual(p.client.session_id.?, p.server.session_id.?);
        try p.client.send("\x50hello");
        try p.server.send("\x51");
        try p.settle(&.{"\x50hello"}, &.{"\x51"});
        try expectEqual(true, p.client.server_takes_ed25519.?);
    };
}

/// A host key whose holder makes the hash itself.
const Holder = struct {
    key: ssh.keys.PrivateKey,
    /// Whose exchanges it signs.
    only: ssh.keys.PublicKey,
    signed: usize = 0,

    fn signer(h: *const Holder) ssh.keys.Signer {
        return .{ .public = h.key.publicKey(), .context = h, .signFn = never, .exchangeFn = sign };
    }

    fn never(_: *const anyopaque, _: []const u8) error{SigningFailed}![64]u8 {
        return error.SigningFailed;
    }

    fn sign(context: *const anyopaque, transcript: *const ssh.kex.Transcript, shared: *const ssh.kex.Shared) error{SigningFailed}![64]u8 {
        const h: *Holder = @ptrCast(@alignCast(@constCast(context)));
        var buf: [8192]u8 = undefined;
        var w: ssh.wire.Writer = .init(&buf);
        transcript.write(shared, &w) catch return error.SigningFailed;
        const hash = ssh.kex.hashFor(w.written(), &h.only.blob()) orelse return error.SigningFailed;
        h.signed += 1;
        return h.key.signer().sign(&hash);
    }
};

test "a host key's holder is given the exchange, and signs none of another key's" {
    for (ssh.kex.Method.default_order) |m| {
        var p: Pair = undefined;
        try p.init(.{ .methods = &.{m} }, .{});
        defer p.deinit();
        var holder: Holder = .{ .key = p.host, .only = p.host.publicKey() };
        p.server.config.host_key = holder.signer();
        try p.connect(1 << 20);
        p.authenticated();
        try p.client.rekey();
        try p.client.send("\x50hello");
        try p.settle(&.{"\x50hello"}, &.{});
        try expectEqual(2, holder.signed);
    }
    var p: Pair = undefined;
    try p.init(.{}, .{});
    defer p.deinit();
    const other: ssh.keys.PrivateKey = try .fromSeed(@splat(8));
    var holder: Holder = .{ .key = p.host, .only = other.publicKey() };
    p.server.config.host_key = holder.signer();
    try expectError(error.SigningFailed, p.connect(1 << 20));
}

test "a text that is no exchange has no hash" {
    const four_empty: [16]u8 = @splat(0);
    try expectEqual(null, ssh.kex.hashFor("", ""));
    try expectEqual(null, ssh.kex.hashFor(&four_empty, ""));
    try expectEqual(null, ssh.kex.hashFor(&four_empty ++ "\x00\x00\x00\x02k", "k"));
    try expect(ssh.kex.hashFor(&four_empty ++ "\x00\x00\x00\x01k", "k") != null);
}

test "the client's order decides" {
    var p: Pair = undefined;
    try p.init(.{ .ciphers = &.{ .aes256_gcm, .chacha20_poly1305 }, .methods = &.{ .curve25519_sha256, .mlkem768x25519_sha256 } }, .{});
    defer p.deinit();
    try p.connect(1 << 20);
    try expect(p.client.tx.state == .aes256_gcm and p.server.tx.state == .aes256_gcm);
    try expectEqual(.curve25519_sha256, p.server.choice.method);
}

test "nothing in common" {
    var p: Pair = undefined;
    try p.init(.{ .ciphers = &.{.aes256_gcm} }, .{ .ciphers = &.{.chacha20_poly1305} });
    defer p.deinit();
    try expectError(error.NoCommonAlgorithm, p.connect(1 << 20));
}

test "messages wait while keys are exchanged, and arrive in order" {
    var p: Pair = undefined;
    try p.init(.{}, .{});
    defer p.deinit();
    try p.connect(1 << 20);
    p.authenticated();
    const id = p.client.session_id.?;
    try p.client.rekey();
    try expect(!p.client.canSend());
    try p.client.send("\x50one");
    try p.server.send("\x50under the old keys");
    try p.client.send("\x50two");
    try p.settle(&.{ "\x50one", "\x50two" }, &.{"\x50under the old keys"});
    try expect(p.client.canSend());
    try expectEqual(id, p.client.session_id.?);
    // Both at the same time.
    try p.client.rekey();
    try p.server.rekey();
    try p.server.send("\x50three");
    try p.settle(&.{}, &.{"\x50three"});
    try expectEqual(1, p.server.tx.packets);
}

test "new keys when a limit is reached" {
    const said = "\x50 only the client speaks";
    const ignored = "\x02\x00\x00\x00\x14 only the client spea";
    for ([_]Overrides{ .{ .rekey_packets = 20 }, .{ .rekey_bytes = 1000 } }) |o| for ([_]bool{ true, false }) |by_client| for ([_][]const u8{ said, ignored }) |message| {
        var p: Pair = undefined;
        try p.init(if (by_client) o else .{}, if (by_client) .{} else o);
        defer p.deinit();
        try p.connect(1 << 20);
        p.authenticated();
        var keys_seen: u32 = 0;
        var key = p.server.rx.state.chacha20_poly1305.packet;
        for (0..200) |_| {
            try p.client.send(message);
            try p.settle(if (message.ptr == said) &.{said} else &.{}, &.{});
            try expect(p.server.rx.packets <= 24);
            const k = p.server.rx.state.chacha20_poly1305.packet;
            if (!std.mem.eql(u8, &k, &key)) keys_seen += 1;
            key = k;
        }
        try expect(keys_seen >= 8);
    };
}

test "a user must be known before keys are renewed" {
    var p: Pair = undefined;
    try p.init(.{}, .{});
    defer p.deinit();
    try p.connect(1 << 20);
    try expectError(error.ProtocolError, p.client.rekey());
    p.client.setAuthenticated();
    try p.client.rekey();
    _ = helpers.move(&p.client, &p.server, 1 << 20);
    try expectError(error.ProtocolError, p.server.next());
    try expectError(error.Closed, p.server.next());
}

test "any changed byte is noticed" {
    for ([_]ssh.cipher.Cipher{ .chacha20_poly1305, .aes256_gcm }) |c| {
        for (0..60) |at| {
            var p: Pair = undefined;
            try p.init(.{ .ciphers = &.{c} }, .{});
            defer p.deinit();
            try p.connect(1 << 20);
            try p.client.send("\x50 a message of some length ");
            const before = p.client.pendingOutput().len;
            if (at >= before) continue;
            _ = helpers.move(&p.client, &p.server, 1 << 20);
            p.server.in[p.server.in_start + at] ^= 1;
            // A length that is now longer only waits: feed it until it is complete.
            const result = while (true) {
                const e = p.server.next() catch |err| break err;
                try expectEqual(null, e);
                const room = p.server.recvBuffer();
                if (room.len < 100) return error.NotNoticed;
                @memset(room[0..100], 0);
                p.server.received(100);
            };
            // The first four bytes are a length, which is used before it can be checked.
            if (at < 4 and (result == error.PacketTooLong or result == error.Malformed)) continue;
            try expectEqual(error.CorruptPacket, result);
        }
    }
}

test "goodbye" {
    var p: Pair = undefined;
    try p.init(.{}, .{});
    defer p.deinit();
    try p.connect(1 << 20);
    p.client.disconnect(.by_application, "enough");
    try expectError(error.Closed, p.client.send("\x50"));
    _ = helpers.move(&p.client, &p.server, 1 << 20);
    const e = (try p.server.next()).?;
    try expectEqual(11, e.disconnect.reason);
    try std.testing.expectEqualStrings("enough", e.disconnect.text);
}
