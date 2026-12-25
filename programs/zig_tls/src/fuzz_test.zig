//! Hostile input. Two forms of the same targets: seeded mutation loops that run on every
//! `zig build test`, and `std.testing.fuzz` for `zig build test --fuzz`. The property is that
//! nothing crashes, leaks, or grows past its bound; safety checks are on.

const std = @import("std");
const tls = @import("zig_tls");
const tc = @import("test_client.zig");
const keys = @import("test_keys.zig");
const chains = @import("test_chains.zig");
const vectors = @import("vectors.zig");
const gpa = std.testing.allocator;

/// Debug builds (tools/mutate.py) do a twentieth of the work; `zig build test` does all of it.
const Optimize = std.builtin.OptimizeMode;
const share = if (@import("builtin").mode == Optimize.Debug) 20 else 1;

const Target = struct {
    prng: tc.Prng,
    cred: tls.Credential,
    ring: tls.tickets.Keyring,
    clock: tc.FakeClock,
    config: tls.Config,

    fn init(t: *Target) !void {
        t.prng = .init(11);
        t.cred = try .fromPem(gpa, keys.ed25519_cert, keys.ed25519);
        t.ring = .{ .current = .generate(t.prng.entropy()) };
        t.clock = .{};
        t.config = .{
            .entropy = t.prng.entropy(),
            .credentials = @as(*const [1]tls.Credential, &t.cred),
            .ticket_keys = &t.ring,
            .clock = t.clock.clock(),
            .alpn = &.{ "h2", "h3" },
        };
    }

    fn deinit(t: *Target) void {
        t.cred.deinit(gpa);
    }

    /// Bytes from a client that never handshook.
    fn connection(t: *Target, bytes: []const u8) !void {
        var conn = try tls.Connection.init(gpa, &t.config, .{});
        defer conn.deinit();
        tc.send(&conn, bytes) catch {};
        try std.testing.expect(!conn.isHandshakeComplete());
        try std.testing.expect(conn.hs.in.capacity <= 2 * @as(usize, t.config.max_message_len));
    }

    fn core(t: *Target, bytes: []const u8, quic: bool) !void {
        var hs = tls.Handshake.init(gpa, &t.config, .{ .transport = if (quic) .{ .quic = .{} } else .tls });
        defer hs.deinit();
        hs.feed(.initial, bytes) catch return;
        while (hs.nextEvent()) |ev| if (ev == .need_transport_parameters) hs.setTransportParameters("p") catch return;
        try std.testing.expect(!hs.isComplete());
    }
};

/// Between one and four random edits: flip, overwrite, delete, repeat, or bump a length.
fn mutate(r: std.Random, seed: []const u8, buf: []u8) []u8 {
    @memcpy(buf[0..seed.len], seed);
    var len = seed.len;
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        if (len < 4) break;
        const at = r.uintLessThan(usize, len);
        switch (r.uintLessThan(u8, 5)) {
            0 => buf[at] ^= @as(u8, 1) << r.int(u3),
            1 => buf[at] = r.int(u8),
            2 => {
                const n = r.uintLessThan(usize, @min(len - at, 16)) + 1;
                std.mem.copyForwards(u8, buf[at .. len - n], buf[at + n .. len]);
                len -= n;
            },
            3 => {
                const n = r.uintLessThan(usize, @min(len - at, buf.len - len, 16) + 1);
                std.mem.copyBackwards(u8, buf[at + n .. len + n], buf[at..len]);
                len += n;
            },
            else => buf[at] +%= if (r.boolean()) 1 else 255,
        }
    }
    return buf[0..len];
}

fn seeds(a: std.mem.Allocator) ![]const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    for ([_][]const u8{ "3", "4", "5", "7" }) |section| {
        try list.append(a, try vectors.get(a, section, "{client} send handshake record", "payload"));
    }
    var c: tc.Client = .{ .a = a };
    try list.append(a, try c.hello(.{
        .server_name = "localhost",
        .alpn = &.{ "h3", "h2" },
        .shares = &.{ 0x1d, 0x17 },
        .extra = &.{.{ .type = 0x39, .data = "params" }},
    }));
    return list.items;
}

test "mutated ClientHellos: 40000 through the core, 10000 through the records" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const list = try seeds(arena.allocator());
    var t: Target = undefined;
    try t.init();
    defer t.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7e57);
    const r = prng.random();
    var buf: [2048]u8 = undefined;
    for (0..40_000 / share) |i| {
        const m = mutate(r, list[i % list.len], &buf);
        // Fix the outer length half the time, so the edits reach the inner parser.
        if (m.len >= 4 and i % 2 == 0) std.mem.writeInt(u24, m[1..4], @intCast(m.len - 4), .big);
        try t.core(m, i % 3 == 0);
        if (i % 4 == 0) try t.connection(try tc.plainRecord(arena.allocator(), 22, m));
    }
}

