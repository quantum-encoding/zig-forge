//! Blocking use of a `Connection` or `ClientConnection` over anything that can receive and
//! send bytes.

const std = @import("std");
const connection = @import("connection.zig");
const Clock = @import("handshake.zig").Clock;

/// `Transport` needs two methods, which may block:
///
///     fn recv(t: *Transport, buf: []u8) !usize   // 0 at end of stream
///     fn sendAll(t: *Transport, bytes: []const u8) !void
///
/// Give the transport its own per-call timeout; `deadline` bounds the handshake as a whole,
/// which a timeout per call does not (a peer may send one byte at a time).
pub fn Stream(comptime Transport: type) type {
    return StreamFor(connection.Connection, Transport);
}

pub fn ClientStream(comptime Transport: type) type {
    return StreamFor(connection.ClientConnection, Transport);
}

fn StreamFor(comptime Connection: type, comptime Transport: type) type {
    return struct {
        conn: *Connection,
        transport: *Transport,

        const Self = @This();

        pub const Deadline = struct { clock: Clock, at_ms: u64 };

        pub fn init(conn: *Connection, transport: *Transport) Self {
            return .{ .conn = conn, .transport = transport };
        }

        pub fn handshake(s: Self, deadline: ?Deadline) !void {
            try s.flush(); // a client speaks first
            while (!s.conn.isHandshakeComplete()) {
                if (s.conn.failure) |e| return e;
                if (deadline) |d| if (d.clock.now() >= d.at_ms) return error.HandshakeTimeout;
                if (!try s.fill()) return error.Truncated;
            }
        }

        /// At least one byte, or zero once the peer has closed properly. A stream that ends
        /// without close_notify is `error.Truncated`.
        pub fn read(s: Self, buf: []u8) !usize {
            if (buf.len == 0) return 0;
            while (true) {
                const n = try s.conn.read(buf);
                if (n != 0) {
                    // Decrypting ahead may have queued an answer, such as a KeyUpdate.
                    try s.flush();
                    return n;
                }
                if (s.conn.peerClosed()) return 0;
                if (!try s.fill()) return error.Truncated;
            }
        }

        pub fn writeAll(s: Self, bytes: []const u8) !void {
            var rest = bytes;
            while (rest.len != 0) {
                const n = try s.conn.write(rest);
                try s.flush();
                if (n == 0) return error.HandshakeIncomplete;
                rest = rest[n..];
            }
        }

        /// Send close_notify. The caller still closes the transport.
        pub fn close(s: Self) !void {
            s.conn.close();
            try s.flush();
        }

        pub fn flush(s: Self) !void {
            const out = s.conn.pendingOutput();
            if (out.len == 0) return;
            try s.transport.sendAll(out);
            s.conn.outputSent(out.len);
        }

        /// One receive. False at end of stream. The alert of a failed connection is sent
        /// before its error is returned.
        fn fill(s: Self) !bool {
            const n = try s.transport.recv(s.conn.recvBuffer());
            if (n == 0) return false;
            s.conn.received(n) catch |e| {
                s.flush() catch {}; // the first error is the one worth reporting
                return e;
            };
            try s.flush();
            return true;
        }
    };
}
