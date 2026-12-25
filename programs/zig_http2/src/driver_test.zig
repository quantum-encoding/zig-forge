//! The server and client drivers. The server is driven by a client `Connection`, the client by
//! octets a server `Connection` wrote.

const std = @import("std");
const http2 = @import("http2");
const rig = @import("rig.zig");
const testing = std.testing;
const f = rig.f;
const get = rig.get;
const post = rig.post;
const Field = http2.Field;

/// Run `function` with its first allocation failing, then its second, until none is left to
/// fail. std.testing.checkAllAllocationFailures wants the same count every time, and an arena
/// that can sometimes grow in place does not have one.
fn failEach(comptime function: anytype, args: anytype) !void {
    for (0..1000) |i| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const result = @call(.auto, function, .{failing.allocator()} ++ args);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) {
            try testing.expect(i > 10); // it did allocate
            return result;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    return error.NeverRanOut;
}

// ---- server ----

const App = struct {
    calls: usize = 0,
    closed: usize = 0,
    last_body: usize = 0,
    left: usize = 0,

    fn handler(a: *App) http2.server.Handler {
        return .{ .context = a, .handleFn = handle };
    }

    fn handle(context: *anyopaque, arena: std.mem.Allocator, r: *const http2.server.Request) anyerror!http2.server.Response {
        const a: *App = @ptrCast(@alignCast(context));
        a.calls += 1;
        a.last_body = r.body.len;
        const p = r.head.path;
        const is = std.mem.eql;
        if (is(u8, p, "/error")) return error.Broken;
        if (is(u8, p, "/split")) return .{ .fields = &.{.{ .name = "location", .value = "/\r\nx: y" }}, .body = a.source() };
        if (is(u8, p, "/bad-length")) return .{ .fields = &.{.{ .name = "content-length", .value = "9" }}, .body = .{ .bytes = "short" } };
        if (is(u8, p, "/source")) {
            a.left = 40_000;
            return .{ .body = a.source(), .trailers = &.{.{ .name = "x-end", .value = "1" }} };
        }
        if (is(u8, p, "/source-short")) {
            a.left = 10;
            return .{ .fields = &.{.{ .name = "content-length", .value = "11" }}, .body = a.source() };
        }
        if (is(u8, p, "/204")) return .{ .status = 204 };
        return .{ .body = .{ .bytes = try std.fmt.allocPrint(arena, "{s} {d} {d}", .{ r.head.method, r.body.len, r.trailers.len }) } };
    }

    fn source(a: *App) http2.server.Body {
        return .{ .source = .{ .context = a, .readFn = read, .closeFn = close } };
    }
    fn read(context: *anyopaque, buf: []u8) anyerror!usize {
        const a: *App = @ptrCast(@alignCast(context));
        const n = @min(buf.len, a.left, 7000);
        @memset(buf[0..n], 's');
        a.left -= n;
        return n;
    }
    fn close(context: *anyopaque) void {
        const a: *App = @ptrCast(@alignCast(context));
        a.closed += 1;
    }
};

const Seen = struct {
    status: u16 = 0,
    length: ?u64 = null,
    body: usize = 0,
    trailers: usize = 0,
    ended: bool = false,
    reset: ?http2.ErrorCode = null,
};

