//! The connection against a peer whose frames are written here octet by octet, so that it can
//! break every rule (rig.zig).

const std = @import("std");
const http2 = @import("http2");
const frame = http2.frame;
const testing = std.testing;
const gpa = testing.allocator;
const ErrorCode = http2.ErrorCode;
const flag = frame.flag;

const rig = @import("rig.zig");
const Rig = rig.Rig;
const f = rig.f;
const get = rig.get;
const post = rig.post;
const ok = rig.ok;
const es = flag.end_stream;

// ---- preface, SETTINGS ----

test "server: the preface is checked octet by octet, and SETTINGS must follow" {
    {
        var r = try Rig.raw(.server, .{});
        defer r.deinit();
        try r.in.appendSlice(gpa, "GET / HTTP/1.1\r\nHost: x\r\n\r\n");
        try r.expectFailed(.protocol_error);
    }
    {
        var r = try Rig.raw(.server, .{});
        defer r.deinit();
        try r.in.appendSlice(gpa, frame.client_preface);
        try r.headers(1, es, &get);
        try r.expectFailed(.protocol_error);
    }
    {
        var r = try Rig.raw(.client, .{});
        defer r.deinit();
        try r.put(.settings, flag.ack, 0, "");
        try r.expectFailed(.protocol_error);
    }
}

test "SETTINGS: ours first, theirs acknowledged, bad values refused" {
    var r = try Rig.raw(.server, .{ .stream_window = 1000 });
    defer r.deinit();
    const first = try r.sent();
    try testing.expectEqual(.settings, first[0].h.type);
    try testing.expectEqual(0, first[0].h.flags);
    try r.in.appendSlice(gpa, frame.client_preface);
    try r.setting(.max_frame_size, 20000);
    try testing.expect((try r.next()).? == .settings);
    const reply = try r.sent();
    try testing.expectEqual(1, reply.len);
    try testing.expectEqual(flag.ack, reply[0].h.flags);

    const bad = [_]struct { frame.Setting, u32, ErrorCode }{
        .{ .enable_push, 2, .protocol_error },
        .{ .initial_window_size, 1 << 31, .flow_control_error },
        .{ .max_frame_size, 16383, .protocol_error },
        .{ .max_frame_size, 1 << 24, .protocol_error },
    };
    for (bad) |b| {
        var x = try Rig.init(.server, .{});
        defer x.deinit();
        try x.setting(b[0], b[1]);
        try x.expectFailed(b[2]);
    }
}

// ---- requests, both ways ----

test "server: request with content and trailers; response with 1xx, content and trailers" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.headers(1, 0, &(post ++ .{f("content-length", "5")}));
    const e = (try r.next()).?.request;
    try testing.expectEqualStrings("POST", e.head.method);
    try testing.expect(!e.end_stream);
    try r.put(.data, flag.padded, 1, "\x03helloPAD");
    try testing.expectEqualStrings("hello", (try r.next()).?.data.bytes);
    try r.headers(1, es, &.{f("x-sum", "1")});
    try testing.expectEqualStrings("x-sum", (try r.next()).?.trailers.fields[0].name);

    try testing.expectError(error.WrongState, r.c.sendData(1, "x", false));
    try r.c.respond(1, &.{f(":status", "103")}, false);
    try r.c.respond(1, &ok, false);
    try testing.expectError(error.WrongState, r.c.respond(1, &ok, false));
    try testing.expectEqual(2, try r.c.sendData(1, "hi", false));
    try r.c.sendTrailers(1, &.{f("grpc-status", "0")});
    try testing.expectError(error.StreamClosed, r.c.sendData(1, "x", false));
    try testing.expectEqual(0, r.c.streamCount());
    const frames = try r.sent();
    try testing.expectEqual(4, frames.len);
    try testing.expectEqual(es | flag.end_headers, frames[3].h.flags);
    try testing.expectError(error.StreamClosed, r.c.respond(99, &ok, true));
}

