//! gRPC with a peer in memory: our client and server with each other, and each of them with a
//! peer that speaks bare HTTP/2 and says what the real ones do not. Interoperation with
//! grpc-go is tools/grpc_interop.sh.

const std = @import("std");
const grpc = @import("grpc");
const http2 = @import("http2");
const pb = @import("protobuf");
const guard = @import("guard.zig");
const t = @import("protos").@"interop.proto";
const Service = @import("interop-service").Service;
const testing = std.testing;
const S = t.TestService;
const Field = http2.Field;

var time_ms: u64 = 1000;
fn now(_: ?*anyopaque) u64 {
    return time_ms;
}
const clock: http2.Clock = .{ .nowFn = now };

var service: Service = .{};
const routes = service.routes();

/// The client's end of a wire to a server that runs whenever the client waits. When neither
/// has anything to say the time passes.
const Wire = struct {
    server: *grpc.Server,
    /// Cuts what passes into pieces of random length.
    random: ?std.Random = null,
    closed: bool = false,

    fn stream(w: *Wire) grpc.Stream {
        return .{ .context = w, .vtable = &.{ .read = read, .write = write } };
    }
    fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!usize {
        const w: *Wire = @ptrCast(@alignCast(context));
        var rest = bytes;
        while (rest.len > 0) {
            const n = if (w.random) |r| r.intRangeAtMost(usize, 1, @min(rest.len, 3000)) else rest.len;
            w.server.receive(rest[0..n]) catch return error.WriteFailed;
            rest = rest[n..];
        }
        return bytes.len;
    }
    fn read(context: *anyopaque, buf: []u8, wait_ms: ?u64) error{ Timeout, ReadFailed }!usize {
        const w: *Wire = @ptrCast(@alignCast(context));
        while (true) {
            const out = w.server.channel.pendingOutput() catch return error.ReadFailed;
            if (out.len > 0) {
                const n = @min(out.len, if (w.random) |r| r.intRangeAtMost(usize, 1, buf.len) else buf.len);
                @memcpy(buf[0..n], out[0..n]);
                w.server.channel.outputSent(n);
                w.server.run() catch return error.ReadFailed;
                return n;
            }
            if (w.closed or w.server.isDone()) return 0;
            const next = w.server.nextTime();
            if (wait_ms) |ms| if (time_ms + ms < next) {
                time_ms += ms;
                return error.Timeout;
            };
            time_ms = @max(time_ms, next);
            w.server.run() catch return error.ReadFailed;
        }
    }
};

const Pair = struct {
    server: grpc.Server,
    wire: Wire,
    client: grpc.Client,
    arena: std.heap.ArenaAllocator,

    fn init(p: *Pair, gpa: std.mem.Allocator, so: grpc.server.Options, co: grpc.ChannelOptions) !void {
        p.server = try .init(gpa, &routes, so, clock);
        errdefer p.server.deinit();
        p.wire = .{ .server = &p.server };
        p.client = try .init(gpa, p.wire.stream(), .{ .authority = "test", .channel = co }, clock);
        p.arena = .init(gpa);
    }
    fn deinit(p: *Pair) void {
        p.client.deinit();
        p.server.deinit();
        p.arena.deinit();
    }
};

fn body(n: usize) *const t.Payload {
    const S1 = struct {
        var zeros: [1 << 20]u8 = @splat(0);
        var p: t.Payload = .{};
    };
    S1.p = .{ .body = S1.zeros[0..n] };
    return &S1.p;
}

fn conversation(p: *Pair) !void {
    const arena = p.arena.allocator();
    const r = try p.client.unary(S.UnaryCall, arena, .{ .response_size = 314159, .payload = body(271828) }, .{});
    try testing.expectEqual(314159, r.payload.?.body.len);
    var a = try p.client.start(S.FullDuplexCall, .{});
    defer a.close();
    var b = try p.client.start(S.StreamingInputCall, .{});
    defer b.close();
    // Of each pair the second comes later, and so before the next pair.
    for ([_]usize{ 27182, 0, 90000 }, [_]usize{ 5, 27182, 5 }) |n, m| {
        try a.send(.{ .payload = body(n), .response_parameters = &.{ .{ .size = 5 }, .{ .size = @intCast(n), .interval_us = 2000 } } });
        try b.send(.{ .payload = body(n) });
        try testing.expectEqual(m, (try a.receive(arena)).?.payload.?.body.len);
    }
    try testing.expectEqual(117182, (try b.only(arena)).aggregated_payload_size);
    try a.endSend();
    for ([_]usize{ 0, 5, 90000 }) |m| try testing.expectEqual(m, (try a.receive(arena)).?.payload.?.body.len);
    try testing.expectEqual(null, try a.receive(arena));
}

test "client and server, whole and in random pieces" {
    var prng: std.Random.DefaultPrng = .init(5);
    for (0..12) |i| {
        var p: Pair = undefined;
        try p.init(testing.allocator, .{}, .{});
        defer p.deinit();
        if (i > 0) p.wire.random = prng.random();
        try conversation(&p);
        try testing.expectEqual(0, p.server.channel.received);
        try testing.expectEqual(0, p.client.channel.received);
    }
}

test "each allocation failing in turn" {
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const ok = blk: {
            var p: Pair = undefined;
            p.init(failing.allocator(), .{}, .{}) catch break :blk false;
            defer p.deinit();
            const arena = p.arena.allocator();
            var call = p.client.start(S.FullDuplexCall, .{ .metadata = &.{.{ .name = "x-grpc-test-echo-initial", .value = "v" }} }) catch break :blk false;
            defer call.close();
            call.send(.{ .payload = body(10), .response_parameters = &.{.{ .size = 5 }} }) catch break :blk false;
            _ = call.receive(arena) catch break :blk false;
            call.endSend() catch break :blk false;
            _ = call.receive(arena) catch break :blk false;
            break :blk true;
        };
        if (!failing.has_induced_failure) return testing.expect(ok);
    }
}

