//! grpc-fuzz SECONDS SEED: a peer that says anything, to our server and to our client. Its
//! HTTP/2 is good, so that what it says arrives, or has damaged octets. All memory lies
//! against unreadable pages. After each step the limits are held against what is there.

const std = @import("std");
const grpc = @import("grpc");
const http2 = @import("http2");
const guard = @import("guard");
const t = @import("protos").@"interop.proto";
const S = t.TestService;
const Field = http2.Field;

var time_ms: u64 = 1000;
fn nowMs(_: ?*anyopaque) u64 {
    return time_ms;
}
const clock: http2.Clock = .{ .nowFn = nowMs };
var service: @import("interop-service").Service = .{};
const max_received = 40_000;
const options: grpc.ChannelOptions = .{ .max_received = max_received, .max_message = 30_000, .max_queued = 20_000 };

const values = [_]Field{
    .{ .name = "grpc-timeout", .value = "5m" },      .{ .name = "grpc-timeout", .value = "99999999H" },     .{ .name = "grpc-timeout", .value = "x" },
    .{ .name = "grpc-encoding", .value = "gzip" },   .{ .name = "grpc-encoding", .value = "identity" },     .{ .name = "a-bin", .value = "AAE=,,AA" },
    .{ .name = "a-bin", .value = "*" },              .{ .name = "x-grpc-test-echo-initial", .value = "v" }, .{ .name = "x-grpc-test-echo-trailing-bin", .value = "q6ur" },
    .{ .name = "grpc-status", .value = "0" },        .{ .name = "grpc-status", .value = "5" },              .{ .name = "grpc-status", .value = "77777777777" },
    .{ .name = "grpc-message", .value = "%41%zz%" },
};
const paths = [_][]const u8{ S.EmptyCall.path, S.UnaryCall.path, S.StreamingInputCall.path, S.StreamingOutputCall.path, S.FullDuplexCall.path, S.HalfDuplexCall.path, "/x" };
/// Messages in their frames: responses asked for, now and later, and an error.
const data = [_][]const u8{
    "\x00\x00\x00\x00\x00",                                     "\x00\x00\x00\x00\x06\x12\x04\x08\xe8\x07\x10", "\x00\x00\x00\x00\x05\x12\x03\x08\xe8\x07",
    "\x00\x00\x00\x00\x09\x12\x07\x08\xe8\x07\x10\x90\xce\x00", "\x00\x00\x00\x00\x06\x3a\x04\x08\x05\x12\x00", "\x00\x00\x00\x00\x02\x10\x09",
    "\x01\x00\x00\x00\x00",                                     "\x00\x00\x00\x75\x00",                         "\x00\xff\xff\xff\xff",
    "\x00",
};
const codes = [_]http2.ErrorCode{ .no_error, .cancel, .refused_stream, .internal_error };