const Session = struct {
    gpa: std.mem.Allocator,
    peer: http2.Connection,
    server: http2.Server,
    seen: [64]Seen = @splat(.{}),

    fn init(gpa: std.mem.Allocator, app: *App, options: http2.server.Options) !Session {
        rig.fake_ms = 0;
        var peer = try http2.Connection.init(gpa, .client, .{}, rig.clock);
        errdefer peer.deinit();
        return .{ .gpa = gpa, .peer = peer, .server = try .init(gpa, options, rig.clock, app.handler()) };
    }
    fn deinit(s: *Session) void {
        s.peer.deinit();
        s.server.deinit();
    }

    /// Pass octets both ways until neither side has any.
    fn settle(s: *Session) !void {
        while (true) {
            const up = s.peer.pendingOutput();
            if (up.len > 0) {
                try s.server.receive(up);
                s.peer.outputSent(up.len);
            }
            const down = s.server.pendingOutput();
            if (up.len == 0 and down.len == 0) return;
            var rest = down;
            while (rest.len > 0) {
                const got = try s.peer.receive(rest);
                rest = rest[got.consumed..];
                const e = got.event orelse continue;
                switch (e) {
                    .response => |r| s.at(r.stream).* = .{ .status = r.head.status, .length = r.head.content_length, .ended = r.end_stream },
                    .data => |d| {
                        s.at(d.stream).body += d.bytes.len;
                        s.at(d.stream).ended = d.end_stream;
                        try s.peer.release(d.stream, d.bytes.len);
                    },
                    .trailers => |t| {
                        s.at(t.stream).trailers = t.fields.len;
                        s.at(t.stream).ended = true;
                    },
                    .reset => |r| s.at(r.stream).reset = r.code,
                    else => {},
                }
            }
            try s.server.outputSent(down.len);
        }
    }

    fn at(s: *Session, id: u31) *Seen {
        return &s.seen[id];
    }

    fn ask(s: *Session, method: []const u8, path: []const u8) !Seen {
        const id = try s.peer.open(&.{ f(":method", method), f(":scheme", "http"), f(":path", path), f(":authority", "x") }, true);
        try s.settle();
        return s.at(id).*;
    }
};

test "server: answers, lengths, HEAD, 204, handler errors and bad fields" {
    var app: App = .{};
    var s = try Session.init(testing.allocator, &app, .{});
    defer s.deinit();
    try testing.expectEqual(Seen{ .status = 200, .length = 7, .body = 7, .ended = true }, try s.ask("GET", "/"));
    try testing.expectEqual(Seen{ .status = 200, .length = 8, .ended = true }, try s.ask("HEAD", "/"));
    try testing.expectEqual(Seen{ .status = 204, .ended = true }, try s.ask("GET", "/204"));
    for ([_][]const u8{ "/error", "/split", "/bad-length" }) |p| {
        try testing.expectEqual(Seen{ .status = 500, .length = 0, .ended = true }, try s.ask("GET", p));
    }
    try testing.expectEqual(1, app.closed); // the source of /split, never read
    try testing.expectEqual(0, s.server.exchanges.items.len);
    try testing.expectEqual(0, s.server.buffered);
}

test "server: a source is read to its end, then trailers; a short one resets; both are closed once" {
    var app: App = .{};
    var s = try Session.init(testing.allocator, &app, .{ .connection = .{ .max_output = 3000 } });
    defer s.deinit();
    try testing.expectEqual(Seen{ .status = 200, .body = 40_000, .trailers = 1, .ended = true }, try s.ask("GET", "/source"));
    try testing.expectEqual(1, app.closed);
    const short = try s.ask("GET", "/source-short");
    try testing.expectEqual(http2.ErrorCode.internal_error, short.reset.?);
    try testing.expectEqual(2, app.closed);
    try testing.expectEqual(0, (try s.ask("HEAD", "/source")).body);
    try testing.expectEqual(3, app.closed);
}

test "server: content over the limits is 413 or 503 without the handler, and the rest is not wanted" {
    var app: App = .{};
    var s = try Session.init(testing.allocator, &app, .{ .max_request_body = 1000, .max_buffered = 3500 });
    defer s.deinit();
    const kb: [1001]u8 = @splat('b');
    // Announced.
    var id = try s.peer.open(&(post ++ .{f("content-length", "1001")}), false);
    try s.settle();
    try testing.expectEqual(413, s.at(id).status);
    try testing.expectEqual(http2.ErrorCode.no_error, s.at(id).reset.?);
    // Not announced.
    id = try s.peer.open(&post, false);
    _ = try s.peer.sendData(id, &kb, false);
    try s.settle();
    try testing.expectEqual(413, s.at(id).status);
    // Four requests kept open, their fields within the limit and their content not.
    var ids: [4]u31 = undefined;
    for (&ids) |*i| i.* = try s.peer.open(&post, false);
    for (&ids) |*i| {
        _ = try s.peer.sendData(i.*, kb[0..900], false);
        try s.settle();
    }
    try testing.expectEqual(503, s.at(ids[3]).status);
    try testing.expectEqual(0, app.calls);
    _ = try s.peer.sendData(ids[0], "", true);
    try s.settle();
    try testing.expectEqual(200, s.at(ids[0]).status);
    try testing.expectEqual(900, app.last_body);
    try testing.expect(s.server.buffered <= 3500);
}

