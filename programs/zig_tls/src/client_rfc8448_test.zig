//! RFC 8448's traces from the client's side. The RFC's client offers extensions this one has no
//! use for, so its ClientHello and private key are put in place of ours; everything after that
//! must come out as printed: secrets, Finished, records.

const std = @import("std");
const tls = @import("zig_tls");
const vectors = @import("vectors.zig");
const tc = @import("test_client.zig");
const expect = std.testing.expect;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

/// The first message our client made is replaced by the RFC's, before the server answers.
fn substitute(c: *tls.ClientConnection, hello: []const u8, group: tls.NamedGroup, private: []const u8) !void {
    c.hs.hello.clearRetainingCapacity();
    try c.hs.hello.appendSlice(gpa, hello);
    c.hs.group = group;
    c.hs.key = .{ .group = group };
    @memcpy(c.hs.key.?.secret[0..private.len], private);
    c.hs.session_id_len = hello[38];
    @memcpy(c.hs.session_id[0..hello[38]], hello[39..][0..hello[38]]);
    c.outputSent(c.pendingOutput().len);
}

fn isPinned(ctx: ?*anyopaque, chain: []const []const u8, _: []const u8, _: i64) tls.trust.Error!void {
    const pinned: *const []const u8 = @ptrCast(@alignCast(ctx.?));
    if (chain.len != 1 or !std.mem.eql(u8, chain[0], pinned.*)) return error.UnknownCa;
}

fn replay(section: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const retry = std.mem.eql(u8, section, "5");
    const compat = std.mem.eql(u8, section, "7");
    const certificate = try vectors.get(a, section, "{server} construct a Certificate handshake", "Certificate");

    var pinned: []const u8 = certificate[11 .. certificate.len - 2];
    var prng: tc.Prng = .init(1);
    const config: tls.ClientConfig = .{
        .entropy = prng.entropy(),
        .server_name = "server", // as in the RFC's ClientHello
        // The certificate has no subjectAltName and 1024 bits, which no root would do for.
        .trust = .{ .custom = .{ .ctx = @ptrCast(&pinned), .verifyFn = isPinned } },
        .now = 1_550_000_000, // February 2019
        .groups = &.{ .x25519, .secp256r1 },
        .min_rsa_bits = 1024,
    };
    var c = try tls.ClientConnection.init(gpa, &config, .{
        .handshake = .{
            .middlebox_compat = compat,
            .extensions = &.{.{ .type = 28, .data = &.{ 0x40, 0x01 } }}, // record_size_limit, which the server answers
        },
    });
    defer c.deinit();
    try substitute(&c, try vectors.get(a, section, "{client} construct a ClientHello", "ClientHello"), .x25519, try vectors.get(a, section, "{client} create an ephemeral x25519", "private key"));

    var records: usize = 0;
    if (retry) {
        try tc.sendTo(&c, try vectors.nth(a, section, "{server} send handshake record", "complete record", 0));
        records = 1;
        try expect(c.hs.retried);
        try std.testing.expectEqual(tls.NamedGroup.secp256r1, c.hs.group);
        const cookie_at = std.mem.indexOf(u8, c.hs.hello.items, c.hs.cookie).?;
        try expect(c.hs.cookie.len == 0x72 and cookie_at != 0); // echoed in our own second hello
        try substitute(&c, try vectors.nth(a, section, "{client} construct a ClientHello", "ClientHello", 1), .secp256r1, try vectors.get(a, section, "{client} create an ephemeral P-256", "private key"));
    }
    try tc.sendTo(&c, try vectors.nth(a, section, "{server} send handshake record", "complete record", records));
    try expectEqualSlices(u8, try vectors.get(a, section, "\"tls13 c hs traffic\"", "expanded"), c.hs.client_hs.slice());
    try expectEqualSlices(u8, try vectors.get(a, section, "\"tls13 s hs traffic\"", "expanded"), c.hs.server_hs.slice());
    if (compat) try tc.sendTo(&c, try vectors.get(a, section, "{server} send change_cipher_spec", "complete record"));
    try tc.sendTo(&c, try vectors.nth(a, section, "{server} send handshake record", "complete record", records + 1));

    try expect(c.isHandshakeComplete());
    const expected = try std.mem.concat(a, u8, &.{
        if (compat) try vectors.get(a, section, "{client} send change_cipher_spec", "complete record") else "",
        try vectors.nth(a, section, "{client} send handshake record", "complete record", records + 1),
    });
    try expectEqualSlices(u8, expected, c.pendingOutput());
    c.outputSent(expected.len);
    try expectEqualSlices(u8, try vectors.get(a, section, "\"tls13 c ap traffic\"", "expanded"), c.hs.client_app.slice());
    try expectEqualSlices(u8, try vectors.get(a, section, "\"tls13 s ap traffic\"", "expanded"), c.hs.server_app.slice());
    try expectEqualSlices(u8, try vectors.get(a, section, "\"tls13 exp master\"", "expanded"), c.hs.exporter.slice());

    if (std.mem.eql(u8, section, "3")) {
        try tc.sendTo(&c, try vectors.nth(a, section, "{server} send handshake record", "complete record", 2)); // NewSessionTicket
        _ = try c.write(try vectors.get(a, section, "{client} send application_data", "payload"));
        try expectEqualSlices(u8, try vectors.get(a, section, "{client} send application_data", "complete record"), c.pendingOutput());
        c.outputSent(c.pendingOutput().len);
        try tc.sendTo(&c, try vectors.get(a, section, "{server} send application_data", "complete record"));
        var buf: [64]u8 = undefined;
        try expectEqualSlices(u8, try vectors.get(a, section, "{server} send application_data", "payload"), buf[0..try c.read(&buf)]);
    }
    c.close();
    try expectEqualSlices(u8, try vectors.get(a, section, "{client} send alert", "complete record"), c.pendingOutput());
    try tc.sendTo(&c, try vectors.get(a, section, "{server} send alert", "complete record"));
    try expect(c.peerClosed());
}

test "RFC 8448 section 3 as the client: 1-RTT handshake, ticket, data both ways, close" {
    try replay("3");
}

test "RFC 8448 section 5 as the client: HelloRetryRequest with a cookie, P-256" {
    try replay("5");
}

test "RFC 8448 section 7 as the client: middlebox compatibility mode" {
    try replay("7");
}