test "deadlines: the client's clock, the server's, and time between responses" {
    var p: Pair = undefined;
    try p.init(testing.allocator, .{}, .{});
    defer p.deinit();
    const arena = p.arena.allocator();
    var call = try p.client.start(S.FullDuplexCall, .{ .timeout_ms = 50 });
    defer call.close();
    const begin = time_ms;
    try call.send(.{ .response_parameters = &.{ .{ .size = 1, .interval_us = 20_000 }, .{ .size = 1, .interval_us = 60_000_000 } } });
    _ = try call.receive(arena);
    try testing.expectEqual(begin + 20, time_ms);
    try testing.expectError(error.CallFailed, call.receive(arena));
    try testing.expectEqual(.deadline_exceeded, call.status().?.code);
    try testing.expectEqual(begin + 50, time_ms);
    // The server has ended it as well, though nobody told it to.
    try p.server.run();
    try testing.expect(p.server.channel.calls.items.len == 0 or p.server.channel.calls.items[0].status.?.code == .deadline_exceeded);
}

test "a silent connection: a sign of life is asked for, and one without calls is closed" {
    var p: Pair = undefined;
    try p.init(testing.allocator, .{ .keepalive_ms = 100, .idle_ms = 1000 }, .{});
    defer p.deinit();
    const arena = p.arena.allocator();
    _ = try p.client.unary(S.EmptyCall, arena, .{}, .{});
    const begin = time_ms;
    // The client answers PING while it waits here, so the connection lasts until it is idle.
    var open = try p.client.start(S.FullDuplexCall, .{ .timeout_ms = 5000 });
    try testing.expectError(error.CallFailed, open.receive(arena));
    try testing.expectEqual(begin + 5000, time_ms);
    open.close();
    // Now nothing answers.
    const from = time_ms;
    while (!p.server.isDone()) {
        time_ms = @max(time_ms, p.server.nextTime());
        try p.server.run();
        p.server.channel.outputSent((try p.server.channel.pendingOutput()).len);
    }
    try testing.expect(time_ms - from <= 200);
}

test "a client that does not read: memory stays bounded" {
    var p: Pair = undefined;
    try p.init(testing.allocator, .{}, .{ .http2 = .{ .stream_window = 65535 } });
    defer p.deinit();
    var call = try p.client.start(S.FullDuplexCall, .{});
    defer call.close();
    // 40 requests for 1 MiB each, and not one response taken, so that no room is given back.
    for (0..40) |_| {
        try call.raw.send(t.StreamingOutputCallRequest{ .payload = body(100_000), .response_parameters = &.{.{ .size = 1 << 20 }} });
        while (true) {
            const out = try p.client.channel.pendingOutput();
            if (out.len == 0) break;
            try p.server.receive(out);
            p.client.channel.outputSent(out.len);
        }
        const answers = try p.server.channel.pendingOutput();
        try p.client.channel.receive(answers);
        p.server.channel.outputSent(answers.len);
        try p.server.run();
    }
    const c = p.server.channel.calls.items[0];
    try testing.expect(c.queued() > 1 << 20);
    try testing.expect(c.queued() <= (1 << 20) + (1 << 20) + 64);
    try testing.expect(c.in.capacity <= 1 << 20);
    try testing.expect(call.raw.queued() > 1 << 20); // the rest waits where it came from
}

test "a client that begins calls and does not read how they end is given up" {
    for ([_]bool{ true, false }) |reads| {
        var s: grpc.Server = try .init(testing.allocator, &routes, .{ .max_unsent = 100_000 }, clock);
        defer s.deinit();
        var c: http2.Connection = try .init(testing.allocator, .client, .{}, clock);
        defer c.deinit();
        var most: usize = 0;
        for (0..20_000) |_| {
            _ = try c.open(with(2, .{ .name = ":path", .value = "/x" }), true);
            try s.receive(c.pendingOutput());
            c.outputSent(c.pendingOutput().len);
            if (s.isDone()) break;
            const out = try s.channel.pendingOutput();
            // It knows, and does as if it had read nothing.
            const new = out[if (reads) 0 else most..];
            var rest = new;
            while (rest.len > 0) rest = rest[(try c.receive(rest)).consumed..];
            most = @max(most, out.len);
            if (reads) s.channel.outputSent(out.len);
        }
        try testing.expectEqual(!reads, s.isDone());
        // Beyond it only what the calls then open say as they end.
        try testing.expect(most <= 101_000);
        try testing.expectEqual(0, (try s.channel.pendingOutput()).len);
        if (reads) continue;
        // Nothing it says is heard any more.
        _ = try c.open(with(2, .{ .name = ":path", .value = "/x" }), true);
        try s.receive(c.pendingOutput());
        try testing.expectEqual(0, (try s.channel.pendingOutput()).len);
        try testing.expectEqual(0, s.channel.calls.items.len);
    }
}

/// Counts what is held.
const Held = struct {
    now: usize = 0,

    fn allocator(h: *Held) std.mem.Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const h: *Held = @ptrCast(@alignCast(ctx));
        const p = testing.allocator.rawAlloc(n, a, ra) orelse return null;
        h.now += n;
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const h: *Held = @ptrCast(@alignCast(ctx));
        if (!testing.allocator.rawResize(m, a, n, ra)) return false;
        h.now = h.now - m.len + n;
        return true;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const h: *Held = @ptrCast(@alignCast(ctx));
        h.now -= m.len;
        testing.allocator.rawFree(m, a, ra);
    }
};

