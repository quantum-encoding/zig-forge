//! TLS for the clients and the receiver, through the forge's zig_tls: a module of its own, `zig_mail_tls`, so
//! that the rest of the library does not need it.

const std = @import("std");
const tls = @import("zig_tls");
const mail = @import("zig_mail");
const Transport = mail.line.Transport;

/// For the clients.
pub const Secure = SecureFor(tls.ClientConnection, tls.ClientStream(Transport), tls.ClientConfig);
/// For the receiver.
pub const SecureServer = SecureFor(tls.Connection, tls.Stream(Transport), tls.Config);

fn SecureFor(comptime Connection: type, comptime Stream: type, comptime Config: type) type {
    return struct {
        under: Transport,
        conn: Connection,
        /// Why the last call failed: the clients only say `TransportFailed`.
        failure: ?anyerror = null,

        const Secured = @This();

        /// The handshake. `under` is the connection as it is: just opened, or after
        /// STARTTLS. A client's `config` has the name the certificate must be for and whom to trust.
        /// It stays where it is until `deinit`, as does the result.
        pub fn open(s: *Secured, gpa: std.mem.Allocator, under: Transport, config: *const Config, deadline: ?Stream.Deadline) !void {
            std.debug.assert(!under.secure);
            s.* = .{ .under = under, .conn = try .init(gpa, config, .{}) };
            errdefer s.conn.deinit();
            try s.stream().handshake(deadline);
        }

        /// Wipes the keys. The connection below stays open.
        pub fn deinit(s: *Secured) void {
            s.stream().close() catch {}; // it is over in either case
            s.conn.deinit();
        }

        pub fn transport(s: *Secured) !Transport {
            var binding: [32]u8 = undefined;
            try s.conn.hs.exportKeyingMaterial("EXPORTER-Channel-Binding", "", &binding); // RFC 9266
            return .{ .ctx = s, .recvFn = recv, .sendFn = send, .secure = true, .binding = binding };
        }

        fn stream(s: *Secured) Stream {
            return .init(&s.conn, &s.under);
        }

        fn recv(ctx: *anyopaque, buf: []u8) error{TransportFailed}!usize {
            const s: *Secured = @ptrCast(@alignCast(ctx));
            return s.stream().read(buf) catch |e| s.failed(e);
        }

        fn send(ctx: *anyopaque, bytes: []const u8) error{TransportFailed}!void {
            const s: *Secured = @ptrCast(@alignCast(ctx));
            return s.stream().writeAll(bytes) catch |e| s.failed(e);
        }

        fn failed(s: *Secured, e: anyerror) error{TransportFailed} {
            s.failure = e;
            return error.TransportFailed;
        }
    };
}