/// Counts the octets in use, and the most there were.
const Meter = struct {
    child: std.mem.Allocator,
    now: usize = 0,
    peak: usize = 0,

    fn allocator(m: *Meter) std.mem.Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn change(m: *Meter, old: usize, new: usize) void {
        m.now = m.now - old + new;
        m.peak = @max(m.peak, m.now);
    }
    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(p));
        const got = m.child.rawAlloc(n, a, ra) orelse return null;
        m.change(0, n);
        return got;
    }
    fn resize(p: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const m: *Meter = @ptrCast(@alignCast(p));
        if (!m.child.rawResize(b, a, n, ra)) return false;
        m.change(b.len, n);
        return true;
    }
    fn remap(p: *anyopaque, b: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(p));
        const got = m.child.rawRemap(b, a, n, ra) orelse return null;
        m.change(b.len, n);
        return got;
    }
    fn free(p: *anyopaque, b: []u8, a: std.mem.Alignment, ra: usize) void {
        const m: *Meter = @ptrCast(@alignCast(p));
        m.child.rawFree(b, a, ra);
        m.change(b.len, 0);
    }
};

test "server: what content takes in memory stays near what is counted for it" {
    var app: App = .{};
    var meter: Meter = .{ .child = testing.allocator };
    var server = try http2.Server.init(meter.allocator(), .{}, rig.clock, app.handler());
    defer server.deinit();
    var peer = try http2.Connection.init(testing.allocator, .client, .{}, rig.clock);
    defer peer.deinit();
    const fixed = meter.now;
    var ids: [8]u31 = undefined;
    for (&ids) |*id| id.* = try peer.open(&post, false);
    const part: [5000]u8 = @splat('p');
    var sent: usize = 0;
    while (sent < 7_000_000) {
        const before = sent;
        for (ids) |id| {
            sent += try peer.sendData(id, &part, false);
            const up = peer.pendingOutput();
            try server.receive(up);
            peer.outputSent(up.len);
            var down = server.pendingOutput();
            const n = down.len;
            while (down.len > 0) down = down[(try peer.receive(down)).consumed..];
            try server.outputSent(n);
        }
        if (sent == before) return error.Stuck;
    }
    try testing.expect(server.buffered >= sent);
    errdefer std.debug.print("counted {d}, peak {d}\n", .{ server.buffered, meter.peak - fixed });
    // Half as much again for lists that grow, and one old copy while it is moved.
    try testing.expect(meter.peak - fixed <= server.buffered / 4 * 7 + 1_000_000);
}

test "server: the fields of requests that never end are counted too" {
    var app: App = .{};
    var s = try Session.init(testing.allocator, &app, .{ .max_buffered = 1000 });
    defer s.deinit();
    var refused: usize = 0;
    for (0..20) |_| {
        const id = try s.peer.open(&post, false);
        try s.settle();
        refused += @intFromBool(s.at(id).status == 503);
        try testing.expect(s.server.buffered <= 1000);
    }
    try testing.expect(refused >= 10 and refused < 20);
}

test "server: header list over the limit is 431; shutdown finishes what is open" {
    var app: App = .{};
    var s = try Session.init(testing.allocator, &app, .{ .connection = .{ .max_header_list_size = 1000 } });
    defer s.deinit();
    const big: [2000]u8 = @splat('~');
    var id = try s.peer.open(&(get ++ .{f("x", &big)}), true); // before its SETTINGS arrive
    try s.settle();
    try testing.expectEqual(431, s.at(id).status);
    try testing.expectError(error.HeaderListTooLarge, s.peer.open(&(get ++ .{f("x", &big)}), true));
    id = try s.peer.open(&post, false);
    try s.settle();
    try s.server.shutdown();
    try s.settle();
    try testing.expect(!s.server.isDone());
    try testing.expectError(error.GoingAway, s.peer.open(&get, true));
    _ = try s.peer.sendData(id, "end", true);
    try s.settle();
    try testing.expectEqual(200, s.at(id).status);
    try testing.expect(s.server.isDone());
}

