//! A virtual network for tests: one client and one server endpoint, a clock that only moves
//! when told, and a link that delays, drops, duplicates and reorders by a seeded generator, so
//! a failing run repeats exactly.
const std = @import("std");
const quic = @import("zig_quic");
const tls = quic.tls;
const Address = quic.Address;

const certs = @import("test_certs.zig");
/// Within the test certificates' validity.
pub const unix_now = 1_800_000_000;

pub const Link = struct {
    delay_us: u64 = 10_000,
    jitter_us: u64 = 0,
    /// In 1/1000.
    loss: u32 = 0,
    duplicate: u32 = 0,
    /// In 1/1000: held back for three more delays, so later packets overtake.
    reorder: u32 = 0,
};

const Flight = struct { at: u64, seq: u64, to_server: bool, from: Address, to: Address, bytes: []u8 };

pub fn address(last: u8, port: u16) Address {
    var a: Address = .{ .ip = @splat(0), .port = port };
    a.ip[15] = last;
    return a;
}

pub const Options = struct {
    seed: u64 = 1,
    link: Link = .{},
    client: ?quic.Config = null,
    server: ?quic.Config = null,
    retry_above: usize = 1000,
    suites: []const tls.CipherSuite = &.{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 },
    server_groups: ?[]const tls.NamedGroup = null,
    /// For the connections alone; the simulation itself uses the other one.
    connection_gpa: ?std.mem.Allocator = null,
    server_name: []const u8 = "quic.test",
    client_alpn: []const []const u8 = &.{"test"},
};

