// What the connection threads share, used by many threads at a time.

const std = @import("std");
const hs = @import("http-sentinel");
const gcp_auth = @import("gcp-auth");
const gcp = @import("gcp.zig");
const oidc = @import("oidc.zig");
const net = std.Io.net;
const testing = std.testing;

const thread_count = 8;

/// An Io for which every name is this server. It gives out tokens that have ended already, and
/// says 200 to a request that has one of them whole.
const Google = struct {
    var real: std.Io = undefined;
    var vtable: std.Io.VTable = undefined;
    var listener: net.Server = undefined;
    var given = std.atomic.Value(u32).init(0);
    var refuse = std.atomic.Value(bool).init(false);
    var stop = std.atomic.Value(bool).init(false);

    fn start(io: std.Io) !std.Io {
        real = io;
        vtable = io.vtable.*;
        vtable.netLookup = lookup;
        vtable.netConnectIp = connect;
        listener = try (try net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{ .kernel_backlog = 256 });
        given.store(0, .monotonic);
        refuse.store(false, .monotonic);
        stop.store(false, .monotonic);
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn lookup(_: ?*anyopaque, name: net.HostName, queue: *std.Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
        defer queue.close(real);
        queue.putOneUncancelable(real, .{ .address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = options.port } } }) catch return;
        queue.putOneUncancelable(real, .{ .canonical_name = name }) catch return;
    }

    fn connect(userdata: ?*anyopaque, _: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
        return real.vtable.netConnectIp(userdata, &listener.socket.address, options);
    }

    fn serve() void {
        while (true) {
            const stream = listener.accept(real) catch return;
            defer stream.close(real);
            if (stop.load(.acquire)) return;
            answer(stream) catch {};
        }
    }

    fn answer(stream: net.Stream) !void {
        var in: [4096]u8 = undefined;
        var out: [512]u8 = undefined;
        var reader = stream.reader(real, &in);
        var writer = stream.writer(real, &out);
        var for_token = false;
        var whole = false;
        while (true) {
            const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            if (std.mem.startsWith(u8, line, "GET /computeMetadata/")) for_token = true;
            const name = "authorization: Bearer ";
            if (std.ascii.startsWithIgnoreCase(line, name)) whole = isToken(line[name.len..]);
        }
        var buf: [256]u8 = undefined;
        const body = if (for_token) blk: {
            const n = given.fetchAdd(1, .monotonic);
            const c: u8 = 'a' + @as(u8, @intCast(n % 26));
            const text: [100]u8 = @splat(c);
            break :blk try std.fmt.bufPrint(&buf, "{{\"access_token\":\"{s}\",\"expires_in\":0}}", .{&text});
        } else "";
        const status = if (for_token and refuse.load(.monotonic)) "500 No" else if (for_token or whole) "200 OK" else "401 No";
        try writer.interface.print("HTTP/1.1 {s}\r\nMetadata-Flavor: Google\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body });
        try writer.interface.flush();
    }

    fn isToken(text: []const u8) bool {
        return text.len == 100 and text[0] >= 'a' and text[0] <= 'z' and std.mem.allEqual(u8, text, text[0]);
    }

    fn finish(thread: std.Thread) void {
        stop.store(true, .release);
        if (listener.socket.address.connect(real, .{ .mode = .stream })) |s| s.close(real) else |_| {}
        thread.join();
        listener.deinit(real);
    }
};

fn askOften(ctx: *gcp.GcpContext, good: *std.atomic.Value(u32)) void {
    for (0..25) |i| {
        var response = (if (i % 5 == 0) ctx.patchFresh("http://api.test/x", "{}") else ctx.get("http://api.test/x")) catch continue;
        defer response.deinit();
        if (response.status == .ok) _ = good.fetchAdd(1, .monotonic);
    }
}

