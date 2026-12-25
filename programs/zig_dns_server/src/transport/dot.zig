//! DNS over TLS (RFC 7858): DNS messages with a two-byte length in front, inside TLS 1.3 from
//! the in-tree zig_tls. One thread per connection, bounded in number and in time.

const std = @import("std");
const tls = @import("zig_tls");
const srv = @import("../server/server.zig");

/// RFC 7858 section 3.1 registers "dot"; offering it is optional for clients.
pub const alpn = [_][]const u8{"dot"};

const max_message = std.math.maxInt(u16);
const min_message = 12; // a DNS header

pub const DoTConfig = struct {
    listen_addr: []const u8 = "0.0.0.0",
    port: u16 = 853,
    /// Certificates, tickets and randomness. Must outlive the server.
    tls: *const tls.Config,
    /// Further clients are turned away while this many are connected.
    max_connections: u32 = 256,
    /// For the whole handshake.
    handshake_timeout_ms: u32 = 10_000,
    /// From one answer to the end of the next query, so a slow sender cannot hold a slot.
    idle_timeout_ms: u32 = 30_000,
};

pub const DoTServer = struct {
    allocator: std.mem.Allocator,
    config: DoTConfig,
    /// Only reads the zones, so every connection may use it at once.
    handler: *srv.QueryHandler,
    socket: ?std.posix.socket_t = null,
    running: std.atomic.Value(bool) = .init(false),
    active: std.atomic.Value(u32) = .init(0),
    stats: Stats = .{},

    pub const Stats = struct {
        connections: std.atomic.Value(u64) = .init(0),
        turned_away: std.atomic.Value(u64) = .init(0),
        tls_failures: std.atomic.Value(u64) = .init(0),
        queries_answered: std.atomic.Value(u64) = .init(0),
    };

    pub fn init(allocator: std.mem.Allocator, config: DoTConfig, handler: *srv.QueryHandler) DoTServer {
        return .{ .allocator = allocator, .config = config, .handler = handler };
    }

    /// Bind and listen.
    pub fn start(self: *DoTServer) !void {
        const sock = try srv.createSocket(std.posix.SOCK.STREAM);
        errdefer closeSocket(sock);
        srv.setsockoptReuseAddr(sock);
        const addr = try srv.parseAddr(self.config.listen_addr, self.config.port);
        try srv.bindSocket(sock, &addr);
        try srv.listenSocket(sock, 128);
        self.socket = sock;
        self.running.store(true, .release);
    }

    /// Accept connections until `stop`.
    pub fn run(self: *DoTServer) !void {
        const sock = self.socket orelse return error.NotStarted;
        while (self.running.load(.acquire)) {
            if (!waitReadable(sock, tick_ms)) continue;
            const client = std.c.accept(sock, null, null);
            if (client < 0) continue;
            if (self.active.load(.acquire) >= self.config.max_connections) {
                _ = self.stats.turned_away.fetchAdd(1, .monotonic);
                closeSocket(client);
                continue;
            }
            _ = self.active.fetchAdd(1, .acq_rel);
            // The default stack: parsing one message puts megabytes of records on it.
            const thread = std.Thread.spawn(.{}, serve, .{ self, client }) catch {
                _ = self.active.fetchSub(1, .acq_rel);
                closeSocket(client);
                continue;
            };
            thread.detach();
        }
    }

    /// Safe from a signal handler. `run` and every connection return within `tick_ms` or so.
    pub fn stop(self: *DoTServer) void {
        self.running.store(false, .release);
    }

    /// Call after `run` has returned. Waits for the connections to end.
    pub fn deinit(self: *DoTServer) void {
        self.stop();
        while (self.active.load(.acquire) != 0) _ = waitReadable(-1, 5);
        if (self.socket) |s| closeSocket(s);
        self.socket = null;
    }

    fn serve(self: *DoTServer, client: std.posix.socket_t) void {
        defer _ = self.active.fetchSub(1, .acq_rel);
        defer closeSocket(client);
        _ = self.stats.connections.fetchAdd(1, .monotonic);
        self.converse(client) catch {};
    }

    fn converse(self: *DoTServer, client: std.posix.socket_t) !void {
        var transport: Transport = .{ .socket = .{ .fd = client }, .running = &self.running };
        const send_timeout: std.posix.timeval = .{ .sec = 10, .usec = 0 };
        try std.posix.setsockopt(client, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&send_timeout));
        var conn = try tls.Connection.init(self.allocator, self.config.tls, .{});
        defer conn.deinit();
        const stream = tls.Stream(Transport).init(&conn, &transport);
        transport.setDeadline(self.config.handshake_timeout_ms);
        stream.handshake(null) catch |e| {
            _ = self.stats.tls_failures.fetchAdd(1, .monotonic);
            return e;
        };

        const query = try self.allocator.alloc(u8, max_message);
        defer self.allocator.free(query);
        const reply = try self.allocator.alloc(u8, 2 + max_message);
        defer self.allocator.free(reply);
        while (true) {
            transport.setDeadline(self.config.idle_timeout_ms);
            var prefix: [2]u8 = undefined;
            if (!try readExactly(stream, &prefix)) break;
            const len = std.mem.readInt(u16, &prefix, .big);
            if (len < min_message) break; // nothing to take an ID from, so nothing to answer
            if (!try readExactly(stream, query[0..len])) break;
            const n = self.handler.handleQuery(query[0..len], reply[2..]) catch break;
            if (n == 0) break;
            // RFC 7858 section 3.3: length and message together, in one record.
            std.mem.writeInt(u16, reply[0..2], @intCast(n), .big);
            try stream.writeAll(reply[0 .. 2 + n]);
            _ = self.stats.queries_answered.fetchAdd(1, .monotonic);
        }
        try stream.close();
    }

    /// False when the client closed before the first byte.
    fn readExactly(stream: tls.Stream(Transport), buf: []u8) !bool {
        var at: usize = 0;
        while (at < buf.len) {
            const n = try stream.read(buf[at..]);
            if (n == 0) return if (at == 0) false else error.Truncated;
            at += n;
        }
        return true;
    }
};

