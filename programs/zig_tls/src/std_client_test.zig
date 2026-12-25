//! Zig's own std.crypto.tls.Client, an independent implementation, against this server: it
//! checks the certificate, the CertificateVerify signature and both Finished messages. The
//! two run in one thread, joined by a reader that runs the server when the client waits.

const std = @import("std");
const tls = @import("zig_tls");
const tc = @import("test_client.zig");
const keys = @import("test_keys.zig");
const Client = std.crypto.tls.Client;
const gpa = std.testing.allocator;

/// The client's end of the "network".
const Wire = struct {
    conn: *tls.Connection,
    to_server: std.Io.Writer,
    from_server: std.Io.Reader,
    echo: bool = false,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const s: *Wire = @fieldParentPtr("from_server", r);
        tc.send(s.conn, s.to_server.buffered()) catch return error.ReadFailed;
        s.to_server.end = 0;
        if (s.echo) {
            var buf: [100]u8 = undefined;
            while (true) {
                const n = s.conn.read(&buf) catch return error.ReadFailed;
                if (n == 0) break;
                _ = s.conn.write(buf[0..n]) catch return error.ReadFailed;
            }
        }
        const out = limit.sliceConst(s.conn.pendingOutput());
        if (out.len == 0) return error.EndOfStream;
        const n = try w.write(out);
        s.conn.outputSent(n);
        return n;
    }
};

fn exchange(config: *const tls.Config, host: []const u8) !void {
    var conn = try tls.Connection.init(gpa, config, .{});
    defer conn.deinit();
    const len = Client.min_buffer_len;
    const bufs = try gpa.alloc(u8, 5 * len);
    defer gpa.free(bufs);
    var wire: Wire = .{
        .conn = &conn,
        .to_server = .fixed(bufs[3 * len ..]),
        .from_server = .{ .vtable = &.{ .stream = Wire.stream }, .buffer = bufs[0..len], .seek = 0, .end = 0 },
    };
    const entropy: [Client.Options.entropy_len]u8 = @splat(0x5a);
    var client = try Client.init(&wire.from_server, &wire.to_server, .{
        .host = .{ .explicit = host },
        .ca = .self_signed,
        .write_buffer = bufs[len..][0..len],
        .read_buffer = bufs[2 * len ..][0..len],
        .entropy = &entropy,
        // Inside the test certificates' hundred years.
        .realtime_now = .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s },
    });
    wire.echo = true;
    const text = "through both record layers";
    try client.writer.writeAll(text);
    try client.writer.flush();
    try std.testing.expectEqualStrings(text, try client.reader.take(text.len));
    try std.testing.expect(conn.isHandshakeComplete());
    try client.end();
    try tc.send(&conn, wire.to_server.buffered());
    try std.testing.expect(conn.peerClosed());
}

test "std.crypto.tls.Client: every suite and group with a P-256 certificate" {
    var prng: tc.Prng = .init(3);
    var ring: tls.tickets.Keyring = .{ .current = .generate(prng.entropy()) };
    var clock: tc.FakeClock = .{};
    var creds: [2]tls.Credential = undefined;
    creds[0] = try .fromPem(gpa, keys.ed25519_cert, keys.ed25519);
    defer creds[0].deinit(gpa);
    creds[1] = try .fromPem(gpa, keys.p256_cert, keys.p256_pkcs8);
    defer creds[1].deinit(gpa);
    for ([_]tls.CipherSuite{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 }) |suite| {
        for ([_]tls.NamedGroup{ .x25519, .secp256r1 }) |group| {
            const config: tls.Config = .{
                .entropy = prng.entropy(),
                .credentials = &creds,
                .cipher_suites = &.{suite},
                .groups = &.{group},
                .ticket_keys = &ring,
                .clock = clock.clock(),
            };
            try exchange(&config, "a.wild.example.test");
            // Zig 0.17.0's client offers ed25519 but has no case for it when it matches the
            // scheme to the certificate's key, so it refuses every such server. OpenSSL, Go and
            // BoGo cover Ed25519. When this line fails the client has been fixed: make it a
            // plain `try exchange`.
            try std.testing.expectError(error.TlsBadSignatureScheme, exchange(&config, "ed.example.test"));
        }
    }
}
