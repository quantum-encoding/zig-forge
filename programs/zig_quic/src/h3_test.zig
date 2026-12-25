//! HTTP/3 over the virtual network: exchanges between our client and server, then a peer that
//! writes whatever bytes it likes on its streams.
const std = @import("std");
const quic = @import("zig_quic");
const sim = @import("sim.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Sim = sim.Sim;
const h3 = quic.h3;
const Field = h3.Field;

/// A simulation with an HTTP/3 layer on both ends.
const Pair = struct {
    s: *Sim,
    client: h3.Connection,
    server: ?h3.Connection = null,
    client_closed: ?quic.connection.Closed = null,
    server_closed: ?quic.connection.Closed = null,
    /// What the server saw and what the client got back, as text.
    server_log: std.ArrayList(u8) = .empty,
    client_log: std.ArrayList(u8) = .empty,
    /// Answers every finished request when set; tests that want control leave it off.
    serve: bool = true,
    connected: bool = false,
    large: usize = 0,
    large_sent: std.AutoHashMapUnmanaged(u64, usize) = .empty,

    fn create(o: sim.Options, config: h3.Config) !*Pair {
        const p = try gpa.create(Pair);
        errdefer gpa.destroy(p);
        const s = try Sim.create(gpa, o);
        p.* = .{ .s = s, .client = .init(gpa, s.client, config) };
        return p;
    }

    fn destroy(p: *Pair) void {
        p.client.deinit();
        if (p.server) |*x| x.deinit();
        p.server_log.deinit(gpa);
        p.client_log.deinit(gpa);
        p.large_sent.deinit(gpa);
        p.s.destroy();
        gpa.destroy(p);
    }

    fn log(list: *std.ArrayList(u8), what: []const u8, fields: []const Field) !void {
        try list.print(gpa, "{s}(", .{what});
        for (fields) |f| try list.print(gpa, "{s}={s};", .{ f.name, f.value });
        try list.appendSlice(gpa, ")");
    }

    fn events(p: *Pair) !void {
        while (p.s.server.nextEvent()) |x| {
            if (p.server == null) p.server = .init(gpa, x.connection, p.client.config);
            p.server.?.onQuic(p.s.now, x.event);
            try p.serverEvents();
        }
        while (p.s.client.nextEvent()) |x| {
            p.client.onQuic(p.s.now, x);
            try p.clientEvents();
        }
    }

    fn serverEvents(p: *Pair) !void {
        const h = &p.server.?;
        while (h.nextEvent()) |ev| switch (ev) {
            .headers => |m| try log(&p.server_log, "headers", m.fields),
            .trailers => |m| try log(&p.server_log, "trailers", m.fields),
            .body => |id| try drain(h, id, &p.server_log),
            .finished => |id| {
                try p.server_log.appendSlice(gpa, "end ");
                if (!p.serve) continue;
                try h.sendResponse(id, &.{ .{ .name = ":status", .value = "200" }, .{ .name = "x-served-by", .value = "zig_quic" } }, false);
                if (p.large > 0) {
                    try p.large_sent.put(gpa, id, 0);
                    try p.pump(id);
                } else {
                    try testing.expectEqual(5, try h.sendBody(id, "hello"));
                    try h.finish(id);
                }
            },
            .writable => |id| try p.pump(id),
            .aborted => |a| try p.server_log.print(gpa, "aborted({x}) ", .{a.code}),
            .stopped => |a| try p.server_log.print(gpa, "stopped({x}) ", .{a.code}),
            .goaway => |id| try p.server_log.print(gpa, "goaway({d}) ", .{id}),
            .closed => |c| p.server_closed = c,
            .connected, .requests_available => {},
        };
    }

    fn pump(p: *Pair, id: u64) !void {
        const sent = p.large_sent.getPtr(id) orelse return;
        const chunk: [10_000]u8 = @splat('z');
        while (sent.* < p.large) {
            const n = try p.server.?.sendBody(id, chunk[0..@min(chunk.len, p.large - sent.*)]);
            if (n == 0) return;
            sent.* += n;
        }
        try p.server.?.finish(id);
    }

    fn clientEvents(p: *Pair) !void {
        const h = &p.client;
        while (h.nextEvent()) |ev| switch (ev) {
            .connected => p.connected = true,
            .headers => |m| try log(&p.client_log, "headers", m.fields),
            .trailers => |m| try log(&p.client_log, "trailers", m.fields),
            .body => |id| try drain(h, id, &p.client_log),
            .finished => try p.client_log.appendSlice(gpa, "end "),
            .aborted => |a| try p.client_log.print(gpa, "aborted({x}) ", .{a.code}),
            .stopped => |a| try p.client_log.print(gpa, "stopped({x}) ", .{a.code}),
            .goaway => |id| try p.client_log.print(gpa, "goaway({d}) ", .{id}),
            .closed => |c| p.client_closed = c,
            .writable, .requests_available => {},
        };
    }

    fn drain(h: *h3.Connection, id: u64, list: *std.ArrayList(u8)) !void {
        var buf: [777]u8 = undefined;
        while (true) {
            const n = try h.readBody(id, &buf);
            if (n == 0) return;
            try list.appendSlice(gpa, buf[0..n]);
        }
    }

    fn step(p: *Pair) !void {
        try testing.expect(try p.s.step());
        try p.events();
    }

    fn connect(p: *Pair) !void {
        while (!p.connected or p.server == null or !p.client.got_settings or !p.server.?.got_settings) try p.step();
    }

    /// Run until nothing is under way any more.
    fn settle(p: *Pair) !void {
        const until = p.s.now + 1_000_000;
        while (try p.s.stepBefore(until)) try p.events();
        try p.events();
    }
};

const get = [_]Field{
    .{ .name = ":method", .value = "GET" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":authority", .value = "quic.test" },
    .{ .name = ":path", .value = "/" },
    .{ .name = "user-agent", .value = "zig_quic test" },
};

const post = [_]Field{
    .{ .name = ":method", .value = "POST" },
    .{ .name = ":scheme", .value = "https" },
    .{ .name = ":authority", .value = "quic.test" },
    .{ .name = ":path", .value = "/up" },
};

test "a request and its response" {
    const p = try Pair.create(.{}, .{});
    defer p.destroy();
    try p.connect();
    _ = try p.client.sendRequest(&get, true);
    try p.settle();
    try testing.expectEqualStrings("headers(:method=GET;:scheme=https;:authority=quic.test;:path=/;user-agent=zig_quic test;)end ", p.server_log.items);
    try testing.expectEqualStrings("headers(:status=200;x-served-by=zig_quic;)helloend ", p.client_log.items);
    try testing.expectEqual(0, p.client.active());
    try testing.expectEqual(0, p.server.?.active());
}

test "bodies both ways, trailers, and an interim response" {
    const p = try Pair.create(.{}, .{});
    defer p.destroy();
    p.serve = false;
    try p.connect();
    const id = try p.client.sendRequest(&(post ++ .{Field{ .name = "content-length", .value = "11" }}), false);
    try testing.expectEqual(6, try p.client.sendBody(id, "hello "));
    try testing.expectEqual(5, try p.client.sendBody(id, "there"));
    try p.client.sendTrailers(id, &.{.{ .name = "x-sum", .value = "42" }});
    try p.settle();
    try testing.expectEqualStrings("headers(:method=POST;:scheme=https;:authority=quic.test;:path=/up;content-length=11;)hello theretrailers(x-sum=42;)end ", p.server_log.items);
    const h = &p.server.?;
    try h.sendResponse(id, &.{.{ .name = ":status", .value = "103" }}, false);
    try h.sendResponse(id, &.{.{ .name = ":status", .value = "204" }}, true);
    try p.settle();
    try testing.expectEqualStrings("headers(:status=103;)headers(:status=204;)end ", p.client_log.items);
}

test "two hundred requests on a bad link, with the dynamic table at work" {
    for (0..5) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        const p = try Pair.create(.{ .seed = seed, .link = .{ .loss = 50, .reorder = 100 } }, .{ .qpack_table_capacity = 512 });
        defer p.destroy();
        try p.connect();
        var sent: usize = 0;
        while (sent < 200 or p.client.active() > 0) {
            while (sent < 200) : (sent += 1) {
                var v: [8]u8 = undefined;
                const value = try std.fmt.bufPrint(&v, "{d}", .{sent % 7});
                _ = p.client.sendRequest(&(get ++ .{ Field{ .name = "x-kind", .value = value }, Field{ .name = "authorization", .value = "secret", .sensitive = true } }), true) catch |e| {
                    try testing.expectEqual(error.StreamLimit, e);
                    break;
                };
            }
            try p.step();
            try testing.expect(p.client_closed == null and p.server_closed == null);
        }
        try testing.expectEqual(200, std.mem.count(u8, p.client_log.items, "helloend"));
        try testing.expectEqual(200, std.mem.count(u8, p.server_log.items, "authorization=secret"));
        try testing.expect(p.server.?.decoder.table.inserted > 0);
        for (0..p.client.encoder.table.entries.items.len) |i| {
            if (i < p.client.encoder.table.head) continue;
            try testing.expect(!std.mem.eql(u8, p.client.encoder.table.entries.items[i].value(), "secret"));
        }
    }
}