test "sending refuses what a peer would have to: response splitting, connection fields" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.headers(1, es, &get);
    _ = try r.next();
    try testing.expectError(error.InvalidFields, r.c.respond(1, &(ok ++ .{f("location", "/a\r\nset-cookie: x")}), true));
    try testing.expectError(error.InvalidFields, r.c.respond(1, &(ok ++ .{f("connection", "close")}), true));
    try testing.expectError(error.InvalidFields, r.c.respond(1, &.{f(":status", "100")}, true));
    try testing.expectEqual(0, r.c.pendingOutput().len);
    try r.c.respond(1, &ok, true);
}

test "client: stream numbers, 1xx, HEAD, and no DATA where there can be none" {
    var r = try Rig.init(.client, .{});
    defer r.deinit();
    try testing.expectEqual(1, try r.c.open(&get, true));
    try testing.expectEqual(3, try r.c.open(&.{ f(":method", "HEAD"), f(":scheme", "http"), f(":path", "/"), f(":authority", "x") }, true));
    try r.headers(1, 0, &.{f(":status", "100")});
    try testing.expectEqual(100, (try r.next()).?.informational.head.status);
    try r.headers(1, 0, &ok);
    try testing.expectEqual(200, (try r.next()).?.response.head.status);
    try r.put(.data, es, 1, "body");
    try testing.expect((try r.next()).?.data.end_stream);
    // HEAD: a Content-Length without content is right, content is not.
    try r.headers(3, 0, &(ok ++ .{f("content-length", "9")}));
    _ = try r.next();
    _ = try r.sent();
    try r.put(.data, es, 3, "123456789");
    try testing.expectEqual(ErrorCode.protocol_error, (try r.next()).?.reset.code);
    try r.expectReset(3, .protocol_error);
}

test "client: the server may not push, open streams, or send DATA before a head" {
    {
        var r = try Rig.init(.client, .{});
        defer r.deinit();
        _ = try r.c.open(&get, true);
        try r.put(.push_promise, flag.end_headers, 1, "\x00\x00\x00\x02\x82");
        try r.expectFailed(.protocol_error);
    }
    {
        var r = try Rig.init(.client, .{});
        defer r.deinit();
        try r.headers(2, es, &ok);
        try r.expectFailed(.protocol_error);
    }
    {
        var r = try Rig.init(.client, .{});
        defer r.deinit();
        _ = try r.c.open(&get, true);
        _ = try r.sent();
        try r.put(.data, 0, 1, "x");
        try testing.expect((try r.next()).? == .reset);
        try r.expectReset(1, .protocol_error);
    }
}

test "a large header block goes out as HEADERS and CONTINUATION, and comes in so" {
    var s = try Rig.init(.server, .{ .max_header_list_size = 65536, .max_header_block = 65536 });
    defer s.deinit();
    var c = try Rig.init(.client, .{});
    defer c.deinit();
    const big: [40000]u8 = @splat('~'); // 13-bit code, so sent plain
    _ = try c.c.open(&(get ++ .{f("x-big", &big)}), true);
    const frames = try c.sent();
    try testing.expectEqual(3, frames.len);
    try testing.expectEqual(.headers, frames[0].h.type);
    try testing.expectEqual(es, frames[0].h.flags);
    try testing.expectEqual(.continuation, frames[2].h.type);
    try testing.expectEqual(flag.end_headers, frames[2].h.flags);
    for (frames) |x| try s.put(x.h.type, x.h.flags, x.h.stream, x.payload);
    const e = (try s.next()).?.request;
    try testing.expect(e.end_stream);
    try testing.expectEqualStrings(&big, e.fields[4].value);
}

// ---- stream states, §5.1 ----