test "open calls that wait hold little, whatever they sent before" {
    var held: Held = .{};
    var s: grpc.Server = try .init(held.allocator(), &routes, .{}, clock);
    defer s.deinit();
    var ch: grpc.Channel = try .init(testing.allocator, .client, .{}, clock);
    defer ch.deinit();
    const Go = struct {
        fn go(c: *grpc.Channel, to: *grpc.Server) !void {
            while (true) {
                const a = try c.pendingOutput();
                try to.receive(a);
                c.outputSent(a.len);
                const b = try to.channel.pendingOutput();
                if (a.len == 0 and b.len == 0) return;
                try c.receive(b);
                to.channel.outputSent(b.len);
            }
        }
    };
    const before = held.now;
    // Requests of 1 MiB, answered with nothing or with 1 MiB, and the calls stay open.
    for (0..40) |i| {
        const c = try ch.open(.{ .authority = "x" }, S.FullDuplexCall.path, &.{}, null);
        const size: t.ResponseParameters = .{ .size = 1 << 20 };
        try c.send(t.StreamingOutputCallRequest{ .payload = body(1 << 20), .response_parameters = if (i % 2 == 0) &.{} else &.{size} });
        try Go.go(&ch, &s);
        while (try c.take()) |_| {}
        try Go.go(&ch, &s);
    }
    try testing.expectEqual(40, s.channel.calls.items.len);
    try testing.expect(held.now - before < 40 * (300 << 10));

    // A unary request whose end does not come is held as it came, and counted.
    const unary_before = held.now;
    const c = try ch.open(.{ .authority = "x" }, S.UnaryCall.path, &.{}, null);
    try c.send(t.SimpleRequest{ .payload = body(100_000) });
    try Go.go(&ch, &s);
    try testing.expectEqual(100_013, s.channel.received);
    try testing.expect(held.now - unary_before < 300_000);
    c.endSend();
    try Go.go(&ch, &s);
    try testing.expectEqual(.ok, c.status.?.code);
    try testing.expectEqual(0, s.channel.received);
}

test "a long message and a part of the next" {
    var s: grpc.Channel = try .init(testing.allocator, .server, .{ .http2 = .{ .stream_window = 1 << 20 } }, clock);
    defer s.deinit();
    var p: Peer = try .init(.client);
    defer p.deinit();
    // The server's settings first, for the size of the window.
    try exchangeChannel(&p, &s);
    const id = try p.http.open(&good, false);
    var long: [5 + 200_000]u8 = @splat(7);
    long[0..5].* = .{ 0, 0, 3, 0x0d, 0x40 };
    _ = try p.http.sendData(id, &long, false);
    _ = try p.http.sendData(id, "\x00\x00\x00\x00\x03a", false);
    try exchangeChannel(&p, &s);
    const c = s.accept().?;
    try testing.expectEqual(200_000, (try c.take()).?.len);
    try testing.expectEqual(null, try c.take());
    try testing.expect(c.in.capacity < 1000);
    _ = try p.http.sendData(id, "bc", true);
    try exchangeChannel(&p, &s);
    try testing.expectEqualStrings("abc", (try c.take()).?);
}

fn exchangeChannel(p: *Peer, s: *grpc.Channel) !void {
    while (true) {
        const a = p.http.pendingOutput();
        try s.receive(a);
        p.http.outputSent(a.len);
        const b = try s.pendingOutput();
        if (a.len == 0 and b.len == 0) return;
        try p.on(b);
        s.outputSent(b.len);
    }
}

test "TLS: a record that comes in drops does not hold up its reader" {
    // What `Secure` asks of a connection; a record is 5 octets, for 1.
    const Tls = struct {
        buf: [5]u8 = undefined,
        n: usize = 0,
        pub fn read(x: *@This(), out: []u8) error{Bad}!usize {
            if (x.n < 5) return 0;
            x.n = 0;
            out[0] = x.buf[4];
            return 1;
        }
        pub fn write(_: *@This(), bytes: []const u8) error{Bad}!usize {
            return bytes.len;
        }
        pub fn peerClosed(_: *@This()) bool {
            return false;
        }
        pub fn pendingOutput(_: *@This()) []const u8 {
            return "";
        }
        pub fn outputSent(_: *@This(), _: usize) void {}
        pub fn recvBuffer(x: *@This()) []u8 {
            return x.buf[x.n..];
        }
        pub fn received(x: *@This(), n: usize) error{Bad}!void {
            x.n += n;
        }
        pub fn close(_: *@This()) void {}
    };
    const Drops = struct {
        fn read(_: *anyopaque, buf: []u8, _: ?u64) error{ Timeout, ReadFailed }!usize {
            buf[0] = 'x';
            return 1;
        }
        fn write(_: *anyopaque, bytes: []const u8) error{WriteFailed}!usize {
            return bytes.len;
        }
    };
    var tls: Tls = .{};
    var secure: grpc.Secure(Tls) = .{ .tls = &tls, .under = .{ .context = &tls, .vtable = &.{ .read = Drops.read, .write = Drops.write } } };
    var buf: [10]u8 = undefined;
    for (0..4) |_| try testing.expectError(error.Timeout, secure.stream().read(&buf, null));
    try testing.expectEqual(1, try secure.stream().read(&buf, null));
}

/// Answers each request at once with 1 MiB.
const Eager = struct {
    pub fn init(_: *Service, _: *grpc.server.Call(S.FullDuplexCall)) anyerror!Eager {
        return .{};
    }
    pub fn message(_: *Eager, call: *grpc.server.Call(S.FullDuplexCall), _: t.StreamingOutputCallRequest) anyerror!void {
        try call.send(.{ .payload = body(1 << 20) });
    }
};

