//! The connection after and around the handshake: tickets, key updates, closing, floods,
//! early data and backpressure.

const std = @import("std");
const tls = @import("zig_tls");
const tc = @import("test_client.zig");
const keys = @import("test_keys.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

/// A server configuration with tickets on, one arena for the clients, and a clock to move.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    prng: tc.Prng,
    clock: tc.FakeClock,
    creds: [2]tls.Credential,
    ring: tls.tickets.Keyring,
    config: tls.Config,

    fn init(r: *Rig) !void {
        r.arena = .init(gpa);
        r.prng = .init(7);
        r.clock = .{};
        r.creds[0] = try .fromPem(gpa, keys.ed25519_cert, keys.ed25519);
        errdefer r.creds[0].deinit(gpa);
        r.creds[1] = try .fromPem(gpa, keys.p256_cert, keys.p256_pkcs8);
        r.ring = .{ .current = .generate(r.prng.entropy()) };
        r.config = .{
            .entropy = r.prng.entropy(),
            .credentials = &r.creds,
            .ticket_keys = &r.ring,
            .clock = r.clock.clock(),
        };
    }

    fn deinit(r: *Rig) void {
        for (&r.creds) |*c| c.deinit(gpa);
        r.arena.deinit();
    }

    fn client(r: *Rig) tc.Client {
        return .{ .a = r.arena.allocator() };
    }

    /// One whole connection; returns its first ticket and whether it was resumed.
    fn once(r: *Rig, hello: tc.Hello) !struct { ?tc.Session, bool } {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        const session = try c.connect(&conn, hello);
        try expectEqual(c.resumed, conn.hs.resumed);
        return .{ session, c.resumed };
    }
};

test "every suite and group completes" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    for ([_]u16{ 0x1301, 0x1302, 0x1303 }) |suite| for ([_]u16{ 0x1d, 0x17 }) |group| for ([_]u16{ 0x0807, 0x0403 }) |scheme| {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        _ = try c.connect(&conn, .{ .suites = &.{suite}, .shares = &.{group}, .schemes = &.{scheme} });
        try expectEqual(suite, @backingInt(conn.hs.suite));
        try expectEqual(group, @backingInt(conn.hs.group));
        try tc.send(&conn, try c.seal(.application_data, "ping"));
        var buf: [8]u8 = undefined;
        try expectEqualStrings("ping", buf[0..try conn.read(&buf)]);
    };
}

test "SNI picks the certificate" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const cases = .{ .{ "localhost", 0 }, .{ "x.wild.example.test", 1 }, .{ "EC.example.test", 1 }, .{ "unknown.test", 0 } };
    inline for (cases) |case| {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        _ = try c.connect(&conn, .{ .server_name = case[0] });
        try expect(std.mem.indexOf(u8, c.flight, r.creds[case[1]].chain[0]) != null);
        try expectEqualStrings(case[0], conn.hs.serverName().?);
    }
}

test "tickets resume; expired, foreign, renamed and altered ones do not" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const session = (try r.once(.{ .server_name = "localhost" }))[0].?;
    const offer: tc.Hello = .{ .server_name = "localhost", .session = session };
    try expect((try r.once(offer))[1]);
    // The PRF hash must fit the suite that was chosen.
    try expect(!(try r.once(.{ .server_name = "localhost", .session = session, .suites = &.{0x1302} }))[1]);
    try expect((try r.once(.{ .server_name = "localhost", .session = session, .suites = &.{0x1303} }))[1]);
    // RFC 6066 section 3: another name, or none, is another session.
    try expect(!(try r.once(.{ .server_name = "ed.example.test", .session = session }))[1]);
    try expect(!(try r.once(.{ .session = session }))[1]);
    // psk_ke alone would drop forward secrecy: a full handshake instead.
    try expect(!(try r.once(.{ .server_name = "localhost", .session = session, .psk_modes = &.{ 1, 0 } }))[1]);
    try expectError(error.DecryptError, r.once(.{ .server_name = "localhost", .session = session, .bad_binder = true }));

    // Every field: key name, nonce, ciphertext and tag.
    for ([_]usize{ 0, 15, 16, 39, 40, 60, session.ticket.len - 17, session.ticket.len - 16, session.ticket.len - 1 }) |i| {
        const copy = try r.arena.allocator().dupe(u8, session.ticket);
        copy[i] ^= 0x10;
        var altered = offer;
        altered.session.?.ticket = copy;
        try expect(!(try r.once(altered))[1]);
    }

    // Rotation: the previous key still opens, a forgotten one does not.
    const old = r.ring;
    r.ring = .{ .current = .generate(r.prng.entropy()), .previous = old.current };
    try expect((try r.once(offer))[1]);
    r.ring.previous = null;
    try expect(!(try r.once(offer))[1]);
    r.ring = old;

    const issued = r.clock.ms;
    r.clock.ms = issued + 7200 * 1000;
    try expect((try r.once(offer))[1]);
    r.clock.ms += 1;
    try expect(!(try r.once(offer))[1]);
    r.clock.ms = issued - 1; // from the future
    try expect(!(try r.once(offer))[1]);
}

