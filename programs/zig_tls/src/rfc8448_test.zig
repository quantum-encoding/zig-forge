//! RFC 8448's handshake traces, replayed through the real server. The client's bytes, the
//! server's random values and the CertificateVerify signature come from the RFC (its server
//! has an RSA key, which this library does not sign with); every byte the server then sends
//! and every secret it derives must be the one the RFC prints.

const std = @import("std");
const tls = @import("zig_tls");
const vectors = @import("vectors.zig");
const expectEqualSlices = std.testing.expectEqualSlices;
const expect = std.testing.expect;

/// Hands out a fixed byte string as randomness.
const Script = struct {
    bytes: []const u8,

    fn entropy(s: *Script) tls.Entropy {
        return .{ .ctx = s, .fillFn = fill };
    }

    fn fill(ctx: ?*anyopaque, out: []u8) void {
        const s: *Script = @ptrCast(@alignCast(ctx.?));
        const n = @min(out.len, s.bytes.len);
        @memcpy(out[0..n], s.bytes[0..n]);
        @memset(out[n..], 0);
        s.bytes = s.bytes[n..];
    }
};

/// Returns the signature the RFC prints, after checking it was asked to sign the right bytes.
const RecordedSigner = struct {
    signature: []const u8,
    certificate_verify_hash: []const u8,

    fn sign(ctx: *anyopaque, msg: []const u8, out: *[tls.credentials.max_signature_len]u8) error{SigningFailed}!usize {
        const s: *RecordedSigner = @ptrCast(@alignCast(ctx));
        // The RFC does not print this hash, so it is computed from the RFC's own messages.
        if (!std.mem.endsWith(u8, msg, s.certificate_verify_hash)) return error.SigningFailed;
        const spaces: [64]u8 = @splat(' ');
        if (!std.mem.startsWith(u8, msg, spaces ++ "TLS 1.3, server CertificateVerify\x00")) return error.SigningFailed;
        @memcpy(out[0..s.signature.len], s.signature);
        return s.signature.len;
    }
};

const Trace = struct {
    arena: std.heap.ArenaAllocator,
    section: []const u8,

    fn v(t: *Trace, context: []const u8, label: []const u8) ![]u8 {
        return vectors.get(t.arena.allocator(), t.section, context, label);
    }
};

