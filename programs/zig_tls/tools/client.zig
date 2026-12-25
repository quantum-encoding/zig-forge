//! A small TLS 1.3 client for tools/interop_client.py and for trying things by hand: connects,
//! says what was negotiated, sends standard input and prints what comes back.
//!
//!     zig-tls-client <ip> <port> <name> <roots.pem> [--alpn name]… [--suite aes128|aes256|chacha20]
//!         [--groups x25519,p256,p384] [--now unix-seconds] [--export label] [--key-update] [--send text]
//!
//! `<roots.pem>` may be `system`. The first line of output is `ok …` or `error <name> [alert n]`.

const std = @import("std");
const tls = @import("zig_tls");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const a = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.next();
    const ip = args.next() orelse return error.Usage;
    const port = try std.fmt.parseInt(u16, args.next() orelse return error.Usage, 10);
    const name = args.next() orelse return error.Usage;
    const roots_path = args.next() orelse return error.Usage;

    const wall = std.Io.Clock.real.now(io);
    var config: tls.ClientConfig = .{ .entropy = tls.system.entropy, .server_name = name, .trust = undefined, .now = wall.toSeconds() };
    var alpn: std.ArrayListUnmanaged([]const u8) = .empty;
    var groups: std.ArrayListUnmanaged(tls.NamedGroup) = .empty;
    var export_label: ?[]const u8 = null;
    var key_update = false;
    var send: []const u8 = "";
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--key-update")) {
            key_update = true;
            continue;
        }
        const v = args.next() orelse return error.Usage;
        if (std.mem.eql(u8, arg, "--alpn")) {
            try alpn.append(a, v);
        } else if (std.mem.eql(u8, arg, "--suite")) {
            config.cipher_suites = if (std.mem.eql(u8, v, "aes128")) &.{.aes_128_gcm_sha256} else if (std.mem.eql(u8, v, "aes256")) &.{.aes_256_gcm_sha384} else &.{.chacha20_poly1305_sha256};
        } else if (std.mem.eql(u8, arg, "--groups")) {
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |g| try groups.append(a, if (std.mem.eql(u8, g, "x25519"))
                .x25519
            else if (std.mem.eql(u8, g, "p256"))
                .secp256r1
            else if (std.mem.eql(u8, g, "p384")) .secp384r1 else return error.UnknownGroup);
            config.groups = groups.items;
        } else if (std.mem.eql(u8, arg, "--now")) {
            config.now = try std.fmt.parseInt(i64, v, 10);
        } else if (std.mem.eql(u8, arg, "--export")) {
            export_label = v;
        } else if (std.mem.eql(u8, arg, "--send")) {
            send = v;
        } else return error.Usage;
    }
    config.alpn = alpn.items;
    var roots: tls.trust.Bundle = .empty;
    defer roots.deinit(gpa);
    if (std.mem.eql(u8, roots_path, "system")) {
        try roots.rescan(gpa, io, wall);
    } else try tls.trust.addRootsFromPem(gpa, &roots, try std.Io.Dir.cwd().readFileAlloc(io, roots_path, a, .limited(8 << 20)), config.now);
    config.trust = .{ .roots = &roots };

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const address = try std.Io.net.IpAddress.parse(ip, port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const timeout: std.posix.timeval = .{ .sec = 10, .usec = 0 };
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    var socket: tls.system.Socket = .{ .fd = stream.socket.handle };
    var conn = try tls.ClientConnection.init(gpa, &config, .{});
    defer conn.deinit();
    const s = tls.ClientStream(tls.system.Socket).init(&conn, &socket);
    s.handshake(null) catch |e| {
        try out.print("error {s}", .{@errorName(e)});
        if (conn.peerAlert()) |d| try out.print(" alert {d}", .{@backingInt(d)});
        try out.writeAll("\n");
        return;
    };
    try out.print("ok suite={s} group={s} alpn={s} retried={}\n", .{ @tagName(conn.hs.suite), @tagName(conn.hs.group), conn.hs.alpn() orelse "-", conn.hs.retried });
    if (export_label) |label| {
        var key: [32]u8 = undefined;
        try conn.hs.exportKeyingMaterial(label, "", &key);
        try out.print("exported {x}\n", .{&key});
    }
    if (key_update) try conn.updateKeys(true);
    if (send.len != 0) try s.writeAll(try std.mem.concat(a, u8, &.{ send, "\r\n\r\n" }));
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = s.read(&buf) catch |e| {
            try out.print("\nread error {s}\n", .{@errorName(e)});
            return;
        };
        if (n == 0) break;
        try out.writeAll(buf[0..n]);
    }
    try out.writeAll("\nclosed\n");
    s.close() catch {};
}
