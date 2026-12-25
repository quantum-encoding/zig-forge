//! An example server: gRPC's interoperability test service.
//!
//!     zig build run-server -- <port> [<chain.pem> <key.pem>]

const std = @import("std");
const grpc = @import("grpc");
const tls = @import("zig_tls");
const net = @import("net.zig");
const Service = @import("service.zig").Service;

const max_connections = 200;
var open_connections: std.atomic.Value(u32) = .init(0);
var service: Service = .{};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2 and args.len != 4) {
        std.debug.print("usage: grpc-server <port> [<chain.pem> <key.pem>]\n", .{});
        return 2;
    }
    var config: tls.Config = undefined;
    if (args.len == 4) {
        const cwd = std.Io.Dir.cwd();
        const limit: std.Io.Limit = .limited(tls.credentials.max_pem_len);
        const credentials = try arena.alloc(tls.Credential, 1);
        credentials[0] = try .fromPem(arena, try cwd.readFileAlloc(io, args[2], arena, limit), try cwd.readFileAlloc(io, args[3], arena, limit));
        config = .{ .entropy = tls.system.entropy, .clock = tls.system.clock, .credentials = credentials, .alpn = &.{"h2"}, .require_alpn = true };
    }
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", try std.fmt.parseInt(u16, args[1], 10));
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("listening on 127.0.0.1:{s}\n", .{args[1]});
    while (true) {
        const stream = listener.accept(io) catch |e| switch (e) {
            error.ConnectionAborted => continue,
            else => return e,
        };
        if (open_connections.fetchAdd(1, .monotonic) >= max_connections) {
            finished(io, stream);
            continue;
        }
        const thread = std.Thread.spawn(.{}, connection, .{ io, stream, if (args.len == 4) &config else null }) catch {
            finished(io, stream);
            continue;
        };
        thread.detach();
    }
}

fn finished(io: std.Io, stream: std.Io.net.Stream) void {
    stream.close(io);
    _ = open_connections.fetchSub(1, .monotonic);
}

fn connection(io: std.Io, stream: std.Io.net.Stream, config: ?*const tls.Config) void {
    defer finished(io, stream);
    run(io, stream, config) catch |e| std.debug.print("connection: {t}\n", .{e});
}

fn run(io: std.Io, stream: std.Io.net.Stream, config: ?*const tls.Config) !void {
    const gpa = std.heap.smp_allocator;
    const routes = service.routes();
    var server: grpc.Server = try .init(gpa, &routes, .{}, net.clock);
    defer server.deinit();
    var plain: grpc.Socket = .{ .io = io, .net = stream };
    if (config) |c| {
        try net.setTimeout(stream.socket.handle);
        var socket: tls.system.Socket = .{ .fd = stream.socket.handle };
        var conn = try tls.Connection.init(gpa, c, .{});
        defer conn.deinit();
        try tls.Stream(tls.system.Socket).init(&conn, &socket).handshake(.{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + net.handshake_ms });
        var secure: grpc.Secure(tls.Connection) = .{ .tls = &conn, .under = plain.stream() };
        try server.serve(secure.stream(), null);
        try secure.close();
    } else try server.serve(plain.stream(), null);
    if (server.channel.failure) |f| std.debug.print("peer: {t}: {s}\n", .{ f.code, f.reason });
}