test "frames on idle, half-closed, finished and reset streams" {
    const Case = struct { kind: frame.Type, payload: []const u8 };
    for ([_]Case{
        .{ .kind = .data, .payload = "x" },
        .{ .kind = .rst_stream, .payload = "\x00\x00\x00\x08" },
        .{ .kind = .window_update, .payload = "\x00\x00\x00\x01" },
        .{ .kind = .window_update, .payload = "\x00\x00\x00\x00" },
    }) |x| {
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.put(x.kind, 0, 5, x.payload);
        try r.expectFailed(.protocol_error);
    }
    { // half-closed (remote)
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.headers(1, es, &post);
        _ = try r.next();
        try r.put(.data, 0, 1, "late");
        try testing.expectEqual(ErrorCode.stream_closed, (try r.next()).?.reset.code);
        try r.expectReset(1, .stream_closed);
        // Now reset by us: what was on its way is dropped without a word.
        try r.put(.data, 0, 1, "later");
        try r.headers(1, es, &.{f("x", "y")});
        try r.word(.window_update, 1, 5);
        try r.word(.rst_stream, 1, 8);
        try testing.expectEqual(null, try r.next());
        try testing.expectEqual(0, (try r.sent()).len);
    }
    for ([_]bool{ true, false }) |data| { // finished
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.headers(1, es, &post);
        _ = try r.next();
        try r.c.respond(1, &ok, true);
        if (data) try r.put(.data, 0, 1, "x") else try r.headers(1, es, &post);
        try r.expectFailed(.stream_closed);
    }
    { // reset by the peer
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.headers(1, 0, &post);
        try r.word(.rst_stream, 1, 8);
        _ = try r.next();
        try testing.expect((try r.next()).?.reset.by_peer);
        try r.put(.data, 0, 1, "x");
        try testing.expectEqual(null, try r.next());
        try r.expectReset(1, .stream_closed);
    }
}

test "stream numbers: even, lower than before" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.headers(2, es, &get);
    try r.expectFailed(.protocol_error);
    var q = try Rig.init(.server, .{});
    defer q.deinit();
    try q.headers(5, es, &get);
    try q.headers(3, es, &get);
    try q.expectFailed(.protocol_error);
}

test "a header block may not be interrupted, even by an unknown frame or another stream's" {
    for ([_]frame.Type{ .ping, .data, .headers, .continuation, @fromBackingInt(@intCast(0xbb)) }) |kind| {
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.put(.headers, es, 1, try r.block(&get));
        try r.put(kind, 0, if (kind == .ping) 0 else 3, "\x00\x00\x00\x00\x00\x00\x00\x00");
        try r.expectFailed(.protocol_error);
    }
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.put(.continuation, flag.end_headers, 1, "");
    try r.expectFailed(.protocol_error);
}

test "a header block that does not decode ends the connection" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.put(.headers, es | flag.end_headers, 1, "\xff\xff\xff\xff\xff\xff");
    try r.expectFailed(.compression_error);
}

// ---- malformed messages, §8.1.1 ----

test "Content-Length must match the DATA, or the stream is reset" {
    const T = struct { len: []const u8, data: []const []const u8 };
    for ([_]T{
        .{ .len = "5", .data = &.{"1234"} },
        .{ .len = "5", .data = &.{ "123", "456" } },
        .{ .len = "0", .data = &.{"1"} },
    }) |t| {
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.headers(1, 0, &(post ++ .{f("content-length", t.len)}));
        _ = try r.next();
        for (t.data, 1..) |d, i| try r.put(.data, if (i == t.data.len) es else 0, 1, d);
        while (try r.next()) |e| {
            if (e == .reset) break;
            try testing.expect(!e.data.end_stream);
        } else return error.NotReset;
        try r.expectReset(1, .protocol_error);
    }
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.headers(1, es, &(post ++ .{f("content-length", "1")}));
    try testing.expectEqual(null, try r.next());
    try r.expectReset(1, .protocol_error);
    // Trailers in place of the missing octets.
    try r.headers(3, 0, &(post ++ .{f("content-length", "1")}));
    try r.headers(3, es, &.{f("x", "y")});
    _ = try r.next();
    try testing.expect((try r.next()).? == .reset);
}

