//! HTTP/2 over TLS without depending on a TLS library: `serveSecure` for a server and
//! `SecureStream` for a client take any connection that has programs/zig_tls's sans-I/O
//! interface.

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
            try server.outputSent(try send(tls, transport, server.pendingOutput()));
        }
        const n = if (server.isDone()) 0 else try receive(tls, transport, &plain);
        if (n == 0) {
            tls.close();
            try flush(tls, transport);
            return server.failure;
        }
        try server.receive(plain[0..n]);
    }
}

/// A TLS connection as a `std.Io.Reader` and `std.Io.Writer`, which is what `Client` takes.
/// `Tls` and `Transport` are as for `serveSecure`. Use it when the handshake is complete and
/// ALPN chose "h2", from one thread, and do not move it once `reader` or `writer` is in use.
///
/// The end of `reader` is the peer's close_notify; a stream cut off without one is ReadFailed,
/// with error.Truncated in `failure`. What `writer` has no buffer for goes out at once.
pub fn SecureStream(comptime Tls: type, comptime Transport: type) type {
    return struct {
        tls: *Tls,
        transport: *Transport,
        reader: std.Io.Reader,
        writer: std.Io.Writer,
        /// What is behind a ReadFailed or WriteFailed. It is final, a timeout too: part of a
        /// record may have been sent, and sending it again would garble the stream.
        failure: ?anyerror = null,

        const Self = @This();

        /// `read_buffer` may not be empty; `write_buffer` may.
        pub fn init(tls: *Tls, transport: *Transport, read_buffer: []u8, write_buffer: []u8) Self {
            std.debug.assert(read_buffer.len > 0);
            return .{
                .tls = tls,
                .transport = transport,
                .reader = .{ .vtable = &.{ .stream = stream }, .buffer = read_buffer, .seek = 0, .end = 0 },
                .writer = .{ .vtable = &.{ .drain = drain }, .buffer = write_buffer },
            };
        }

        /// Flush, then send close_notify. The transport is the caller's to close.
        pub fn close(s: *Self) !void {
            s.writer.flush() catch return s.failure.?;
            if (s.failure) |e| return e;
            s.tls.close();
            flush(s.tls, s.transport) catch |e| {
                s.failure = e;
                return e;
            };
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const s: *Self = @alignCast(@fieldParentPtr("reader", r));
            const room = limit.slice(try w.writableSliceGreedy(1));
            if (room.len == 0) return 0;
            if (s.failure != null) return error.ReadFailed;
            const n = receive(s.tls, s.transport, room) catch |e| {
                s.failure = e;
                return error.ReadFailed;
            };
            if (n == 0) return error.EndOfStream;
            w.advance(n);
            return n;
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const s: *Self = @alignCast(@fieldParentPtr("writer", w));
            try s.sendAll(w.buffered());
            w.end = 0;
            var n: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try s.sendAll(bytes);
                n += bytes.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| try s.sendAll(last);
            return n + last.len * splat;
        }

        fn sendAll(s: *Self, bytes: []const u8) std.Io.Writer.Error!void {
            if (s.failure != null) return error.WriteFailed;
            var rest = bytes;
            while (rest.len > 0) {
                const n = send(s.tls, s.transport, rest) catch |e| {
                    s.failure = e;
                    return error.WriteFailed;
                };
                rest = rest[n..];
            }
        }
    };
}

/// At least one octet, or 0 when the peer has closed.
fn receive(tls: anytype, transport: anytype, buf: []u8) !usize {
    while (true) {
        const n = tls.read(buf) catch |e| return giveUp(tls, transport, e);
        if (n > 0 or tls.peerClosed()) return n;
        // Reading may have queued an answer of its own, such as a KeyUpdate.
        try flush(tls, transport);
        const got = try transport.recv(tls.recvBuffer());
        if (got == 0) return error.Truncated;
        tls.received(got) catch |e| return giveUp(tls, transport, e);
    }
}

/// Encrypt and send some of `bytes`, at least one.
fn send(tls: anytype, transport: anytype, bytes: []const u8) !usize {
    const n = tls.write(bytes) catch |e| return giveUp(tls, transport, e);
    // Room is made by sending; if there is nothing to send either, it never comes.
    if (n == 0 and tls.pendingOutput().len == 0) return error.WriteStuck;
    try flush(tls, transport);
    return n;
}

/// The TLS connection failed: send its alert. `e` is the error worth reporting.
fn giveUp(tls: anytype, transport: anytype, e: anytype) @TypeOf(e) {
    flush(tls, transport) catch {};
    return e;
}

fn flush(tls: anytype, transport: anytype) !void {
    const out = tls.pendingOutput();
    if (out.len == 0) return;
    try transport.sendAll(out);
    tls.outputSent(out.len);
}