test "a retry, then resumption with the binder over the retried transcript" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const session = (try r.once(.{}))[0].?;
    var conn = try tls.Connection.init(gpa, &r.config, .{});
    defer conn.deinit();
    var c = r.client();
    try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .shares = &.{}, .session = session })));
    var out: tc.Records = .{ .bytes = try c.take(&conn) };
    try c.onRetry(out.next().?.body);
    try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .session = session })));
    _ = try c.finish(&conn);
    try expect(c.resumed and conn.hs.resumed and conn.hs.retried);
}

/// A completed connection and its client.
const Pair = struct {
    r: Rig,
    conn: tls.Connection,
    c: tc.Client,

    fn init(p: *Pair, options: tls.connection.Options) !void {
        try p.r.init();
        errdefer p.r.deinit();
        p.r.config.ticket_keys = null;
        p.conn = try .init(gpa, &p.r.config, options);
        errdefer p.conn.deinit();
        p.c = p.r.client();
        _ = try p.c.connect(&p.conn, .{});
    }

    fn deinit(p: *Pair) void {
        p.conn.deinit();
        p.r.deinit();
    }

    fn clientUpdate(p: *Pair, ask: u8) !void {
        try tc.send(&p.conn, try p.c.seal(.handshake, &.{ 24, 0, 0, 1, ask }));
        const h = p.c.suite.hash();
        p.c.client_app = tls.key_schedule.nextTrafficSecret(h, p.c.client_app.slice());
        p.c.writer = .init(p.c.suite, p.c.client_app.slice());
    }

    fn serverUpdated(p: *Pair) void {
        const h = p.c.suite.hash();
        p.c.server_app = tls.key_schedule.nextTrafficSecret(h, p.c.server_app.slice());
        p.c.reader = .init(p.c.suite, p.c.server_app.slice());
    }

    fn expectRead(p: *Pair, want: []const u8) !void {
        var buf: [64]u8 = undefined;
        try expectEqualStrings(want, buf[0..try p.conn.read(&buf)]);
    }
};

test "key updates in both directions" {
    var p: Pair = undefined;
    try p.init(.{});
    defer p.deinit();
    try p.clientUpdate(0);
    try expectEqual(0, p.conn.pendingOutput().len);
    try tc.send(&p.conn, try p.c.seal(.application_data, "after"));
    try p.expectRead("after");

    // Two requests before anything is sent get one answer.
    try p.clientUpdate(1);
    try p.clientUpdate(1);
    var out: tc.Records = .{ .bytes = try p.c.take(&p.conn) };
    const answer = try p.c.open(&out);
    try std.testing.expectEqualSlices(u8, &.{ 24, 0, 0, 1, 0 }, answer.data);
    try expectEqual(0, out.bytes.len);
    p.serverUpdated();
    _ = try p.conn.write("new key");
    out = .{ .bytes = try p.c.take(&p.conn) };
    try expectEqualStrings("new key", (try p.c.open(&out)).data);
    // Once that is sent, the next request is answered again.
    try p.clientUpdate(1);
    try expect(p.conn.pendingOutput().len != 0);
}