test "a request that was answered at once gives its memory back, though nobody reads the answer" {
    var held: Held = .{};
    const eager = [_]grpc.Route{grpc.streaming(S.FullDuplexCall, Eager, &service)};
    var s: grpc.Server = try .init(held.allocator(), &eager, .{}, clock);
    defer s.deinit();
    // Its windows stay as they are.
    var http: http2.Connection = try .init(testing.allocator, .client, .{ .stream_window = 1 }, clock);
    defer http.deinit();
    const before = held.now;
    const long = try testing.allocator.alloc(u8, 5 + 4 + (1 << 20));
    defer testing.allocator.free(long);
    @memset(long, 0);
    // An unknown field (15) of 1 MiB.
    long[0..9].* = .{ 0, 0, 0x10, 0, 4, 0x7a, 0x80, 0x80, 0x40 };
    for (0..20) |_| {
        const id = try http.open(with(2, .{ .name = ":path", .value = S.FullDuplexCall.path }), false);
        var at: usize = 0;
        while (true) {
            at += try http.sendData(id, long[at..], false);
            const a = http.pendingOutput();
            try s.receive(a);
            // At once: nothing more may come.
            if (s.channel.received == 0) for (s.channel.calls.items) |c| try testing.expect(c.in.capacity <= 64 << 10);
            http.outputSent(a.len);
            const b = try s.channel.pendingOutput();
            if (a.len == 0 and b.len == 0) break;
            var rest = b;
            while (rest.len > 0) rest = rest[(try http.receive(rest)).consumed..];
            s.channel.outputSent(b.len);
        }
        try testing.expectEqual(long.len, at);
    }
    try testing.expectEqual(0, s.channel.received);
    var out: usize = 0;
    for (s.channel.calls.items) |c| {
        try testing.expect(c.in.capacity <= 64 << 10);
        try testing.expect(c.queued() >= 1 << 20);
        out += c.out.capacity;
    }
    try testing.expect(held.now - before - out < 20 * (100 << 10) + (1 << 20));
}

test "a client whose caller takes one message, or cancels, keeps no more than is there" {
    var p: Pair = undefined;
    try p.init(testing.allocator, .{}, .{});
    defer p.deinit();
    const arena = p.arena.allocator();
    var a = try p.client.start(S.FullDuplexCall, .{});
    defer a.close();
    try a.send(.{ .response_parameters = &.{.{ .size = 1 << 20 }} });
    try testing.expectEqual(1 << 20, (try a.receive(arena)).?.payload.?.body.len);
    try testing.expect(a.raw.in.capacity <= 64 << 10);
    var b = try p.client.start(S.FullDuplexCall, .{});
    defer b.close();
    try b.raw.send(t.StreamingOutputCallRequest{ .payload = body(1 << 20) });
    try b.cancel();
    try testing.expectEqual(0, b.raw.out.capacity);
}

const Endless = struct {
    pub fn init(_: *Service, call: *grpc.server.Call(S.FullDuplexCall)) anyerror!Endless {
        call.ready_at = 0;
        return .{};
    }
    pub fn ready(_: *Endless, call: *grpc.server.Call(S.FullDuplexCall)) anyerror!void {
        call.ready_at = 0;
        try call.send(.{ .payload = body(10_000) });
    }
};

/// A client with the largest windows there are, that takes everything it is sent, or nothing.
const Greedy = struct {
    http: http2.Connection,
    sent: usize = 0,
    takes: bool = true,
    stop: std.atomic.Value(bool) = .init(false),
    call: u31 = 0,
    server: *grpc.Server,
    /// Before the call was over.
    heard_stop: bool = false,

    fn stream(g: *Greedy) grpc.Stream {
        return .{ .context = g, .vtable = &.{ .read = read, .write = write } };
    }
    fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!usize {
        const g: *Greedy = @ptrCast(@alignCast(context));
        if (!g.takes) return 0;
        g.sent += bytes.len;
        // Without this a server that never listens would not end.
        return if (g.sent > 64 << 20) error.WriteFailed else bytes.len;
    }
    fn read(context: *anyopaque, buf: []u8, wait_ms: ?u64) error{ Timeout, ReadFailed }!usize {
        const g: *Greedy = @ptrCast(@alignCast(context));
        if (g.sent > 200_000) g.stop.store(true, .release);
        if (g.sent > 2_000_000 and g.call != 0) {
            g.heard_stop = g.server.channel.http.goaway_sent != null;
            g.http.reset(g.call, .cancel) catch return error.ReadFailed;
            g.call = 0;
        }
        const out = g.http.pendingOutput();
        if (out.len == 0) {
            time_ms += wait_ms orelse return 0;
            return error.Timeout;
        }
        const n = @min(out.len, buf.len);
        @memcpy(buf[0..n], out[0..n]);
        g.http.outputSent(n);
        return n;
    }
};

test "a server that always has more to send hears the client and stops when told" {
    const endless = [_]grpc.Route{grpc.streaming(S.FullDuplexCall, Endless, &service)};
    for ([_]bool{ true, false }) |takes| {
        var s: grpc.Server = try .init(testing.allocator, &endless, .{}, clock);
        defer s.deinit();
        const most = std.math.maxInt(u31);
        var g: Greedy = .{ .http = try .init(testing.allocator, .client, .{ .stream_window = most, .connection_window = most }, clock), .takes = takes, .server = &s };
        defer g.http.deinit();
        g.call = try g.http.open(with(2, .{ .name = ":path", .value = S.FullDuplexCall.path }), false);
        const begin = time_ms;
        if (takes) {
            try s.serve(g.stream(), &g.stop);
            try testing.expect(g.sent < 8 << 20);
            try testing.expect(g.heard_stop);
            try testing.expectEqual(0, s.channel.calls.items.len);
        } else {
            // Nothing is taken: that has an end too.
            try testing.expectError(error.WriteFailed, s.serve(g.stream(), &g.stop));
            try testing.expect(time_ms - begin >= 60_000 and time_ms - begin < 61_000);
        }
    }
}