test "random bytes: 20000 connections" {
    var t: Target = undefined;
    try t.init();
    defer t.deinit();
    var prng: std.Random.DefaultPrng = .init(0xbad);
    const r = prng.random();
    var buf: [600]u8 = undefined;
    for (0..20_000 / share) |i| {
        const b = buf[0..r.uintLessThan(usize, buf.len)];
        r.bytes(b);
        if (i % 2 == 0 and b.len > 5) b[0..5].* = .{ 20 + r.uintLessThan(u8, 4), 3, 3, 0, r.int(u8) };
        try t.connection(b);
    }
}

test "an authenticated client sending nonsense: 3000 connections" {
    var t: Target = undefined;
    try t.init();
    defer t.deinit();
    var prng: std.Random.DefaultPrng = .init(0xfeed);
    const r = prng.random();
    for (0..3000 / share) |_| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var conn = try tls.Connection.init(gpa, &t.config, .{});
        defer conn.deinit();
        var c: tc.Client = .{ .a = arena.allocator() };
        _ = try c.connect(&conn, .{});
        var body: [40]u8 = undefined;
        for (0..20) |_| {
            const b = body[0..r.uintLessThan(usize, body.len)];
            r.bytes(b);
            if (r.boolean() and b.len >= 5) b[0..5].* = .{ 24, 0, 0, 1, r.uintLessThan(u8, 3) };
            const kind: tls.record.ContentType = @fromBackingInt(@intCast(20 + r.uintLessThan(u8, 4)));
            tc.send(&conn, try c.seal(kind, b)) catch break;
            var out: [64]u8 = undefined;
            _ = conn.read(&out) catch break;
            conn.outputSent(conn.pendingOutput().len);
        }
    }
}

/// A client and the answers a real server gave it, to be altered. The client draws the same
/// random numbers every time, so the same answers fit every new one.
const ClientTarget = struct {
    arena: std.heap.ArenaAllocator,
    roots: tls.trust.Bundle = .empty,
    config: tls.ClientConfig = undefined,
    prng: tc.Prng = undefined,
    hello: []const u8 = "",
    flight: []const u8 = "",

    fn init(t: *ClientTarget) !void {
        t.* = .{ .arena = .init(gpa) };
        const a = t.arena.allocator();
        var chain: [2][]const u8 = undefined;
        for (&chain, [_][]const u8{ chains.good_ed25519, chains.intermediate }) |*c, pem| {
            var it = try tls.credentials.PemIterator.init(pem);
            c.* = try (try it.next()).?.decode(a);
        }
        const now = 1_800_000_000;
        try tls.trust.addRootsFromPem(gpa, &t.roots, chains.root, now);
        t.config = .{ .entropy = t.prng.entropy(), .server_name = "good.test", .trust = .{ .roots = &t.roots }, .now = now, .alpn = &.{"h3"} };
        const server_config: tls.Config = .{
            .entropy = tls.system.entropy,
            .credentials = &.{.{ .chain = &chain, .key = try tls.credentials.keyFromPem(a, keys.ed25519) }},
            .alpn = &.{"h3"},
        };
        var c = try t.client();
        defer c.deinit();
        var server = tls.Handshake.init(gpa, &server_config, .{});
        defer server.deinit();
        try server.feed(.initial, c.nextEvent().?.write.bytes);
        while (server.nextEvent()) |ev| if (ev == .write) {
            if (ev.write.level == .initial) t.hello = try a.dupe(u8, ev.write.bytes) else t.flight = try a.dupe(u8, ev.write.bytes);
        };
        try std.testing.expect(try t.answer(t.hello, t.flight)); // unaltered, it completes
    }

    fn deinit(t: *ClientTarget) void {
        t.roots.deinit(gpa);
        t.arena.deinit();
    }

    fn client(t: *ClientTarget) !tls.ClientHandshake {
        t.prng = .init(77);
        var c = tls.ClientHandshake.init(gpa, &t.config, .{});
        errdefer c.deinit();
        try c.start();
        return c;
    }

    /// Whether a fresh client that gets these answers completes.
    fn answer(t: *ClientTarget, hello: []const u8, flight: []const u8) !bool {
        var c = try t.client();
        defer c.deinit();
        while (c.nextEvent()) |_| {}
        c.feed(.initial, hello) catch return false;
        while (c.nextEvent()) |_| {}
        c.feed(.handshake, flight) catch return false;
        return c.isComplete();
    }
};

test "mutated server messages: 20000 to the client, and none completes" {
    var t: ClientTarget = undefined;
    try t.init();
    defer t.deinit();
    var prng: std.Random.DefaultPrng = .init(0xc11e);
    const r = prng.random();
    var buf: [4096]u8 = undefined;
    for (0..20_000 / share) |i| {
        const of_hello = i % 2 == 0;
        const seed = if (of_hello) t.hello else t.flight;
        const m = mutate(r, seed, &buf);
        if (of_hello and m.len >= 4 and i % 4 == 0) std.mem.writeInt(u24, m[1..4], @intCast(m.len - 4), .big);
        if (std.mem.eql(u8, m, seed)) continue; // edits can cancel out
        try std.testing.expect(!try t.answer(if (of_hello) m else t.hello, if (of_hello) t.flight else m));
    }
}