test "the sending key is replaced after the record limit" {
    var p: Pair = undefined;
    try p.init(.{ .rekey_after_records = 3 });
    defer p.deinit();
    for (0..4) |_| _ = try p.conn.write("x");
    var out: tc.Records = .{ .bytes = try p.c.take(&p.conn) };
    for (0..3) |_| try expectEqualStrings("x", (try p.c.open(&out)).data);
    try std.testing.expectEqualSlices(u8, &.{ 24, 0, 0, 1, 0 }, (try p.c.open(&out)).data);
    p.serverUpdated();
    try expectEqualStrings("x", (try p.c.open(&out)).data);
}

test "post-handshake messages a client may not send" {
    const cases = [_]struct { []const u8, tls.Error }{
        .{ &.{ 24, 0, 0, 1, 2 }, error.IllegalParameter },
        .{ &.{ 24, 0, 0, 2, 0, 0 }, error.DecodeError },
        .{ &.{ 24, 0, 0, 0 }, error.DecodeError },
        .{ &.{ 24, 0, 0, 1, 0, 24, 0, 0, 1, 0 }, error.UnexpectedMessage }, // past the key change
        .{ &.{ 1, 0, 0, 1, 0 }, error.UnexpectedMessage }, // renegotiation
        .{ &.{ 4, 0, 0, 1, 0 }, error.UnexpectedMessage },
        .{ &.{}, error.UnexpectedMessage },
    };
    for (cases) |case| {
        var p: Pair = undefined;
        try p.init(.{});
        defer p.deinit();
        try expectError(case[1], tc.send(&p.conn, try p.c.seal(.handshake, case[0])));
        // The alert goes out under the current keys and says the same.
        var out: tc.Records = .{ .bytes = try p.c.take(&p.conn) };
        const alert = try p.c.open(&out);
        try std.testing.expectEqualSlices(u8, &.{ 2, @backingInt(tls.alertFor(case[1])) }, alert.data);
        try expectError(case[1], p.conn.write("x"));
    }
}

test "nothing may interrupt a handshake message" {
    var p: Pair = undefined;
    try p.init(.{});
    defer p.deinit();
    try tc.send(&p.conn, try p.c.seal(.handshake, &.{ 24, 0 }));
    try expectError(error.UnexpectedMessage, tc.send(&p.conn, try p.c.seal(.application_data, "x")));

    // The client's Finished cut in two with a ChangeCipherSpec between, which is let through
    // before and after it.
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    for ([_]bool{ true, false }) |inside| {
        var conn: tls.Connection = try .init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        const fin = try untilFinished(&c, &conn);
        const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
        if (!inside) try tc.send(&conn, &ccs);
        try tc.send(&conn, try c.seal(.handshake, fin[0..10]));
        if (inside) try expectError(error.UnexpectedMessage, tc.send(&conn, &ccs)) else {
            try tc.send(&conn, try c.seal(.handshake, fin[10..]));
            try expect(conn.isHandshakeComplete());
        }
    }
}

test "nothing of the application's before the handshake is over" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var conn: tls.Connection = try .init(gpa, &r.config, .{});
    defer conn.deinit();
    var c = r.client();
    _ = try untilFinished(&c, &conn);
    var out: [16]u8 = undefined;
    try expectError(error.NotComplete, conn.hs.exportKeyingMaterial("EXPORTER-x", "", &out));
    try expectEqual(0, try conn.write("x"));
    try expectError(error.UnexpectedMessage, tc.send(&conn, try c.seal(.application_data, "x")));
    try expectError(error.UnexpectedMessage, conn.read(&out));
}

/// Everything up to the client's Finished, which is returned and not sent.
fn untilFinished(c: *tc.Client, conn: *tls.Connection) ![]const u8 {
    try tc.send(conn, try tc.plainRecord(c.a, 22, try c.hello(.{})));
    var out = tc.Records{ .bytes = try c.take(conn) };
    try c.onServerHello(out.next().?.body);
    return c.onFlight((try c.open(&out)).data);
}