pub const Sim = struct {
    gpa: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    link: Link,
    now: u64 = 1_000_000,
    flights: std.ArrayList(Flight) = .empty,
    seq: u64 = 0,
    delivered: u64 = 0,
    dropped: u64 = 0,
    /// Set to see (and change) every datagram as it is delivered; return false to drop it.
    tap: ?*const fn (sim: *Sim, to_server: bool, bytes: []u8) bool = null,
    tap_state: u64 = 0,
    /// Bytes put on the wire by the server before it heard anything more.
    server_sent: u64 = 0,
    server_received: u64 = 0,

    client_config: quic.Config,
    server_config: quic.Config,
    roots: std.crypto.Certificate.Bundle = .empty,
    tls_client: quic.tls_client.Config,
    credential: [1]tls.Credential,
    tls_server: tls.Config,
    client_addr: Address = address(1, 40_000),
    server_addr: Address = address(2, 443),
    client: *quic.Connection,
    server: quic.Endpoint,

    fn fill(ctx: ?*anyopaque, out: []u8) void {
        const prng: *std.Random.DefaultPrng = @ptrCast(@alignCast(ctx.?));
        prng.random().bytes(out);
    }

    pub fn create(gpa: std.mem.Allocator, o: Options) !*Sim {
        const s = try gpa.create(Sim);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .prng = .init(o.seed),
            .link = o.link,
            .client_config = undefined,
            .server_config = undefined,
            .tls_client = undefined,
            .credential = undefined,
            .tls_server = undefined,
            .client = undefined,
            .server = undefined,
        };
        const entropy: tls.Entropy = .{ .ctx = &s.prng, .fillFn = fill };
        s.client_config = o.client orelse .{ .entropy = entropy, .reset_key = @splat(1) };
        s.server_config = o.server orelse .{ .entropy = entropy, .reset_key = @splat(2) };
        s.client_config.entropy = entropy;
        s.server_config.entropy = entropy;
        try quic.pem.addRoots(gpa, &s.roots, certs.quick_root, unix_now);
        errdefer s.roots.deinit(gpa);
        s.tls_client = .{
            .entropy = entropy,
            .server_name = o.server_name,
            .alpn = o.client_alpn,
            .roots = &s.roots,
            .unix_seconds = unix_now,
            .cipher_suites = o.suites,
        };
        s.credential = .{try tls.Credential.fromPem(gpa, certs.quick_leaf, certs.quick_leaf_key)};
        s.tls_server = .{ .entropy = entropy, .credentials = &s.credential, .alpn = &.{"test"} };
        if (o.server_groups) |g| s.tls_server.groups = g;
        const conn_gpa = o.connection_gpa orelse gpa;
        s.server = .init(conn_gpa, .{
            .config = &s.server_config,
            .tls = &s.tls_server,
            .token_key = @splat(3),
            .retry_above = o.retry_above,
        });
        s.client = quic.Connection.initClient(conn_gpa, .{ .config = &s.client_config, .tls = &s.tls_client, .server = s.server_addr, .now = s.now }) catch |e| {
            s.server.deinit();
            s.credential[0].deinit(gpa);
            return e;
        };
        return s;
    }

    pub fn destroy(s: *Sim) void {
        const gpa = s.gpa;
        s.client.destroy();
        s.server.deinit();
        for (s.flights.items) |f| gpa.free(f.bytes);
        s.flights.deinit(gpa);
        s.credential[0].deinit(gpa);
        s.roots.deinit(gpa);
        gpa.destroy(s);
    }

    /// The server's only connection.
    pub fn accepted(s: *Sim) *quic.Connection {
        return s.server.connections()[0];
    }

    fn chance(s: *Sim, per_mille: u32) bool {
        return s.prng.random().uintLessThan(u32, 1000) < per_mille;
    }

    pub fn send(s: *Sim, to_server: bool, from: Address, to: Address, bytes: []const u8) !void {
        const copies: usize = if (s.chance(s.link.loss)) 0 else if (s.chance(s.link.duplicate)) 2 else 1;
        if (copies == 0) s.dropped += 1;
        for (0..copies) |_| {
            var at = s.now + s.link.delay_us;
            if (s.link.jitter_us > 0) at += s.prng.random().uintLessThan(u64, s.link.jitter_us);
            if (s.chance(s.link.reorder)) at += 3 * s.link.delay_us;
            const copy = try s.gpa.dupe(u8, bytes);
            errdefer s.gpa.free(copy);
            try s.flights.append(s.gpa, .{ .at = at, .seq = s.seq, .to_server = to_server, .from = from, .to = to, .bytes = copy });
            s.seq += 1;
        }
    }

    pub fn flush(s: *Sim) !void {
        var buf: [quic.Config.max_datagram_limit]u8 = undefined;
        while (s.client.poll(s.now, &buf)) |d| try s.send(true, s.client_addr, d.to, d.bytes);
        while (s.server.poll(s.now, &buf)) |d| {
            s.server_sent += d.bytes.len;
            try s.send(false, s.server_addr, d.to, d.bytes);
        }
    }

    /// Send what there is, then move to the next arrival or deadline and handle it. False when
    /// nothing will ever happen again.
    pub fn step(s: *Sim) !bool {
        return s.stepBefore(std.math.maxInt(u64));
    }

    /// `step`, but when nothing happens before `limit`, only move the clock there: false.
    pub fn stepBefore(s: *Sim, limit: u64) !bool {
        try s.flush();
        var next: ?u64 = null;
        var arrival: ?usize = null;
        for (s.flights.items, 0..) |f, i| {
            const best = if (arrival) |a| s.flights.items[a] else null;
            if (best == null or f.at < best.?.at or (f.at == best.?.at and f.seq < best.?.seq)) arrival = i;
        }
        if (arrival) |a| next = s.flights.items[a].at;
        for ([_]?u64{ s.client.deadline(s.now), s.server.deadline(s.now) }) |d| if (d) |t| {
            if (next == null or t < next.?) {
                next = t;
                arrival = null;
            }
        };
        const at = next orelse limit;
        if (at >= limit) {
            if (limit != std.math.maxInt(u64)) s.now = @max(s.now, limit);
            return false;
        }
        s.now = @max(s.now, at);
        if (arrival) |a| {
            const f = s.flights.orderedRemove(a);
            defer s.gpa.free(f.bytes);
            // The client's old address is a dead end after it moved.
            if (!f.to_server and !f.to.eql(s.client_addr)) return true;
            if (s.tap) |t| if (!t(s, f.to_server, f.bytes)) return true;
            s.delivered += 1;
            if (f.to_server) {
                s.server_received += f.bytes.len;
                s.server.receive(s.now, f.from, f.bytes);
            } else s.client.receive(s.now, f.from, f.bytes);
        } else {
            s.client.onTimeout(s.now);
            s.server.onTimeout(s.now);
        }
        return true;
    }
};
