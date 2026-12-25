//! A small TLS 1.3 server for tools/interop.py and for trying things by hand. Answers an HTTP
//! GET with what was negotiated and echoes anything else.
//!
//!     zig-tls-server --port 4433 --cert chain.pem --key key.pem [--cert … --key …]
//!         [--alpn name]… [--suite aes128|aes256|chacha20] [--group x25519|p256]
//!         [--tickets] [--strict-sni] [--rekey-after records] [--key-update]

const std = @import("std");
const tls = @import("zig_tls");

const Server = struct {
    gpa: std.mem.Allocator,
    config: tls.Config,
    rekey_after: u64 = 1 << 23,
    key_update: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const a = init.arena.allocator();

    var creds: std.ArrayListUnmanaged(tls.Credential) = .empty;
    var alpn: std.ArrayListUnmanaged([]const u8) = .empty;
    var cert_pem: ?[]const u8 = null;
    var port: u16 = 4433;
    var ring: tls.tickets.Keyring = .{ .current = .generate(tls.system.entropy) };
    var server: Server = .{ .gpa = gpa, .config = .{ .entropy = tls.system.entropy, .credentials = &.{}, .clock = tls.system.clock } };

    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--port")) {
            port = try std.fmt.parseInt(u16, try value(&args), 10);
        } else if (std.mem.eql(u8, arg, "--cert")) {
            cert_pem = try std.Io.Dir.cwd().readFileAlloc(io, try value(&args), a, .limited(tls.credentials.max_pem_len));
        } else if (std.mem.eql(u8, arg, "--key")) {
            const key = try std.Io.Dir.cwd().readFileAlloc(io, try value(&args), a, .limited(tls.credentials.max_pem_len));
            try creds.append(a, try .fromPem(a, cert_pem orelse return error.KeyBeforeCert, key));
        } else if (std.mem.eql(u8, arg, "--alpn")) {
            try alpn.append(a, try value(&args));
        } else if (std.mem.eql(u8, arg, "--suite")) {
            const v = try value(&args);
            server.config.cipher_suites = if (std.mem.eql(u8, v, "aes128"))
                &.{.aes_128_gcm_sha256}
            else if (std.mem.eql(u8, v, "aes256"))
                &.{.aes_256_gcm_sha384}
            else if (std.mem.eql(u8, v, "chacha20")) &.{.chacha20_poly1305_sha256} else return error.UnknownSuite;
        } else if (std.mem.eql(u8, arg, "--group")) {
            const v = try value(&args);
            server.config.groups = if (std.mem.eql(u8, v, "x25519"))
                &.{.x25519}
            else if (std.mem.eql(u8, v, "p256")) &.{.secp256r1} else return error.UnknownGroup;
        } else if (std.mem.eql(u8, arg, "--tickets")) {
            server.config.ticket_keys = &ring;
        } else if (std.mem.eql(u8, arg, "--strict-sni")) {
            server.config.strict_sni = true;
        } else if (std.mem.eql(u8, arg, "--rekey-after")) {
            server.rekey_after = try std.fmt.parseInt(u64, try value(&args), 10);
        } else if (std.mem.eql(u8, arg, "--key-update")) {
            server.key_update = true;
        } else return error.UnknownArgument;
    }
    if (creds.items.len == 0) return error.NoCertificate;
    server.config.credentials = creds.items;
    server.config.alpn = alpn.items;

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    std.debug.print("listening on 127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = try listener.accept(io);
        const t = std.Thread.spawn(.{}, serve, .{ &server, stream, io }) catch {
            stream.close(io);
            continue;
        };
        t.detach();
    }
}

fn value(args: anytype) ![]const u8 {
    return args.next() orelse error.MissingValue;
}

fn serve(server: *const Server, stream: std.Io.net.Stream, io: std.Io) void {
    defer stream.close(io);
    talk(server, stream) catch |e| std.debug.print("connection: {s}\n", .{@errorName(e)});
}

fn talk(server: *const Server, stream: std.Io.net.Stream) !void {
    const timeout: std.posix.timeval = .{ .sec = 10, .usec = 0 };
    try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    var socket: tls.system.Socket = .{ .fd = stream.socket.handle };
    var conn = try tls.Connection.init(server.gpa, &server.config, .{ .rekey_after_records = server.rekey_after });
    defer conn.deinit();
    const s = tls.Stream(tls.system.Socket).init(&conn, &socket);
    s.handshake(.{ .clock = tls.system.clock, .at_ms = tls.system.clock.now() + 10_000 }) catch |e| {
        if (conn.peerAlert()) |d| std.debug.print("peer alert {d}\n", .{@backingInt(d)});
        return e;
    };
    if (server.key_update) try conn.updateKeys(true);

    var buf: [16 * 1024]u8 = undefined;
    var have: usize = 0;
    while (true) {
        const n = try s.read(buf[have..]);
        if (n == 0) break;
        have += n;
        const got = buf[0..have];
        if (std.mem.startsWith(u8, got, "GET ") or std.mem.startsWith(u8, "GET ", got)) {
            // A request may come in any number of records.
            if (have < buf.len and std.mem.indexOf(u8, got, "\r\n\r\n") == null) continue;
            var body: [512]u8 = undefined;
            const text = try std.fmt.bufPrint(&body, "suite={s} group={s} alpn={s} sni={s} resumed={}\n", .{
                @tagName(conn.hs.suite), @tagName(conn.hs.group), conn.hs.alpn() orelse "-", conn.hs.serverName() orelse "-", conn.hs.resumed,
            });
            var reply: [640]u8 = undefined;
            try s.writeAll(try std.fmt.bufPrint(&reply, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ text.len, text }));
            break;
        }
        try s.writeAll(got);
        have = 0;
    }
    try s.close();
}