test "smuggling: a malformed request never becomes an event, and the connection goes on" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    const bad = [_]http2.Field{ f("transfer-encoding", "chunked"), f("x", "a\r\nGET /admin HTTP/1.1"), f("Host", "x"), f("content-length", "1, 2") };
    for (bad, 0..) |b, i| {
        const id: u31 = @intCast(i * 2 + 1);
        try r.headers(id, 0, &(post ++ .{b}));
        try r.put(.data, es, id, "GET /admin HTTP/1.1\r\n\r\n");
        try testing.expectEqual(null, try r.next());
        try r.expectReset(id, .protocol_error);
    }
    try r.headers(101, es, &get);
    try testing.expect((try r.next()).? == .request);
}

test "trailers without END_STREAM, or with pseudo-header fields" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.headers(1, 0, &post);
    try r.headers(1, 0, &.{f("x", "y")});
    try r.headers(3, 0, &post);
    try r.headers(3, es, &.{f(":path", "/")});
    _ = try r.next();
    try testing.expectEqual(1, (try r.next()).?.reset.stream);
    _ = try r.next();
    try testing.expectEqual(3, (try r.next()).?.reset.stream);
}

// ---- flow control ----

test "receiving: windows are enforced, and given back only when released" {
    var r = try Rig.init(.server, .{ .stream_window = 1000 });
    defer r.deinit();
    try r.headers(1, 0, &post);
    _ = try r.next();
    const kb: [1000]u8 = @splat('d');
    try r.put(.data, 0, 1, &kb);
    try testing.expectEqual(1000, (try r.next()).?.data.bytes.len);
    try testing.expectEqual(0, (try r.sent()).len);
    try r.c.release(1, 499);
    try testing.expectEqual(0, (try r.sent()).len);
    try r.c.release(1, 1);
    const w = try r.sent();
    try testing.expectEqual(.window_update, w[0].h.type);
    try testing.expectEqual(500, std.mem.readInt(u32, w[0].payload[0..4], .big));
    try r.put(.data, 0, 1, kb[0..501]);
    try testing.expectEqual(ErrorCode.flow_control_error, (try r.next()).?.reset.code);
    // Releasing more than was given does not open the window further.
    try r.c.release(1, 1 << 40);
    try testing.expectEqual(0, r.c.held);
}

test "receiving: the connection window ends the connection, and padding counts" {
    var r = try Rig.init(.server, .{ .connection_window = 65535, .stream_window = 1 << 20 });
    defer r.deinit();
    try r.headers(1, 0, &post);
    _ = try r.next();
    // 3 frames of 16384 that are nearly all padding are returned without the application.
    var padded: [257]u8 = @splat(0);
    padded[0] = 255;
    for (0..1000) |_| {
        try r.put(.data, flag.padded, 1, &padded);
        try testing.expectEqual(1, (try r.next()).?.data.bytes.len);
    }
    try testing.expect(r.c.recv_window > 0);
    const big: [16384]u8 = @splat(0);
    for (0..5) |_| try r.put(.data, 0, 1, &big);
    try r.expectFailed(.flow_control_error);
}

test "receiving: a stream opened before our SETTINGS were read has 65535 until they are" {
    var r = try Rig.raw(.server, .{ .stream_window = 100 });
    defer r.deinit();
    try r.in.appendSlice(gpa, frame.client_preface);
    try r.put(.settings, 0, 0, "");
    try r.headers(1, 0, &post);
    const some: [60]u8 = @splat('d');
    for (0..3) |_| try r.put(.data, 0, 1, &some);
    try r.put(.settings, flag.ack, 0, "");
    try r.put(.data, 0, 1, &some); // 180 of 100 are used
    var data: usize = 0;
    while (r.in.items.len > 0) switch ((try r.next()) orelse continue) {
        .data => |d| data += d.bytes.len,
        .reset => |x| {
            try testing.expectEqual(ErrorCode.flow_control_error, x.code);
            try testing.expectEqual(180, data);
            return;
        },
        else => {},
    };
    return error.WindowNotEnforced;
}