/// Set up section `section`'s server and run it to completion over records.
fn replay(section: []const u8) !void {
    const gpa = std.testing.allocator;
    var t: Trace = .{ .arena = .init(gpa), .section = section };
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const retry = std.mem.eql(u8, section, "5");

    const hello1 = try t.v("{client} construct a ClientHello", "ClientHello");
    const server_hello = try vectors.nth(a, section, "{server} construct a ServerHello", "ServerHello", @intFromBool(retry));
    const encrypted_extensions = try t.v("{server} construct an EncryptedExtensions", "EncryptedExtensions");
    const certificate = try t.v("{server} construct a Certificate handshake", "Certificate");
    const certificate_verify = try t.v("{server} construct a CertificateVerify", "CertificateVerify");

    // Transcript up to the Certificate, for the signer's check.
    var hash = tls.Transcript.init(.sha256);
    if (retry) {
        hash = .initRetry(.sha256, hello1);
        hash.update(try t.v("{server} construct a ServerHello", "ServerHello"));
        hash.update(try vectors.nth(a, section, "{client} construct a ClientHello", "ClientHello", 1));
    } else hash.update(hello1);
    for ([_][]const u8{ server_hello, encrypted_extensions, certificate }) |msg| hash.update(msg);
    const cv_hash = hash.peek();

    var signer: RecordedSigner = .{ .signature = certificate_verify[8..], .certificate_verify_hash = cv_hash.slice() };
    var script: Script = .{
        .bytes = try std.mem.concat(a, u8, &.{
            server_hello[6..38], // random
            try t.v(if (retry) "{server} create an ephemeral P-256" else "{server} create an ephemeral x25519", "private key"),
        }),
    };
    const config: tls.Config = .{
        .entropy = script.entropy(),
        .credentials = &.{.{
            .chain = &.{certificate[11 .. certificate.len - 2]},
            .key = .{ .external = .{ .ctx = &signer, .scheme = .rsa_pss_rsae_sha256, .signFn = RecordedSigner.sign } },
            .names = &.{"server"},
        }},
        .groups = if (retry) &.{.secp256r1} else &.{ .x25519, .secp256r1 },
    };
    // supported_groups and record_size_limit, which the RFC's server adds and this one only
    // passes through; server_name, which ends the list, must come from the server itself.
    const extras = try passThrough(a, encrypted_extensions);
    var cookie: ?[]const u8 = null;
    if (retry) {
        const hrr = try t.v("{server} construct a ServerHello", "ServerHello");
        // The cookie extension: type 44, its length, the cookie's length, the cookie.
        const at = std.mem.indexOf(u8, hrr, &.{ 0x00, 0x2c, 0x00, 0x74, 0x00, 0x72 }).?;
        cookie = hrr[at + 6 ..][0..0x72];
    }
    var c = try tls.Connection.init(gpa, &config, .{ .handshake = .{
        .encrypted_extensions = extras,
        .retry_cookie = cookie,
    } });
    defer c.deinit();

    if (retry) {
        try feedAll(&c, try t.v("{client} send handshake record", "complete record"));
        try expectEqualSlices(u8, try t.v("{server} send handshake record", "complete record"), c.pendingOutput());
        c.outputSent(c.pendingOutput().len);
        try feedAll(&c, try vectors.nth(a, section, "{client} send handshake record", "complete record", 1));
    } else try feedAll(&c, try t.v("{client} send handshake record", "complete record"));

    const first: usize = @intFromBool(retry);
    const expected = try std.mem.concat(a, u8, &.{
        try vectors.nth(a, section, "{server} send handshake record", "complete record", first),
        if (std.mem.eql(u8, section, "7")) try t.v("{server} send change_cipher_spec", "complete record") else "",
        try vectors.nth(a, section, "{server} send handshake record", "complete record", first + 1),
    });
    try expectEqualSlices(u8, expected, c.pendingOutput());
    c.outputSent(expected.len);

    try expect(!c.isHandshakeComplete());
    if (std.mem.eql(u8, section, "7")) try feedAll(&c, try t.v("{client} send change_cipher_spec", "complete record"));
    try feedAll(&c, try vectors.nth(a, section, "{client} send handshake record", "complete record", first + 1));
    try expect(c.isHandshakeComplete());
    try expectEqualSlices(u8, try t.v("{server} derive secret \"tls13 exp master\"", "expanded"), c.hs.exporter.slice());

    if (std.mem.eql(u8, section, "3")) {
        // The RFC's server spent record 0 on a NewSessionTicket; this one has no ticket keys.
        c.writer.?.seq = 1;
        try feedAll(&c, try t.v("{client} send application_data", "complete record"));
        var buf: [64]u8 = undefined;
        const n = try c.read(&buf);
        try expectEqualSlices(u8, try t.v("{client} send application_data", "payload"), buf[0..n]);
        const reply = try t.v("{server} send application_data", "payload");
        try std.testing.expectEqual(reply.len, try c.write(reply));
        try expectEqualSlices(u8, try t.v("{server} send application_data", "complete record"), c.pendingOutput());
        c.outputSent(c.pendingOutput().len);
    }
    try feedAll(&c, try t.v("{client} send alert", "complete record"));
    try expect(c.peerClosed());
    c.close();
    try expectEqualSlices(u8, try t.v("{server} send alert", "complete record"), c.pendingOutput());
}

fn passThrough(a: std.mem.Allocator, encrypted_extensions: []const u8) ![]const tls.Extension {
    var list: std.ArrayListUnmanaged(tls.Extension) = .empty;
    var at: usize = 6;
    while (at < encrypted_extensions.len) {
        const kind = std.mem.readInt(u16, encrypted_extensions[at..][0..2], .big);
        const len = std.mem.readInt(u16, encrypted_extensions[at + 2 ..][0..2], .big);
        if (kind != 0) try list.append(a, .{ .type = kind, .data = encrypted_extensions[at + 4 ..][0..len] });
        at += 4 + @as(usize, len);
    }
    return list.items;
}

fn feedAll(c: *tls.Connection, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = try c.recv(rest);
        try expect(n != 0);
        rest = rest[n..];
    }
}

test "RFC 8448 section 3: 1-RTT handshake, data both ways, close" {
    try replay("3");
}

test "RFC 8448 section 5: HelloRetryRequest with a cookie, P-256" {
    try replay("5");
}

test "RFC 8448 section 7: middlebox compatibility mode" {
    try replay("7");
}

