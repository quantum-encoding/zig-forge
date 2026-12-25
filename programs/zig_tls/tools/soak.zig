//! A client and a server on a simulated network, driven by random calls: bytes arrive in any
//! pieces, both sides write, read, update keys and close when they like. In half of the runs the
//! network also alters, drops, repeats or invents bytes.
//!
//!     zig-tls-soak <first seed> <seconds>
//!
//! Always: what a reader gets is a prefix of what the other side wrote; output stays bounded;
//! nothing is queued after close_notify; a failure is final; no leak and no panic. On a sound
//! network also: no error, all data arrives, exporters agree. Prints the seed before it fails.

const std = @import("std");
const tls = @import("zig_tls");
const keys = @import("test_keys");
const chains = @import("test_chains");

const now = 1_800_000_000;
const Buf = std.ArrayListUnmanaged(u8);

const Prng = struct {
    state: std.Random.DefaultPrng,

    fn entropy(p: *Prng) tls.Entropy {
        return .{ .ctx = p, .fillFn = fill };
    }
    fn fill(ctx: ?*anyopaque, out: []u8) void {
        const p: *Prng = @ptrCast(@alignCast(ctx.?));
        p.state.random().bytes(out);
    }
};

/// Byte `i` of the stream that side `s` writes.
fn content(s: usize, i: usize) u8 {
    return @truncate((i *% 0x9e3779b1 +% s *% 77) >> 11);
}

const Stats = struct { runs: usize = 0, honest: usize = 0, complete: usize = 0, retried: usize = 0, bytes: usize = 0, errors: usize = 0 };

/// What one side did, and the bytes on their way to it.
const Side = struct {
    wire: Buf = .empty,
    written: usize = 0,
    read: usize = 0,
    closed: bool = false,
    after_close: usize = 0,
    failed: ?anyerror = null,
    idle: usize = 0,
};

