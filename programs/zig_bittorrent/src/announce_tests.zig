//! Which addresses a tracker's URL may lead to. A server on this machine counts who comes;
//! redirects from a public address and names that resolve to a private one are in tools/interop.py.

const std = @import("std");
const bt = @import("zig_bittorrent");
const Announce = @import("announce.zig").Announce;
const testing = std.testing;
const net_policy = @import("http-sentinel").net_policy;

const Server = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    stopping: std.atomic.Value(bool) = .init(false),
    came: std.atomic.Value(u32) = .init(0),

    fn run(s: *Server) void {
        while (true) {
            const stream = s.listener.accept(s.io) catch return;
            defer stream.close(s.io);
            if (s.stopping.load(.acquire)) return;
            _ = s.came.fetchAdd(1, .monotonic);
            s.answer(stream) catch {};
        }
    }

    fn answer(s: *Server, stream: std.Io.net.Stream) !void {
        var in: [4096]u8 = undefined;
        var reader = stream.reader(s.io, &in);
        const line = try reader.interface.takeDelimiterInclusive('\n');
        const moved = std.mem.startsWith(u8, line, "GET /moved");
        while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
        var writer = stream.writer(s.io, &.{});
        if (moved) return writer.interface.writeAll("HTTP/1.1 302 Found\r\nLocation: /announce\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 25\r\nConnection: close\r\n\r\nd8:intervali60e5:peers0:e");
    }
};

fn announce(io: std.Io, url: []const u8, local: bool) !struct { bool, []const u8 } {
    const a: *Announce = try .start(testing.allocator, io, url, .{
        .hash = @splat(1),
        .peer_id = @splat('a'),
        .port = 1,
        .uploaded = 0,
        .downloaded = 0,
        .left = 0,
        .key = 0,
        .event = .none,
    }, &.{@splat(1)}, &.{.none}, local);
    defer a.deinit();
    try a.group.await(io);
    return .{ a.result != null, try testing.allocator.dupe(u8, a.why) };
}

test "a tracker on this machine or its network is asked only if the user allows it" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const any: std.Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);
    var server: Server = .{ .io = io, .listener = try any.listen(io, .{}) };
    defer server.listener.deinit(io);
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer {
        server.stopping.store(true, .release);
        if (server.listener.socket.address.connect(io, .{ .mode = .stream })) |c| c.close(io) else |_| {}
        thread.join();
    }
    const port = server.listener.socket.address.getPort();
    for ([_][]const u8{
        "127.0.0.1",          "localhost",         "localhost.",        "LOCALHOST",  "127.1",      "0.0.0.0",         "0",
        "2130706433",         "0x7f000001",        "0177.0.0.1",        "[::1]",      "[::]",       "%6cocalhost",     "127.0.0.%31",
        "[::ffff:127.0.0.1]", "[0:0:0:0:0:0:0:1]", "[::ffff:7f00:1]",   "10.0.0.1",   "172.16.0.1", "192.168.1.1",     "169.254.169.254",
        "[fe80::1]",          "[fd00::1]",         "[64:ff9b::7f00:1]", "100.64.0.1", "x.local",    "admin.localhost",
    }) |host| for ([_][]const u8{ "/announce", "/admin", "/announce/../admin", "/announceX" }) |path| {
        var buffer: [100]u8 = undefined;
        const url = try std.fmt.bufPrint(&buffer, "http://{s}:{d}{s}", .{ host, port, path });
        errdefer std.debug.print("{s}\n", .{url});
        const ok, const why = try announce(io, url, false);
        defer testing.allocator.free(why);
        try testing.expect(!ok);
        try testing.expectEqualStrings("not a public address", why);
    };
    try testing.expectEqual(0, server.came.load(.monotonic));

    for ([_][]const u8{ "/announce", "/moved" }, [_]u32{ 1, 3 }) |path, came| {
        var buffer: [100]u8 = undefined;
        const ok, const why = try announce(io, try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}{s}", .{ port, path }), true);
        defer testing.allocator.free(why);
        errdefer std.debug.print("{s}: {s}\n", .{ path, why });
        try testing.expect(ok);
        try testing.expectEqual(came, server.came.load(.monotonic));
    }
}

test "public addresses are the same ones to the DHT and to http_sentinel" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    const starts6 = [_][4]u8{ .{ 0x20, 1, 0, 0 }, .{ 0x20, 1, 1, 0xff }, .{ 0x20, 1, 2, 0 }, .{ 0x20, 1, 0x0d, 0xb8 }, .{ 0x20, 1, 0x0d, 0xb9 }, .{ 0x20, 2, 1, 1 }, .{ 0x3f, 0xff, 0x0f, 1 }, .{ 0x3f, 0xff, 0x10, 1 }, .{ 0, 0x64, 0xff, 0x9b }, .{ 0, 0, 0, 0 }, .{ 0xfe, 0x80, 0, 0 }, .{ 0xfd, 0, 0, 0 }, .{ 0x2a, 0, 0, 0 } };
    var public: usize = 0;
    // Every IPv4 network of 24 bits where some are special, and samples of the rest.
    for (0..1 << 24) |i| {
        const first: u8 = @intCast(i >> 16);
        if (std.mem.indexOfScalar(u8, &.{ 0, 10, 100, 127, 169, 172, 192, 198, 203, 224 }, first) == null and i % 257 != 0) continue;
        var a: bt.address.Address = .{ .ip4 = .{ .bytes = undefined, .port = 1 } };
        std.mem.writeInt(u32, &a.ip4.bytes, @as(u32, @intCast(i)) << 8 | 1, .big);
        const want = !net_policy.isSpecialPurpose(a);
        if (bt.address.isPublic(a) != want) return error.Different;
        public += @intFromBool(want);
    }
    try testing.expect(public > 300_000);
    for (0..200_000) |_| {
        var a: bt.address.Address = .{ .ip6 = .{ .bytes = undefined, .port = 1 } };
        r.bytes(&a.ip6.bytes);
        if (r.boolean()) a.ip6.bytes[0..4].* = starts6[r.uintLessThan(usize, starts6.len)];
        if (r.boolean()) @memset(a.ip6.bytes[4..10], 0);
        if (r.boolean()) a.ip6.bytes[10..12].* = if (r.boolean()) .{ 0, 0 } else .{ 0xff, 0xff };
        if (r.boolean()) a.ip6.bytes[12] = ([_]u8{ 10, 127, 8, 192 })[r.uintLessThan(usize, 4)];
        try testing.expectEqual(!net_policy.isSpecialPurpose(a), bt.address.isPublic(a));
    }
}