test "TLS: what a slow peer has not taken goes out later, in order" {
    const Tls = struct {
        out: std.ArrayList(u8) = .empty,
        pub fn read(_: *@This(), _: []u8) error{Bad}!usize {
            return 0;
        }
        pub fn write(x: *@This(), bytes: []const u8) error{ OutOfMemory, Bad }!usize {
            const n = @min(bytes.len, 7);
            try x.out.appendSlice(testing.allocator, bytes[0..n]);
            return n;
        }
        pub fn peerClosed(_: *@This()) bool {
            return false;
        }
        pub fn pendingOutput(x: *@This()) []const u8 {
            return x.out.items;
        }
        pub fn outputSent(x: *@This(), n: usize) void {
            x.out.replaceRangeAssumeCapacity(0, n, "");
        }
        pub fn recvBuffer(_: *@This()) []u8 {
            return &.{};
        }
        pub fn received(_: *@This(), _: usize) error{Bad}!void {}
        pub fn close(_: *@This()) void {}
    };
    const Slow = struct {
        got: std.ArrayList(u8) = .empty,
        turn: usize = 0,
        fn read(_: *anyopaque, _: []u8, _: ?u64) error{ Timeout, ReadFailed }!usize {
            return error.Timeout;
        }
        fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!usize {
            const x: *@This() = @ptrCast(@alignCast(context));
            x.turn += 1;
            const n = @min(bytes.len, x.turn % 3);
            x.got.appendSlice(testing.allocator, bytes[0..n]) catch return error.WriteFailed;
            return n;
        }
    };
    var tls: Tls = .{};
    defer tls.out.deinit(testing.allocator);
    var slow: Slow = .{};
    defer slow.got.deinit(testing.allocator);
    var secure: grpc.Secure(Tls) = .{ .tls = &tls, .under = .{ .context = &slow, .vtable = &.{ .read = Slow.read, .write = Slow.write } } };
    const text = "what a slow peer has not taken goes out later";
    var rest: []const u8 = text;
    while (rest.len > 0) rest = rest[try secure.stream().write(rest)..];
    try testing.expect(secure.stream().unsent());
    while (secure.stream().unsent()) _ = try secure.stream().write("");
    try testing.expectEqualStrings(text, slow.got.items);
}

test "over TCP with small buffers, both sides sending much" {
    const io = testing.io;
    var listener = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const small = std.mem.toBytes(@as(c_int, 65536));
    const SO = std.posix.SO;
    for ([_]u32{ SO.SNDBUF, SO.RCVBUF }) |o| try std.posix.setsockopt(listener.socket.handle, std.posix.SOL.SOCKET, o, &small);
    const Serve = struct {
        fn run(l: *std.Io.net.Server) void {
            const net = l.accept(testing.io) catch return;
            defer net.close(testing.io);
            var socket: grpc.Socket = .{ .io = testing.io, .net = net };
            const eager = [_]grpc.Route{grpc.streaming(S.FullDuplexCall, Eager, &service)};
            var s: grpc.Server = grpc.Server.init(std.heap.smp_allocator, &eager, .{}, clock) catch return;
            defer s.deinit();
            s.serve(socket.stream(), null) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Serve.run, .{&listener});
    defer thread.join();
    const net = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer net.close(io);
    for ([_]u32{ SO.SNDBUF, SO.RCVBUF }) |o| try std.posix.setsockopt(net.socket.handle, std.posix.SOL.SOCKET, o, &small);
    var socket: grpc.Socket = .{ .io = io, .net = net };
    var client: grpc.Client = try .init(testing.allocator, socket.stream(), .{ .authority = "x" }, clock);
    defer client.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var calls: [6]grpc.client.Call(S.FullDuplexCall) = undefined;
    for (&calls) |*c| c.* = try client.start(S.FullDuplexCall, .{});
    defer for (&calls) |*c| c.close();
    for (&calls) |*c| try c.send(.{ .payload = body(1 << 20) });
    for (&calls) |*c| try testing.expectEqual(1 << 20, (try c.receive(arena.allocator())).?.payload.?.body.len);
}

test "over TCP, until told to stop" {
    const io = testing.io;
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var stop: std.atomic.Value(bool) = .init(false);
    const Serve = struct {
        fn run(l: *std.Io.net.Server, flag: *std.atomic.Value(bool), result: *anyerror!void) void {
            result.* = serve(l, flag);
        }
        fn serve(l: *std.Io.net.Server, flag: *std.atomic.Value(bool)) !void {
            const net = try l.accept(testing.io);
            defer net.close(testing.io);
            var socket: grpc.Socket = .{ .io = testing.io, .net = net };
            var s: grpc.Server = try .init(std.heap.smp_allocator, &routes, .{}, clock);
            defer s.deinit();
            try s.serve(socket.stream(), flag);
        }
    };
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{}, Serve.run, .{ &listener, &stop, &result });
    {
        errdefer thread.detach();
        const net = try listener.socket.address.connect(io, .{ .mode = .stream });
        defer net.close(io);
        var socket: grpc.Socket = .{ .io = io, .net = net };
        var client: grpc.Client = try .init(testing.allocator, socket.stream(), .{ .authority = "x" }, clock);
        defer client.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const r = try client.unary(S.UnaryCall, arena.allocator(), .{ .response_size = 314159, .payload = body(271828) }, .{});
        try testing.expectEqual(314159, r.payload.?.body.len);
        // A call that is open when the server is told may end as it likes; new ones may not begin.
        var open = try client.start(S.FullDuplexCall, .{});
        defer open.close();
        try open.send(.{ .response_parameters = &.{.{ .size = 3 }} });
        _ = try open.receive(arena.allocator());
        stop.store(true, .release);
        try open.send(.{ .response_parameters = &.{.{ .size = 4 }} });
        try testing.expectEqual(4, (try open.receive(arena.allocator())).?.payload.?.body.len);
        try open.endSend();
        try testing.expectEqual(null, try open.receive(arena.allocator()));
    }
    thread.join();
    try result;
}

// ---- a peer that speaks bare HTTP/2 ----