test "RFC 8448: the secrets, through the bare handshake core" {
    const gpa = std.testing.allocator;
    var t: Trace = .{ .arena = .init(gpa), .section = "3" };
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const server_hello = try t.v("{server} construct a ServerHello", "ServerHello");
    const certificate = try t.v("{server} construct a Certificate handshake", "Certificate");
    const cv = try t.v("{server} construct a CertificateVerify", "CertificateVerify");
    var signer: RecordedSigner = .{ .signature = cv[8..], .certificate_verify_hash = "" };
    var script: Script = .{ .bytes = try std.mem.concat(a, u8, &.{
        server_hello[6..38], try t.v("{server} create an ephemeral x25519", "private key"),
    }) };
    const config: tls.Config = .{
        .entropy = script.entropy(),
        .credentials = &.{.{
            .chain = &.{certificate[11 .. certificate.len - 2]},
            .key = .{ .external = .{ .ctx = &signer, .scheme = .rsa_pss_rsae_sha256, .signFn = RecordedSigner.sign } },
            .names = &.{"server"},
        }},
    };
    const ee = try t.v("{server} construct an EncryptedExtensions", "EncryptedExtensions");
    var hs = tls.Handshake.init(gpa, &config, .{ .encrypted_extensions = &.{
        .{ .type = 10, .data = ee[10..30] },
        .{ .type = 28, .data = &.{ 0x40, 0x01 } },
    } });
    defer hs.deinit();
    // One byte at a time: the core must reassemble.
    const hello = try t.v("{client} construct a ClientHello", "ClientHello");
    for (hello[0 .. hello.len - 1]) |*b| {
        try hs.feed(.initial, b[0..1]);
        try expect(hs.nextEvent() == null);
    }
    try hs.feed(.initial, hello[hello.len - 1 ..]);

    try expectEqualSlices(u8, server_hello, hs.nextEvent().?.write.bytes);
    try expectSecret(&hs, .handshake, .server, try t.v("\"tls13 s hs traffic\"", "expanded"));
    try expectSecret(&hs, .handshake, .client, try t.v("\"tls13 c hs traffic\"", "expanded"));
    try expectEqualSlices(u8, try vectors.nth(a, "3", "{server} send handshake record", "payload", 1), hs.nextEvent().?.write.bytes);
    try expectSecret(&hs, .application, .server, try t.v("\"tls13 s ap traffic\"", "expanded"));
    try expect(hs.nextEvent() == null);
    try std.testing.expectEqualStrings("server", hs.serverName().?);

    try hs.feed(.handshake, try t.v("{client} construct a Finished", "Finished"));
    try expectSecret(&hs, .application, .client, try t.v("\"tls13 c ap traffic\"", "expanded"));
    try expect(hs.nextEvent().? == .complete);
    try expect(hs.nextEvent() == null);
}

fn expectSecret(hs: *tls.Handshake, level: tls.Level, side: tls.Side, want: []const u8) !void {
    const s = hs.nextEvent().?.secret;
    try std.testing.expectEqual(level, s.level);
    try std.testing.expectEqual(side, s.side);
    try std.testing.expectEqual(tls.CipherSuite.aes_128_gcm_sha256, s.suite);
    try expectEqualSlices(u8, want, s.secret.slice());
}

test "RFC 8448 sections 3 and 4: resumption PSK and PSK binder" {
    var t: Trace = .{ .arena = .init(std.testing.allocator), .section = "3" };
    defer t.arena.deinit();
    const ks = tls.key_schedule;
    const master = try t.v("\"tls13 res master\"", "expanded");
    const psk = ks.resumptionPsk(.sha256, master, &.{ 0, 0 });
    try expectEqualSlices(u8, try t.v("generate resumption secret", "expanded"), psk.slice());

    // Section 4 offers that PSK; its ClientHello ends in a 32-byte binder after 3 length bytes.
    t.section = "4";
    const hello = try t.v("{client} send handshake record", "payload");
    const ch = try tls.messages.ClientHello.parse(hello);
    try std.testing.expectEqual(hello.len - 35, ch.psk.?.truncated_len);
    const early = ks.KeySchedule.init(.sha256, psk.slice());
    const empty = tls.Hash.digest(.sha256, "");
    const key = early.derive("res binder", empty.slice());
    const th = tls.Hash.digest(.sha256, hello[0..ch.psk.?.truncated_len]);
    const binder = ks.finishedMac(.sha256, key.slice(), th.slice());
    try expectEqualSlices(u8, ch.psk.?.binders[1..], binder.slice());
}