test "a large body waits for flow control instead of memory" {
    const p = try Pair.create(.{}, .{});
    defer p.destroy();
    p.large = 5_000_000;
    p.s.server_config.stream_send_buffer = 100_000;
    try p.connect();
    _ = try p.client.sendRequest(&get, true);
    while (!std.mem.endsWith(u8, p.client_log.items, "end ")) try p.step();
    // One more is in the header value "zig_quic".
    try testing.expectEqual(5_000_000 + 1, std.mem.count(u8, p.client_log.items, "z"));
    try testing.expect(std.mem.endsWith(u8, p.client_log.items, "zend "));
}

test "a request body of many datagrams arrives piece by piece" {
    const p = try Pair.create(.{ .link = .{ .loss = 30, .reorder = 50 } }, .{});
    defer p.destroy();
    try p.connect();
    const id = try p.client.sendRequest(&post, false);
    const body: [200_000]u8 = @splat('u');
    // Two DATA frames, each far longer than a datagram.
    try testing.expectEqual(120_000, try p.client.sendBody(id, body[0..120_000]));
    try testing.expectEqual(80_000, try p.client.sendBody(id, body[120_000..]));
    try p.client.finish(id);
    try p.settle();
    try testing.expectEqual(200_000, std.mem.count(u8, p.server_log.items, "uu") * 2);
    try testing.expect(std.mem.endsWith(u8, p.server_log.items, "uend "));
    try testing.expect(std.mem.endsWith(u8, p.client_log.items, "helloend "));
}

