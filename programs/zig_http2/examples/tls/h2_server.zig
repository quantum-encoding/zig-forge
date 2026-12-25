//! An example server: HTTP/2 over TLS 1.3 (programs/zig_tls), chosen by ALPN; a thread for
//! each connection.
//!
//!     zig build run -- <port> <chain.pem> <key.pem>        # 127.0.0.1
//!     curl --cacert <ca.pem> https://localhost:<port>/
//!
//! It speaks nothing but "h2": a client that does not offer it is refused in the handshake
//! (no_application_protocol). What it answers is in ../routes.zig.

const std = @import("std");
const http2 = @import("http2");
const tls = @import("zig_tls");
const routes = @import("routes");

const max_connections = 256;
const idle_seconds = 60;
const handshake_ms = 10_000;
var open_connections: std.atomic.Value(u32) = .init(0);

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) {
        std.debug.print("usage: h2-server <port> <chain.pem> <key.pem>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(tls.credentials.max_pem_len);
    const credential: tls.Credential = try .fromPem(arena, try cwd.readFileAlloc(io, args[2], arena, limit), try cwd.readFileAlloc(io, args[3], arena, limit));
    const config: tls.Config = .{
        .entropy = tls.system.entropy,
        .clock = tls.system.clock,
        .credentials = &.{credential},
        .alpn = &.{"h2"},
        .require_alpn = true,
    };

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
        const thread = std.Thread.spawn(.{}, connectionThread, .{ &config, io, stream }) catch {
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

fn connectionThread(config: *const tls.Config, io: std.Io, stream: std.Io.net.Stream) void {
    defer finished(io, stream);
    run(config, io, stream) catch |e| std.debug.print("connection: {t}\n", .{e});
}

fn nowMs(_: ?*anyopaque) u64 {
    return tls.system.clock.now();
}

fn run(config: *const tls.Config, io: std.Io, stream: std.Io.net.Stream) !void {
    const gpa = std.heap.smp_allocator;
    const fd = stream.socket.handle;
    const timeout: std.posix.timeval = .{ .sec = idle_seconds, .usec = 0 };
    for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |option| {
        try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, option, std.mem.asBytes(&timeout));
    }
    var socket: tls.system.Socket = .{ .fd = fd };
    var secure = try tls.Connection.init(gpa, config, .{});
    defer secure.deinit();
    try tls.Stream(tls.system.Socket).init(&secure, &socket).handshake(.{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + handshake_ms });
    // `require_alpn` has seen to it; without it a client could get here having agreed to nothing.
    if (!std.mem.eql(u8, secure.hs.alpn() orelse "", "h2")) return error.NotHttp2;

    var server = try http2.Server.init(gpa, routes.options, .{ .nowFn = nowMs }, routes.handler);
    defer server.deinit();
    if (try http2.serveSecure(&server, &secure, &socket)) |failure| {
        std.debug.print("peer: {t}: {s}\n", .{ failure.code, failure.reason });
        // As in h2c_server.zig: read what is on its way, or a TCP reset can overtake GOAWAY.
        stream.shutdown(io, .send) catch return;
        var rest: [4096]u8 = undefined;
        for (0..64) |_| if ((socket.recv(&rest) catch return) == 0) return;
    }
}
