//! An example client: HTTP/2 over TLS 1.3 (programs/zig_tls), chosen by ALPN.
//!
//!     zig build run-client -- <ip> <port> <name> <roots.pem> <path>... [--post <text> | --post-bytes <n>]
//!
//! The server must prove that it is <name> with a chain to one of <roots.pem>, or to one of the
//! system's roots if that is the word "system", and must choose "h2". What the client does with
//! the paths is in ../requests.zig.

const std = @import("std");
const http2 = @import("http2");
const tls = @import("zig_tls");
const requests = @import("requests");

const timeout_seconds = 60;
const handshake_ms = 10_000;

fn nowMs(_: ?*anyopaque) u64 {
    return tls.system.clock.now();
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 6) {
        std.debug.print("usage: h2-client <ip> <port> <name> <roots.pem> {s}\n", .{requests.usage});
        return 2;
    }

    const now = std.Io.Clock.real.now(io);
    var roots: tls.trust.Bundle = .empty;
    defer roots.deinit(gpa);
    if (std.mem.eql(u8, args[4], "system")) {
        try roots.rescan(gpa, io, now);
    } else {
        const pem = try std.Io.Dir.cwd().readFileAlloc(io, args[4], arena, .limited(8 << 20));
        try tls.trust.addRootsFromPem(gpa, &roots, pem, now.toSeconds());
    }
    const config: tls.ClientConfig = .{
        .entropy = tls.system.entropy,
        .server_name = args[3],
        .trust = .{ .roots = &roots },
        .now = now.toSeconds(),
        .alpn = &.{"h2"},
        .require_alpn = true,
    };

    const address = try std.Io.net.IpAddress.parse(args[1], try std.fmt.parseInt(u16, args[2], 10));
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const fd = stream.socket.handle;
    const timeout: std.posix.timeval = .{ .sec = timeout_seconds, .usec = 0 };
    for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |option| {
        try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, option, std.mem.asBytes(&timeout));
    }
    var socket: tls.system.Socket = .{ .fd = fd };
    var conn = try tls.ClientConnection.init(gpa, &config, .{});
    defer conn.deinit();
    tls.ClientStream(tls.system.Socket).init(&conn, &socket).handshake(.{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + handshake_ms }) catch |e| {
        std.debug.print("handshake: {t}\n", .{e});
        return 1;
    };
    // `require_alpn` has seen to it; without it a server could get here having agreed to nothing.
    if (!std.mem.eql(u8, conn.hs.alpn() orelse "", "h2")) return error.NotHttp2;

    var read_buffer: [16384]u8 = undefined;
    // `Client` writes in large pieces, so there is nothing to gather.
    var secure: http2.SecureStream(tls.ClientConnection, tls.system.Socket) = .init(&conn, &socket, &read_buffer, &.{});
    var client = try http2.Client.init(gpa, &secure.reader, &secure.writer, requests.options, .{ .nowFn = nowMs });
    defer client.deinit();
    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const authority = try std.fmt.allocPrint(arena, "{s}:{s}", .{ args[3], args[2] });
    requests.run(arena, &client, "https", authority, args[5..], &stdout.interface) catch |e| {
        if (secure.failure) |cause| std.debug.print("connection: {t}\n", .{cause});
        return e;
    };
    try secure.close();
    return 0;
}