const Peer = struct {
    http: http2.Connection,
    arena: std.heap.ArenaAllocator,
    /// The last field section and all content, by the order of streams.
    status: []const u8 = "",
    grpc_status: []const u8 = "",
    message: []const u8 = "",
    content: std.ArrayList(u8) = .empty,
    resets: usize = 0,

    fn init(role: http2.connection.Role) !Peer {
        return .{ .http = try .init(testing.allocator, role, .{ .connection_window = 1 << 24, .stream_window = 1 << 20, .max_output = 1 << 24 }, clock), .arena = .init(testing.allocator) };
    }
    fn deinit(p: *Peer) void {
        p.http.deinit();
        p.arena.deinit();
    }
    fn on(p: *Peer, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const got = try p.http.receive(rest);
            rest = rest[got.consumed..];
            switch (got.event orelse continue) {
                .response => |r| try p.fields(r.fields),
                .trailers => |r| try p.fields(r.fields),
                .data => |d| {
                    try p.content.appendSlice(p.arena.allocator(), d.bytes);
                    try p.http.release(d.stream, d.bytes.len);
                },
                .reset => p.resets += 1,
                .failed => return error.PeerFailed,
                else => {},
            }
        }
    }
    fn fields(p: *Peer, list: []const Field) !void {
        const a = p.arena.allocator();
        for (list) |f| {
            if (std.mem.eql(u8, f.name, ":status")) p.status = try a.dupe(u8, f.value);
            if (std.mem.eql(u8, f.name, "grpc-status")) p.grpc_status = try a.dupe(u8, f.value);
            if (std.mem.eql(u8, f.name, "grpc-message")) p.message = try a.dupe(u8, f.value);
        }
    }
};

fn exchange(p: *Peer, s: *grpc.Server) !void {
    while (true) {
        const a = p.http.pendingOutput();
        try s.receive(a);
        p.http.outputSent(a.len);
        const b = try s.channel.pendingOutput();
        if (a.len == 0 and b.len == 0) return;
        try p.on(b);
        s.channel.outputSent(b.len);
    }
}

const good = [_]Field{
    .{ .name = ":method", .value = "POST" },         .{ .name = ":scheme", .value = "http" },
    .{ .name = ":path", .value = S.UnaryCall.path }, .{ .name = ":authority", .value = "x" },
    .{ .name = "te", .value = "trailers" },          .{ .name = "content-type", .value = "application/grpc+proto" },
};

fn with(comptime i: ?usize, comptime f: Field) []const Field {
    const S1 = struct {
        const list = if (i) |at| blk: {
            var l = good;
            l[at] = f;
            break :blk l;
        } else good ++ [_]Field{f};
    };
    return &S1.list;
}

test "PROTOCOL-HTTP2.md: the octets of a message and the fields around it" {
    var s: grpc.Server = try .init(testing.allocator, &routes, .{}, clock);
    defer s.deinit();
    var p: Peer = try .init(.client);
    defer p.deinit();
    const id = try p.http.open(&good, false);
    // Compressed-Flag 0, Message-Length 2 as 4 octets big-endian, response_size (2) = 3.
    _ = try p.http.sendData(id, &.{ 0, 0, 0, 0, 2, 0x10, 3 }, true);
    try exchange(&p, &s);
    try testing.expectEqualStrings("200", p.status);
    try testing.expectEqualStrings("0", p.grpc_status);
    // Length 7: payload (1), 5 octets: body (2), 3 octets.
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 7, 0x0a, 5, 0x12, 3, 0, 0, 0 }, p.content.items);
}