test "goaway: requests under way finish, new ones are refused" {
    const p = try Pair.create(.{}, .{});
    defer p.destroy();
    try p.connect();
    _ = try p.client.sendRequest(&get, true);
    try p.settle();
    try p.server.?.goaway();
    // This one crosses the GOAWAY on the way.
    _ = try p.client.sendRequest(&get, true);
    try p.settle();
    try testing.expect(std.mem.endsWith(u8, p.client_log.items, "goaway(4) aborted(10b) stopped(10b) ") or
        std.mem.endsWith(u8, p.client_log.items, "goaway(4) aborted(10b) "));
    try testing.expectError(error.GoingAway, p.client.sendRequest(&get, true));
}

test "cancelling a request tells the server" {
    const p = try Pair.create(.{}, .{});
    defer p.destroy();
    p.serve = false;
    try p.connect();
    const id = try p.client.sendRequest(&post, false);
    try p.settle();
    p.client.cancel(id, .request_cancelled);
    try p.settle();
    try testing.expect(std.mem.find(u8, p.server_log.items, "aborted(10c)") != null);
    try testing.expectEqual(0, p.client.active());
}

test "a request cancelled with news of it still queued is not opened again" {
    const p = try Pair.create(.{}, .{});
    defer p.destroy();
    p.serve = false;
    try p.connect();
    const id = try p.client.sendRequest(&post, false);
    try p.settle();
    _ = try p.client.sendBody(id, "more");
    try p.s.flush();
    // Deliver it, but cancel before the event is taken.
    const until = p.s.now + 15_000;
    while (try p.s.stepBefore(until)) {}
    p.server.?.cancel(id, .request_cancelled);
    while (p.s.server.nextEvent()) |x| p.server.?.onQuic(p.s.now, x.event);
    while (p.server.?.nextEvent()) |_| {}
    try testing.expectEqual(0, p.server.?.active());
}