test "receiving: DATA on a stream that was reset still returns the connection window" {
    var r = try Rig.init(.server, .{ .connection_window = 65535 });
    defer r.deinit();
    try r.headers(1, 0, &post);
    try r.drain();
    try r.c.reset(1, .cancel);
    const part: [16384]u8 = @splat('x');
    var given: usize = 0;
    for (0..20) |_| { // five windows of it
        try r.put(.data, 0, 1, &part);
        try testing.expectEqual(null, try r.next());
        for (try r.sent()) |s| if (s.h.type == .window_update and s.h.stream == 0) {
            given += std.mem.readInt(u32, s.payload[0..4], .big);
        };
    }
    try testing.expectEqual(20 * 16384, given);
}

test "receiving: a window under 65535 is given back though the peer passed it before reading our SETTINGS" {
    var r = try Rig.raw(.server, .{ .stream_window = 16384 });
    defer r.deinit();
    try r.in.appendSlice(gpa, frame.client_preface);
    try r.put(.settings, 0, 0, "");
    try r.headers(1, 0, &post);
    const part: [10_000]u8 = @splat('x');
    try r.put(.data, 0, 1, &part);
    try r.put(.data, 0, 1, &part);
    try r.put(.settings, flag.ack, 0, "");
    while (r.in.items.len > 0) if (try r.next()) |e| if (e == .data) try r.c.release(1, e.data.bytes.len);
    // The peer has 16384 - 20000 left. All of it was released, so it must hear of 20000 more:
    // nothing else will happen that could tell it.
    var given: u32 = 0;
    for (try r.sent()) |s| {
        if (s.h.type == .window_update and s.h.stream == 1) given += std.mem.readInt(u32, s.payload[0..4], .big);
    }
    try testing.expectEqual(20_000, given);
}

test "sending: the connection window holds when the stream's is larger" {
    var r = try Rig.init(.server, .{ .max_output = 1 << 20 });
    defer r.deinit();
    try r.setting(.initial_window_size, 1 << 20);
    try r.headers(1, es, &get);
    try r.drain();
    try r.c.respond(1, &ok, false);
    const data: [100_000]u8 = @splat('x');
    try testing.expectEqual(65535, try r.c.sendData(1, &data, true));
}

test "sending: both windows, a lowered initial window, and overflow" {
    var r = try Rig.init(.server, .{ .max_output = 1 << 20 });
    defer r.deinit();
    try r.headers(1, es, &get);
    _ = try r.next();
    try r.c.respond(1, &ok, false);
    const data: [100_000]u8 = @splat('x');
    try testing.expectEqual(65535, try r.c.sendData(1, &data, true));
    for ((try r.sent())[1..]) |x| {
        try testing.expect(x.h.length <= 16384);
        try testing.expectEqual(0, x.h.flags);
    }
    // §6.9.2: down by 65535 - 10 leaves the stream at -65525.
    try r.setting(.initial_window_size, 10);
    try r.word(.window_update, 0, 1000);
    try r.word(.window_update, 1, 65525);
    try r.drain();
    try testing.expectEqual(0, try r.c.sendData(1, &data, true));
    try r.word(.window_update, 1, 7);
    try r.drain();
    try testing.expectEqual(7, try r.c.sendData(1, &data, true));
    try r.word(.window_update, 1, frame.max_window);
    try testing.expect((try r.next()).? == .window);
    try r.word(.window_update, 1, 1);
    try testing.expectEqual(ErrorCode.flow_control_error, (try r.next()).?.reset.code);
    try r.word(.window_update, 0, frame.max_window);
    try r.expectFailed(.flow_control_error);
}

test "sending: a new initial window may not take a stream past 2^31-1" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.headers(1, 0, &post);
    try r.word(.window_update, 1, frame.max_window - 65535);
    try r.drain();
    try r.setting(.initial_window_size, 65536);
    try r.expectFailed(.flow_control_error);
}