test "requests that are refused" {
    const Case = struct { fields: []const Field = &good, data: []const u8 = "\x00\x00\x00\x00\x00", end: bool = true, http: []const u8 = "200", code: []const u8 = "", chunks: usize = 1 };
    const cases = [_]Case{
        .{ .fields = with(0, .{ .name = ":method", .value = "PUT" }), .http = "405" },
        .{ .fields = with(5, .{ .name = "content-type", .value = "application/json" }), .http = "415" },
        .{ .fields = with(5, .{ .name = "x", .value = "" }), .http = "415" },
        .{ .fields = with(2, .{ .name = ":path", .value = "/grpc.testing.TestService/No" }), .code = "12" },
        .{ .fields = with(2, .{ .name = ":path", .value = "/" }), .code = "12" },
        .{ .fields = with(null, .{ .name = "grpc-encoding", .value = "gzip" }), .code = "12" },
        .{ .fields = with(null, .{ .name = "grpc-timeout", .value = "5x" }), .code = "13" },
        .{ .fields = with(null, .{ .name = "grpc-timeout", .value = "0n" }), .code = "4" },
        .{ .fields = with(null, .{ .name = "a-bin", .value = "*" }), .code = "13" },
        .{ .data = "\x01\x00\x00\x00\x00", .code = "13" }, // compressed
        .{ .data = "\x02\x00\x00\x00\x00", .code = "13" },
        .{ .data = "\x00\xff\xff\xff\xff", .end = false, .code = "8" }, // 4 GiB
        .{ .data = "\x00\x00\x40\x00\x01", .end = false, .code = "8" }, // 4 MiB and 1
        .{ .data = "\x00\x00\x00\x00\x05ab", .code = "13" }, // cut off
        .{ .data = "\x00\x00", .code = "13" },
        .{ .data = "", .code = "13" }, // no message
        .{ .data = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", .code = "13" }, // two
        .{ .data = "\x00\x00\x00\x00\x01\x10", .code = "13" }, // not a message
        .{ .data = "\x00\x00\x00\x00\x02\x10\x00\x00\x00\x00", .code = "13" }, // one, and a part
    };
    for (cases) |c| {
        errdefer std.debug.print("{any}\n", .{c});
        var s: grpc.Server = try .init(testing.allocator, &routes, .{}, clock);
        defer s.deinit();
        var p: Peer = try .init(.client);
        defer p.deinit();
        const id = try p.http.open(c.fields, false);
        _ = try p.http.sendData(id, c.data, c.end);
        try exchange(&p, &s);
        try testing.expectEqualStrings(c.http, p.status);
        try testing.expectEqualStrings(c.code, p.grpc_status);
        // Nothing stays behind.
        try testing.expectEqual(0, s.channel.calls.items.len);
        try testing.expectEqual(0, s.channel.received);
        try testing.expectEqual(0, s.channel.http.streamCount());
    }
}

test "what is received and not taken is bounded for all calls together" {
    var s: grpc.Server = try .init(testing.allocator, &routes, .{ .channel = .{ .max_received = 100_000 } }, clock);
    defer s.deinit();
    var p: Peer = try .init(.client);
    defer p.deinit();
    const part: [30_000]u8 = @splat(0);
    for (0..10) |_| {
        const id = try p.http.open(&good, false);
        _ = try p.http.sendData(id, "\x00\x00\x10\x00\x00" ++ part, false); // 1 MiB to come
        try exchange(&p, &s);
        try testing.expect(s.channel.received <= 100_000);
    }
    try testing.expectEqualStrings("8", p.grpc_status);
    try testing.expectEqual(3, s.channel.calls.items.len);
}

test "the client resets its calls: the handlers are gone at once" {
    var s: grpc.Server = try .init(testing.allocator, &routes, .{}, clock);
    defer s.deinit();
    var p: Peer = try .init(.client);
    defer p.deinit();
    for (0..50) |_| {
        const id = try p.http.open(with(2, .{ .name = ":path", .value = S.FullDuplexCall.path }), false);
        _ = try p.http.sendData(id, "\x00\x00\x00\x00\x00\x00\x00", false);
        try exchange(&p, &s);
        try testing.expectEqual(1, s.channel.calls.items.len);
        try p.http.reset(id, .cancel);
        try exchange(&p, &s);
        try testing.expectEqual(0, s.channel.calls.items.len);
        try testing.expectEqual(0, s.channel.received);
    }
}

/// A server that answers every request with the same.
const Script = struct {
    peer: Peer,
    head: []const Field = &answer,
    data: []const u8 = "",
    /// Null: the content is the end.
    last: ?[]const Field = &.{.{ .name = "grpc-status", .value = "0" }},
    reset: ?http2.ErrorCode = null,
    goaway: bool = false,

    fn stream(s: *Script) grpc.Stream {
        return .{ .context = s, .vtable = &.{ .read = read, .write = write } };
    }
    fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!usize {
        const s: *Script = @ptrCast(@alignCast(context));
        s.take(bytes) catch return error.WriteFailed;
        return bytes.len;
    }
    fn take(s: *Script, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const got = try s.peer.http.receive(rest);
            rest = rest[got.consumed..];
            const id = switch (got.event orelse continue) {
                .request => |r| r.stream,
                .data => |d| {
                    try s.peer.http.release(d.stream, d.bytes.len);
                    continue;
                },
                else => continue,
            };
            if (s.goaway) {
                // The request was not seen: GOAWAY with last stream 0.
                s.peer.http.last_peer = 0;
                try s.peer.http.shutdown();
                continue;
            }
            if (s.reset) |code| {
                try s.peer.http.reset(id, code);
                continue;
            }
            const none = s.data.len == 0 and s.last != null and s.last.?.len == 0;
            try s.peer.http.respond(id, s.head, none);
            if (none) continue;
            _ = try s.peer.http.sendData(id, s.data, s.last == null);
            if (s.last) |l| try s.peer.http.sendTrailers(id, l);
        }
    }
    fn read(context: *anyopaque, buf: []u8, wait_ms: ?u64) error{ Timeout, ReadFailed }!usize {
        const s: *Script = @ptrCast(@alignCast(context));
        const out = s.peer.http.pendingOutput();
        if (out.len == 0) {
            time_ms += wait_ms orelse return 0;
            return error.Timeout;
        }
        const n = @min(out.len, buf.len);
        @memcpy(buf[0..n], out[0..n]);
        s.peer.http.outputSent(n);
        return n;
    }
};
const answer = [_]Field{ .{ .name = ":status", .value = "200" }, .{ .name = "content-type", .value = "application/grpc" } };

test "answers that are not what they should be" {
    const ok = "\x00\x00\x00\x00\x00";
    const Case = struct { code: grpc.Code, head: []const Field = &answer, data: []const u8 = ok, last: ?[]const Field = &.{.{ .name = "grpc-status", .value = "0" }}, reset: ?http2.ErrorCode = null, goaway: bool = false };
    const cases = [_]Case{
        .{ .code = .ok },
        .{ .code = .not_found, .last = &.{.{ .name = "grpc-status", .value = "5" }} },
        .{ .code = .unknown, .last = &.{.{ .name = "grpc-status", .value = "99" }} },
        .{ .code = .unknown, .last = &.{.{ .name = "x", .value = "" }} }, // no status
        .{ .code = .unknown, .last = null },
        .{ .code = .aborted, .data = "", .head = &(answer ++ [_]Field{.{ .name = "grpc-status", .value = "10" }}), .last = &.{} }, // all in one
        // http-grpc-status-mapping.md
        .{ .code = .internal, .head = &.{.{ .name = ":status", .value = "400" }}, .data = "", .last = &.{} },
        .{ .code = .unauthenticated, .head = &.{.{ .name = ":status", .value = "401" }}, .data = "", .last = &.{} },
        .{ .code = .permission_denied, .head = &.{.{ .name = ":status", .value = "403" }}, .data = "", .last = &.{} },
        .{ .code = .unimplemented, .head = &.{.{ .name = ":status", .value = "404" }}, .data = "<html>", .last = null },
        .{ .code = .unavailable, .head = &.{.{ .name = ":status", .value = "503" }}, .data = "<html>", .last = null },
        .{ .code = .unknown, .head = &.{.{ .name = ":status", .value = "500" }}, .data = "", .last = &.{} },
        .{ .code = .unknown, .head = &.{ .{ .name = ":status", .value = "200" }, .{ .name = "content-type", .value = "text/html" } }, .data = "<html>", .last = null },
        // Messages
        .{ .code = .internal, .data = "" },
        .{ .code = .internal, .data = ok ++ ok },
        .{ .code = .internal, .data = ok ++ "\x00" }, // OK, but there is a rest
        .{ .code = .internal, .data = "\x00\x00\x00\x00\x09abc" },
        .{ .code = .internal, .data = "\x01\x00\x00\x00\x00" },
        .{ .code = .internal, .data = "\x00\x00\x00\x00\x01\x0a" },
        .{ .code = .resource_exhausted, .data = "\x00\xff\xff\xff\xff" },
        .{ .code = .internal, .head = &(answer ++ [_]Field{.{ .name = "grpc-encoding", .value = "gzip" }}) },
        .{ .code = .internal, .head = &(answer ++ [_]Field{.{ .name = "a-bin", .value = "*" }}) },
        .{ .code = .internal, .last = &.{ .{ .name = "grpc-status", .value = "0" }, .{ .name = "a-bin", .value = "*" } } },
        // PROTOCOL-HTTP2.md, "Errors"
        .{ .code = .unavailable, .reset = .refused_stream },
        .{ .code = .cancelled, .reset = .cancel },
        .{ .code = .resource_exhausted, .reset = .enhance_your_calm },
        .{ .code = .permission_denied, .reset = .inadequate_security },
        .{ .code = .internal, .reset = .protocol_error },
        .{ .code = .unavailable, .goaway = true },
    };
    for (cases, 0..) |c, i| {
        var script: Script = .{ .peer = try .init(.server), .head = c.head, .data = c.data, .last = c.last, .reset = c.reset, .goaway = c.goaway };
        defer script.peer.deinit();
        var client: grpc.Client = try .init(testing.allocator, script.stream(), .{ .authority = "x" }, clock);
        defer client.deinit();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        errdefer std.debug.print("case {d}: {t} {s}\n", .{ i, client.status.code, client.status.message });
        const r = client.unary(S.EmptyCall, arena.allocator(), .{}, .{});
        if (c.code == .ok) _ = try r else try testing.expectError(error.CallFailed, r);
        try testing.expectEqual(c.code, client.status.code);
        try testing.expectEqual(0, client.channel.calls.items.len);
        try testing.expectEqual(0, client.channel.received);
        try testing.expectEqual(0, client.channel.http.streamCount());
    }
}

