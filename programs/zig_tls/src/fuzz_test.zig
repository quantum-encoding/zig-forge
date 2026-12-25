//! Hostile input. Two forms of the same targets: seeded mutation loops that run on every
//! `zig build test`, and `std.testing.fuzz` for `zig build test --fuzz`. The property is that
//! nothing crashes, leaks, or grows past its bound; safety checks are on.

const std = @import("std");
const tls = @import("zig_tls");
const tc = @import("test_client.zig");
const keys = @import("test_keys.zig");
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

test "fuzz: handshake core" {
    var t: Target = undefined;
    try t.init();
    defer t.deinit();
    try std.testing.fuzz(&t, struct {
        fn one(target: *Target, smith: *std.testing.Smith) anyerror!void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            try target.core(buf[0..n], n % 2 == 0);
            try target.connection(buf[0..n]);
        }
    }.one, .{});
}
