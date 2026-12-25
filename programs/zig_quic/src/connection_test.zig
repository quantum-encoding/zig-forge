//! Whole connections over the virtual network of sim.zig.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const testing = std.testing;
const Sim = sim.Sim;

/// Drives a simulation where the server echoes every stream and the client checks the echo.
const Echo = struct {
    s: *Sim,
    client_connected: bool = false,
    server_connected: bool = false,
    client_closed: ?quic.connection.Closed = null,
    server_closed: ?quic.connection.Closed = null,
    /// Per client stream: bytes got back, and whether it ended.
    got: std.AutoHashMapUnmanaged(u64, Got) = .empty,
    ended: usize = 0,

    const Got = struct { hash: std.crypto.hash.sha2.Sha256 = .init(.{}), len: u64 = 0 };

    fn deinit(e: *Echo) void {
        e.got.deinit(testing.allocator);
    }

    fn events(e: *Echo) !void {
        var buf: [16 * 1024]u8 = undefined;
        while (e.s.server.nextEvent()) |x| switch (x.event) {
            .connected => e.server_connected = true,
            .closed => |c| e.server_closed = c,
            .readable => |id| while (true) switch (try x.connection.read(id, &buf)) {
                .data => |n| {
                    if (n == 0) break;
                    if (quic.stream.direction(id) == .bidi) {
                        try testing.expectEqual(n, try x.connection.write(id, buf[0..n]));
                    }
                },
                .end => {
                    if (quic.stream.direction(id) == .bidi) try x.connection.finishStream(id);
                    break;
                },
                .reset => break,
            },
            else => {},
        };
        while (e.s.client.nextEvent()) |ev| switch (ev) {
            .connected => e.client_connected = true,
            .closed => |c| e.client_closed = c,
            .readable => |id| while (true) switch (try e.s.client.read(id, &buf)) {
                .data => |n| {
                    if (n == 0) break;
                    const g = try e.got.getOrPutValue(testing.allocator, id, .{});
                    g.value_ptr.hash.update(buf[0..n]);
                    g.value_ptr.len += n;
                },
                .end => {
                    e.ended += 1;
                    break;
                },
                .reset => break,
            },
            else => {},
        };
    }

    fn connect(e: *Echo) !void {
        while (!(e.client_connected and e.server_connected)) {
            if (e.client_closed) |c| {
                std.debug.print("client closed: {t} {x} {s}\n", .{ c.reason, c.code, c.text() });
                return error.ConnectionClosed;
            }
            try testing.expect(try e.s.step());
            try e.events();
        }
    }

    fn sendAll(e: *Echo, count: usize, size: usize) !void {
        const data = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(data);
        var want: std.AutoHashMapUnmanaged(u64, [32]u8) = .empty;
        defer want.deinit(testing.allocator);
        const already = e.ended;
        for (0..count) |_| {
            const id = try e.s.client.open(.bidi);
            e.s.prng.random().bytes(data);
            try testing.expectEqual(size, try e.s.client.write(id, data));
            try e.s.client.finishStream(id);
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &h, .{});
            try want.put(testing.allocator, id, h);
        }
        while (e.ended < already + count) {
            if (e.client_closed) |c| {
                std.debug.print("client closed: {t} {x} {s}\n", .{ c.reason, c.code, c.text() });
                return error.ConnectionClosed;
            }
            try testing.expect(try e.s.step());
            try e.events();
        }
        var it = want.iterator();
        while (it.next()) |w| {
            const g = e.got.getPtr(w.key_ptr.*) orelse {
                try testing.expectEqual(0, size);
                continue;
            };
            try testing.expectEqual(size, g.len);
            try testing.expectEqualSlices(u8, w.value_ptr, &g.hash.finalResult());
        }
    }

    fn until(e: *Echo, comptime done: fn (*Echo) bool) !void {
        while (!done(e)) {
            try testing.expect(try e.s.step());
            try e.events();
        }
    }
};

test "handshake and echo on a clean link" {
    const s = try Sim.create(testing.allocator, .{});
    defer s.destroy();
    var e: Echo = .{ .s = s };
    defer e.deinit();
    const start = s.now;
    try e.connect();
    // One round trip each way for the server's flight and the client's Finished.
    try testing.expectEqual(3 * s.link.delay_us, s.now - start);
    try testing.expectEqualStrings("test", s.client.alpn().?);
    try testing.expectEqualStrings("test", s.accepted().alpn().?);
    try e.sendAll(10, 50_000);
    try testing.expect(s.client.isConfirmed());
}

test "every cipher suite carries data" {
    for ([_]quic.tls.CipherSuite{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 }) |suite| {
        const s = try Sim.create(testing.allocator, .{ .suites = &.{suite} });
        defer s.destroy();
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.connect();
        try e.sendAll(2, 20_000);
    }
}

test "loss, reordering, duplication and jitter: every byte arrives, over many seeds" {
    for (0..60) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const s = try Sim.create(testing.allocator, .{
            .seed = seed,
            .link = .{ .loss = 100, .duplicate = 50, .reorder = 100, .jitter_us = 5_000 },
        });
        defer s.destroy();
        var e: Echo = .{ .s = s };
        defer e.deinit();
        try e.connect();
        try e.sendAll(5, 60_000);
        try testing.expect(s.dropped > 0);
    }
}
