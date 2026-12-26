//! The connections: a thread for each, a limit on how many, and a time limit on each step.

const std = @import("std");
const net = std.Io.net;
const http = std.http;
const Io = std.Io;

const head_rules = @import("head.zig");
const router = @import("router.zig");

pub const Options = struct {
    /// Connections at once. Further ones are closed.
    max_connections: u32 = 64,
    max_requests_per_conn: u32 = 100,
    /// For a whole head, counted from the end of the answer before it.
    head_timeout_ms: u32 = 10_000,
    /// From the head to the end of the answer, with the body.
    request_timeout_ms: u32 = 30_000,
};

const Place = struct {
    used: bool = false,
    stream: net.Stream = undefined,
    /// In ms of the clock that `now` reads.
    deadline: i64 = 0,
    waiting: bool = false,
};

/// Not to be moved while it runs.
pub const Server = struct {
    allocator: std.mem.Allocator,
    io: Io,
    options: Options,
    listener: net.Server,
    stopping: *const std.atomic.Value(bool),
    mutex: Io.Mutex = .init,
    places: []Place,
    request_ids: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, io: Io, address: net.IpAddress, options: Options, stopping: *const std.atomic.Value(bool)) !Server {
        // `reuse_address` also lets a second server listen on the port, and the kernel would
        // share the clients out between the two.
        if (address.getPort() != 0) if (address.connect(io, .{ .mode = .stream })) |other| {
            other.close(io);
            return error.AddressInUse;
        } else |_| {};

        const places = try allocator.alloc(Place, options.max_connections);
        errdefer allocator.free(places);
        @memset(places, .{});
        return .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .listener = try net.IpAddress.listen(&address, io, .{ .reuse_address = true }),
            .stopping = stopping,
            .places = places,
        };
    }

    /// When `run` has returned true.
    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
        self.allocator.free(self.places);
    }

    /// Until `stopping`. Then whether all connections have ended.
    pub fn run(self: *Server) bool {
        while (!self.stopping.load(.acquire)) {
            // `std.http.Server` has no time limits, and a signal does not end `accept`.
            self.endLate(false);
            var fds = [_]std.posix.pollfd{.{ .fd = self.listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 100) catch 0;
            if (ready == 0) continue;
            const stream = self.listener.accept(self.io) catch {
                // Out of descriptors, it would be asked again at once.
                self.pause(50);
                continue;
            };
            const place = self.take(stream) orelse {
                stream.close(self.io);
                continue;
            };
            const thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, handle, .{ self, place }) catch {
                self.free(place);
                continue;
            };
            thread.detach();
        }
        for (0..50) |_| {
            self.endLate(true);
            if (self.count() == 0) return true;
            self.pause(100);
        }
        return false;
    }

    fn pause(self: *Server, ms: i64) void {
        self.io.sleep(.{ .nanoseconds = ms * std.time.ns_per_ms }, .awake) catch {};
    }

    fn now(self: *Server) i64 {
        return Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    pub fn count(self: *Server) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var n: usize = 0;
        for (self.places) |p| n += @intFromBool(p.used);
        return n;
    }

    fn take(self: *Server, stream: net.Stream) ?*Place {
        const deadline = self.now() + self.options.head_timeout_ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.places) |*p| if (!p.used) {
            p.* = .{ .used = true, .stream = stream, .deadline = deadline, .waiting = true };
            return p;
        };
        return null;
    }

    /// Closes under the lock: `endLate` must not meet a descriptor that is another's by then.
    fn free(self: *Server, place: *Place) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        place.stream.close(self.io);
        place.used = false;
    }

    fn setDeadline(self: *Server, place: *Place, waiting: bool, ms: u32) void {
        const deadline = self.now() + ms;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        place.deadline = deadline;
        place.waiting = waiting;
    }

    /// Ends the connections past their time, and with `idle` those between two requests. Their
    /// threads see the end of the stream.
    fn endLate(self: *Server, idle: bool) void {
        const t = self.now();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.places) |*p| {
            if (p.used and (t >= p.deadline or (idle and p.waiting))) p.stream.shutdown(self.io, .both) catch {};
        }
    }

    fn handle(self: *Server, place: *Place) void {
        defer self.free(place);
        const io = self.io;
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = place.stream.reader(io, &read_buf);
        var writer = place.stream.writer(io, &write_buf);
        var connection = http.Server.init(&reader.interface, &writer.interface);

        for (0..self.options.max_requests_per_conn) |i| {
            var request = connection.receiveHead() catch |err| {
                switch (err) {
                    error.HttpHeadersInvalid => self.refuse(place, &reader.interface, &writer.interface, "400 Bad Request"),
                    error.HttpHeadersOversize => self.refuse(place, &reader.interface, &writer.interface, "431 Request Header Fields Too Large"),
                    else => {},
                }
                return;
            };
            self.setDeadline(place, false, self.options.request_timeout_ms);
            head_rules.check(request.head_buffer) catch |err| return self.refuse(place, &reader.interface, &writer.interface, switch (err) {
                error.BadHead => "400 Bad Request",
                error.UnknownCoding => "501 Not Implemented",
                error.Chunked => "411 Length Required",
            });
            if (request.head.expect) |expect| {
                if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) return self.refuse(place, &reader.interface, &writer.interface, "417 Expectation Failed");
                request.head.expect = if (request.head.version == .@"HTTP/1.1") "100-continue" else null;
            }
            const last = i + 1 == self.options.max_requests_per_conn;
            const again = self.respond(&request, last) catch return;
            if (!again) return self.linger(place, &reader.interface);
            self.setDeadline(place, true, self.options.head_timeout_ms);
        }
    }

    /// Whether another request may follow.
    fn respond(self: *Server, request: *http.Server.Request, last: bool) !bool {
        const stays_open = head_rules.staysOpen(request);
        const with_body = (request.head.content_length orelse 0) != 0;
        // Without a length there is no body. `std` would read one to the end of the stream.
        if (!with_body) request.head.content_length = 0;

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const result = router.dispatch(request, arena.allocator(), self.io);
        if (result.handled) return false;

        // `std` keeps the connection after a body that was not read, or only in part, and takes
        // the rest of it for the next request.
        const state = request.server.reader.state;
        const at_end = state == .ready or (state == .received_head and !with_body);
        const again = at_end and !last and stays_open and !self.stopping.load(.acquire);
        // Nobody will read what the client would be asked for.
        request.head.expect = null;

        var id_buf: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "req-{d}", .{self.request_ids.fetchAdd(1, .monotonic) + 1});
        const headers = try std.mem.concat(arena.allocator(), http.Header, &.{ result.headers, &.{.{ .name = "x-request-id", .value = id }} });
        try request.respond(result.body, .{ .status = result.status, .extra_headers = headers, .keep_alive = again });
        return again;
    }

    fn refuse(self: *Server, place: *Place, in: *Io.Reader, out: *Io.Writer, status: []const u8) void {
        out.print("HTTP/1.1 {s}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{status}) catch return;
        out.flush() catch return;
        self.linger(place, in);
    }

    /// Takes a little of what is still coming. A close with bytes unread is a reset, which may
    /// cost the client the answer.
    fn linger(self: *Server, place: *Place, in: *Io.Reader) void {
        self.setDeadline(place, false, 1000);
        place.stream.shutdown(self.io, .send) catch return;
        _ = in.discard(.limited(1 << 20)) catch return;
        while (true) _ = in.discard(.limited(1 << 16)) catch return;
    }
};