test "threads that renew the token under each other's hands each send a whole one" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = try Google.start(threaded.io());
    const server = try std.Thread.spawn(.{}, Google.serve, .{});
    defer Google.finish(server);

    var ctx: gcp.GcpContext = .{
        .allocator = testing.allocator,
        .clients = .initWithIo(testing.allocator, io, .{}),
        .provider = .{ .metadata = .init(testing.allocator) },
        .project_id = "test-project",
    };
    defer ctx.deinit();

    var good = std.atomic.Value(u32).init(0);
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, askOften, .{ &ctx, &good });
    for (threads) |t| t.join();
    try testing.expectEqual(thread_count * 25, good.load(.monotonic));
    try testing.expectEqual(thread_count * 25, Google.given.load(.monotonic));

    // Without a token the others do not each ask again.
    Google.refuse.store(true, .monotonic);
    try testing.expectError(error.MetadataUnavailable, ctx.get("http://api.test/x"));
    const asked = Google.given.load(.monotonic);
    try testing.expectError(error.TokenUnavailable, ctx.get("http://api.test/x"));
    try testing.expectEqual(asked, Google.given.load(.monotonic));
    ctx.failed_at = 0;
    Google.refuse.store(false, .monotonic);
    var response = try ctx.get("http://api.test/x");
    response.deinit();
}

/// An issuer whose keys' names tell which fetch they are from.
const Issuer = struct {
    var fetches: u32 = 0;
    var down = false;

    fn fetch(_: std.mem.Allocator, _: *hs.HttpClient, _: []const u8, now: i64) anyerror!oidc.JwksCache {
        fetches += 1;
        if (down) return error.JwksFetchFailed;
        var cache: oidc.JwksCache = .{ .count = oidc.MAX_JWKS_KEYS, .fetched_at = now };
        for (&cache.keys) |*k| k.* = .{ .kid = @splat(@truncate(fetches)), .kid_len = 128 };
        return cache;
    }
};

fn lookOften(source: *oidc.KeySource, clients: *hs.ClientPool, torn: *std.atomic.Value(u32)) void {
    for (0..500) |i| {
        const keys = source.current(testing.allocator, clients, @intCast(i * 100_000), null) catch continue;
        for (&keys.keys) |*k| {
            if (std.mem.allEqual(u8, &k.kid, keys.keys[0].kid[0])) continue;
            _ = torn.fetchAdd(1, .monotonic);
            break;
        }
    }
}

test "an issuer's keys are of one fetch, and it is not asked for every unknown key" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var clients: hs.ClientPool = .initWithIo(testing.allocator, threaded.io(), .{});
    defer clients.deinit();
    Issuer.fetches = 0;
    var source: oidc.KeySource = .{ .url = "", .fetch = Issuer.fetch };

    var torn = std.atomic.Value(u32).init(0);
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, lookOften, .{ &source, &clients, &torn });
    for (threads) |t| t.join();
    try testing.expectEqual(0, torn.load(.monotonic));

    Issuer.fetches = 0;
    source = .{ .url = "", .fetch = Issuer.fetch };
    const unknown = "eyJhbGciOiJSUzI1NiIsImtpZCI6Im5vbmUifQ.e30.AA";
    for ([_]struct { i64, u32 }{ .{ 1000, 1 }, .{ 1001, 1 }, .{ 1059, 1 }, .{ 1060, 2 }, .{ 1119, 2 }, .{ 1120, 3 } }) |step| {
        try testing.expectError(error.KeyNotFound, source.verify(testing.allocator, &clients, unknown, step[0]));
        try testing.expectEqual(step[1], Issuer.fetches);
    }

    // An issuer that does not answer leaves the keys that are there, for a day.
    Issuer.down = true;
    defer Issuer.down = false;
    try testing.expectError(error.JwksFetchFailed, source.verify(testing.allocator, &clients, unknown, 1180));
    _ = try source.current(testing.allocator, &clients, 1181, null);
    for ([_]struct { i64, u32 }{ .{ 90_000, 5 }, .{ 90_004, 5 }, .{ 90_005, 6 } }) |step| {
        try testing.expectError(error.JwksFetchFailed, source.current(testing.allocator, &clients, step[0], null));
        try testing.expectEqual(step[1], Issuer.fetches);
    }
}