test "what the application may not send" {
    const p = try Pair.create(.{}, .{ .max_field_section = 1000 });
    defer p.destroy();
    try p.connect();
    const long: [1000]u8 = @splat('a');
    try testing.expectError(error.InvalidMessage, p.client.sendRequest(get[1..], true));
    try testing.expectError(error.InvalidMessage, p.client.sendRequest(&(get ++ .{Field{ .name = "X-Upper", .value = "a" }}), true));
    try testing.expectError(error.InvalidMessage, p.client.sendRequest(&(get ++ .{Field{ .name = "x", .value = "a\r\nb: c" }}), true));
    try testing.expectError(error.FieldsTooLarge, p.client.sendRequest(&(get ++ .{Field{ .name = "x", .value = &long }}), true));
    try testing.expectEqual(0, p.client.active());
}

// ---- a peer that writes raw bytes ----

/// The whole connection fails with `code`.
const Conn = struct { what: []const u8, bytes: []const u8, code: h3.Code, fin: bool = false };

/// HEADERS with a literal section: names and values under 7 and 127 bytes.
/// Only called at compile time.
fn headersFrame(comptime fields: []const [2][]const u8) []const u8 {
    var body: []const u8 = &.{ 0, 0 };
    for (fields) |f| {
        const name_len = if (f[0].len < 7) &[_]u8{0x20 | f[0].len} else &[_]u8{ 0x27, f[0].len - 7 };
        body = body ++ name_len ++ f[0] ++ &[_]u8{f[1].len} ++ f[1];
    }
    const len: [2]u8 = .{ 0x40 | body.len >> 8, body.len & 0xff };
    return &[_]u8{0x01} ++ &len ++ body;
}

const good = [_][2][]const u8{ .{ ":method", "GET" }, .{ ":scheme", "https" }, .{ ":authority", "a" }, .{ ":path", "/" } };
const good_headers = headersFrame(&good);

const on_request = [_]Conn{
    .{ .what = "DATA first", .bytes = &.{ 0x00, 1, 'x' }, .code = .frame_unexpected },
    .{ .what = "DATA after trailers", .bytes = good_headers ++ headersFrame(&.{.{ "a", "b" }}) ++ &[_]u8{ 0, 1, 'x' }, .code = .frame_unexpected },
    .{ .what = "a third field section", .bytes = good_headers ++ headersFrame(&.{.{ "a", "b" }}) ++ headersFrame(&.{.{ "a", "b" }}), .code = .frame_unexpected },
    .{ .what = "HEADERS in a CONNECT tunnel", .bytes = headersFrame(&.{ .{ ":method", "CONNECT" }, .{ ":authority", "a:1" } }) ++ headersFrame(&.{.{ "a", "b" }}), .code = .frame_unexpected },
    .{ .what = "SETTINGS on a request stream", .bytes = &.{ 0x04, 0 }, .code = .frame_unexpected },
    .{ .what = "GOAWAY on a request stream", .bytes = &.{ 0x07, 1, 0 }, .code = .frame_unexpected },
    .{ .what = "PUSH_PROMISE from a client", .bytes = &.{ 0x05, 1, 0 }, .code = .frame_unexpected },
    .{ .what = "HTTP/2 PRIORITY", .bytes = &.{ 0x02, 0 }, .code = .frame_unexpected },
    .{ .what = "HTTP/2 PING", .bytes = &.{ 0x06, 0 }, .code = .frame_unexpected },
    .{ .what = "a frame cut short", .bytes = &.{ 0x01, 5, 0, 0 }, .code = .frame_error, .fin = true },
    .{ .what = "DATA cut short", .bytes = good_headers ++ &[_]u8{ 0x00, 5, 'x' }, .code = .frame_error, .fin = true },
    .{ .what = "a frame header cut short", .bytes = good_headers ++ &[_]u8{0x00}, .code = .frame_error, .fin = true },
    .{ .what = "QPACK that refers to nothing", .bytes = &.{ 0x01, 3, 0, 0, 0x80 }, .code = .qpack_decompression_failed },
    .{ .what = "QPACK with no prefix", .bytes = &.{ 0x01, 0 }, .code = .qpack_decompression_failed },
};