test "GOAWAY: calls that the server saw go on, later ones are over" {
    var p: Peer = try .init(.server);
    defer p.deinit();
    var ch: grpc.Channel = try .init(testing.allocator, .client, .{}, clock);
    defer ch.deinit();
    const seen = try ch.open(.{ .authority = "x" }, S.EmptyCall.path, &.{}, null);
    const unseen = try ch.open(.{ .authority = "x" }, S.EmptyCall.path, &.{}, null);
    try p.on(try ch.pendingOutput());
    p.http.last_peer = seen.id;
    try p.http.shutdown();
    try ch.receive(p.http.pendingOutput());
    p.http.outputSent(p.http.pendingOutput().len);
    try testing.expectEqual(.unavailable, unseen.status.?.code);
    try testing.expectEqual(null, seen.status);
    try testing.expectError(error.ConnectionOver, ch.open(.{ .authority = "x" }, S.EmptyCall.path, &.{}, null));
    try p.http.respond(seen.id, &answer, false);
    try p.http.sendTrailers(seen.id, &.{.{ .name = "grpc-status", .value = "0" }});
    try ch.receive(p.http.pendingOutput());
    try testing.expectEqual(.ok, seen.status.?.code);
}

test "responses before an error are given out first" {
    var script: Script = .{ .peer = try .init(.server), .data = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", .last = &.{ .{ .name = "grpc-status", .value = "5" }, .{ .name = "grpc-message", .value = "gone%21" } } };
    defer script.peer.deinit();
    var client: grpc.Client = try .init(testing.allocator, script.stream(), .{ .authority = "x" }, clock);
    defer client.deinit();
    var call = try client.start(S.StreamingOutputCall, .{});
    defer call.close();
    try call.endSend();
    for (0..2) |_| try testing.expect(try call.receive(testing.allocator) != null);
    try testing.expectError(error.CallFailed, call.receive(testing.allocator));
    try testing.expectEqualStrings("gone!", call.status().?.message);
}

test "damaged conversations, with all memory against unreadable pages" {
    if (!guard.supported) return error.SkipZigTest;
    const gpa = guard.Place.end.allocator();
    // What a client says in two calls, with a deadline, metadata and several messages.
    var said: std.ArrayList(u8) = .empty;
    defer said.deinit(testing.allocator);
    {
        var ch: grpc.Channel = try .init(testing.allocator, .client, .{}, clock);
        defer ch.deinit();
        for ([_][]const u8{ S.UnaryCall.path, S.FullDuplexCall.path }) |path| {
            const c = try ch.open(.{ .authority = "x" }, path, &.{.{ .name = "a-bin", .value = "\x01\x02" }}, 1000);
            for (0..3) |i| try c.send(t.StreamingOutputCallRequest{ .payload = body(20 * i), .response_parameters = &.{.{ .size = 9 }} });
            c.endSend();
        }
        try said.appendSlice(testing.allocator, try ch.pendingOutput());
    }
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    const copy = try testing.allocator.alloc(u8, said.items.len);
    defer testing.allocator.free(copy);
    for (0..400) |_| {
        @memcpy(copy, said.items);
        // Past the preface, or nothing else would ever be reached.
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| copy[random.intRangeLessThan(usize, 24, copy.len)] = random.int(u8);
        var s: grpc.Server = try .init(gpa, &routes, .{ .channel = .{ .http2 = .{ .stream_window = 65535 } } }, clock);
        defer s.deinit();
        var rest: []const u8 = copy;
        while (rest.len > 0 and !s.isDone()) {
            const n = random.intRangeAtMost(usize, 1, rest.len);
            const piece = try gpa.dupe(u8, rest[0..n]);
            defer gpa.free(piece);
            try s.receive(piece);
            s.channel.outputSent((try s.channel.pendingOutput()).len);
            try s.run();
            rest = rest[n..];
        }
        time_ms += 2000;
        try s.run();
    }
}