const tick_ms = 250;

/// The client socket, with an overall deadline that arriving bytes do not extend.
const Transport = struct {
    socket: tls.system.Socket,
    running: *const std.atomic.Value(bool),
    deadline_ms: u64 = 0,

    fn setDeadline(t: *Transport, from_now_ms: u32) void {
        t.deadline_ms = tls.system.clock.now() + from_now_ms;
    }

    pub fn recv(t: *Transport, buf: []u8) !usize {
        while (true) {
            if (!t.running.load(.acquire)) return error.ServerStopping;
            const now = tls.system.clock.now();
            if (now >= t.deadline_ms) return error.Timeout;
            if (waitReadable(t.socket.fd, @intCast(@min(t.deadline_ms - now, tick_ms)))) return t.socket.recv(buf);
        }
    }

    pub fn sendAll(t: *Transport, bytes: []const u8) !void {
        return t.socket.sendAll(bytes);
    }
};

/// poll() skips a negative descriptor, which makes this a plain wait.
fn waitReadable(fd: std.posix.fd_t, timeout_ms: i32) bool {
    var fds = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&fds, timeout_ms) catch 0) != 0;
}

fn closeSocket(fd: std.posix.socket_t) void {
    _ = std.c.close(fd);
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

const testing = std.testing;
const test_keys = @import("zig_tls_test_keys");
const zone_mod = @import("../zones/zone.zig");
const types = @import("../protocol/types.zig");
const parser = @import("../protocol/parser.zig");

const Rig = struct {
    zones: zone_mod.ZoneStore,
    handler: srv.QueryHandler,
    cred: tls.Credential,
    tls_config: tls.Config,
    server: DoTServer,
    thread: std.Thread,
    port: u16,

    fn init(r: *Rig, tweak: struct { max_connections: u32 = 4, idle_timeout_ms: u32 = 5000 }) !void {
        const gpa = testing.allocator;
        r.zones = .init(gpa);
        errdefer r.zones.deinit();
        var zone = zone_mod.Zone.init(gpa, try types.Name.fromString("example.com"));
        var record: zone_mod.ZoneRecord = .{ .name = try types.Name.fromString("www.example.com"), .rtype = .A, .ttl = 60 };
        record.rdata[0..4].* = .{ 192, 0, 2, 7 };
        record.rdlength = 4;
        try zone.addRecord(record);
        try r.zones.addZone(zone);
        r.handler = .init(&r.zones, .{});
        r.cred = try .fromPem(gpa, test_keys.p256_cert, test_keys.p256_pkcs8);
        errdefer r.cred.deinit(gpa);
        r.tls_config = .{
            .entropy = tls.system.entropy,
            .credentials = @as(*const [1]tls.Credential, &r.cred),
            .alpn = &alpn,
        };
        r.server = .init(gpa, .{
            .listen_addr = "127.0.0.1",
            .port = 0,
            .tls = &r.tls_config,
            .max_connections = tweak.max_connections,
            .idle_timeout_ms = tweak.idle_timeout_ms,
        }, &r.handler);
        try r.server.start();
        errdefer r.server.deinit();
        var addr: std.posix.sockaddr.in = undefined;
        var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
        if (std.c.getsockname(r.server.socket.?, @ptrCast(&addr), &len) != 0) return error.GetsocknameFailed;
        r.port = std.mem.bigToNative(u16, addr.port);
        r.thread = try std.Thread.spawn(.{}, DoTServer.run, .{&r.server});
    }

    fn deinit(r: *Rig) void {
        r.server.stop();
        r.thread.join();
        r.server.deinit();
        r.cred.deinit(testing.allocator);
        r.zones.deinit();
    }

    fn connect(r: *Rig) !std.posix.socket_t {
        const fd = try srv.createSocket(std.posix.SOCK.STREAM);
        errdefer closeSocket(fd);
        const addr = try srv.parseAddr("127.0.0.1", r.port);
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) != 0) return error.ConnectFailed;
        return fd;
    }
};