test "floods of records that carry nothing are cut off" {
    const Flood = enum { empty_data, key_update, user_canceled };
    for ([_]Flood{ .empty_data, .key_update, .user_canceled }) |kind| {
        var p: Pair = undefined;
        try p.init(.{});
        defer p.deinit();
        var sent: usize = 0;
        const e = while (sent < 100) : (sent += 1) {
            (switch (kind) {
                .empty_data => tc.send(&p.conn, try p.c.seal(.application_data, "")),
                .key_update => p.clientUpdate(1),
                .user_canceled => tc.send(&p.conn, try p.c.seal(.alert, &.{ 1, 90 })),
            }) catch |e| break e;
        } else error.NeverRefused;
        try expectEqual(error.UnexpectedMessage, e);
        try expectEqual(32, sent);
        // And the answers it provoked did not pile up.
        try expect(p.conn.pendingOutput().len < 100);
    }
}

test "records that cannot be right" {
    const Case = struct { []const u8, tls.connection.Error };
    const cases = [_]Case{
        .{ &.{ 23, 3, 3, 0x41, 1 }, error.RecordOverflow }, // judged by the header alone
        .{ &.{ 22, 3, 3, 0x40, 1 }, error.RecordOverflow },
        .{ &.{ 99, 3, 3, 0, 1 }, error.UnexpectedMessage },
        .{ &.{ 23, 2, 3, 0, 1 }, error.ProtocolVersion },
        .{ &.{ 23, 3, 3, 0, 5, 1, 2, 3, 4, 5 }, error.BadRecordMac },
        .{ &([_]u8{ 23, 3, 3, 0, 32 } ++ @as([32]u8, @splat(7))), error.BadRecordMac },
        .{ &.{ 21, 3, 3, 0, 2, 2, 40 }, error.UnexpectedMessage }, // plaintext alert after the handshake
        .{ &.{ 20, 3, 3, 0, 1, 1 }, error.UnexpectedMessage }, // and ChangeCipherSpec
    };
    for (cases) |case| {
        var p: Pair = undefined;
        try p.init(.{});
        defer p.deinit();
        try expectError(case[1], tc.send(&p.conn, case[0]));
        try expectError(case[1], p.conn.received(0)); // it stays failed
    }

    // Decrypts, but holds no content type; or one that may not be encrypted.
    inline for (.{ .invalid, .change_cipher_spec }) |kind| {
        var p: Pair = undefined;
        try p.init(.{});
        defer p.deinit();
        const k: tls.record.ContentType = if (kind == .invalid) @fromBackingInt(@intCast(0)) else .change_cipher_spec;
        try expectError(error.UnexpectedMessage, tc.send(&p.conn, try p.c.seal(k, if (kind == .invalid) "" else "\x01")));
    }

    // RFC 8446 section 5.4: an alert or handshake record without content.
    for ([_]tls.record.ContentType{ .alert, .handshake }) |kind| {
        var p: Pair = undefined;
        try p.init(.{});
        defer p.deinit();
        try expectError(error.UnexpectedMessage, tc.send(&p.conn, try p.c.seal(kind, "")));
    }

    // Content, type and padding may fill 2^14 + 1 bytes together and no more (RFC 8446 section
    // 5.4). Sealed by hand, since `seal` does not pad. The first nonce is the IV itself.
    for ([_]usize{ (1 << 14) + 1, (1 << 14) + 2 }) |inner_len| {
        const Aead = std.crypto.aead.aes_gcm.Aes128Gcm;
        var o: tls.record.Protector = .init(.aes_128_gcm_sha256, &@as([32]u8, @splat(5)));
        const body = try gpa.alloc(u8, inner_len + 16);
        defer gpa.free(body);
        @memset(body, 0);
        body[0] = 'x';
        body[1] = 23;
        var header = [_]u8{ 23, 3, 3, 0, 0 };
        std.mem.writeInt(u16, header[3..5], @intCast(body.len), .big);
        Aead.encrypt(body[0..inner_len], body[inner_len..][0..16], body[0..inner_len], &header, o.iv, o.key[0..16].*);
        if (inner_len == (1 << 14) + 1) {
            try expectEqualStrings("x", (try o.open(&header, body)).data);
        } else try expectError(error.RecordOverflow, o.open(&header, body));
    }

    // A replayed record is a wrong sequence number.
    var p: Pair = undefined;
    try p.init(.{});
    defer p.deinit();
    const once = try p.c.seal(.application_data, "x");
    try tc.send(&p.conn, once);
    try p.expectRead("x");
    try expectError(error.BadRecordMac, tc.send(&p.conn, once));
}