test "server: a reset in the middle frees the exchange" {
    var app: App = .{};
    var s = try Session.init(testing.allocator, &app, .{ .connection = .{ .max_output = 100 } });
    defer s.deinit();
    const id = try s.peer.open(&.{ f(":method", "GET"), f(":scheme", "http"), f(":path", "/source"), f(":authority", "x") }, true);
    try s.server.receive(s.peer.pendingOutput());
    s.peer.outputSent(s.peer.pendingOutput().len);
    try testing.expectEqual(1, s.server.exchanges.items.len);
    try s.peer.reset(id, .cancel);
    try s.settle();
    try testing.expectEqual(0, s.server.exchanges.items.len);
    try testing.expectEqual(1, app.closed);
}

fn session(gpa: std.mem.Allocator) !void {
    var app: App = .{};
    var s = try Session.init(gpa, &app, .{});
    defer s.deinit();
    const id = try s.peer.open(&post, false);
    _ = try s.peer.sendData(id, "body", false);
    try s.peer.sendTrailers(id, &.{f("t", "1")});
    try s.settle();
    // The handler allocates too, and its failure is a 500, not the end of the connection.
    if (s.at(id).status == 500) return error.OutOfMemory;
    try testing.expectEqual(200, s.at(id).status);
    _ = try s.ask("GET", "/source");
    _ = try s.ask("GET", "/split");
    try testing.expectEqual(2, app.closed);
}

test "server: every allocation may fail, and nothing leaks" {
    try failEach(session, .{});
}

// ---- over TLS ----

/// Has the interface serveSecure wants and no cryptography: "ciphertext" is the plaintext. It
/// takes and gives a few octets at a time, as a full record buffer would make it.
const FakeTls = struct {
    in: [64]u8 = undefined,
    in_len: usize = 0,
    out: std.ArrayList(u8) = .empty,
    /// close_notify is an octet that HTTP/2 text here never starts a piece with.
    ending: bool = false,
    closed: usize = 0,
    fail_at: ?usize = null,
    /// A bad record behind this many good octets: reading the last of them finds it, and the
    /// next call says so.
    good: usize = std.math.maxInt(usize),
    failed: bool = false,

    fn fail(t: *FakeTls) !void {
        t.failed = true;
        try t.out.appendSlice(testing.allocator, "ALERT");
    }

    pub fn read(t: *FakeTls, buf: []u8) !usize {
        if (t.failed) return error.BadRecord;
        const n = @min(buf.len, t.in_len);
        @memcpy(buf[0..n], t.in[0..n]);
        std.mem.copyForwards(u8, t.in[0 .. t.in_len - n], t.in[n..t.in_len]);
        t.in_len -= n;
        t.good -= n;
        if (t.good == 0) try t.fail();
        return n;
    }
    pub fn write(t: *FakeTls, bytes: []const u8) !usize {
        if (t.failed) return error.BadRecord;
        const n = @min(bytes.len, 100 - @min(100, t.out.items.len));
        try t.out.appendSlice(testing.allocator, bytes[0..n]);
        return n;
    }
    pub fn recvBuffer(t: *FakeTls) []u8 {
        return t.in[t.in_len..];
    }
    pub fn received(t: *FakeTls, n: usize) !void {
        if (t.fail_at) |*left| {
            if (n >= left.*) {
                try t.fail();
                return error.BadRecord;
            }
            left.* -= n;
        }
        t.in_len += n;
    }
    pub fn pendingOutput(t: *const FakeTls) []const u8 {
        return t.out.items;
    }
    pub fn outputSent(t: *FakeTls, n: usize) void {
        std.debug.assert(n == t.out.items.len);
        t.out.clearRetainingCapacity();
    }
    pub fn peerClosed(t: *const FakeTls) bool {
        return t.ending and t.in_len == 0;
    }
    pub fn close(t: *FakeTls) void {
        t.closed += 1;
    }
};