test "WINDOW_UPDATE: the reserved bit is ignored, and two for each DATA frame are free" {
    var r = try Rig.init(.server, .{ .overhead = .{ .burst = 10, .per_second = 0 } });
    defer r.deinit();
    try r.headers(1, es, &get);
    try r.drain();
    try r.c.respond(1, &ok, false);
    try testing.expectEqual(1, try r.c.sendData(1, "x", false));
    const before = r.c.send_window;
    var left: usize = 0;
    // Ten less the SETTINGS and its acknowledgement of `init`, and two free ones.
    while (left < 100) : (left += 1) {
        try r.word(.window_update, 0, (1 << 31) | 5);
        if ((try r.next()).? == .failed) break;
    }
    try testing.expectEqual(10, left);
    try testing.expectEqual(before + 5 * 10, r.c.send_window);
}

test "sending: end of stream needs no window, and output is bounded" {
    var r = try Rig.init(.server, .{ .max_output = 5000 });
    defer r.deinit();
    try r.setting(.initial_window_size, 0);
    try r.headers(1, es, &get);
    try r.headers(3, es, &get);
    try r.drain();
    try r.c.respond(1, &ok, false);
    try testing.expectEqual(0, try r.c.sendData(1, "x", true));
    try testing.expectEqual(0, try r.c.sendData(1, "", true));
    try testing.expectError(error.StreamClosed, r.c.sendData(1, "", true));
    try r.setting(.initial_window_size, 60000);
    try r.drain();
    _ = try r.sent();
    try r.c.respond(3, &ok, false);
    const data: [60000]u8 = @splat('x');
    const n = try r.c.sendData(3, &data, true);
    try testing.expect(n > 4000 and n <= 5000);
    try testing.expectEqual(0, r.c.sendRoom(3));
    try testing.expectEqual(0, try r.c.sendData(3, &data, true));
}

// ---- limits ----

test "streams over the limit are refused; after GOAWAY new ones are ignored" {
    var r = try Rig.init(.server, .{ .max_concurrent_streams = 2 });
    defer r.deinit();
    try r.headers(1, es, &get);
    try r.headers(3, es, &get);
    try r.headers(5, es, &get);
    _ = try r.next();
    _ = try r.next();
    try testing.expectEqual(null, try r.next());
    try r.expectReset(5, .refused_stream);
    try r.c.shutdown();
    try testing.expectEqual(5, std.mem.readInt(u32, (try r.sent())[0].payload[0..4], .big));
    try r.headers(7, 0, &(post ++ .{f("x-new", "in the table")}));
    try r.put(.data, es, 7, "x");
    try testing.expectEqual(null, try r.next());
    try r.c.respond(1, &ok, true);
    try r.c.respond(3, &ok, true);
    try testing.expectEqual(0, r.c.streamCount());
    // The block was still decoded: the tables agree.
    try testing.expectEqual(2, r.enc.table.count); // :authority, x-new
    try testing.expectEqual(r.enc.table.count, r.c.decoder.table.count);
}

test "client: GOAWAY drops the streams it names and stops new ones; the peer's stream limit holds" {
    var r = try Rig.init(.client, .{});
    defer r.deinit();
    try r.setting(.max_concurrent_streams, 2);
    try r.drain();
    _ = try r.c.open(&get, true);
    _ = try r.c.open(&get, true);
    try testing.expectError(error.TooManyStreams, r.c.open(&get, true));
    try r.put(.goaway, 0, 0, "\x00\x00\x00\x01\x00\x00\x00\x00bye");
    const g = (try r.next()).?.goaway;
    try testing.expectEqual(1, g.last_stream);
    try testing.expectEqualStrings("bye", g.debug);
    try testing.expectEqual(1, r.c.streamCount());
    try testing.expectError(error.GoingAway, r.c.open(&get, true));
}