test "ChangeCipherSpec: only between ClientHello and Finished, only the byte 1" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const ccs = [_]u8{ 20, 3, 3, 0, 1, 1 };
    {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        try expectError(error.UnexpectedMessage, tc.send(&conn, &ccs));
    }
    {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .session_id = "id" })));
        try tc.send(&conn, &ccs);
        _ = try c.finish(&conn);
        try expect(conn.isHandshakeComplete());
    }
    {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{})));
        try expectError(error.UnexpectedMessage, tc.send(&conn, &.{ 20, 3, 3, 0, 1, 2 }));
    }
}

test "early data is stepped over, within a bound, and never delivered" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const junk = [_]u8{ 23, 3, 3, 4, 0 } ++ @as([1024]u8, @splat(0xee));
    for ([_]bool{ false, true }) |retry| for ([_]usize{ 16, 17 }) |count| {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .early_data = true, .shares = if (retry) &.{} else &.{0x1d} })));
        const result = for (0..count) |_| {
            tc.send(&conn, &junk) catch |e| break e;
        } else {};
        if (count == 17) {
            try expectError(error.BadRecordMac, result);
            continue;
        }
        try result;
        if (retry) {
            var out: tc.Records = .{ .bytes = try c.take(&conn) };
            try c.onRetry(out.next().?.body);
            try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{})));
        }
        _ = try c.finish(&conn);
        var buf: [8]u8 = undefined;
        try expectEqual(0, try conn.read(&buf));
        // With the handshake done the tolerance is over.
        try expectError(error.BadRecordMac, tc.send(&conn, &junk));
    };
    // It ends with the first record that decrypts, even in the middle of the Finished.
    {
        var conn = try tls.Connection.init(gpa, &r.config, .{});
        defer conn.deinit();
        var c = r.client();
        try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .early_data = true })));
        var out: tc.Records = .{ .bytes = try c.take(&conn) };
        try c.onServerHello(out.next().?.body);
        try tc.send(&conn, &junk);
        const fin = try c.onFlight((try c.open(&out)).data);
        try tc.send(&conn, try c.seal(.handshake, fin[0..10]));
        try expectError(error.BadRecordMac, tc.send(&conn, &junk));
    }
    // Without the early_data extension there is none to begin with.
    var conn = try tls.Connection.init(gpa, &r.config, .{});
    defer conn.deinit();
    var c = r.client();
    try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{})));
    try expectError(error.BadRecordMac, tc.send(&conn, &junk));
}

test "closing: close_notify, truncation, half-close, fatal alerts" {
    var p: Pair = undefined;
    try p.init(.{});
    defer p.deinit();
    try expectError(error.Truncated, p.conn.transportClosed());
    try tc.send(&p.conn, try p.c.seal(.application_data, "last"));
    try p.expectRead("last");
    try tc.send(&p.conn, try p.c.seal(.alert, &.{ 1, 0 }));
    try expect(p.conn.peerClosed());
    try p.conn.transportClosed();
    // The other direction still works until we close it.
    try expectEqual(3, try p.conn.write("bye"));
    p.conn.close();
    try expectError(error.ConnectionClosed, p.conn.write("more"));
    try expectError(error.ConnectionClosed, p.conn.updateKeys(false));
    var out: tc.Records = .{ .bytes = try p.c.take(&p.conn) };
    try expectEqualStrings("bye", (try p.c.open(&out)).data);
    const alert = try p.c.open(&out);
    try expectEqual(tls.record.ContentType.alert, alert.kind);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, alert.data);

    var q: Pair = undefined;
    try q.init(.{});
    defer q.deinit();
    try expectError(error.PeerAlert, tc.send(&q.conn, try q.c.seal(.alert, &.{ 2, 48 })));
    try expectEqual(48, @backingInt(q.conn.peerAlert().?));
    try expectEqual(0, q.conn.pendingOutput().len); // an alert is not answered with an alert

    // Before the handshake is over, close_notify is a failure and not a quiet end.
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    var early: tls.Connection = try .init(gpa, &r.config, .{});
    defer early.deinit();
    try expectError(error.PeerAlert, tc.send(&early, &.{ 21, 3, 3, 0, 2, 1, 0 }));
    try expectEqual(0, @backingInt(early.peerAlert().?));
}