const FakeSocket = struct {
    tls: *FakeTls,
    input: []const u8,
    /// Whether close_notify follows the input.
    clean: bool,
    sent: std.ArrayList(u8) = .empty,
    /// How often sending still works.
    sends: usize = std.math.maxInt(usize),

    pub fn recv(s: *FakeSocket, buf: []u8) !usize {
        const n = @min(buf.len, s.input.len, 33);
        @memcpy(buf[0..n], s.input[0..n]);
        s.input = s.input[n..];
        if (s.input.len == 0 and s.clean) s.tls.ending = true;
        return n;
    }
    pub fn sendAll(s: *FakeSocket, bytes: []const u8) !void {
        if (s.sends == 0) {
            // Half of it left before the timeout, and the next try would work.
            s.sends = std.math.maxInt(usize);
            try s.sent.appendSlice(testing.allocator, bytes[0 .. bytes.len / 2]);
            return error.Timeout;
        }
        s.sends -= 1;
        try s.sent.appendSlice(testing.allocator, bytes);
    }
};

const Secured = struct {
    result: anyerror!?http2.ErrorCode,
    body: usize = 0,
    goaway: ?http2.ErrorCode = null,
    closed: usize,
    tail: [5]u8 = @splat(0),
};

fn secured(input: []const u8, clean: bool, fail_at: ?usize) !Secured {
    var app: App = .{};
    var server: http2.Server = try .init(testing.allocator, .{}, rig.clock, app.handler());
    defer server.deinit();
    var tls: FakeTls = .{ .fail_at = fail_at };
    defer tls.out.deinit(testing.allocator);
    var socket: FakeSocket = .{ .tls = &tls, .input = input, .clean = clean };
    defer socket.sent.deinit(testing.allocator);
    var r: Secured = .{ .result = null, .closed = 0 };
    if (http2.serveSecure(&server, &tls, &socket)) |failure| {
        r.result = if (failure) |x| x.code else null;
    } else |e| r.result = e;
    r.closed = tls.closed;
    @memcpy(&r.tail, socket.sent.items[socket.sent.items.len - 5 ..]);
    var peer: http2.Connection = try .init(testing.allocator, .client, .{}, rig.clock);
    defer peer.deinit();
    _ = try peer.open(&.{ f(":method", "GET"), f(":scheme", "https"), f(":path", "/source"), f(":authority", "x") }, true);
    var rest: []const u8 = socket.sent.items;
    while (rest.len > 0) {
        const got = try peer.receive(rest);
        rest = rest[got.consumed..];
        switch (got.event orelse continue) {
            .data => |d| r.body += d.bytes.len,
            .goaway => |g| r.goaway = g.code,
            else => {},
        }
    }
    return r;
}

test "serveSecure: answers through small buffers, close_notify, truncation, a bad record, a bad peer" {
    var peer: http2.Connection = try .init(testing.allocator, .client, .{}, rig.clock);
    defer peer.deinit();
    _ = try peer.open(&.{ f(":method", "GET"), f(":scheme", "https"), f(":path", "/source"), f(":authority", "x") }, true);
    const input = peer.pendingOutput();

    const clean = try secured(input, true, null);
    try testing.expectEqual(null, try clean.result);
    try testing.expectEqual(40_000, clean.body);
    try testing.expectEqual(1, clean.closed);

    const cut = try secured(input, false, null);
    try testing.expectError(error.Truncated, cut.result);
    try testing.expectEqual(40_000, cut.body);

    const bad = try secured(input[0..60], false, 50);
    try testing.expectError(error.BadRecord, bad.result);
    try testing.expectEqualStrings("ALERT", &bad.tail);

    const rude = try secured("GET / HTTP/1.1\r\n\r\n", false, null);
    try testing.expectEqual(http2.ErrorCode.protocol_error, (try rude.result).?);
    try testing.expectEqual(http2.ErrorCode.protocol_error, rude.goaway.?);
    try testing.expectEqual(1, rude.closed);
}

