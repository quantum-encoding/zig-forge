//! An HTTP/3 client on zig_quic.
//!
//!     h3_client <ca.pem> <server-name> <ip> <port> <path> [count] [post-file]
//!
//! Sends `count` (default 1) equal requests at once and writes the last response's body to
//! standard output; statuses go to standard error. Exits 0 only when every response was a
//! complete 200. The server must prove it is <server-name> with a certificate from <ca.pem>.
const std = @import("std");
const quic = @import("zig_quic");
const KeyLogFile = @import("key_log.zig").KeyLogFile;
const h3 = quic.h3;
const tls = quic.tls;

const max_file = 64 << 20;

const Exchange = struct { ok: bool = false, sent: usize = 0 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 6) {
        std.debug.print("usage: h3_client <ca.pem> <server-name> <ip> <port> <path> [count] [post-file]\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const unix = std.Io.Timestamp.now(init.io, .real).toSeconds();
    var roots: std.crypto.Certificate.Bundle = .empty;
    defer roots.deinit(gpa);
    try quic.pem.addRoots(gpa, &roots, try cwd.readFileAlloc(init.io, args[1], arena, .limited(max_file)), unix);
    const name = args[2];
    const server = quic.udp.parseAddress(args[3], try std.fmt.parseInt(u16, args[4], 10)) orelse return error.BadAddress;
    const count = if (args.len > 6) try std.fmt.parseInt(usize, args[6], 10) else 1;
    const post: ?[]const u8 = if (args.len > 7) try cwd.readFileAlloc(init.io, args[7], arena, .limited(max_file)) else null;

    const entropy = tls.system.entropy;
    var config: quic.Config = .{ .entropy = entropy, .reset_key = undefined };
    entropy.fill(&config.reset_key);
    var key_log: KeyLogFile = undefined;
    if (init.environ_map.get("SSLKEYLOGFILE")) |path| {
        key_log = try .open(init.io, path);
        config.key_log = key_log.keyLog();
    }
    const tls_config: quic.tls_client.Config = .{
        .entropy = entropy,
        .server_name = name,
        .alpn = &.{h3.alpn},
        .roots = &roots,
        .unix_seconds = unix,
    };
    var local = quic.udp.any;
    if (std.mem.startsWith(u8, &server.ip, quic.udp.parseAddress("0.0.0.0", 0).?.ip[0..12])) local.ip = quic.udp.parseAddress("0.0.0.0", 0).?.ip;
    const socket: quic.udp.Socket = try .open(local);
    defer socket.close();
    const q: *quic.Connection = try .initClient(gpa, .{ .config = &config, .tls = &tls_config, .server = server, .now = quic.udp.now() });
    defer q.destroy();
    var h: h3.Connection = .init(gpa, q, .{});
    defer h.deinit();

    var length: [20]u8 = undefined;
    const body_len = std.fmt.bufPrint(&length, "{d}", .{if (post) |b| b.len else 0}) catch return error.BadLength;
    var fields = [_]h3.Field{
        .{ .name = ":method", .value = if (post == null) "GET" else "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":authority", .value = name },
        .{ .name = ":path", .value = args[5] },
        .{ .name = "user-agent", .value = "zig_quic-h3-client" },
        .{ .name = "content-length", .value = body_len },
    };
    const request = fields[0..if (post == null) 5 else 6];

    var stdout_buf: [65536]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    var exchanges: std.AutoHashMapUnmanaged(u64, Exchange) = .empty;
    defer exchanges.deinit(gpa);
    var opened: usize = 0;
    var last: ?u64 = null;
    var done: usize = 0;
    var good: usize = 0;
    var connected = false;
    var buf: [65536]u8 = undefined;
    while (!q.isDone()) {
        while (socket.receive(&buf)) |d| {
            q.receive(quic.udp.now(), d.from, d.bytes);
        }
        q.onTimeout(quic.udp.now());
        while (q.nextEvent()) |x| {
            h.onQuic(quic.udp.now(), x);
            while (h.nextEvent()) |ev| switch (ev) {
                .connected => connected = true,
                .requests_available => {},
                .headers => |m| {
                    const e = exchanges.getPtr(m.id).?;
                    // Interim responses (1xx) come before the one that counts.
                    for (m.fields) |f| if (std.mem.eql(u8, f.name, ":status") and f.value[0] != '1') {
                        e.ok = std.mem.eql(u8, f.value, "200");
                        if (count == 1 or !e.ok) std.debug.print("status {s}\n", .{f.value});
                    };
                },
                .body => |id| while (true) {
                    const n = try h.readBody(id, &buf);
                    if (n == 0) break;
                    if (id == last) try stdout.interface.writeAll(buf[0..n]);
                },
                .writable => |id| try pump(&h, id, exchanges.getPtr(id).?, post.?),
                .finished => |id| {
                    done += 1;
                    if (exchanges.getPtr(id).?.ok) good += 1;
                },
                .aborted => |a| {
                    std.debug.print("request {d} aborted with {x}\n", .{ a.id, a.code });
                    done += 1;
                },
                .goaway => |id| std.debug.print("server is going away after {d}\n", .{id}),
                .trailers, .stopped => {},
                .closed => |c| {
                    if (c.reason != .local or c.code != @backingInt(h3.Code.no_error)) {
                        std.debug.print("closed: {t} {x} {s}\n", .{ c.reason, c.code, c.text() });
                        std.process.exit(1);
                    }
                },
            };
        }
        while (connected and opened < count) : (opened += 1) {
            const id = h.sendRequest(request, post == null) catch |e| switch (e) {
                error.StreamLimit => break,
                else => return e,
            };
            try exchanges.put(gpa, id, .{});
            if (post) |b| try pump(&h, id, exchanges.getPtr(id).?, b);
            if (opened + 1 == count) last = id;
        }
        const over = done == count;
        if (over) h.close(quic.udp.now());
        while (q.poll(quic.udp.now(), &buf)) |d| socket.send(d.to, d.bytes);
        if (over) break;
        socket.wait(q.deadline(quic.udp.now()));
    }
    try stdout.interface.flush();
    if (count > 1) std.debug.print("{d} of {d} complete\n", .{ good, count });
    if (good != count) std.process.exit(1);
}

fn pump(h: *h3.Connection, id: u64, e: *Exchange, body: []const u8) !void {
    while (e.sent < body.len) {
        const n = try h.sendBody(id, body[e.sent..]);
        if (n == 0) return;
        e.sent += n;
    }
    try h.finish(id);
}