test "output is bounded and input waits for the reader" {
    var p: Pair = undefined;
    try p.init(.{ .max_pending_output = 32 * 1024 });
    defer p.deinit();
    const big = try p.c.a.alloc(u8, 1 << 20);
    @memset(big, 'z');
    const taken = try p.conn.write(big);
    try expect(taken >= 32 * 1024 and taken <= 48 * 1024);
    try expectEqual(0, try p.conn.write(big));
    p.conn.outputSent(p.conn.pendingOutput().len);
    try expect(try p.conn.write(big) != 0);

    // Unread plaintext closes the receive buffer; reading it opens the buffer again.
    const two = try std.mem.concat(p.c.a, u8, &.{ try p.c.seal(.application_data, "one"), try p.c.seal(.application_data, "two") });
    try expectEqual(two.len, try p.conn.recv(two));
    try expectEqual(0, p.conn.recvBuffer().len);
    try expectEqual(0, try p.conn.recv("more"));
    try p.expectRead("one");
    try p.expectRead("two");
    try expect(p.conn.recvBuffer().len != 0);
}

test "exporters agree on both ends and differ by label and context" {
    var p: Pair = undefined;
    try p.init(.{});
    defer p.deinit();
    // HKDF gives at most 255 blocks, and "tls13 " and the label fit in 255 bytes.
    var long: [255 * 48 + 1]u8 = undefined;
    const max = 255 * p.conn.hs.suite.hash().len();
    try p.conn.hs.exportKeyingMaterial("x", "", long[0..max]);
    try expectError(error.InvalidLength, p.conn.hs.exportKeyingMaterial("x", "", long[0 .. max + 1]));
    try p.conn.hs.exportKeyingMaterial(&@as([249]u8, @splat('x')), "", long[0..32]);
    try expectError(error.InvalidLength, p.conn.hs.exportKeyingMaterial(&@as([250]u8, @splat('x')), "", long[0..32]));
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    try p.conn.hs.exportKeyingMaterial("EXPORTER-test", "ctx", &a);
    try p.conn.hs.exportKeyingMaterial("EXPORTER-test", "", &b);
    try expect(!std.mem.eql(u8, &a, &b));
    try p.conn.hs.exportKeyingMaterial("EXPORTER-tesu", "ctx", &b);
    try expect(!std.mem.eql(u8, &a, &b));
}

test "QUIC mode: pause for transport parameters, events in order, no KeyUpdate" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    r.config.alpn = &.{"h3"};
    var c = r.client();
    var hs = tls.Handshake.init(gpa, &r.config, .{ .transport = .{ .quic = .{} } });
    defer hs.deinit();
    try hs.feed(.initial, try c.hello(.{ .alpn = &.{ "h2", "h3" }, .extra = &.{.{ .type = 0x39, .data = "theirs" }} }));
    try expectEqualStrings("theirs", hs.nextEvent().?.peer_transport_parameters);
    try expect(hs.nextEvent().? == .need_transport_parameters);
    try expect(hs.nextEvent() == null);
    try hs.setTransportParameters("ours");
    const sh = hs.nextEvent().?.write;
    try expectEqual(tls.Level.initial, sh.level);
    try c.onServerHello(sh.bytes);
    try std.testing.expectEqualSlices(u8, c.server_hs.slice(), hs.nextEvent().?.secret.secret.slice());
    try std.testing.expectEqualSlices(u8, c.client_hs.slice(), hs.nextEvent().?.secret.secret.slice());
    const flight = hs.nextEvent().?.write;
    try expectEqual(tls.Level.handshake, flight.level);
    try expect(std.mem.indexOf(u8, flight.bytes, "\x00\x39\x00\x04ours") != null);
    const fin = try c.onFlight(try c.a.dupe(u8, flight.bytes));
    const app = hs.nextEvent().?.secret;
    try expect(app.level == .application and app.side == .server);
    try std.testing.expectEqualSlices(u8, c.server_app.slice(), app.secret.slice());
    try expectEqualStrings("h3", hs.alpn().?);
    try hs.feed(.handshake, fin);
    try std.testing.expectEqualSlices(u8, c.client_app.slice(), hs.nextEvent().?.secret.secret.slice());
    try expect(hs.nextEvent().? == .complete);
    const nst = hs.nextEvent().?.write;
    try expectEqual(tls.Level.application, nst.level);
    try expect(std.mem.endsWith(u8, nst.bytes, "\x00\x00")); // no extensions, so no early data
    try expect(hs.nextEvent() == null);
    try expectError(error.UnexpectedMessage, hs.feed(.application, &.{ 24, 0, 0, 1, 0 }));
}