const on_control = [_]Conn{
    .{ .what = "control stream without SETTINGS first", .bytes = &.{ 0x00, 0x07, 1, 0 }, .code = .missing_settings },
    .{ .what = "unknown frame before SETTINGS", .bytes = &.{ 0x00, 0x21, 0 }, .code = .missing_settings },
    .{ .what = "SETTINGS twice", .bytes = &.{ 0x00, 0x04, 0, 0x04, 0 }, .code = .frame_unexpected },
    .{ .what = "a setting twice", .bytes = &.{ 0x00, 0x04, 4, 0x06, 1, 0x06, 1 }, .code = .settings_error },
    .{ .what = "an HTTP/2 setting", .bytes = &.{ 0x00, 0x04, 2, 0x02, 1 }, .code = .settings_error },
    .{ .what = "SETTINGS cut short", .bytes = &.{ 0x00, 0x04, 1, 0x06 }, .code = .frame_error },
    .{ .what = "DATA on the control stream", .bytes = &.{ 0x00, 0x04, 0, 0x00, 1, 'x' }, .code = .frame_unexpected },
    .{ .what = "HEADERS on the control stream", .bytes = &.{ 0x00, 0x04, 0, 0x01, 0 }, .code = .frame_unexpected },
    .{ .what = "GOAWAY that goes up", .bytes = &.{ 0x00, 0x04, 0, 0x07, 1, 4, 0x07, 1, 8 }, .code = .id_error },
    .{ .what = "GOAWAY of the wrong length", .bytes = &.{ 0x00, 0x04, 0, 0x07, 2, 4, 4 }, .code = .frame_error },
    .{ .what = "MAX_PUSH_ID that goes down", .bytes = &.{ 0x00, 0x04, 0, 0x0d, 1, 4, 0x0d, 1, 3 }, .code = .id_error },
    .{ .what = "CANCEL_PUSH of nothing", .bytes = &.{ 0x00, 0x04, 0, 0x03, 1, 0 }, .code = .id_error },
    .{ .what = "a control frame of absurd length", .bytes = &.{ 0x00, 0x04, 0, 0x07, 0x80, 1, 0, 0 }, .code = .excessive_load },
    .{ .what = "the control stream ends", .bytes = &.{ 0x00, 0x04, 0 }, .code = .closed_critical_stream, .fin = true },
    .{ .what = "the QPACK encoder stream ends", .bytes = &.{0x02}, .code = .closed_critical_stream, .fin = true },
    .{ .what = "a push stream from a client", .bytes = &.{ 0x01, 0 }, .code = .stream_creation_error },
    .{ .what = "rubbish on the QPACK encoder stream", .bytes = &.{ 0x02, 0x00 }, .code = .qpack_encoder_stream_error },
    .{ .what = "rubbish on the QPACK decoder stream", .bytes = &.{ 0x03, 0x00 }, .code = .qpack_decoder_stream_error },
};

/// A server with HTTP/3 facing a client without: it gets `bytes` on one new stream.
fn rawPeer(dir: quic.stream.Dir, bytes: []const u8, fin: bool) !*Pair {
    const p = try Pair.create(.{}, .{});
    errdefer p.destroy();
    p.serve = false;
    while (p.server == null or !p.s.client.isConfirmed()) {
        try testing.expect(try p.s.step());
        while (p.s.server.nextEvent()) |x| {
            if (p.server == null) p.server = .init(gpa, x.connection, .{});
            p.server.?.onQuic(p.s.now, x.event);
            try p.serverEvents();
        }
    }
    while (p.s.client.nextEvent()) |_| {}
    const id = try p.s.client.open(dir);
    _ = try p.s.client.write(id, bytes);
    if (fin) try p.s.client.finishStream(id);
    const until = p.s.now + 500_000;
    while (try p.s.stepBefore(until)) {
        while (p.s.server.nextEvent()) |x| {
            p.server.?.onQuic(p.s.now, x.event);
            try p.serverEvents();
        }
        while (p.s.client.nextEvent()) |ev| if (ev == .closed) {
            p.client_closed = ev.closed;
        };
    }
    return p;
}

