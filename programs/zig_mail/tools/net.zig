//! A TCP connection, encrypted or not, for the tools.

const std = @import("std");
const mail = @import("zig_mail");
const tls = @import("zig_tls");
const Secure = @import("zig_mail_tls").Secure;

/// Stays where it is while it is used.
pub const Connection = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    socket: tls.system.Socket,
    roots: tls.trust.Bundle = .empty,
    config: tls.ClientConfig,
    secure: ?Secure = null,

    /// `name` is what the certificate must be for; `ca` PEM roots, null for the system's.
    pub fn open(n: *Connection, a: std.mem.Allocator, io: std.Io, address: []const u8, port: u16, name: []const u8, ca: ?[]const u8) !void {
        const ip: std.Io.net.IpAddress = try .parse(address, port);
        const wall = std.Io.Clock.real.now(io);
        var roots: tls.trust.Bundle = .empty;
        if (ca) |pem| try tls.trust.addRootsFromPem(a, &roots, pem, wall.toSeconds()) else try roots.rescan(a, io, wall);
        const stream = try ip.connect(io, .{ .mode = .stream });
        const timeout: std.posix.timeval = .{ .sec = 60, .usec = 0 };
        for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |o| try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, o, std.mem.asBytes(&timeout));
        n.* = .{ .io = io, .stream = stream, .socket = .{ .fd = stream.socket.handle }, .roots = roots, .config = .{ .entropy = tls.system.entropy, .server_name = name, .trust = .{ .roots = &n.roots }, .now = wall.toSeconds() } };
    }

    pub fn plain(n: *Connection) mail.Transport {
        return .{ .ctx = n, .recvFn = recv, .sendFn = send };
    }

    pub fn encrypt(n: *Connection, a: std.mem.Allocator) !mail.Transport {
        n.secure = @as(Secure, undefined);
        errdefer n.secure = null;
        try n.secure.?.open(a, n.plain(), &n.config, .{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + 60_000 });
        return n.secure.?.transport();
    }

    pub fn close(n: *Connection) void {
        if (n.secure) |*s| s.deinit();
        n.stream.close(n.io);
    }

    fn recv(ctx: *anyopaque, buf: []u8) error{TransportFailed}!usize {
        const n: *Connection = @ptrCast(@alignCast(ctx));
        return n.socket.recv(buf) catch return error.TransportFailed;
    }

    fn send(ctx: *anyopaque, bytes: []const u8) error{TransportFailed}!void {
        const n: *Connection = @ptrCast(@alignCast(ctx));
        return n.socket.sendAll(bytes) catch return error.TransportFailed;
    }
};