/// Zig's own TLS client on a loopback socket.
const TestClient = struct {
    fd: std.posix.socket_t,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    client: std.crypto.tls.Client,
    bufs: [4][std.crypto.tls.Client.min_buffer_len]u8,

    fn init(t: *TestClient, r: *Rig) !void {
        t.fd = try r.connect();
        errdefer closeSocket(t.fd);
        const stream: std.Io.net.Stream = .{ .socket = .{ .handle = t.fd, .address = .{ .ip4 = .loopback(r.port) } } };
        t.reader = stream.reader(testing.io, &t.bufs[0]);
        t.writer = stream.writer(testing.io, &t.bufs[1]);
        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        tls.system.entropy.fill(&entropy);
        t.client = try .init(&t.reader.interface, &t.writer.interface, .{
            .host = .{ .explicit = "ec.example.test" },
            .ca = .self_signed,
            .write_buffer = &t.bufs[2],
            .read_buffer = &t.bufs[3],
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s },
        });
    }

    fn send(t: *TestClient, bytes: []const u8) !void {
        try t.client.writer.writeAll(bytes);
        try t.client.writer.flush();
        try t.writer.interface.flush();
    }

    fn receive(t: *TestClient, buf: []u8) ![]u8 {
        const len = try t.client.reader.takeInt(u16, .big);
        try t.client.reader.readSliceAll(buf[0..len]);
        return buf[0..len];
    }
};

fn framedQuery(buf: []u8, id: u16) ![]u8 {
    var b = parser.Builder.init(buf[2..]);
    var flags = std.mem.zeroes(@FieldType(types.Header, "flags"));
    flags.rd = true;
    try b.writeHeader(.{ .id = id, .flags = flags, .qd_count = 1, .an_count = 0, .ns_count = 0, .ar_count = 0 });
    try b.writeQuestion(.{ .name = try types.Name.fromString("www.example.com"), .qtype = .A, .qclass = .IN });
    std.mem.writeInt(u16, buf[0..2], @intCast(b.pos), .big);
    return buf[0 .. 2 + b.pos];
}

fn expectAnswer(reply: []const u8, id: u16) !void {
    const m = try parser.Message.parse(reply);
    try testing.expectEqual(id, m.header.id);
    try testing.expectEqual(1, m.header.an_count);
    try testing.expect(std.mem.indexOf(u8, reply, &.{ 192, 0, 2, 7 }) != null);
}

test "DoT: queries whole, pipelined and in pieces, over a verified TLS 1.3 connection" {
    var r: Rig = undefined;
    try r.init(.{});
    defer r.deinit();
    const c = try testing.allocator.create(TestClient);
    defer testing.allocator.destroy(c);
    try c.init(&r);
    defer closeSocket(c.fd);
    var out: [1024]u8 = undefined;
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;

    const one = try framedQuery(&a, 1);
    try c.send(one);
    try expectAnswer(try c.receive(&out), 1);
    var two: [256]u8 = undefined;
    const q2 = try framedQuery(&a, 2);
    const q3 = try framedQuery(&b, 3);
    @memcpy(two[0..q2.len], q2);
    @memcpy(two[q2.len..][0..q3.len], q3);
    try c.send(two[0 .. q2.len + q3.len]);
    try expectAnswer(try c.receive(&out), 2);
    try expectAnswer(try c.receive(&out), 3);
    for (try framedQuery(&a, 4)) |byte| try c.send(&.{byte});
    try expectAnswer(try c.receive(&out), 4);

    // Too short to be DNS: a clean close, which the client only reports for a close_notify.
    try c.send(&.{ 0, 1, 0 });
    try testing.expectError(error.EndOfStream, c.client.reader.takeByte());
}

test "DoT: plaintext, silence and too many clients" {
    var r: Rig = undefined;
    try r.init(.{ .max_connections = 1, .idle_timeout_ms = 300 });
    defer r.deinit();
    var buf: [128]u8 = undefined;
    {
        const fd = try r.connect();
        defer closeSocket(fd);
        var s: tls.system.Socket = .{ .fd = fd };
        try s.sendAll(try framedQuery(&buf, 9)); // DNS over TCP on the TLS port
        const n = try s.recv(&buf);
        try testing.expectEqual(21, buf[0]); // an alert, never an answer
        try testing.expect(n == 7);
    }
    while (r.server.active.load(.acquire) != 0) _ = waitReadable(-1, 5);

    const c = try testing.allocator.create(TestClient);
    defer testing.allocator.destroy(c);
    try c.init(&r);
    defer closeSocket(c.fd);
    // The only slot is taken, so the next connection is closed at once.
    const second = try r.connect();
    defer closeSocket(second);
    var s: tls.system.Socket = .{ .fd = second };
    try testing.expectEqual(0, try s.recv(&buf));
    try testing.expectEqual(1, r.server.stats.turned_away.load(.monotonic));
    // And the silent one is dropped when its time is up.
    try testing.expectEqual(0, r.server.stats.queries_answered.load(.monotonic));
    var waited: usize = 0;
    while (r.server.active.load(.acquire) != 0) : (waited += 1) {
        try testing.expect(waited < 400);
        _ = waitReadable(-1, 10);
    }
}