test "connection errors: each rule with its code" {
    for ([_]struct { quic.stream.Dir, []const Conn }{ .{ .bidi, &on_request }, .{ .uni, &on_control } }) |group| {
        for (group[1]) |c| {
            errdefer std.debug.print("case: {s}\n", .{c.what});
            const p = try rawPeer(group[0], c.bytes, c.fin);
            defer p.destroy();
            const closed = p.client_closed orelse return error.TestExpectedError;
            try testing.expect(closed.application);
            try testing.expectEqual(@backingInt(c.code), closed.code);
        }
    }
}

test "unknown frames, settings and streams are ignored" {
    {
        const p = try rawPeer(.uni, &.{ 0x00, 0x04, 6, 0x40, 0x99, 1, 0x21, 0x41, 0x23, 0x21, 3, 1, 2, 3, 0x40, 0x5f, 0 }, false);
        defer p.destroy();
        try testing.expect(p.client_closed == null and p.server.?.got_settings);
    }
    {
        const p = try rawPeer(.uni, &.{ 0x40, 0x54, 1, 2, 3 }, true);
        defer p.destroy();
        try testing.expect(p.client_closed == null);
    }
    {
        const p = try rawPeer(.bidi, comptime &[_]u8{ 0x21, 2, 9, 9 } ++ good_headers ++ &[_]u8{ 0x21, 0, 0x00, 1, 'x', 0x21, 1, 0 }, true);
        defer p.destroy();
        try testing.expectEqualStrings("headers(:method=GET;:scheme=https;:authority=a;:path=/;)xend ", p.server_log.items);
    }
}

