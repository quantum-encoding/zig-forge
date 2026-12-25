//! Serving over TLS without depending on a TLS library: `serveSecure` takes any connection
//! that has programs/zig_tls's sans-I/O interface.

const std = @import("std");
const server_mod = @import("server.zig");
const connection = @import("connection.zig");

const chunk_len = 16384;

/// Serve one connection over TLS until it is over. Call it when the handshake is complete and
/// ALPN chose "h2" (RFC 9113 §3.2). Returns the failure if the peer broke HTTP/2's rules;
/// GOAWAY and close_notify have been sent by then.
///
/// `tls` is a pointer to a type with
///
///     fn read(*T, []u8) !usize            // decrypted octets; 0 when there are none yet
///     fn write(*T, []const u8) !usize     // how many it took
///     fn recvBuffer(*T) []u8
///     fn received(*T, usize) !void
///     fn pendingOutput(*const T) []const u8
///     fn outputSent(*T, usize) void
///     fn peerClosed(*const T) bool        // close_notify came and all is read
///     fn close(*T) void
///
/// and `transport` a pointer to one with
///
///     fn recv(*T, []u8) !usize            // may block; 0 at the end of the stream
///     fn sendAll(*T, []const u8) !void
///
/// Timeouts belong to `transport`. A stream that ends without close_notify is
/// `error.Truncated`.
pub fn serveSecure(server: *server_mod.Server, tls: anytype, transport: anytype) !?@FieldType(connection.Event, "failed") {
    var plain: [chunk_len]u8 = undefined;
    while (true) {
        while (server.pendingOutput().len > 0) {
            const n = try tls.write(server.pendingOutput());
            // Room is made by sending; if there is nothing to send either, it never comes.
            if (n == 0 and tls.pendingOutput().len == 0) return error.WriteStuck;
            try flush(tls, transport);
            try server.outputSent(n);
        }
        try flush(tls, transport);
        if (server.isDone() or tls.peerClosed()) {
            tls.close();
            try flush(tls, transport);
            return server.failure;
        }
        const n = try tls.read(&plain);
        if (n > 0) {
            try server.receive(plain[0..n]);
            continue;
        }
        // Reading may have found the end, or queued an answer of its own.
        if (tls.peerClosed() or tls.pendingOutput().len > 0) continue;
        const got = try transport.recv(tls.recvBuffer());
        if (got == 0) return error.Truncated;
        tls.received(got) catch |e| {
            flush(tls, transport) catch {}; // the alert; `e` is the error worth reporting
            return e;
        };
    }
}

fn flush(tls: anytype, transport: anytype) !void {
    const out = tls.pendingOutput();
    if (out.len == 0) return;
    try transport.sendAll(out);
    tls.outputSent(out.len);
}