const Peer = struct {
    http: http2.Connection,
    random: std.Random,
    streams: std.ArrayList(u31) = .empty,
    a: std.mem.Allocator,

    fn header(p: *Peer, first: []const Field) ![]const Field {
        var list: std.ArrayList(Field) = .empty;
        try list.appendSlice(p.a, first);
        for (0..p.random.uintLessThan(usize, 4)) |_| try list.append(p.a, values[p.random.uintLessThan(usize, values.len)]);
        return list.items;
    }

    fn some(p: *Peer) ?u31 {
        if (p.streams.items.len == 0) return null;
        return p.streams.items[p.random.uintLessThan(usize, p.streams.items.len)];
    }

    /// Errors are HTTP/2's way of saying that this cannot be said now.
    fn say(p: *Peer) !void {
        const r = p.random;
        const client = p.http.role == .client;
        const end = r.uintLessThan(u8, 15) == 0;
        switch (r.uintLessThan(u8, 12)) {
            0, 1, 2 => if (client) {
                const id = p.http.open(try p.header(&.{
                    .{ .name = ":method", .value = if (r.uintLessThan(u8, 30) == 0) "GET" else "POST" },
                    .{ .name = ":scheme", .value = "http" },
                    .{ .name = ":path", .value = paths[r.uintLessThan(usize, paths.len)] },
                    .{ .name = ":authority", .value = "x" },
                    .{ .name = "content-type", .value = if (r.uintLessThan(u8, 30) == 0) "text/html" else "application/grpc" },
                }), end) catch return;
                try p.streams.append(p.a, id);
            } else if (p.some()) |id| p.http.respond(id, try p.header(&.{
                .{ .name = ":status", .value = if (r.uintLessThan(u8, 20) == 0) "503" else "200" },
                .{ .name = "content-type", .value = if (r.uintLessThan(u8, 20) == 0) "text/html" else "application/grpc" },
            }), end) catch return,
            3, 4, 5, 6 => if (p.some()) |id| {
                const d = data[r.uintLessThan(usize, data.len)];
                _ = p.http.sendData(id, d, end) catch return;
            },
            7, 8 => if (p.some()) |id| {
                const zeros: [20000]u8 = @splat(0);
                _ = p.http.sendData(id, zeros[0..r.uintLessThan(usize, zeros.len)], end) catch return;
            },
            9 => if (p.some()) |id| p.http.sendTrailers(id, try p.header(if (r.boolean()) &.{.{ .name = "grpc-status", .value = "0" }} else &.{.{ .name = "x", .value = "" }})) catch return,
            10 => if (p.some()) |id| if (r.uintLessThan(u8, 4) == 0) p.http.reset(id, codes[r.uintLessThan(usize, codes.len)]) catch return,
            else => if (r.uintLessThan(u8, 40) == 0) p.http.shutdown() catch return,
        }
    }

    /// Reads, and not always gives room back.
    fn hear(p: *Peer, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const got = try p.http.receive(rest);
            rest = rest[got.consumed..];
            switch (got.event orelse if (got.consumed == 0) return else continue) {
                .request => |q| try p.streams.append(p.a, q.stream),
                .data => |d| if (p.random.uintLessThan(u8, 4) != 0) try p.http.release(d.stream, d.bytes.len),
                else => {},
            }
        }
    }
};

fn check(ch: *const grpc.Channel) !void {
    var sum: usize = 0;
    for (ch.calls.items) |c| {
        sum += c.in.items.len - c.in_start;
        if (c.in.capacity > (64 << 10) + 3 * (c.in.items.len - c.in_start)) return error.MemoryKept;
        if (c.status != null and c.in.items.len != c.in_start and ch.http.role == .server) return error.KeptAfterTheEnd;
    }
    if (sum != ch.received) return error.WrongCount;
    if (sum > max_received) return error.TooMuch;
    if (ch.calls.items.len > 100) return error.TooManyCalls;
}

/// What the peer has to say, perhaps damaged, in memory that ends where it ends.
fn wire(p: *Peer, outside: std.mem.Allocator, damage: bool) ![]u8 {
    const out = p.http.pendingOutput();
    const copy = try outside.dupe(u8, out);
    p.http.outputSent(out.len);
    if (damage and copy.len > 0 and p.random.uintLessThan(u8, 20) == 0) copy[p.random.uintLessThan(usize, copy.len)] = p.random.int(u8);
    return copy;
}

fn toServer(random: std.Random, outside: std.mem.Allocator, a: std.mem.Allocator, damage: bool) !void {
    const routes = service.routes();
    var s: grpc.Server = try .init(outside, &routes, .{ .channel = options }, clock);
    defer s.deinit();
    var p: Peer = .{ .http = try .init(a, .client, .{}, clock), .random = random, .a = a };
    for (0..60) |_| {
        for (0..random.uintLessThan(usize, 6)) |_| try p.say();
        const said = try wire(&p, outside, damage);
        defer outside.free(said);
        try s.receive(said);
        try check(&s.channel);
        if (random.uintLessThan(u8, 3) == 0) time_ms += random.uintLessThan(u64, 30);
        if (random.uintLessThan(u8, 60) == 0) time_ms += 130_000;
        try s.run();
        if (random.uintLessThan(u8, 4) != 0) {
            const out = try s.channel.pendingOutput();
            // A peer whose octets were damaged hears nonsense in return.
            p.hear(out) catch {};
            s.channel.outputSent(out.len);
        }
        try check(&s.channel);
        if (s.isDone()) break;
    }
}