test "fuzz: server messages to the client" {
    var t: ClientTarget = undefined;
    try t.init();
    defer t.deinit();
    try std.testing.fuzz(&t, struct {
        fn one(target: *ClientTarget, smith: *std.testing.Smith) anyerror!void {
            var buf: [600]u8 = undefined;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var c = try target.client();
            defer c.deinit();
            while (c.nextEvent()) |_| {}
            // Mostly the real ServerHello, so that the encrypted messages are reached.
            const hello = if (smith.value(u8) % 4 != 0) target.hello else try tc.message(a, 2, buf[0..smith.slice(&buf)]);
            c.feed(.initial, hello) catch return;
            while (c.nextEvent()) |_| {}
            var at: usize = 0;
            while (at + 4 <= target.flight.len) {
                const len = 4 + @as(usize, std.mem.readInt(u24, target.flight[at + 1 ..][0..3], .big));
                const real = target.flight[at..][0..len];
                at += len;
                const msg = switch (smith.value(u8) % 6) {
                    0 => try tc.message(a, real[0], buf[0..smith.slice(&buf)]),
                    1 => changed: {
                        const copy = try a.dupe(u8, real);
                        copy[4 + smith.value(u16) % (copy.len - 4)] = smith.value(u8);
                        break :changed copy;
                    },
                    else => real,
                };
                c.feed(.handshake, msg) catch return;
                while (c.nextEvent()) |_| {}
            }
            for (0..3) |_| {
                const kind: u8 = if (smith.value(bool)) 4 else 24;
                c.feed(.application, try tc.message(a, kind, buf[0..smith.slice(&buf)])) catch return;
                while (c.nextEvent()) |_| {}
            }
        }
    }.one, .{});
}

/// A ClientHello with sound outer framing whose fields and extensions the fuzzer picks: bytes
/// chosen blindly never get past the first length check.
fn smithHello(a: std.mem.Allocator, smith: *std.testing.Smith) ![]u8 {
    var c: tc.Client = .{ .a = a };
    const valid = try c.hello(.{
        .server_name = "localhost",
        .alpn = &.{ "h3", "h2" },
        .shares = &.{ 0x1d, 0x17 },
        .extra = &.{ .{ .type = 0x39, .data = "params" }, .{ .type = 44, .data = "\x00\x01c" }, .{ .type = 42, .data = "" } },
    });
    const ch = try tls.messages.ClientHello.parse(valid);
    var buf: [200]u8 = undefined;
    var exts: tc.List = .empty;
    const kinds = [_]u16{ 0, 10, 13, 16, 43, 45, 51, 0x39, 44, 42, 41, 28 };
    // Start from every extension in its valid form, then drop or replace some.
    for (kinds) |kind| {
        const body: []const u8 = switch (smith.value(u8) % 8) {
            0 => continue,
            1 => buf[0..smith.slice(&buf)],
            2 => cut: { // the valid body with one byte changed
                const from = ch.extension(kind) orelse continue;
                const copy = try a.dupe(u8, from);
                if (copy.len != 0) copy[smith.value(u8) % copy.len] = smith.value(u8);
                break :cut copy;
            },
            else => ch.extension(kind) orelse continue,
        };
        try exts.appendSlice(a, &tc.be(kind));
        try exts.appendSlice(a, &tc.be(@intCast(body.len)));
        try exts.appendSlice(a, body);
    }
    const session: []const u8 = if (smith.value(bool)) "" else try a.dupe(u8, buf[0..@min(smith.slice(&buf), 40)]);
    const suites: []const u8 = if (smith.value(u8) % 4 != 0) ch.cipher_suites.bytes else try a.dupe(u8, buf[0..smith.slice(&buf)]);
    const compression: []const u8 = if (smith.value(u8) % 8 != 0) "\x00" else "\x01\x00";
    return tc.message(a, 1, try std.mem.concat(a, u8, &.{
        &.{ 3, 3 },                       ch.random,
        &.{@intCast(session.len)},        session,
        &tc.be(@intCast(suites.len)),     suites,
        &.{@intCast(compression.len)},    compression,
        &tc.be(@intCast(exts.items.len)), exts.items,
    }));
}

test "fuzz: ClientHello and what may follow it" {
    var t: Target = undefined;
    try t.init();
    defer t.deinit();
    try std.testing.fuzz(&t, struct {
        fn one(target: *Target, smith: *std.testing.Smith) anyerror!void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const hello = try smithHello(a, smith);
            if (smith.value(bool)) return target.core(hello, true);
            // Over records, then more records of the fuzzer's making: early data, alerts, junk.
            var conn = try tls.Connection.init(gpa, &target.config, .{});
            defer conn.deinit();
            tc.send(&conn, try tc.plainRecord(a, 22, hello)) catch return;
            var buf: [64]u8 = undefined;
            for (0..4) |_| {
                const body = buf[0..smith.slice(&buf)];
                tc.send(&conn, try tc.plainRecord(a, 20 + smith.value(u8) % 4, body)) catch return;
            }
            try std.testing.expect(!conn.isHandshakeComplete());
        }
    }.one, .{});
}