test "serveSecure: the alert for a bad record behind a good one goes out before any answer" {
    var peer: http2.Connection = try .init(testing.allocator, .client, .{}, rig.clock);
    defer peer.deinit();
    var app: App = .{};
    var server: http2.Server = try .init(testing.allocator, .{}, rig.clock, app.handler());
    defer server.deinit();
    // The preface and SETTINGS, which the server has an answer to.
    const input = peer.pendingOutput();
    var tls: FakeTls = .{ .good = input.len };
    defer tls.out.deinit(testing.allocator);
    var socket: FakeSocket = .{ .tls = &tls, .input = input, .clean = false };
    defer socket.sent.deinit(testing.allocator);
    try testing.expectError(error.BadRecord, http2.serveSecure(&server, &tls, &socket));
    try testing.expect(std.mem.endsWith(u8, socket.sent.items, "ALERT"));
}

const SecureClient = struct {
    tls: FakeTls = .{},
    socket: FakeSocket,
    buffer: [50]u8 = undefined,
    stream: http2.SecureStream(FakeTls, FakeSocket),
    client: http2.Client,

    fn init(x: *SecureClient, input: []const u8, clean: bool) !void {
        x.* = .{ .socket = .{ .tls = &x.tls, .input = input, .clean = clean }, .stream = undefined, .client = undefined };
        x.stream = .init(&x.tls, &x.socket, &x.buffer, &.{});
        x.client = try .init(testing.allocator, &x.stream.reader, &x.stream.writer, .{}, rig.clock);
    }
    fn deinit(x: *SecureClient) void {
        x.client.deinit();
        x.socket.sent.deinit(testing.allocator);
        x.tls.out.deinit(testing.allocator);
    }
};

test "SecureStream: a client's request and answer through small buffers, then close_notify" {
    var s = try Script.init();
    defer s.conn.deinit();
    try s.conn.headers(1, 0, &rig.ok);
    try s.conn.put(.data, es, 1, &@as([3000]u8, @splat('d')));
    var x: SecureClient = undefined;
    try x.init(s.conn.in.items, true);
    defer x.deinit();
    const body: [30_000]u8 = @splat('u');
    var r = try x.client.fetch(.{ .method = "POST", .authority = "a", .body = &body });
    defer r.deinit();
    try testing.expectEqual(3000, r.body.len);
    try x.client.close();
    try testing.expectEqual(0, x.tls.closed);
    try x.stream.close();
    try testing.expectEqual(1, x.tls.closed);

    // All of the upload got there, whole and once.
    var peer: http2.Connection = try .init(testing.allocator, .server, .{}, rig.clock);
    defer peer.deinit();
    var rest: []const u8 = x.socket.sent.items;
    var uploaded: usize = 0;
    var ended = false;
    while (rest.len > 0) {
        const got = try peer.receive(rest);
        rest = rest[got.consumed..];
        switch (got.event orelse continue) {
            .data => |d| {
                uploaded += d.bytes.len;
                ended = d.end_stream;
                try peer.release(d.stream, d.bytes.len);
            },
            .failed => return error.ClientBrokeTheProtocol,
            else => {},
        }
    }
    try testing.expectEqual(body.len, uploaded);
    try testing.expect(ended);
}