const Server = struct {
    peer: Peer,
    outside: std.mem.Allocator,
    damage: bool,

    fn write(context: *anyopaque, bytes: []const u8) error{WriteFailed}!usize {
        const s: *Server = @ptrCast(@alignCast(context));
        const n = if (s.peer.random.uintLessThan(u8, 4) == 0) s.peer.random.uintAtMost(usize, bytes.len) else bytes.len;
        s.peer.hear(bytes[0..n]) catch return error.WriteFailed;
        return n;
    }
    fn read(context: *anyopaque, buf: []u8, wait_ms: ?u64) error{ Timeout, ReadFailed }!usize {
        const s: *Server = @ptrCast(@alignCast(context));
        for (0..s.peer.random.uintLessThan(usize, 5)) |_| s.peer.say() catch return error.ReadFailed;
        const out = s.peer.http.pendingOutput();
        if (out.len == 0) {
            if (s.peer.random.uintLessThan(u8, 30) == 0) return 0;
            time_ms += @min(wait_ms orelse 1, 5);
            return error.Timeout;
        }
        const n = @min(out.len, buf.len);
        @memcpy(buf[0..n], out[0..n]);
        s.peer.http.outputSent(n);
        if (s.damage and s.peer.random.uintLessThan(u8, 20) == 0) buf[s.peer.random.uintLessThan(usize, n)] = s.peer.random.int(u8);
        return n;
    }
};

fn toClient(random: std.Random, outside: std.mem.Allocator, a: std.mem.Allocator, damage: bool) !void {
    var s: Server = .{ .peer = .{ .http = try .init(a, .server, .{}, clock), .random = random, .a = a }, .outside = outside, .damage = damage };
    const stream: grpc.Stream = .{ .context = &s, .vtable = &.{ .read = Server.read, .write = Server.write } };
    var client: grpc.Client = try .init(outside, stream, .{ .authority = "x", .channel = options }, clock);
    defer client.deinit();
    for (0..6) |_| {
        const o: grpc.client.CallOptions = .{ .timeout_ms = random.uintLessThan(u64, 200) };
        if (random.boolean()) {
            _ = client.unary(S.UnaryCall, a, .{ .response_size = 5 }, o) catch |err| switch (err) {
                error.CallFailed, error.ConnectionOver, error.TooManyCalls => {},
                else => return err,
            };
        } else {
            var calls: [3]grpc.client.Call(S.FullDuplexCall) = undefined;
            var n: usize = 0;
            defer for (calls[0..n]) |*c| c.close();
            for (&calls) |*c| {
                c.* = client.start(S.FullDuplexCall, o) catch break;
                n += 1;
            }
            for (0..8) |_| for (calls[0..n]) |*c| {
                (switch (random.uintLessThan(u8, 6)) {
                    0, 1 => c.send(.{ .payload = &.{ .body = "abc" } }),
                    2 => c.endSend(),
                    3 => if (random.uintLessThan(u8, 5) == 0) c.cancel() else {},
                    else => if (c.receive(a)) |_| {} else |err| err,
                }) catch |err| switch (err) {
                    error.CallFailed, error.CallOver => {},
                    else => return err,
                };
                try check(&client.channel);
            };
        }
        try check(&client.channel);
        if (client.channel.calls.items.len != 0 or client.channel.received != 0) return error.LeftBehind;
    }
}

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(ts.sec);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const end = now() + try std.fmt.parseInt(u64, args[1], 10);
    var seed = try std.fmt.parseInt(u64, args[2], 10) << 32;
    var count: usize = 0;
    // One alone, to see it again.
    const once = args.len > 3;
    if (once) seed = try std.fmt.parseInt(u64, args[3], 10);
    while (now() < end) : (seed += 1) {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer arena.deinit();
        const outside = guard.Place.end.allocator();
        const damage = random.uintLessThan(u8, 3) == 0;
        (if (random.boolean()) toServer(random, outside, arena.allocator(), damage) else toClient(random, outside, arena.allocator(), damage)) catch |err| {
            std.debug.print("{t}: seed {d}\n", .{ err, seed });
            std.process.exit(1);
        };
        count += 1;
        if (once) break;
    }
    std.debug.print("{d} conversations\n", .{count});
}