test "CVE-2023-44487 rapid reset: ENHANCE_YOUR_CALM after the burst, and the rate refills" {
    var r = try Rig.init(.server, .{ .resets = .{ .burst = 50, .per_second = 10 } });
    defer r.deinit();
    var id: u31 = 1;
    for (0..50) |_| {
        try r.headers(id, es, &get);
        try r.word(.rst_stream, id, 8);
        try testing.expect((try r.next()).? == .request);
        try testing.expect((try r.next()).? == .reset);
        id += 2;
    }
    rig.fake_ms = 1000; // ten more
    for (0..10) |_| {
        try r.headers(id, es, &get);
        try r.word(.rst_stream, id, 8);
        _ = try r.next();
        try testing.expect((try r.next()).? == .reset);
        id += 2;
    }
    try r.headers(id, es, &get);
    try r.word(.rst_stream, id, 8);
    try r.expectFailed(.enhance_your_calm);
}

test "CVE-2025-8671: making the server reset its streams counts the same" {
    var r = try Rig.init(.server, .{ .resets = .{ .burst = 50, .per_second = 0 } });
    defer r.deinit();
    for (0..51) |i| {
        const id: u31 = @intCast(i * 2 + 1);
        try r.headers(id, es, &get);
        try r.word(.window_update, id, 0);
    }
    try r.expectFailed(.enhance_your_calm);
}

test "CONTINUATION flood: too many frames, or too many octets" {
    {
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.put(.headers, es, 1, "");
        for (0..9) |_| try r.put(.continuation, 0, 1, "");
        try r.expectFailed(.enhance_your_calm);
    }
    {
        var r = try Rig.init(.server, .{ .max_header_block = 20000 });
        defer r.deinit();
        const junk: [16384]u8 = @splat(0x82);
        try r.put(.headers, es, 1, &junk);
        try r.put(.continuation, 0, 1, &junk);
        try r.expectFailed(.enhance_your_calm);
    }
    for ([_]usize{ 500, 501 }) |n| { // the limit itself is allowed, one more is not
        var r = try Rig.init(.server, .{ .max_header_block = 1000 });
        defer r.deinit();
        const junk: [501]u8 = @splat(0x20); // table size updates
        try r.put(.headers, es, 1, junk[0..500]);
        try r.put(.continuation, flag.end_headers, 1, junk[0..n]);
        if (n > 500) try r.expectFailed(.enhance_your_calm) else {
            try r.drain();
            try r.expectReset(1, .protocol_error); // it held no request
        }
    }
    { // One frame over the limit does not get past it either.
        var r = try Rig.init(.server, .{ .max_header_block = 1000 });
        defer r.deinit();
        const junk: [1001]u8 = @splat(0x82);
        try r.put(.headers, es | flag.end_headers, 1, &junk);
        try r.expectFailed(.enhance_your_calm);
    }
}

test "HPACK bomb: a list over the limit is reported without its fields; the stream can be answered" {
    var r = try Rig.init(.server, .{ .max_header_list_size = 8192 });
    defer r.deinit();
    const big: [2900]u8 = @splat('v');
    try r.headers(1, es, &(get ++ .{f("x-bomb", &big)}));
    try testing.expect((try r.next()).? == .request);
    const bomb: [10000]u8 = @splat(0x80 | 62);
    try r.put(.headers, es | flag.end_headers, 3, &bomb);
    try testing.expectEqual(3, (try r.next()).?.request_too_large.stream);
    try r.c.respond(3, &.{f(":status", "431")}, true);
}

/// A 4000-octet name into the table, then `n` times two octets that insert it again.
fn reinsertions(a: std.mem.Allocator, n: usize) ![]const u8 {
    const b = try a.alloc(u8, 1 + 3 + 4000 + 1 + 2 * n);
    b[0..4].* = .{ 0x40, 0x7f, 0xa1, 0x1e }; // literal, new name of 127 + 0x21 + (0x1e << 7) = 4000
    @memset(b[4..][0..4000], 'a');
    b[4004] = 0;
    for (0..n) |i| b[4005 + 2 * i ..][0..2].* = .{ 0x7e, 0 }; // literal, name of entry 62, empty value
    return b;
}