test "malformed requests are refused one by one; the connection lives" {
    const cases = comptime [_]struct { what: []const u8, bytes: []const u8, code: h3.Code = .message_error }{
        .{ .what = "no :method", .bytes = headersFrame(good[1..]) },
        .{ .what = "no :path", .bytes = headersFrame(good[0..3]) },
        .{ .what = "no :authority or host", .bytes = headersFrame(&.{ good[0], good[1], good[3] }) },
        .{ .what = "empty :path", .bytes = headersFrame(&.{ good[0], good[1], good[2], .{ ":path", "" } }) },
        .{ .what = "relative :path", .bytes = headersFrame(&.{ good[0], good[1], good[2], .{ ":path", "x" } }) },
        .{ .what = ":method twice", .bytes = headersFrame(&(good ++ .{good[0]})) },
        .{ .what = "unknown pseudo-header", .bytes = headersFrame(&(good ++ .{[2][]const u8{ ":x", "y" }})) },
        .{ .what = ":status in a request", .bytes = headersFrame(&(good ++ .{[2][]const u8{ ":status", "200" }})) },
        .{ .what = "pseudo-header after a field", .bytes = headersFrame(&(good[0..3].* ++ .{ [2][]const u8{ "a", "b" }, good[3] })) },
        .{ .what = "upper case name", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "Abc", "y" }})) },
        .{ .what = "empty name", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "", "y" }})) },
        .{ .what = "space in a name", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "a b", "y" }})) },
        .{ .what = "CR LF in a value", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "a", "x\r\ny: z" }})) },
        .{ .what = "NUL in a value", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "a", "x\x00" }})) },
        .{ .what = "a value ending in a blank", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "a", "x " }})) },
        .{ .what = "connection", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "connection", "close" }})) },
        .{ .what = "transfer-encoding", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "transfer-encoding", "chunked" }})) },
        .{ .what = "te other than trailers", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "te", "gzip" }})) },
        .{ .what = "host that is not :authority", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "host", "b" }})) },
        .{ .what = "content-length with a sign", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "content-length", "+1" }})) },
        .{ .what = "two content-lengths", .bytes = headersFrame(&(good ++ .{ [2][]const u8{ "content-length", "1" }, [2][]const u8{ "content-length", "2" } })) },
        .{ .what = "less than content-length", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "content-length", "2" }})) ++ &[_]u8{ 0, 1, 'x' } },
        .{ .what = "more than content-length", .bytes = headersFrame(&(good ++ .{[2][]const u8{ "content-length", "1" }})) ++ &[_]u8{ 0, 2, 'x', 'x' } },
        .{ .what = "pseudo-header in trailers", .bytes = good_headers ++ headersFrame(&.{good[0]}) },
        .{ .what = "CONNECT with a :path", .bytes = headersFrame(&.{ .{ ":method", "CONNECT" }, good[2], good[3] }) },
        .{ .what = "nothing at all", .bytes = "", .code = .request_incomplete },
        .{ .what = "a field section too long to be allowed", .bytes = &.{ 0x01, 0x80, 0x10, 0, 0 }, .code = .excessive_load },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.what});
        const p = try rawPeer(.bidi, c.bytes, true);
        defer p.destroy();
        try testing.expect(p.client_closed == null);
        var want: [32]u8 = undefined;
        const text = try std.fmt.bufPrint(&want, "aborted({x}) ", .{@backingInt(c.code)});
        errdefer std.debug.print("found {s}\n", .{p.server_log.items});
        try testing.expect(std.mem.endsWith(u8, p.server_log.items, text));
        try testing.expect(std.mem.find(u8, p.server_log.items, "end ") == null);
        // The next request is served as if nothing had happened.
        const id = try p.s.client.open(.bidi);
        _ = try p.s.client.write(id, good_headers);
        try p.s.client.finishStream(id);
        const until = p.s.now + 100_000;
        while (try p.s.stepBefore(until)) while (p.s.server.nextEvent()) |x| {
            p.server.?.onQuic(p.s.now, x.event);
            try p.serverEvents();
        };
        try testing.expect(std.mem.endsWith(u8, p.server_log.items, ":path=/;)end "));
    }
}

test "responses: what a client refuses" {
    const Checker = quic.h3_message.Checker;
    const status = struct {
        fn f(comptime v: []const u8) Field {
            return .{ .name = ":status", .value = v };
        }
    }.f;
    var c: Checker = .initResponse(.{ .is_head = false, .is_connect = false });
    try testing.expectError(error.Malformed, c.onHeaders(&.{}));
    for ([_]Field{ status("20"), status("2000"), status("abc"), status("099"), status("101"), .{ .name = ":path", .value = "/" } }) |f| {
        try testing.expectError(error.Malformed, c.onHeaders(&.{f}));
    }
    try testing.expect(!try c.onHeaders(&.{status("100")}));
    const length: Field = .{ .name = "content-length", .value = "5" };
    try testing.expect(try c.onHeaders(&.{ status("200"), length }));
    try testing.expectError(error.Malformed, c.finish());
    // HEAD, 204 and 304 say a length and send nothing.
    c = .initResponse(.{ .is_head = true, .is_connect = false });
    _ = try c.onHeaders(&.{ status("200"), length });
    try c.finish();
    try testing.expectError(error.Malformed, c.onData(5));
    c = .initResponse(.{ .is_head = false, .is_connect = false });
    _ = try c.onHeaders(&.{ status("304"), length });
    try c.finish();
}

test "hostile: random bytes on request and control streams" {
    var prng: std.Random.DefaultPrng = .init(114);
    const rng = prng.random();
    for (0..300) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var bytes: [400]u8 = undefined;
        const n = rng.uintAtMost(usize, bytes.len);
        rng.bytes(bytes[0..n]);
        for (bytes[0..n]) |*b| if (rng.boolean()) {
            b.* %= 16;
        };
        const uni = rng.boolean();
        if (uni and n > 3) bytes[0..3].* = .{ rng.uintLessThan(u8, 4), 4, 0 };
        const p = try rawPeer(if (uni) .uni else .bidi, bytes[0..n], rng.boolean());
        p.destroy();
    }
}
