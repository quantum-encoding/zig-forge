//! An HTTP/3 server on zig_quic, small enough to read.
//!
//!     h3_server <port> <cert.pem> <key.pem> [retry]
//!
//! GET /            a line of text
//! GET /bytes/<n>   n bytes, at most 1 GiB
//! POST /echo       the request body, as it arrives
//!
//! It serves no files, so there are no paths to escape from. SSLKEYLOGFILE, when set, gets the
//! TLS secrets.
const std = @import("std");
const quic = @import("zig_quic");
const KeyLogFile = @import("key_log.zig").KeyLogFile;
const h3 = quic.h3;
const tls = quic.tls;

const max_file = 1 << 20;
const max_bytes = 1 << 30;

const Reply = union(enum) {
    /// Bytes of the alphabet still to send, and how many went before.
    bytes: struct { left: u64, sent: u64 = 0 },
    echo: struct { ended: bool = false },
};

/// One client. `quic.Connection.user` points at it.
const Client = struct {
    h: h3.Connection,
    replies: std.AutoHashMapUnmanaged(u64, Reply) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        std.debug.print("usage: h3_server <port> <cert.pem> <key.pem> [retry]\n", .{});
        std.process.exit(2);
    }
    const port = try std.fmt.parseInt(u16, args[1], 10);
    const cwd = std.Io.Dir.cwd();
    const cert = try cwd.readFileAlloc(init.io, args[2], init.arena.allocator(), .limited(max_file));
    const key = try cwd.readFileAlloc(init.io, args[3], init.arena.allocator(), .limited(max_file));
    var credentials = [_]tls.Credential{try .fromPem(gpa, cert, key)};
    defer credentials[0].deinit(gpa);

    const entropy = tls.system.entropy;
    var config: quic.Config = .{ .entropy = entropy, .reset_key = undefined };
    entropy.fill(&config.reset_key);
    var key_log: KeyLogFile = undefined;
    if (init.environ_map.get("SSLKEYLOGFILE")) |path| {
        key_log = try .open(init.io, path);
        config.key_log = key_log.keyLog();
    }
    const tls_config: tls.Config = .{ .entropy = entropy, .credentials = &credentials, .alpn = &.{h3.alpn} };
    var options: quic.endpoint.Options = .{ .config = &config, .tls = &tls_config, .token_key = undefined };
    entropy.fill(&options.token_key);
    if (args.len > 4) options.retry_above = 0;
    var ep: quic.Endpoint = .init(gpa, options);
    defer ep.deinit();

    const socket: quic.udp.Socket = try .open(.{ .ip = @splat(0), .port = port });
    defer socket.close();
    std.debug.print("listening on port {d}\n", .{try socket.localPort()});

    var buf: [65536]u8 = undefined;
    while (true) {
        while (socket.receive(&buf)) |d| {
            ep.receive(quic.udp.now(), d.from, d.bytes);
            try handle(gpa, &ep);
        }
        ep.onTimeout(quic.udp.now());
        try handle(gpa, &ep);
        while (ep.poll(quic.udp.now(), &buf)) |d| socket.send(d.to, d.bytes);
        socket.wait(ep.deadline(quic.udp.now()));
    }
}

fn handle(gpa: std.mem.Allocator, ep: *quic.Endpoint) !void {
    while (ep.nextEvent()) |x| {
        const c: *Client = if (x.connection.user) |u| @ptrCast(@alignCast(u)) else blk: {
            const new = try gpa.create(Client);
            new.* = .{ .h = .init(gpa, x.connection, .{}) };
            x.connection.user = new;
            break :blk new;
        };
        c.h.onQuic(quic.udp.now(), x.event);
        while (c.h.nextEvent()) |ev| {
            if (ev == .closed) {
                c.h.deinit();
                c.replies.deinit(gpa);
                gpa.destroy(c);
                x.connection.user = null;
                break;
            }
            // One request going wrong is that request's problem.
            onEvent(gpa, c, ev) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }
    }
}