const testing = std.testing;

/// A server on a port of its own.
const Rig = struct {
    stopping: std.atomic.Value(bool) = .init(false),
    server: Server = undefined,
    thread: std.Thread = undefined,
    whole: bool = false,

    fn start(self: *Rig, options: Options) !void {
        self.server = try .init(testing.allocator, testing.io, .{ .ip4 = .loopback(0) }, options, &self.stopping);
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *Rig) void {
        self.whole = self.server.run();
    }

    fn stop(self: *Rig) !void {
        self.stopping.store(true, .release);
        self.thread.join();
        defer self.server.deinit();
        try testing.expect(self.whole);
    }

    fn dial(self: *Rig) !net.Stream {
        return self.server.listener.socket.address.connect(testing.io, .{ .mode = .stream });
    }

    /// All that comes back, until the server ends the connection.
    fn ask(self: *Rig, wire: []const u8, buf: []u8) ![]const u8 {
        const s = try self.dial();
        defer s.close(testing.io);
        var w = s.writer(testing.io, &.{});
        try w.interface.writeAll(wire);
        var r = s.reader(testing.io, &.{});
        const n = try r.interface.readSliceShort(buf);
        return buf[0..n];
    }

    /// The status codes in it.
    fn expect(self: *Rig, wire: []const u8, codes: []const u8) !void {
        var buf: [8192]u8 = undefined;
        const got = try self.ask(wire, &buf);
        var seen: [64]u8 = undefined;
        var len: usize = 0;
        var rest = got;
        while (std.mem.indexOf(u8, rest, "HTTP/1.1 ")) |i| {
            @memcpy(seen[len..][0..4], rest[i + 9 ..][0..4]);
            len += 4;
            rest = rest[i + 9 ..];
        }
        errdefer std.debug.print("{s}\n{s}\n", .{ wire, got });
        try testing.expectEqualStrings(codes, std.mem.trimEnd(u8, seen[0..len], " "));
    }
};

const next = "GET /healthz HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n";