test "SecureStream: the end, a cut, a bad record and a failed send are told apart, and failures stay" {
    var s = try Script.init();
    defer s.conn.deinit();
    try s.conn.headers(1, 0, &rig.ok);
    {
        var x: SecureClient = undefined;
        try x.init(s.conn.in.items, true);
        defer x.deinit();
        try testing.expectError(error.ConnectionLost, x.client.fetch(request));
        try testing.expectEqual(null, x.stream.failure);
    }
    {
        var x: SecureClient = undefined;
        try x.init(s.conn.in.items, false);
        defer x.deinit();
        try testing.expectError(error.ReadFailed, x.client.fetch(request));
        try testing.expectEqual(error.Truncated, x.stream.failure.?);
        try testing.expectError(error.Truncated, x.stream.close());
        try testing.expectEqual(0, x.tls.closed);
    }
    {
        var x: SecureClient = undefined;
        try x.init(s.conn.in.items, false);
        defer x.deinit();
        x.tls.fail_at = 10;
        try testing.expectError(error.ReadFailed, x.client.fetch(request));
        try testing.expectEqual(error.BadRecord, x.stream.failure.?);
        try testing.expect(std.mem.endsWith(u8, x.socket.sent.items, "ALERT"));
    }
    {
        var x: SecureClient = undefined;
        try x.init(s.conn.in.items, false);
        defer x.deinit();
        x.socket.sends = 0;
        try testing.expectError(error.WriteFailed, x.client.fetch(request));
        try testing.expectEqual(error.Timeout, x.stream.failure.?);
        const sent = x.socket.sent.items.len;
        try testing.expect(sent > 0);
        try testing.expectError(error.WriteFailed, x.client.fetch(request));
        try testing.expectError(error.ReadFailed, x.stream.reader.peekGreedy(1));
        try testing.expectError(error.Timeout, x.stream.close());
        try testing.expectEqual(sent, x.socket.sent.items.len); // half a record is not followed by more
    }
}

test "SecureStream: a buffered writer keeps the order" {
    var tls: FakeTls = .{};
    defer tls.out.deinit(testing.allocator);
    var socket: FakeSocket = .{ .tls = &tls, .input = "", .clean = false };
    defer socket.sent.deinit(testing.allocator);
    var read_buffer: [1]u8 = undefined;
    var write_buffer: [8]u8 = undefined;
    var stream: http2.SecureStream(FakeTls, FakeSocket) = .init(&tls, &socket, &read_buffer, &write_buffer);
    try stream.writer.writeAll("one");
    try testing.expectEqual(0, socket.sent.items.len);
    try stream.writer.writeAll(" and two");
    try stream.writer.splatByteAll('.', 20);
    try stream.writer.writeAll("end");
    try stream.close();
    try testing.expectEqualStrings("one and two" ++ "...................." ++ "end", socket.sent.items);
}

// ---- client ----

/// What a server sends, prepared in advance; numbers are 1, 3, 5 in the order of the requests.
const Script = struct {
    conn: rig.Rig,

    fn init() !Script {
        var r = try rig.Rig.raw(.server, .{});
        errdefer r.deinit();
        try r.setting(.max_concurrent_streams, 10);
        try r.put(.settings, http2.frame.flag.ack, 0, "");
        return .{ .conn = r };
    }
};

const Fixture = struct {
    reader: std.Io.Reader,
    writer: std.Io.Writer.Allocating,
    client: http2.Client,

    fn init(x: *Fixture, gpa: std.mem.Allocator, script: []const u8, options: http2.client.Options) !void {
        x.reader = .fixed(script);
        x.writer = .init(gpa);
        errdefer x.writer.deinit();
        x.client = try .init(gpa, &x.reader, &x.writer.writer, options, rig.clock);
    }
    fn deinit(x: *Fixture) void {
        x.client.deinit();
        x.writer.deinit();
    }
};

const request: http2.client.Request = .{ .authority = "a" };
const es = http2.frame.flag.end_stream;