test "every allocation failure is an error, not a leak or a crash" {
    const run = struct {
        fn f(a: std.mem.Allocator, r: *Rig, session: tc.Session) !void {
            var conn = try tls.Connection.init(a, &r.config, .{});
            defer conn.deinit();
            var c = r.client();
            _ = c.connect(&conn, .{ .session = session }) catch |e| return if (conn.failure != null) error.OutOfMemory else e;
            if (try conn.write("data") != 4) return error.OutOfMemory;
        }
    }.f;
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const session = (try r.once(.{}))[0].?;
    try std.testing.checkAllAllocationFailures(gpa, run, .{ &r, session });
}

/// The rig with a third credential, for "acme-tls/1" and one name (RFC 8737).
const Reserved = struct {
    rig: Rig,
    creds: [3]tls.Credential,

    fn init(r: *Reserved) !void {
        try r.rig.init();
        errdefer r.rig.deinit();
        // First in the list, where a fallback would look first.
        r.creds = .{ try .fromPem(gpa, keys.p256_cert, keys.p256_pkcs8), r.rig.creds[0], r.rig.creds[1] };
        r.creds[0].names = &.{"new.example.test"};
        r.creds[0].alpn = "acme-tls/1";
        r.rig.config.credentials = &r.creds;
        r.rig.config.alpn = &.{ "h2", "http/1.1" };
    }

    fn deinit(r: *Reserved) void {
        r.creds[0].deinit(gpa);
        r.rig.deinit();
    }

    const Seen = struct { reserved: bool, alpn: ?[]const u8, resumed: bool, ticket: ?tc.Session, scheme: u16 };

    fn once(r: *Reserved, hello: tc.Hello) !Seen {
        var conn = try tls.Connection.init(gpa, &r.rig.config, .{});
        defer conn.deinit();
        var c = r.rig.client();
        const ticket = try c.connect(&conn, hello);
        try expect(conn.isHandshakeComplete());
        const cert_at = std.mem.indexOf(u8, c.transcript_bytes.items, r.creds[1].chain[0]);
        return .{
            .reserved = conn.hs.usesReserved(),
            .alpn = conn.hs.alpn(),
            .resumed = conn.hs.resumed,
            .ticket = ticket,
            .scheme = if (cert_at != null) 0x0807 else 0x0403,
        };
    }
};

test "a credential reserved for a protocol" {
    var r: Reserved = undefined;
    try r.init();
    defer r.deinit();
    const only: tc.Hello = .{ .server_name = "new.example.test", .alpn = &.{"acme-tls/1"} };
    const seen = try r.once(only);
    try expect(seen.reserved and seen.scheme == 0x0403);
    try expectEqualStrings("acme-tls/1", seen.alpn.?);
    // No ticket for it, although the client takes them and others get them.
    try expect(seen.ticket == null);
    var strict = only;
    strict.server_name = "NEW.example.test";
    r.rig.config.strict_sni = true;
    r.rig.config.require_alpn = true;
    try expect((try r.once(strict)).reserved);
}