test "a body is never the next request" {
    var rig: Rig = .{};
    try rig.start(.{});
    try rig.expect("GET /healthz HTTP/1.1\r\nHost: a\r\n\r\n" ++ next, "200 200");
    try rig.expect("POST /x HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n" ++ next, "404 200");
    try rig.expect("POST /x HTTP/1.1\r\nHost: a\r\n\r\n" ++ next, "404 200");
    for ([_][]const u8{ "GET", "HEAD", "DELETE", "OPTIONS", "POST", "PUT", "PATCH" }) |method| {
        var buf: [256]u8 = undefined;
        const wire = try std.fmt.bufPrint(&buf, "{s} /api/tokens HTTP/1.1\r\nHost: a\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, next.len, next });
        try rig.expect(wire, if (std.mem.eql(u8, method, "OPTIONS")) "204" else "503");
    }
    try rig.expect("POST /x HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\nabc", "411");
    try rig.expect("GET /healthz HTTP/1.0\r\nConnection: keep-alive\r\n\r\n" ++ next, "200");
    try rig.expect("GET /healthz HTTP/1.1\r\nHost: a\r\nConnection: x, Close\r\nConnection: y\r\n\r\n" ++ next, "200");
    try rig.expect("GET /healthz HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\na", "400");
    try rig.expect("GET /healthz HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip\r\n\r\n", "501");
    try rig.expect("nonsense\r\n\r\n", "400");
    try rig.stop();
}

test "Expect" {
    var rig: Rig = .{};
    try rig.start(.{});
    try rig.expect("POST /x HTTP/1.1\r\nHost: a\r\nExpect: 100-Continue\r\nContent-Length: 5\r\n\r\n", "404");
    try rig.expect("POST /x HTTP/1.1\r\nHost: a\r\nExpect: more\r\nContent-Length: 5\r\n\r\n", "417");
    try rig.stop();
}

test "a head that is too long" {
    var rig: Rig = .{};
    try rig.start(.{});
    try rig.expect("GET / HTTP/1.1\r\nHost: a\r\nX: " ++ &@as([9000]u8, @splat('x')), "431");
    try rig.stop();
}

test "a connection ends after its requests, and after its time" {
    var rig: Rig = .{};
    try rig.start(.{ .max_requests_per_conn = 2, .head_timeout_ms = 300, .request_timeout_ms = 300 });
    const one = "GET /healthz HTTP/1.1\r\nHost: a\r\n\r\n";
    try rig.expect(one ++ one ++ one, "200 200");
    var buf: [2048]u8 = undefined;
    const got = try rig.ask(one ++ one, &buf);
    try testing.expectEqual(1, std.mem.count(u8, got, "connection: close"));
    try rig.expect("GET /healthz HTT", "");
    try rig.expect(one, "200");
    try rig.expect("", "");
    try rig.stop();
}

test "silent clients leave their places" {
    var rig: Rig = .{};
    try rig.start(.{ .max_connections = 3, .head_timeout_ms = 400 });
    var held: [3]net.Stream = undefined;
    for (&held) |*s| s.* = try rig.dial();
    defer for (held) |s| s.close(testing.io);
    while (rig.server.count() < 3) rig.server.pause(5);
    var buf: [10]u8 = undefined;
    // No place: closed without an answer, which may be a reset.
    if (rig.ask(next, &buf)) |got| try testing.expectEqual(0, got.len) else |_| {}
    while (rig.server.count() != 0) rig.server.pause(5);
    try rig.expect(next, "200");
    try rig.stop();
}

test "stopping does not wait for a client that asks nothing" {
    var rig: Rig = .{};
    try rig.start(.{});
    const s = try rig.dial();
    defer s.close(testing.io);
    while (rig.server.count() == 0) rig.server.pause(5);
    const before = rig.server.now();
    try rig.stop();
    const after = Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    try testing.expect(after - before < 2000);
}

test "a port that another server has" {
    var rig: Rig = .{};
    try rig.start(.{});
    const address = rig.server.listener.socket.address;
    try testing.expectError(error.AddressInUse, Server.init(testing.allocator, testing.io, address, .{}, &rig.stopping));
    try rig.stop();
}

test "a body that a handler reads" {
    const types = @import("store/types.zig");
    const tokens = @import("auth/tokens.zig");
    const Store = @import("store/store.zig").Store;
    const io = testing.io;
    const dir = "test-data-server";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    var store = try Store.open(testing.allocator, io, dir);
    defer store.deinit(io);
    const token = "jnpat_jak_d4554b81_75abc1dfa1c5245b783012a05fdcd712226201baac2e6556b92eaf6a86dd1778";
    try store.insertToken(io, .{ .hash = tokens.hashToken(token), .repo_pattern = types.FixedStr128.fromSlice("*") });
    router.setStore(&store);
    defer router.setStore(null);

    var rig: Rig = .{};
    try rig.start(.{ .request_timeout_ms = 400 });
    const post = "POST /api/notifications/seen HTTP/1.1\r\nHost: a\r\nAuthorization: Bearer " ++ token ++ "\r\n";
    try rig.expect(post ++ "Content-Length: 10\r\n\r\n{\"upTo\":1}" ++ next, "204 200");
    try rig.expect(post ++ "Expect: 100-continue\r\nContent-Length: 10\r\n\r\n{\"upTo\":1}" ++ next, "100 204 200");
    try rig.expect(post ++ "\r\n" ++ next, "400 200");
    // Read only in part.
    try rig.expect(post ++ "Content-Length: 300\r\n\r\n" ++ &@as([300]u8, @splat(' ')) ++ next, "400");

    const before = rig.server.now();
    var buf: [1024]u8 = undefined;
    _ = rig.ask(post ++ "Content-Length: 10\r\n\r\n{", &buf) catch {};
    try testing.expect(rig.server.now() - before < 2000);
    try rig.stop();
}