test "HPACK: the octets a block makes the table copy are bounded by the block and the list limit" {
    // 20 entries are over the list limit alone, and the stream can still be answered.
    {
        var r = try Rig.init(.server, .{});
        defer r.deinit();
        try r.put(.headers, flag.end_headers | es, 1, try reinsertions(r.arena.allocator(), 20));
        try testing.expectEqual(1, (try r.next()).?.request_too_large.stream);
        // The table followed: its one entry is that name.
        try testing.expectEqual(1, r.c.decoder.table.count);
        try r.c.respond(1, &.{f(":status", "431")}, true);
    }
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.put(.headers, flag.end_headers | es, 1, try reinsertions(r.arena.allocator(), 6000));
    try r.expectFailed(.enhance_your_calm);
}

test "header lists over the limit are counted like the frames that carry nothing" {
    var r = try Rig.init(.server, .{ .overhead = .{ .burst = 10, .per_second = 1 } });
    defer r.deinit();
    const block = try reinsertions(r.arena.allocator(), 20);
    var id: u31 = 1;
    while (id < 50) : (id += 2) try r.put(.headers, flag.end_headers | es, id, block);
    var answered: usize = 0;
    while (try r.next()) |e| switch (e) {
        .request_too_large => |q| {
            answered += 1;
            try r.c.respond(q.stream, &.{f(":status", "431")}, true);
        },
        .failed => |x| {
            try testing.expectEqual(.enhance_your_calm, x.code);
            try testing.expect(answered >= 5 and answered <= 10);
            return;
        },
        else => return error.Unexpected,
    };
    return error.NeverFailed;
}

test "floods of frames that carry nothing: PING, SETTINGS, PRIORITY, empty DATA, WINDOW_UPDATE, unknown" {
    const X = struct { kind: frame.Type, stream: u31, payload: []const u8 };
    for ([_]X{
        .{ .kind = .ping, .stream = 0, .payload = "12345678" },
        .{ .kind = .settings, .stream = 0, .payload = "" },
        .{ .kind = .priority, .stream = 9, .payload = "\x00\x00\x00\x00\x10" },
        .{ .kind = .data, .stream = 1, .payload = "" },
        .{ .kind = .window_update, .stream = 1, .payload = "\x00\x00\x00\x01" },
        .{ .kind = .window_update, .stream = 0, .payload = "\x00\x00\x00\x01" },
        .{ .kind = @fromBackingInt(@intCast(0x99)), .stream = 0, .payload = "?" },
    }) |x| {
        errdefer std.debug.print("{any}\n", .{x.kind});
        var r = try Rig.init(.server, .{ .overhead = .{ .burst = 100, .per_second = 10 } });
        defer r.deinit();
        try r.headers(1, 0, &post);
        _ = try r.next();
        rig.fake_ms = 100_000; // full again
        for (0..100) |_| try r.put(x.kind, 0, x.stream, x.payload);
        while (r.in.items.len > 0) {
            if (try r.next()) |e| try testing.expect(e != .failed);
            _ = try r.sent();
        }
        try r.put(x.kind, 0, x.stream, x.payload);
        try r.expectFailed(.enhance_your_calm);
    }
}

test "replies a peer never reads are bounded, whatever the clock says" {
    var r = try Rig.init(.server, .{ .max_queued_replies = 50 });
    defer r.deinit();
    for (0..60) |_| try r.put(.ping, 0, 0, "12345678");
    try testing.expect((try r.next()).? == .failed);
    try testing.expect(r.c.pendingOutput().len < 60 * 17 + 200);
}

test "our own limits: header lists over the peer's, frames over ours" {
    var r = try Rig.init(.server, .{});
    defer r.deinit();
    try r.setting(.max_header_list_size, 100);
    try r.headers(1, es, &get);
    try r.drain();
    const long: [100]u8 = @splat('a');
    try testing.expectError(error.HeaderListTooLarge, r.c.respond(1, &(ok ++ .{f("x", &long)}), true));
    try r.c.respond(1, &ok, true);
    const big: [16385]u8 = @splat(0);
    try r.put(@fromBackingInt(@intCast(0x77)), 0, 0, &big);
    try r.expectFailed(.frame_size_error);
}