fn Run(comptime honest: bool) type {
    return struct {
        gpa: std.mem.Allocator,
        r: std.Random,
        server: *tls.Connection,
        client: *tls.ClientConnection,
        side: [2]Side = .{ .{}, .{} },

        const Self = @This();

        fn step(t: *Self, conn: anytype, me: usize) !void {
            const s = &t.side[me];
            const other = &t.side[1 - me];
            const r = t.r;
            switch (r.uintLessThan(u8, 12)) {
                0...3 => { // send some
                    const out = conn.pendingOutput();
                    const n = if (r.boolean()) out.len else r.uintAtMost(usize, out.len);
                    try other.wire.appendSlice(t.gpa, out[0..n]);
                    conn.outputSent(n);
                    if (s.closed) s.after_close -= n;
                },
                4...6 => { // receive some
                    if (!honest and s.wire.items.len != 0 and r.uintLessThan(u8, 40) == 0) try t.harm(&s.wire);
                    const most = @min(s.wire.items.len, conn.recvBuffer().len);
                    const n = if (r.boolean()) most else r.uintAtMost(usize, most);
                    const took = conn.recv(s.wire.items[0..n]) catch |e| {
                        try t.failed(conn, s, e);
                        s.wire.clearRetainingCapacity();
                        return;
                    };
                    if (took != n) return error.TookLess;
                    s.wire.replaceRangeAssumeCapacity(0, n, "");
                },
                7, 8 => try t.drain(conn, me),
                9, 10 => { // write
                    var data: [40_000]u8 = undefined;
                    const most: usize = if (r.uintLessThan(u8, 8) == 0) data.len else 300;
                    const n = r.uintAtMost(usize, most);
                    for (data[0..n], s.written..) |*b, i| b.* = content(me, i);
                    const took = conn.write(data[0..n]) catch |e| {
                        if (e == error.ConnectionClosed and s.closed) return;
                        return t.failed(conn, s, e);
                    };
                    if (s.closed) return error.WroteAfterClose;
                    s.written += took;
                    if (took != 0) s.idle = 0;
                },
                else => switch (r.uintLessThan(u8, 24)) {
                    0 => {
                        // Before that, close_notify is a failure for the peer (RFC 8446 section 6.1).
                        if (honest and !conn.isHandshakeComplete()) return;
                        conn.close();
                        if (!s.closed and conn.failure == null) {
                            s.closed = true;
                            s.after_close = conn.pendingOutput().len;
                        }
                    },
                    1...12 => {
                        // More in a row than a peer puts up with is an attack.
                        if (s.idle > 12 or s.closed) return;
                        s.idle += 1;
                        conn.updateKeys(r.boolean()) catch |e| return t.failed(conn, s, e);
                    },
                    else => {},
                },
            }
            if (s.closed and conn.failure == null and conn.pendingOutput().len != s.after_close) return error.OutputAfterClose;
            // One write past the limit is a record; the handshake's flight and answers come on top.
            if (conn.pendingOutput().len > conn.options.max_pending_output + 40_000) return error.OutputUnbounded;
        }

        fn drain(t: *Self, conn: anytype, me: usize) !void {
            const s = &t.side[me];
            var buf: [20_000]u8 = undefined;
            const n = conn.read(buf[0 .. 1 + t.r.uintLessThan(usize, buf.len)]) catch |e| return t.failed(conn, s, e);
            if (s.read + n > t.side[1 - me].written) return error.ReadMoreThanWritten;
            for (buf[0..n], s.read..) |b, i| if (b != content(1 - me, i)) return error.WrongData;
            s.read += n;
        }

        fn failed(_: *Self, conn: anytype, s: *Side, e: anyerror) !void {
            if (honest) return e;
            if (s.failed) |first| if (first != e) return error.FailureChanged;
            if (conn.failure == null) return error.FailureForgotten;
            s.failed = e;
            var one: [1]u8 = undefined;
            if (conn.recvBuffer().len != 0) return error.ReceivesAfterFailure;
            if (conn.plain.len == 0) if (conn.read(&one)) |_| return error.ReadsAfterFailure else |_| {};
            if (conn.write("x")) |_| return error.WritesAfterFailure else |_| {}
        }

        fn harm(t: *Self, wire: *Buf) !void {
            const r = t.r;
            const at = r.uintLessThan(usize, wire.items.len);
            switch (r.uintLessThan(u8, 6)) {
                0 => wire.items[at] ^= @as(u8, 1) << r.int(u3),
                1 => wire.items[at] = r.int(u8),
                2 => wire.replaceRangeAssumeCapacity(at, r.uintAtMost(usize, @min(64, wire.items.len - at)), ""),
                3 => { // the same bytes twice
                    const n = r.uintAtMost(usize, wire.items.len - at);
                    const again = try t.gpa.dupe(u8, wire.items[at..][0..n]);
                    defer t.gpa.free(again);
                    try wire.insertSlice(t.gpa, at, again);
                },
                4 => { // a record of our own
                    const kinds = [_]u8{ 20, 21, 22, 23, 24, 0 };
                    const n = r.uintLessThan(u8, 40);
                    var rec: [45]u8 = undefined;
                    r.bytes(&rec);
                    rec[0..5].* = .{ kinds[r.uintLessThan(usize, kinds.len)], 3, r.uintLessThan(u8, 5), 0, n };
                    try wire.insertSlice(t.gpa, at, rec[0 .. 5 + @as(usize, n)]);
                },
                else => wire.shrinkRetainingCapacity(at),
            }
        }
    };
}

fn someOf(comptime T: type, r: std.Random, all: []const T, buf: []T) []const T {
    @memcpy(buf[0..all.len], all);
    r.shuffle(T, buf[0..all.len]);
    return buf[0 .. 1 + r.uintLessThan(usize, all.len)];
}