test "a reserved credential is out of reach for everyone else" {
    var r: Reserved = undefined;
    try r.init();
    defer r.deinit();
    const name = "new.example.test";
    // With other protocols, without any, without a name, for another name: the usual ones.
    for ([_]tc.Hello{
        .{ .server_name = name, .alpn = &.{ "acme-tls/1", "h2" } },
        .{ .server_name = name, .alpn = &.{ "http/1.1", "acme-tls/1" } },
        .{ .server_name = name, .alpn = &.{"h2"} },
        .{ .server_name = name },
        .{ .server_name = "nobody.example.test" },
        .{},
    }) |hello| {
        const seen = try r.once(hello);
        try expect(!seen.reserved and seen.scheme == 0x0807);
        try expect(seen.alpn == null or !std.mem.eql(u8, seen.alpn.?, "acme-tls/1"));
        try expect(seen.ticket != null);
    }
    // The protocol alone, but for no name or another: refused, as any unknown protocol is.
    try expectError(error.NoApplicationProtocol, r.once(.{ .alpn = &.{"acme-tls/1"} }));
    try expectError(error.NoApplicationProtocol, r.once(.{ .server_name = "localhost", .alpn = &.{"acme-tls/1"} }));
    try expectError(error.NoApplicationProtocol, r.once(.{ .server_name = name, .alpn = &.{ "acme-tls/1", "acme-tls/1" } }));
    // A client that cannot check its key gets nothing else in its place.
    try expectError(error.HandshakeFailure, r.once(.{ .server_name = name, .alpn = &.{"acme-tls/1"}, .schemes = &.{0x0807} }));
    // Only the reserved credential fits, so nothing does.
    try expectError(error.HandshakeFailure, r.once(.{ .server_name = name, .schemes = &.{0x0804} }));
    r.rig.config.credentials = r.creds[0..1];
    try expectError(error.HandshakeFailure, r.once(.{ .server_name = name }));
    try expectError(error.HandshakeFailure, r.once(.{}));
    r.rig.config.strict_sni = true;
    try expectError(error.UnrecognizedName, r.once(.{ .server_name = name }));
    r.rig.config.credentials = &r.creds;
    try expectError(error.UnrecognizedName, r.once(.{ .server_name = name }));
    r.rig.config.strict_sni = false;
    r.rig.config.require_alpn = true;
    try expectError(error.NoApplicationProtocol, r.once(.{ .server_name = name }));
}

test "a reserved credential is shown even to a client with a session" {
    var r: Reserved = undefined;
    try r.init();
    defer r.deinit();
    const session = (try r.once(.{ .server_name = "new.example.test" })).ticket.?;
    try expect((try r.once(.{ .server_name = "new.example.test", .session = session })).resumed);
    const seen = try r.once(.{ .server_name = "new.example.test", .alpn = &.{"acme-tls/1"}, .session = session });
    try expect(!seen.resumed and seen.reserved and seen.ticket == null);
}

test "a retry does not change the choice of a reserved credential" {
    var r: Reserved = undefined;
    try r.init();
    defer r.deinit();
    for ([_]bool{ true, false }) |alone| {
        const alpn: []const []const u8 = if (alone) &.{"acme-tls/1"} else &.{ "acme-tls/1", "h2" };
        var conn = try tls.Connection.init(gpa, &r.rig.config, .{});
        defer conn.deinit();
        var c = r.rig.client();
        try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .server_name = "new.example.test", .alpn = alpn, .shares = &.{} })));
        var out = tc.Records{ .bytes = try c.take(&conn) };
        try c.onRetry(out.next().?.body);
        try expect(!conn.hs.usesReserved());
        try tc.send(&conn, try tc.plainRecord(c.a, 22, try c.hello(.{ .server_name = "new.example.test", .alpn = alpn })));
        _ = try c.finish(&conn);
        try expect(conn.hs.retried and conn.isHandshakeComplete());
        try expectEqual(alone, conn.hs.usesReserved());
    }
}

test "QUIC does not use a reserved credential" {
    var r: Reserved = undefined;
    try r.init();
    defer r.deinit();
    var c = r.rig.client();
    var hs = tls.Handshake.init(gpa, &r.rig.config, .{ .transport = .{ .quic = .{ .transport_parameters = "ours" } } });
    defer hs.deinit();
    const hello = try c.hello(.{ .server_name = "new.example.test", .alpn = &.{"acme-tls/1"}, .extra = &.{.{ .type = 0x39, .data = "theirs" }} });
    try expectError(error.NoApplicationProtocol, hs.feed(.initial, hello));
}