test "client: three requests at once, answered out of order" {
    var s = try Script.init();
    defer s.conn.deinit();
    const c = &s.conn;
    try c.headers(3, es, &.{f(":status", "404")});
    try c.headers(1, 0, &.{f(":status", "103")});
    try c.headers(1, 0, &(rig.ok ++ .{f("x", "y")}));
    try c.put(.data, 0, 1, "ab");
    try c.headers(5, 0, &rig.ok);
    try c.put(.data, es, 5, "five");
    try c.put(.data, 0, 1, "cd");
    try c.headers(1, es, &.{f("t", "1")});
    var x: Fixture = undefined;
    try x.init(testing.allocator, c.in.items, .{});
    defer x.deinit();
    var ids: [3]u31 = undefined;
    for (&ids) |*id| id.* = try x.client.start(request);
    var one = try x.client.finish(ids[0]);
    defer one.deinit();
    try testing.expectEqualStrings("abcd", one.body);
    try testing.expectEqualStrings("y", one.get("x").?);
    try testing.expectEqual(1, one.trailers.len);
    var two = try x.client.finish(ids[1]);
    defer two.deinit();
    try testing.expectEqual(404, two.status);
    try testing.expectError(error.UnknownRequest, x.client.finish(ids[1]));
}

fn expectOutcome(want: anyerror, script: *const Script, options: http2.client.Options) !void {
    var x: Fixture = undefined;
    try x.init(testing.allocator, script.conn.in.items, options);
    defer x.deinit();
    try testing.expectError(want, x.client.fetch(request));
}

test "client: how a request can fail" {
    {
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.headers(1, 0, &rig.ok);
        try s.conn.put(.data, 0, 1, "cut off");
        try expectOutcome(error.ConnectionLost, &s, .{});
        try expectOutcome(error.ResponseTooLarge, &s, .{ .max_response_body = 6 });
    }
    {
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.word(.rst_stream, 1, 7);
        try expectOutcome(error.NotProcessed, &s, .{});
    }
    {
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.word(.rst_stream, 1, 2);
        try expectOutcome(error.StreamReset, &s, .{});
    }
    {
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.put(.goaway, 0, 0, "\x00\x00\x00\x00\x00\x00\x00\x00");
        try expectOutcome(error.NotProcessed, &s, .{});
    }
    { // GOAWAY names the last stream that may have been processed, and that one is answered.
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.put(.goaway, 0, 0, "\x00\x00\x00\x01\x00\x00\x00\x00");
        try s.conn.headers(1, es, &rig.ok);
        var x: Fixture = undefined;
        try x.init(testing.allocator, s.conn.in.items, .{});
        defer x.deinit();
        var got = try x.client.fetch(request);
        defer got.deinit();
        try testing.expectEqual(200, got.status);
    }
    { // Without the answer it is lost, not safe to send again.
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.put(.goaway, 0, 0, "\x00\x00\x00\x01\x00\x00\x00\x00");
        try expectOutcome(error.ConnectionLost, &s, .{});
    }
    {
        var s = try Script.init();
        defer s.conn.deinit();
        try s.conn.put(.data, 0, 0, "x");
        try expectOutcome(error.ConnectionLost, &s, .{});
    }
}

test "client: an answer before the upload is done stops the upload" {
    var s = try Script.init();
    defer s.conn.deinit();
    try s.conn.headers(1, es, &.{f(":status", "413")});
    var x: Fixture = undefined;
    try x.init(testing.allocator, s.conn.in.items, .{});
    defer x.deinit();
    const big: [200_000]u8 = @splat('u');
    var r = try x.client.fetch(.{ .method = "POST", .authority = "a", .body = &big });
    defer r.deinit();
    try testing.expectEqual(413, r.status);
    try testing.expectEqual(0, x.client.conn.streamCount());
}

fn fetchOnce(gpa: std.mem.Allocator, script: []const u8) !void {
    var x: Fixture = undefined;
    try x.init(gpa, script, .{ .connection = .{} });
    defer x.deinit();
    var r = x.client.fetch(.{ .method = "POST", .authority = "a", .body = "up" }) catch |e| switch (e) {
        // The writer here is memory, too.
        error.WriteFailed => return error.OutOfMemory,
        else => return e,
    };
    r.deinit();
}

test "client: every allocation may fail, and nothing leaks" {
    var s = try Script.init();
    defer s.conn.deinit();
    try s.conn.headers(1, 0, &(rig.ok ++ .{f("x", "y")}));
    try s.conn.put(.data, 0, 1, "content");
    try s.conn.headers(1, es, &.{f("t", "1")});
    try failEach(fetchOnce, .{s.conn.in.items});
}