fn run(comptime honest: bool, gpa: std.mem.Allocator, seed: u64, creds: []const tls.Credential, roots: *const tls.trust.Bundle, stats: *Stats) !void {
    var prng: Prng = .{ .state = .init(seed) };
    var ops: std.Random.DefaultPrng = .init(seed ^ 0x5555);
    const r = ops.random();
    const suites = [_]tls.CipherSuite{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 };
    const groups = [_]tls.NamedGroup{ .x25519, .secp256r1, .secp384r1 };
    var ring: tls.tickets.Keyring = .{ .current = .generate(prng.entropy()) };
    var buf: [2][3]tls.CipherSuite = undefined;
    var gbuf: [3]tls.NamedGroup = undefined;
    const client_groups = someOf(tls.NamedGroup, r, &groups, &gbuf);
    const server_config: tls.Config = .{
        .entropy = prng.entropy(),
        .credentials = creds,
        .cipher_suites = &suites,
        // Often one the client has sent no share for.
        .groups = if (r.boolean()) &groups else client_groups[client_groups.len - 1 ..],
        .ticket_keys = if (r.boolean()) &ring else null,
        .clock = tls.system.clock,
        .alpn = if (r.boolean()) &.{ "h2", "http/1.1" } else &.{},
    };
    const client_config: tls.ClientConfig = .{
        .entropy = prng.entropy(),
        .server_name = "good.test",
        .trust = .{ .roots = roots },
        .now = now,
        .require_alpn = false,
        .alpn = if (r.boolean()) &.{"http/1.1"} else &.{},
        .cipher_suites = someOf(tls.CipherSuite, r, &suites, &buf[0]),
        .groups = client_groups,
    };
    var server: tls.Connection = try .init(gpa, &server_config, .{
        .rekey_after_records = 1 + r.uintLessThan(u64, 60),
        .max_pending_output = 1 + r.uintLessThan(usize, 70_000),
        .handshake = .{ .retry_cookie = if (r.boolean()) "cookie" else null },
    });
    defer server.deinit();
    var client: tls.ClientConnection = try .init(gpa, &client_config, .{
        .rekey_after_records = 1 + r.uintLessThan(u64, 60),
        .max_pending_output = 1 + r.uintLessThan(usize, 70_000),
        .handshake = .{ .middlebox_compat = r.boolean() },
    });
    defer client.deinit();
    var t: Run(honest) = .{ .gpa = gpa, .r = r, .server = &server, .client = &client };
    defer for (&t.side) |*s| s.wire.deinit(gpa);
    for (0..200 + r.uintLessThan(usize, 1500)) |_| {
        if (r.boolean()) try t.step(&server, 0) else try t.step(&client, 1);
        if (t.side[0].failed != null and t.side[1].failed != null) break;
    }
    stats.runs += 1;
    if (server.isHandshakeComplete() and client.isHandshakeComplete()) {
        stats.complete += 1;
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        if (server.hs.exportKeyingMaterial("EXPORTER-soak", "c", &a)) |_| {
            if (client.hs.exportKeyingMaterial("EXPORTER-soak", "c", &b)) |_| {
                if (!std.mem.eql(u8, &a, &b)) return error.ExportersDiffer;
            } else |_| {}
        } else |_| {}
    }
    stats.retried += @intFromBool(client.hs.retried);
    stats.bytes += t.side[0].read + t.side[1].read;
    if (!honest) {
        for (t.side) |s| stats.errors += @intFromBool(s.failed != null);
        return;
    }
    stats.honest += 1;
    // Let everything arrive. A side that closed early may leave the other waiting; that is all.
    var quiet: usize = 0;
    while (quiet < 3) : (quiet += 1) {
        inline for (.{ &server, &client }, 0..) |conn, me| {
            const s = &t.side[me];
            const other = &t.side[1 - me];
            const out = conn.pendingOutput();
            if (out.len != 0) quiet = 0;
            try other.wire.appendSlice(gpa, out);
            conn.outputSent(out.len);
            while (true) {
                const n = try conn.recv(s.wire.items);
                s.wire.replaceRangeAssumeCapacity(0, n, "");
                const before = s.read;
                try t.drain(conn, me);
                if (n == 0 and s.read == before) break;
            }
        }
    }
    for (t.side, 0..) |s, me| {
        const other = t.side[1 - me];
        if (s.read != other.written) return error.DataMissing;
        if (other.closed and !(if (me == 0) server.peerClosed() else client.peerClosed())) {
            // close_notify before the handshake is over is a failure for the peer, not an end.
            return error.CloseMissing;
        }
    }
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Usage;
    var seed = try std.fmt.parseInt(u64, args[1], 10);
    const end = tls.system.clock.now() + 1000 * try std.fmt.parseInt(u64, args[2], 10);
    const a = init.arena.allocator();
    var debug: std.heap.DebugAllocator(.{}) = .init;
    const gpa = debug.allocator();
    var roots: tls.trust.Bundle = .empty;
    try tls.trust.addRootsFromPem(a, &roots, chains.root, now);
    const creds = [_]tls.Credential{
        try .fromPem(a, chains.good ++ chains.intermediate, keys.p256_pkcs8),
        try .fromPem(a, chains.good_ed25519 ++ chains.intermediate, keys.ed25519),
    };
    var stats: Stats = .{};
    while (tls.system.clock.now() < end) : (seed += 1) {
        const which = creds[@intCast(seed / 2 % 2)..][0..1];
        const result = if (seed % 2 == 0) run(true, gpa, seed, which, &roots, &stats) else run(false, gpa, seed, which, &roots, &stats);
        result catch |e| {
            std.debug.print("seed {d}: {t}\n", .{ seed, e });
            return 1;
        };
    }
    if (debug.deinit() != .ok) return 1;
    std.debug.print("{any}\n", .{stats});
    return 0;
}