fn onEvent(gpa: std.mem.Allocator, c: *Client, ev: h3.Event) !void {
    switch (ev) {
        .headers => |m| try start(gpa, c, m.id, m.fields),
        .body => |id| {
            if (c.replies.getPtr(id)) |r| if (r.* == .echo) return echo(c, id, r);
            // A body nobody asked for: read and drop it.
            var buf: [16 * 1024]u8 = undefined;
            while (try c.h.readBody(id, &buf) > 0) {}
        },
        .finished => |id| if (c.replies.getPtr(id)) |r| if (r.* == .echo) {
            r.echo.ended = true;
            try echo(c, id, r);
        },
        .writable => |id| if (c.replies.getPtr(id)) |r| switch (r.*) {
            .bytes => try pump(c, id, r),
            .echo => try echo(c, id, r),
        },
        .aborted, .stopped => |x| _ = c.replies.remove(x.id),
        .connected, .trailers, .goaway, .requests_available, .closed => {},
    }
}

fn field(fields: []const h3.Field, name: []const u8) []const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
    return "";
}

fn start(gpa: std.mem.Allocator, c: *Client, id: u64, fields: []const h3.Field) !void {
    const method = field(fields, ":method");
    const path = field(fields, ":path");
    const is_get = std.mem.eql(u8, method, "GET");
    const is_head = std.mem.eql(u8, method, "HEAD");
    if (std.mem.eql(u8, method, "POST") and std.mem.eql(u8, path, "/echo")) {
        try c.h.sendResponse(id, &.{ .{ .name = ":status", .value = "200" }, .{ .name = "content-type", .value = "application/octet-stream" } }, false);
        return c.replies.put(gpa, id, .{ .echo = .{} });
    }
    if (!is_get and !is_head) return text(c, id, "405", "method not allowed\n", is_head);
    if (std.mem.eql(u8, path, "/")) return text(c, id, "200", "hello from zig_quic over HTTP/3\n", is_head);
    const prefix = "/bytes/";
    if (std.mem.startsWith(u8, path, prefix)) {
        const n = std.fmt.parseInt(u64, path[prefix.len..], 10) catch return text(c, id, "400", "not a number\n", is_head);
        if (n > max_bytes) return text(c, id, "400", "too many\n", is_head);
        var len: [20]u8 = undefined;
        try c.h.sendResponse(id, &.{
            .{ .name = ":status", .value = "200" },
            .{ .name = "content-type", .value = "text/plain" },
            .{ .name = "content-length", .value = try std.fmt.bufPrint(&len, "{d}", .{n}) },
        }, is_head);
        if (is_head) return;
        try c.replies.put(gpa, id, .{ .bytes = .{ .left = n } });
        return pump(c, id, c.replies.getPtr(id).?);
    }
    return text(c, id, "404", "not found\n", is_head);
}

fn text(c: *Client, id: u64, status: []const u8, body: []const u8, is_head: bool) !void {
    var len: [20]u8 = undefined;
    try c.h.sendResponse(id, &.{
        .{ .name = ":status", .value = status },
        .{ .name = "content-type", .value = "text/plain" },
        .{ .name = "content-length", .value = try std.fmt.bufPrint(&len, "{d}", .{body.len}) },
    }, is_head);
    if (is_head) return;
    _ = try c.h.sendBody(id, body); // a fresh stream has room for one line
    try c.h.finish(id);
}

const alphabet = "abcdefghijklmnopqrstuvwxyz";
/// Any 16 KiB of the repeated alphabet, starting at any letter.
const pattern: [16 * 1024 + alphabet.len]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var p: [16 * 1024 + alphabet.len]u8 = undefined;
    for (&p, 0..) |*b, i| b.* = alphabet[i % alphabet.len];
    break :blk p;
};

fn pump(c: *Client, id: u64, r: *Reply) !void {
    const b = &r.bytes;
    while (b.left > 0) {
        const from: usize = @intCast(b.sent % alphabet.len);
        const n = try c.h.sendBody(id, pattern[from..][0..@intCast(@min(b.left, 16 * 1024))]);
        if (n == 0) return;
        b.sent += n;
        b.left -= n;
    }
    try c.h.finish(id);
    _ = c.replies.remove(id);
}

/// Read no more than can be sent on, so the client is slowed down rather than buffered.
fn echo(c: *Client, id: u64, r: *Reply) !void {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const room = c.h.bodyRoom(id);
        if (room == 0) return;
        const n = try c.h.readBody(id, buf[0..@min(room, buf.len)]);
        if (n == 0) break;
        if (try c.h.sendBody(id, buf[0..n]) != n) return error.Closed; // `bodyRoom` promised
    }
    if (r.echo.ended) {
        try c.h.finish(id);
        _ = c.replies.remove(id);
    }
}
