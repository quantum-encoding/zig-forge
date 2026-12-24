// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Persistent-connection, framing, deadline and cancellation tests for
//! HttpClient over loopback. Expected behaviour comes from RFC 9110 and
//! RFC 9112; the section is named on each test.

const std = @import("std");
const builtin = @import("builtin");
const http_client = @import("http_client.zig");
const script = @import("testing/script_server.zig");
const fake_net = @import("testing/fake_net.zig");
const HttpClient = http_client.HttpClient;

const gpa = std.testing.allocator;

const keep_alive_ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

const Fixture = struct {
    threaded: std.Io.Threaded,
    client: HttpClient,
    url_buf: [128]u8,

    fn init(self: *Fixture) void {
        self.threaded = std.Io.Threaded.init(gpa, .{});
        self.client = HttpClient.initWithIo(gpa, self.threaded.io());
        // A regression in framing shows up as a read that never ends; the
        // deadline turns it into a failure instead of a hang.
        self.client.request_timeout_ns = 5 * std.time.ns_per_s;
    }
    fn deinit(self: *Fixture) void {
        self.client.deinit();
        self.threaded.deinit();
    }
    fn io(self: *Fixture) std.Io {
        return self.threaded.io();
    }
    fn url(self: *Fixture, server: *const script.Server, path: []const u8) []const u8 {
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}{s}", .{ server.port, path }) catch "";
    }
};

test "RFC 9112 §9.3: sequential requests share one persistent connection" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = keep_alive_ok }, .{ .respond = keep_alive_ok }, .{ .respond = keep_alive_ok },
    }});
    defer server.finish();

    var a = try f.client.get(f.url(server, "/a"), &.{});
    a.deinit();
    var b = try f.client.post(f.url(server, "/b"), &.{}, "body");
    b.deinit();
    var c = try f.client.head(f.url(server, "/c"), &.{});
    c.deinit();
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expectEqual(@as(usize, 1), server.connectionCount());
}

test "RFC 9112 §6.3 rule 1: 204 and 304 end at the header section, and the connection is reused" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // RFC 9110 §8.6: a 304 may carry the Content-Length a 200 would have had.
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = "HTTP/1.1 204 No Content\r\n\r\n" },
        .{ .respond = "HTTP/1.1 304 Not Modified\r\nContent-Length: 5000\r\nETag: \"x\"\r\n\r\n" },
        .{ .respond = "HTTP/1.1 204 No Content\r\n\r\n" },
        .{ .respond = "HTTP/1.1 204 No Content\r\n\r\n" },
        .{ .respond = keep_alive_ok },
    }});
    defer server.finish();

    var deleted = try f.client.delete(f.url(server, "/1"), &.{});
    defer deleted.deinit();
    try std.testing.expectEqual(std.http.Status.no_content, deleted.status);
    try std.testing.expectEqual(@as(usize, 0), deleted.body.len);

    var cached = try f.client.get(f.url(server, "/2"), &.{});
    defer cached.deinit();
    try std.testing.expectEqual(std.http.Status.not_modified, cached.status);
    try std.testing.expectEqual(@as(usize, 0), cached.body.len);

    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    const streamed = try f.client.deleteStreamToWriter(f.url(server, "/3"), &.{}, &sink.writer, .{});
    try std.testing.expectEqual(std.http.Status.no_content, streamed.status);
    try std.testing.expectEqual(@as(u64, 0), streamed.bytes_written);

    var posted = try f.client.post(f.url(server, "/4"), &.{}, "x");
    defer posted.deinit();
    try std.testing.expectEqual(std.http.Status.no_content, posted.status);

    var last = try f.client.get(f.url(server, "/5"), &.{});
    defer last.deinit();
    try std.testing.expectEqualStrings("ok", last.body);
    try std.testing.expectEqual(@as(usize, 1), server.connectionCount());
}

test "RFC 9110 §15.2: interim 1xx responses are skipped until the final response" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // The 103 example of RFC 8297 §2, then the final response.
    const server = try script.Server.start(gpa, f.io(), &.{&.{.{ .respond = "HTTP/1.1 100 Continue\r\n\r\n" ++
        "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload; as=style\r\n\r\n" ++
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfinal" }}});
    defer server.finish();
    var resp = try f.client.get(f.url(server, "/"), &.{});
    defer resp.deinit();
    try std.testing.expectEqual(std.http.Status.ok, resp.status);
    try std.testing.expectEqualStrings("final", resp.body);
}

test "an endless run of 1xx responses is an error" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const flood = comptime blk: {
        @setEvalBranchQuota(10_000);
        var s: []const u8 = "";
        for (0..40) |_| s = s ++ "HTTP/1.1 103 Early Hints\r\n\r\n";
        break :blk s;
    };
    const server = try script.Server.start(gpa, f.io(), &.{&.{.{ .respond_then_hold = flood }}});
    defer server.finish();
    try std.testing.expectError(error.TooManyInterimResponses, f.client.get(f.url(server, "/"), &.{}));
}

test "RFC 9112 §9.3.1: an idempotent request on a connection the server had closed is resent once on a new one" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // The first connection answers once and closes without saying so.
    const server = try script.Server.start(gpa, f.io(), &.{
        &.{.{ .respond = keep_alive_ok }},
        &.{.{ .respond = keep_alive_ok }},
    });
    defer server.finish();
    var a = try f.client.get(f.url(server, "/a"), &.{});
    a.deinit();
    var b = try f.client.get(f.url(server, "/b"), &.{});
    defer b.deinit();
    try std.testing.expectEqualStrings("ok", b.body);
    try std.testing.expectEqual(@as(usize, 2), server.connectionCount());
}

test "RFC 9110 §9.2.2: a POST that may have reached the server is never resent" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{
        &.{ .{ .respond = keep_alive_ok }, .drop },
        &.{.{ .respond = keep_alive_ok }},
    });
    defer server.finish();
    var a = try f.client.get(f.url(server, "/a"), &.{});
    a.deinit();
    if (f.client.post(f.url(server, "/pay"), &.{}, "amount=1")) |r| {
        var resp = r;
        resp.deinit();
        return error.PostWasReplayed;
    } else |_| {}
    try std.testing.expect(f.client.last_outcome.sent);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(@as(usize, 1), server.connectionCount());
}

test "RFC 9110 §9.2.2: an automatic resend that fails is not itself resent" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{
        &.{ .{ .respond = keep_alive_ok }, .drop },
        &.{.drop},
        &.{.{ .respond = keep_alive_ok }},
    });
    defer server.finish();
    var a = try f.client.get(f.url(server, "/a"), &.{});
    a.deinit();
    if (f.client.get(f.url(server, "/b"), &.{})) |r| {
        var resp = r;
        resp.deinit();
        return error.ResentTwice;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 2), server.connectionCount());
}

test "a connection that failed mid-exchange is not reused" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{
        // No response at all.
        &.{.drop},
        // The body stops short of its Content-Length.
        &.{.{ .respond = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc" }},
        // An unparsable head, with a valid response queued behind it.
        &.{.{ .respond_then_hold = "HTTP/1.1 abc OK\r\n\r\n" ++ keep_alive_ok }},
        // More body than the caller accepts.
        &.{.{ .respond_then_hold = "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n12345678" }},
        &.{.{ .respond = keep_alive_ok }},
    });
    defer server.finish();
    for ([_][]const u8{ "/dropped", "/short", "/garbled", "/big" }) |path| {
        if (f.client.postWithOptions(f.url(server, path), &.{}, "x", .{ .max_body_size = 4 })) |r| {
            var resp = r;
            resp.deinit();
            return error.ExpectedFailure;
        } else |_| {}
        try std.testing.expectEqual(@as(usize, 0), f.client.client.connection_pool.free_len);
    }
    var ok = try f.client.post(f.url(server, "/ok"), &.{}, "x");
    defer ok.deinit();
    try std.testing.expectEqualStrings("ok", ok.body);
    try std.testing.expectEqual(@as(usize, 5), server.connectionCount());
}

test "RFC 9112 §8: a body shorter than its Content-Length is incomplete, not a result" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const short = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100\r\n\r\ndata: a\n\n";
    const server = try script.Server.startOptions(gpa, f.io(), &.{&.{.{ .respond = short }}}, true);
    defer server.finish();
    try std.testing.expectError(error.IncompleteBody, f.client.get(f.url(server, "/"), &.{}));
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();
    try std.testing.expectError(error.IncompleteBody, f.client.getStreamToWriter(f.url(server, "/"), &.{}, &sink.writer, .{}));
    const ignore = struct {
        fn cb(_: HttpClient.SseEvent, _: ?*anyopaque) bool {
            return true;
        }
    }.cb;
    try std.testing.expectError(error.IncompleteBody, f.client.postSseStream(f.url(server, "/"), &.{}, "x", ignore, null));
}

/// A `requestStream` receiver that takes every body into `w`.
fn bodyTo(w: *std.Io.Writer) HttpClient.Receiver {
    return .{ .ctx = w, .head = struct {
        fn head(_: *const HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
            return @ptrCast(@alignCast(ctx));
        }
    }.head };
}

const Coding = enum { gzip, deflate };

/// `data` as one stored block (RFC 1951 §3.2.4) in a gzip member (RFC 1952)
/// or zlib stream (RFC 1950). Stored, a damaged data byte still inflates, so
/// only the checksum can tell.
fn storedStream(buf: []u8, coding: Coding, data: []const u8) ![]u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll(switch (coding) {
        .gzip => "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff",
        .deflate => "\x78\x01",
    });
    try w.writeByte(1);
    try w.writeInt(u16, @intCast(data.len), .little);
    try w.writeInt(u16, ~@as(u16, @intCast(data.len)), .little);
    try w.writeAll(data);
    switch (coding) {
        .gzip => {
            try w.writeInt(u32, std.hash.Crc32.hash(data), .little);
            try w.writeInt(u32, @intCast(data.len), .little);
        },
        .deflate => try w.writeInt(u32, std.hash.Adler32.hash(data), .big),
    }
    return w.buffered();
}

fn codedResponse(buf: []u8, coding: Coding, stated_len: ?usize, body: []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.print("HTTP/1.1 200 OK\r\nContent-Encoding: {t}\r\n", .{coding});
    if (stated_len) |n| {
        try w.print("Content-Length: {d}\r\n\r\n", .{n});
        try w.writeAll(body);
    } else try w.print("Transfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ body.len, body });
    return w.buffered();
}

/// The result of reading `response`, with the connection closed after it,
/// through every way of reading a body.
fn expectEveryRead(want: anyerror!void, open_response: []const u8) !void {
    const line_end = std.mem.indexOf(u8, open_response, "\r\n").?;
    const response = try std.mem.concat(gpa, u8, &.{ open_response[0..line_end], "\r\nConnection: close", open_response[line_end..] });
    defer gpa.free(response);
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.io(), &.{&.{.{ .respond = response }}}, true);
    defer server.finish();
    const ignore = struct {
        fn cb(_: HttpClient.SseEvent, _: ?*anyopaque) bool {
            return true;
        }
    }.cb;
    for (0..5) |way| {
        var sink: std.Io.Writer.Allocating = .init(gpa);
        defer sink.deinit();
        const target = f.url(server, "/");
        const got: anyerror!void = switch (way) {
            0 => if (f.client.get(target, &.{})) |r| r2: {
                var resp = r;
                resp.deinit();
                break :r2 {};
            } else |e| e,
            1 => if (f.client.getFull(target, &.{}, .{})) |r| r2: {
                var resp = r;
                resp.deinit();
                break :r2 {};
            } else |e| e,
            2 => if (f.client.getStreamToWriter(target, &.{}, &sink.writer, .{})) |_| {} else |e| e,
            3 => if (f.client.postSseStream(target, &.{}, "x", ignore, null)) |_| {} else |e| e,
            4 => if (f.client.requestStream(.GET, target, &.{}, null, bodyTo(&sink.writer), .{})) |_| {} else |e| e,
            else => unreachable,
        };
        std.testing.expectEqualDeep(want, got) catch |e| {
            std.debug.print("way of reading: {d}\n", .{way});
            return e;
        };
    }
}

test "a damaged compressed body is CorruptBody from every way of reading it" {
    const event = "data: transfer 100 to alice\n\n";
    for ([_]Coding{ .gzip, .deflate }) |coding| {
        var body_buf: [256]u8 = undefined;
        var wire: [512]u8 = undefined;
        const body = try storedStream(&body_buf, coding, event);
        try expectEveryRead({}, try codedResponse(&wire, coding, body.len, body));
        try expectEveryRead({}, try codedResponse(&wire, coding, null, body));
        // One bit of the data: "100" arrives as "900".
        const digit = std.mem.indexOf(u8, body, "100").?;
        body[digit] ^= 0x08;
        try expectEveryRead(error.CorruptBody, try codedResponse(&wire, coding, body.len, body));
        body[digit] ^= 0x08;
        // One bit of the last trailer field.
        body[body.len - 1] ^= 0x01;
        try expectEveryRead(error.CorruptBody, try codedResponse(&wire, coding, body.len, body));
    }
}

test "a truncated compressed body is IncompleteBody from every way of reading it" {
    var body_buf: [256]u8 = undefined;
    var wire: [512]u8 = undefined;
    const body = try storedStream(&body_buf, .gzip, "data: a\n\n");
    // The connection closed early; then a server that framed a cut body as whole.
    try expectEveryRead(error.IncompleteBody, try codedResponse(&wire, .gzip, body.len, body[0 .. body.len - 1]));
    for ([_]usize{ 0, 5, 12, body.len - 8, body.len - 1 }) |n|
        try expectEveryRead(error.IncompleteBody, try codedResponse(&wire, .gzip, n, body[0..n]));
    // The data is whole and verified, but the message is not.
    try expectEveryRead(error.IncompleteBody, try codedResponse(&wire, .gzip, body.len + 1, body));
    const chunked = try codedResponse(&wire, .gzip, null, body);
    try expectEveryRead(error.HttpChunkTruncated, chunked[0 .. chunked.len - "0\r\n\r\n".len]);
}

test "RFC 1952 §2.2: every member of a gzip body is read and checked; other bytes after it are skipped" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var one_buf: [64]u8 = undefined;
    var two_buf: [64]u8 = undefined;
    var wires: [4][512]u8 = undefined;
    const one = try storedStream(&one_buf, .gzip, "one,");
    const two = try storedStream(&two_buf, .gzip, "two");
    const both = try std.mem.concat(gpa, u8, &.{ one, two });
    defer gpa.free(both);
    const padded = try std.mem.concat(gpa, u8, &.{ one, "\x00\x00\x00" });
    defer gpa.free(padded);
    // All on one connection: reading to the end of the message keeps it usable.
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = try codedResponse(&wires[0], .gzip, null, both) },
        .{ .respond = try codedResponse(&wires[1], .gzip, padded.len, padded) },
        .{ .respond = keep_alive_ok },
    }});
    defer server.finish();
    for ([_][]const u8{ "one,two", "one,", "ok" }) |want| {
        var resp = try f.client.get(f.url(server, "/"), &.{});
        defer resp.deinit();
        try std.testing.expectEqualStrings(want, resp.body);
    }
    try std.testing.expectEqual(@as(usize, 1), server.connectionCount());

    both[one.len + 6] ^= 0xff; // The second member's header; MTIME is not checked.
    both[both.len - 5] ^= 0x01;
    try expectEveryRead(error.CorruptBody, try codedResponse(&wires[2], .gzip, both.len, both));
    // More after the data than is worth reading.
    const long = try gpa.alloc(u8, one.len + 70 * 1024);
    defer gpa.free(long);
    @memset(long, 0);
    @memcpy(long[0..one.len], one);
    const wire = try gpa.alloc(u8, long.len + 256);
    defer gpa.free(wire);
    try expectEveryRead(error.CorruptBody, try codedResponse(wire, .gzip, long.len, long));
}

test "max_stream_size bounds what a streamed body writes, exactly" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var body_buf: [64]u8 = undefined;
    var wire: [256]u8 = undefined;
    const body = try storedStream(&body_buf, .gzip, "0123456789");
    const server = try script.Server.start(gpa, f.io(), &.{
        &.{ .{ .respond = try codedResponse(&wire, .gzip, body.len, body) }, .{ .respond = try codedResponse(&wire, .gzip, body.len, body) } },
    });
    defer server.finish();
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    const whole = try f.client.getStreamToWriter(f.url(server, "/"), &.{}, &out, .{ .max_stream_size = 10 });
    try std.testing.expectEqual(@as(u64, 10), whole.bytes_written);
    out = .fixed(&out_buf);
    try std.testing.expectError(error.StreamTooLong, f.client.getStreamToWriter(f.url(server, "/"), &.{}, &out, .{ .max_stream_size = 9 }));
    try std.testing.expectEqualStrings("012345678", out.buffered());
}

test "postSseStream keeps at most max_sse_error_body of an error response" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const max = HttpClient.max_sse_error_body;
    const wire = try gpa.alloc(u8, max + 4096);
    defer gpa.free(wire);
    @memset(wire, 'e');
    const head = try std.fmt.bufPrint(wire, "HTTP/1.1 500 Oops\r\nContent-Length: {d}\r\n\r\n", .{max + 1});
    const server = try script.Server.start(gpa, f.io(), &.{&.{.{ .respond = wire[0 .. head.len + max + 1] }}});
    defer server.finish();
    const ignore = struct {
        fn cb(_: HttpClient.SseEvent, _: ?*anyopaque) bool {
            return true;
        }
    }.cb;
    try std.testing.expectEqual(std.http.Status.internal_server_error, try f.client.postSseStream(f.url(server, "/"), &.{}, "x", ignore, null));
    try std.testing.expectEqual(max, f.client.last_sse_error_body.?.len);
}

test "RFC 9112 §9.2: bytes after a complete response are never read as the next response" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{
        &.{.{ .respond_then_hold = keep_alive_ok ++ "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nforged" }},
        &.{.{ .respond = keep_alive_ok }},
    });
    defer server.finish();
    var a = try f.client.get(f.url(server, "/a"), &.{});
    a.deinit();
    var b = try f.client.get(f.url(server, "/b"), &.{});
    defer b.deinit();
    try std.testing.expectEqualStrings("ok", b.body);
    try std.testing.expectEqual(@as(usize, 2), server.connectionCount());
}

test "a redirect whose body never ends does not stall the client" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{
        &.{.{ .respond_then_hold = "HTTP/1.1 302 Found\r\nLocation: /next\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n" }},
        &.{.{ .respond = keep_alive_ok }},
    });
    defer server.finish();
    var resp = try f.client.get(f.url(server, "/"), &.{});
    defer resp.deinit();
    try std.testing.expectEqualStrings("ok", resp.body);
}

test "timeout_ns: a silent server ends the call with error.Timeout on every entry point" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.io(), &.{&.{.hold}}, true);
    defer server.finish();
    const short: HttpClient.RequestOptions = .{ .timeout_ns = 60 * std.time.ns_per_ms };
    var sink: std.Io.Writer.Allocating = .init(gpa);
    defer sink.deinit();

    const start = std.Io.Timestamp.now(f.io(), .awake);
    try std.testing.expectError(error.Timeout, f.client.getWithOptions(f.url(server, "/"), &.{}, short));
    try std.testing.expect(f.client.last_outcome.sent);
    try std.testing.expectError(error.Timeout, f.client.postWithOptions(f.url(server, "/"), &.{}, "x", short));
    try std.testing.expectError(error.Timeout, f.client.getStreamToWriter(f.url(server, "/"), &.{}, &sink.writer, short));
    try std.testing.expectError(error.Timeout, f.client.requestStream(.GET, f.url(server, "/"), &.{}, null, bodyTo(&sink.writer), short));

    f.client.request_timeout_ns = 60 * std.time.ns_per_ms;
    try std.testing.expectError(error.Timeout, f.client.get(f.url(server, "/"), &.{}));
    try std.testing.expectError(error.Timeout, f.client.postExtractHeader(f.url(server, "/"), &.{}, "x", "X-A"));
    const ignore = struct {
        fn cb(_: HttpClient.SseEvent, _: ?*anyopaque) bool {
            return true;
        }
    }.cb;
    try std.testing.expectError(error.Timeout, f.client.postSseStream(f.url(server, "/"), &.{}, "x", ignore, null));
    const elapsed = start.untilNow(f.io(), .awake).toMilliseconds();
    try std.testing.expect(elapsed >= 7 * 60 and elapsed < 5_000);
    try std.testing.expectEqual(@as(usize, 0), f.client.client.connection_pool.free_len);
}

test "timeout_ns covers a body that stalls after the head" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond_then_hold = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc" },
    }});
    defer server.finish();
    try std.testing.expectError(error.Timeout, f.client.getWithOptions(f.url(server, "/"), &.{}, .{ .timeout_ns = 60 * std.time.ns_per_ms }));
}

test "connect_timeout_ns ends a TLS handshake nobody answers, on the first hop and after a redirect" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.client.setCaBundle(.empty);
    f.client.setCertValidationTime(.{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s });
    // Accepts, and never says anything.
    const silent = try script.Server.startOptions(gpa, f.io(), &.{&.{.hold}}, true);
    defer silent.finish();
    var buf: [128]u8 = undefined;
    const secure = try std.fmt.bufPrint(&buf, "https://127.0.0.1:{d}/", .{silent.port});
    var redirect_buf: [256]u8 = undefined;
    const redirect = try std.fmt.bufPrint(&redirect_buf, "HTTP/1.1 302 F\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{secure});
    const server = try script.Server.start(gpa, f.io(), &.{&.{.{ .respond = redirect }}});
    defer server.finish();
    const start = std.Io.Timestamp.now(f.io(), .awake);

    const short: HttpClient.RequestOptions = .{ .connect_timeout_ns = 60 * std.time.ns_per_ms };
    try std.testing.expectError(error.ConnectTimeout, f.client.postWithOptions(secure, &.{}, "x", short));
    try std.testing.expect(!f.client.last_outcome.sent);
    try std.testing.expectError(error.ConnectTimeout, f.client.getWithOptions(f.url(server, "/"), &.{}, short));
    // Whichever deadline is first names the error.
    try std.testing.expectError(error.ConnectTimeout, f.client.getWithOptions(secure, &.{}, .{ .connect_timeout_ns = 60 * std.time.ns_per_ms, .timeout_ns = 5 * std.time.ns_per_s }));
    try std.testing.expectError(error.Timeout, f.client.getWithOptions(secure, &.{}, .{ .connect_timeout_ns = 5 * std.time.ns_per_s, .timeout_ns = 60 * std.time.ns_per_ms }));
    const elapsed = start.untilNow(f.io(), .awake).toMilliseconds();
    try std.testing.expect(elapsed >= 4 * 60 and elapsed < 4_000);
    // Only the connection that brought the redirect is kept.
    try std.testing.expectEqual(@as(usize, 1), f.client.client.connection_pool.free_len);
}

test "connect_timeout_ns does not bound the response, and a refused connection keeps its own error" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{&.{ .{ .respond = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" }, .hold }});
    defer server.finish();
    const options: HttpClient.RequestOptions = .{ .connect_timeout_ns = 100 * std.time.ns_per_ms, .timeout_ns = 400 * std.time.ns_per_ms };
    var first = try f.client.getWithOptions(f.url(server, "/"), &.{}, options);
    first.deinit();
    // On the kept connection, silence outlasts the connect deadline.
    try std.testing.expectError(error.Timeout, f.client.getWithOptions(f.url(server, "/"), &.{}, options));
    try std.testing.expectEqual(1, server.connectionCount());
    try std.testing.expectError(error.ConnectionRefused, f.client.getWithOptions("http://127.0.0.1:1/", &.{}, options));
}

test "canceling the task that runs a request ends it with error.Canceled" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.startOptions(gpa, f.io(), &.{&.{.hold}}, true);
    defer server.finish();
    const Task = struct {
        fn run(client: *HttpClient, target: []const u8, timeout_ns: u64) anyerror!void {
            var r = try client.getWithOptions(target, &.{}, .{ .timeout_ns = timeout_ns });
            r.deinit();
        }
    };
    // With and without a deadline of its own: the two take different paths.
    for ([_]u64{ 0, 30 * std.time.ns_per_s }, 1..) |timeout_ns, n| {
        f.client.request_timeout_ns = 0;
        var task = try f.io().concurrent(Task.run, .{ &f.client, f.url(server, "/"), timeout_ns });
        while (server.requestCount() < n) try f.io().sleep(.fromMilliseconds(2), .awake);
        try std.testing.expectError(error.Canceled, task.cancel(f.io()));
        try std.testing.expectEqual(@as(usize, 0), f.client.client.connection_pool.free_len);
    }
}

test "last_outcome: a refused connection sent nothing" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // Port 1 on loopback has no listener.
    try std.testing.expectError(error.ConnectionRefused, f.client.post("http://127.0.0.1:1/", &.{}, "x"));
    try std.testing.expect(!f.client.last_outcome.sent);
    try std.testing.expectEqual(null, f.client.last_outcome.status);
}

test "last_outcome: a POST answered 303 counts as sent although the next hop is refused" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = "HTTP/1.1 303 See Other\r\nLocation: http://127.0.0.1:1/done\r\nContent-Length: 0\r\n\r\n" },
    }});
    defer server.finish();
    try std.testing.expectError(error.ConnectionRefused, f.client.post(f.url(server, "/pay"), &.{}, "x"));
    try std.testing.expect(f.client.last_outcome.sent);
}

test "last_outcome: status and Retry-After of the final response, both RFC 9110 §10.2.3 forms" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 120\r\nContent-Length: 0\r\n\r\n" },
        // §10.2.3's own date example, one minute after the Date header.
        .{ .respond = "HTTP/1.1 429 Too Many Requests\r\nDate: Fri, 31 Dec 1999 23:58:59 GMT\r\n" ++
            "Retry-After: Fri, 31 Dec 1999 23:59:59 GMT\r\nContent-Length: 0\r\n\r\n" },
        .{ .respond = keep_alive_ok },
    }});
    defer server.finish();
    var a = try f.client.get(f.url(server, "/"), &.{});
    a.deinit();
    try std.testing.expectEqual(std.http.Status.service_unavailable, f.client.last_outcome.status.?);
    try std.testing.expectEqual(@as(?u64, 120_000), f.client.last_outcome.retry_after_ms);
    var b = try f.client.get(f.url(server, "/"), &.{});
    b.deinit();
    try std.testing.expectEqual(@as(?u64, 60_000), f.client.last_outcome.retry_after_ms);
    var c = try f.client.get(f.url(server, "/"), &.{});
    c.deinit();
    try std.testing.expectEqual(@as(?u64, null), f.client.last_outcome.retry_after_ms);
}

test "clients made by init share one runtime, so freeing one leaves the others' signal handling in place" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const posix = std.posix;
    var before: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, null, &before);

    var a = try HttpClient.init(gpa);
    var b = try HttpClient.init(gpa);
    var during: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, null, &during);
    // Freed in creation order: a runtime per client would restore SIGPIPE's
    // default here, and b's next write to a closed socket would end the process.
    a.deinit();
    var after_first: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, null, &after_first);
    try std.testing.expectEqual(during.handler.handler, after_first.handler.handler);
    try std.testing.expect(after_first.handler.handler != posix.SIG.DFL);
    b.deinit();
    var after: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, null, &after);
    try std.testing.expectEqual(before.handler.handler, after.handler.handler);
}

test "request: every method of RFC 9110 §9.3 the engine sends, and no content where §9.3 defines none" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const methods = [_]std.http.Method{ .GET, .POST, .PUT, .PATCH, .DELETE, .OPTIONS };
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = keep_alive_ok }, .{ .respond = keep_alive_ok }, .{ .respond = keep_alive_ok },
        .{ .respond = keep_alive_ok }, .{ .respond = keep_alive_ok }, .{ .respond = keep_alive_ok },
    }});
    defer server.finish();
    for (methods, 0..) |m, i| {
        var r = try f.client.request(m, f.url(server, "/m"), &.{}, null, .{});
        r.deinit();
        const line = server.request(i).bytes;
        try std.testing.expect(std.mem.startsWith(u8, line, @tagName(m)));
    }
    try std.testing.expectError(error.BodyNotAllowed, f.client.request(.GET, f.url(server, "/m"), &.{}, "x", .{}));
}

test "getFull: every field line in order, repeats kept, values readable after the body; 304 and 3xx as sent" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    // Longer than the client's read buffer, so the head's memory is reused.
    const body: []const u8 = &@as([40_000]u8, @splat('x'));
    const server = try script.Server.start(gpa, f.io(), &.{&.{
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nSet-Cookie: a=1\r\nETag:  \"v1\" \r\nset-cookie: b=2\r\nX-Empty:\r\n" ++
            std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{body.len}) ++ body },
        .{ .respond = "HTTP/1.1 302 Found\r\nLocation: ../next?a=b#frag\r\nContent-Length: 4\r\n\r\nmove" },
        .{ .respond = "HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\nContent-Length: 40000\r\n\r\n" },
        .{ .respond = keep_alive_ok },
    }});
    defer server.finish();

    var page = try f.client.getFull(f.url(server, "/"), &.{}, .{});
    defer page.deinit();
    try std.testing.expectEqual(std.http.Status.ok, page.status);
    try std.testing.expectEqualStrings(body, page.body);
    const want = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
        .{ .name = "Set-Cookie", .value = "a=1" },
        .{ .name = "ETag", .value = "\"v1\"" },
        .{ .name = "set-cookie", .value = "b=2" },
        .{ .name = "X-Empty", .value = "" },
        .{ .name = "Content-Length", .value = "40000" },
    };
    try std.testing.expectEqual(want.len, page.headers.len);
    for (want, page.headers) |w, h| {
        try std.testing.expectEqualStrings(w.name, h.name);
        try std.testing.expectEqualStrings(w.value, h.value);
    }
    try std.testing.expectEqualStrings("a=1", page.header("SET-COOKIE").?);
    try std.testing.expectEqual(null, page.header("Location"));

    var hop = try f.client.getFull(f.url(server, "/dir/old"), &.{}, .{ .max_redirects = 0 });
    defer hop.deinit();
    try std.testing.expectEqual(std.http.Status.found, hop.status);
    try std.testing.expectEqualStrings("../next?a=b#frag", hop.header("location").?);
    try std.testing.expectEqualStrings("move", hop.body);

    var same = try f.client.getFull(f.url(server, "/"), &.{.{ .name = "If-None-Match", .value = "\"v1\"" }}, .{});
    defer same.deinit();
    try std.testing.expectEqual(std.http.Status.not_modified, same.status);
    try std.testing.expectEqualStrings("\"v1\"", same.header("etag").?);
    try std.testing.expectEqual(@as(usize, 0), same.body.len);

    // All of it leaves the connection usable.
    var last = try f.client.getFull(f.url(server, "/"), &.{}, .{});
    defer last.deinit();
    try std.testing.expectEqualStrings("ok", last.body);
    try std.testing.expectEqual(@as(usize, 1), server.connectionCount());
}

test "getFull: nothing leaks when any allocation fails" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.startOptions(gpa, threaded.io(), &.{&.{.{ .respond = "HTTP/1.1 200 OK\r\nA: 1\r\nB: 2\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok" }}}, true);
    defer server.finish();
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator, io: std.Io, port: u16) !void {
            var buffer: [64]u8 = undefined;
            const url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}/", .{port});
            var client = HttpClient.initWithIo(allocator, io);
            defer client.deinit();
            var r = try client.getFull(url, &.{}, .{});
            r.deinit();
        }
    }.run, .{ threaded.io(), server.port });
}

test "public_only: every hop is resolved, checked, and dialled at the checked address" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.start(gpa, threaded.io(), &.{
        &.{.{ .respond = "HTTP/1.1 302 Found\r\nLocation: http://b.example/two\r\nConnection: close\r\nContent-Length: 0\r\n\r\n" }},
        &.{.{ .respond = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok" }},
        &.{.{ .respond = "HTTP/1.1 302 Found\r\nLocation: http://c.example/latest/meta-data\r\nConnection: close\r\nContent-Length: 0\r\n\r\n" }},
    });
    defer server.finish();
    const site: [4]u8 = .{ 93, 184, 216, 34 };
    const other: [4]u8 = .{ 8, 8, 4, 4 };
    const inside: [4]u8 = .{ 169, 254, 169, 254 };
    var answers = [_]fake_net.Answer{
        .{ .host = "a.example", .answers = &.{&.{site}} },
        // The answer changes after the check: a rebinding server.
        .{ .host = "b.example", .answers = &.{ &.{other}, &.{inside} } },
        .{ .host = "c.example", .answers = &.{&.{ site, inside }} },
    };
    var client = HttpClient.initWithIo(gpa, fake_net.init(threaded.io(), &answers, server.port));
    defer client.deinit();
    client.address_policy = .public_only;

    var ok = try client.getFull("http://a.example/one", &.{}, .{});
    defer ok.deinit();
    try std.testing.expectEqualStrings("ok", ok.body);
    // Looked up once a hop, and dialled at exactly that answer.
    try std.testing.expectEqual(@as(usize, 1), answers[0].asked);
    try std.testing.expectEqual(@as(usize, 1), answers[1].asked);
    try std.testing.expectEqual(@as(usize, 2), fake_net.dialled().len);
    try std.testing.expectEqual(site, fake_net.dialled()[0].ip4.bytes);
    try std.testing.expectEqual(other, fake_net.dialled()[1].ip4.bytes);
    // The server is still asked for the name.
    try std.testing.expect(std.mem.indexOf(u8, server.request(1).bytes, "b.example") != null);

    try std.testing.expectError(error.SsrfBlocked, client.getFull("http://b.example/", &.{}, .{}));
    try std.testing.expectError(error.SsrfBlocked, client.getFull("https://b.example/", &.{}, .{}));
    try std.testing.expectError(error.SsrfBlocked, client.getFull("https://c.example/", &.{}, .{}));
    try std.testing.expectEqual(@as(usize, 2), fake_net.dialled().len);

    // A public host that redirects to one with a private address: only the
    // first is dialled.
    try std.testing.expectError(error.SsrfBlocked, client.getFull("http://a.example/three", &.{}, .{}));
    try std.testing.expectEqual(@as(usize, 3), fake_net.dialled().len);
    try std.testing.expectEqual(site, fake_net.dialled()[2].ip4.bytes);
}

/// Accepts one connection and keeps the first TLS record it is sent.
const HelloCatcher = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    record: [4096]u8 = undefined,
    len: usize = 0,

    fn run(self: *HelloCatcher) void {
        self.catchHello();
        // The client connects once more to learn why the handshake failed.
        const again = self.listener.accept(self.io) catch return;
        again.close(self.io);
    }

    fn catchHello(self: *HelloCatcher) void {
        const stream = self.listener.accept(self.io) catch return;
        defer stream.close(self.io);
        var reader = stream.reader(self.io, &self.record);
        const head = reader.interface.peek(5) catch return;
        const size = 5 + @as(usize, std.mem.readInt(u16, head[3..5], .big));
        _ = reader.interface.peek(@min(size, self.record.len)) catch return;
        self.len = size;
    }
};

test "public_only over https: dialled at the checked address, TLS opened for the host in the URL" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var catcher: HelloCatcher = .{ .io = threaded.io(), .listener = try loopback.listen(threaded.io(), .{}) };
    defer catcher.listener.deinit(threaded.io());
    const thread = try std.Thread.spawn(.{}, HelloCatcher.run, .{&catcher});

    const address: [4]u8 = .{ 93, 184, 216, 34 };
    var answers = [_]fake_net.Answer{.{ .host = "secure.example", .answers = &.{&.{address}} }};
    var client = HttpClient.initWithIo(gpa, fake_net.init(threaded.io(), &answers, catcher.listener.socket.address.ip4.port));
    defer client.deinit();
    client.address_policy = .public_only;
    // An empty trust store: no system scan, and nothing could be trusted.
    client.setCaBundle(.empty);
    client.setCertValidationTime(.{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s });

    const result = client.getFull("https://secure.example/", &.{}, .{});
    // Ends the catcher's accepts if no connection was made.
    const own: std.Io.net.IpAddress = .{ .ip4 = .loopback(catcher.listener.socket.address.ip4.port) };
    for (0..2) |_| if (own.connect(threaded.io(), .{ .mode = .stream })) |s| s.close(threaded.io()) else |_| {};
    thread.join();
    if (result) |_| return error.TestUnexpectedResult else |_| {}

    try std.testing.expectEqual(@as(usize, 1), answers[0].asked);
    try std.testing.expectEqual(@as(usize, 2), fake_net.dialled().len);
    for (fake_net.dialled()) |dialled| {
        try std.testing.expectEqual(address, dialled.ip4.bytes);
        try std.testing.expectEqual(@as(u16, 443), dialled.ip4.port);
    }
    // RFC 6066 §3: server_name extension (0), one host_name (0) entry. std
    // checks the certificate against the same name it sends here.
    const name = "secure.example";
    const sni = [_]u8{ 0, 0, 0, name.len + 5, 0, name.len + 3, 0, 0, name.len } ++ name;
    const hello = catcher.record[0..catcher.len];
    try std.testing.expect(std.mem.indexOf(u8, hello, sni) != null);
    try std.testing.expect(std.mem.indexOf(u8, hello, "93.184.216.34") == null);
}

/// A TLS 1.2 server's ServerHello, Certificate and ServerKeyExchange (RFC 5246
/// §7.4.1.3, §7.4.2, §7.4.3), the last with a worthless signature. A 1.2
/// server sends its certificate unencrypted, so fixed bytes reach every check
/// on it.
const CertificateServer = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    certificate: []const u8,
    stopping: std.atomic.Value(bool) = .init(false),
    accepted: usize = 0,

    fn run(self: *CertificateServer) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            if (self.stopping.load(.acquire)) return;
            self.accepted += 1;
            self.answer(stream) catch {};
        }
    }

    fn answer(self: *CertificateServer, stream: std.Io.net.Stream) !void {
        var hello_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &hello_buf);
        const head = try reader.interface.takeArray(5);
        try reader.interface.discardAll(std.mem.readInt(u16, head[3..5], .big));
        var writer = stream.writer(self.io, &.{});
        const w = &writer.interface;
        const cert_len = self.certificate.len;
        // ServerHello: 1.2, a random, no session id, ECDHE_RSA_WITH_AES_128_GCM_SHA256.
        const random: [32]u8 = @splat(7);
        try w.writeAll("\x16\x03\x03\x00\x2a" ++ "\x02\x00\x00\x26" ++ "\x03\x03" ++ random ++ "\x00" ++ "\xc0\x2f" ++ "\x00");
        try w.writeAll("\x16\x03\x03");
        try w.writeInt(u16, @intCast(4 + 3 + 3 + cert_len), .big);
        try w.writeByte(11);
        try w.writeInt(u24, @intCast(3 + 3 + cert_len), .big);
        try w.writeInt(u24, @intCast(3 + cert_len), .big);
        try w.writeInt(u24, @intCast(cert_len), .big);
        try w.writeAll(self.certificate);
        // named_curve secp256r1, a 65-byte point, rsa_pkcs1_sha256, 256 bytes.
        const point: [65]u8 = @splat(4);
        const signature: [256]u8 = @splat(9);
        try w.writeAll("\x16\x03\x03\x01\x4d" ++ "\x0c\x00\x01\x49" ++ "\x03\x00\x17\x41" ++ point ++ "\x04\x01\x01\x00" ++ signature);
        // Until the client hangs up: closing with its alert unread could
        // reset the connection before it has read the certificate.
        stream.shutdown(self.io, .send) catch {};
        _ = reader.interface.discardRemaining() catch {};
    }
};

// `openssl req -x509` 4.0.3, 2026-12-23; the private keys were not kept.
// Each is for secure.example from the test root and valid 2026 to 2056,
// apart from what its name says.
fn testCertificate(comptime name: []const u8) *const [@embedFile("testdata/tls/" ++ name ++ ".der").len:0]u8 {
    return @embedFile("testdata/tls/" ++ name ++ ".der");
}

fn expectTlsError(want: anyerror, certificate: []const u8, policy: http_client.AddressPolicy) !void {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server: CertificateServer = .{ .io = threaded.io(), .listener = try loopback.listen(threaded.io(), .{}), .certificate = certificate };
    defer server.listener.deinit(threaded.io());
    const own: std.Io.net.IpAddress = .{ .ip4 = .loopback(server.listener.socket.address.ip4.port) };
    const thread = try std.Thread.spawn(.{}, CertificateServer.run, .{&server});
    defer {
        server.stopping.store(true, .release);
        if (own.connect(threaded.io(), .{ .mode = .stream })) |s| s.close(threaded.io()) else |_| {}
        thread.join();
    }
    var answers = [_]fake_net.Answer{.{ .host = "secure.example", .answers = &.{&.{.{ 93, 184, 216, 34 }}} }};
    var client = HttpClient.initWithIo(gpa, fake_net.init(threaded.io(), &answers, own.ip4.port));
    defer client.deinit();
    client.address_policy = policy;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    {
        errdefer bundle.deinit(gpa);
        try bundle.bytes.appendSlice(gpa, testCertificate("root"));
        // 2027-01-15.
        try bundle.parseCert(gpa, 0, 1_800_000_000);
    }
    client.setCaBundle(bundle);
    client.setCertValidationTime(.{ .nanoseconds = 1_800_000_000 * std.time.ns_per_s });

    if (client.getFull("https://secure.example/", &.{}, .{})) |r| {
        var response = r;
        response.deinit();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(want, err);
    try std.testing.expect(!client.last_outcome.sent);
    // One more handshake at most, to the same address.
    try std.testing.expectEqual(@as(usize, 2), fake_net.dialled().len);
    for (fake_net.dialled()) |address| try std.testing.expectEqual([4]u8{ 93, 184, 216, 34 }, address.ip4.bytes);
}

test "a refused certificate says why: wrong name, expired, not yet valid, untrusted, unreadable" {
    // Its first date, "260101000000Z", with a thirteenth month.
    var unreadable = testCertificate("good").*;
    unreadable[std.mem.indexOf(u8, &unreadable, "260101000000Z").? + 2 ..][0..2].* = "13".*;
    for ([_]http_client.AddressPolicy{ .default, .public_only }) |policy| {
        try expectTlsError(error.CertificateHostMismatch, testCertificate("wrong_name"), policy);
        try expectTlsError(error.CertificateExpired, testCertificate("expired"), policy);
        try expectTlsError(error.CertificateNotYetValid, testCertificate("not_yet"), policy);
        try expectTlsError(error.CertificateNotTrusted, testCertificate("untrusted"), policy);
        try expectTlsError(error.CertificateNotTrusted, testCertificate("self_signed"), policy);
        // Names the trusted root as its issuer, signed by another key.
        try expectTlsError(error.CertificateNotTrusted, testCertificate("forged"), policy);
        try expectTlsError(error.CertificateInvalid, &unreadable, policy);
        // A good certificate is not blamed for a handshake that breaks off.
        try expectTlsError(error.TlsInitializationFailed, testCertificate("good"), policy);
    }
}

test "a connection lost to a signal during connect is opened again, a bounded number of times" {
    for ([_]http_client.AddressPolicy{ .default, .public_only }) |policy| {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        const server = try script.Server.startOptions(gpa, threaded.io(), &.{&.{.{ .respond = keep_alive_ok }}}, true);
        defer server.finish();
        var answers = [_]fake_net.Answer{.{ .host = "api.example", .answers = &.{&.{.{ 93, 184, 216, 34 }}} }};
        var client = HttpClient.initWithIo(gpa, fake_net.init(threaded.io(), &answers, server.port));
        defer client.deinit();
        client.address_policy = policy;

        // A POST: nothing was sent, so this is not a resend.
        fake_net.lost_connects = 3;
        var ok = try client.post("http://api.example/", &.{}, "x");
        defer ok.deinit();
        try std.testing.expectEqualStrings("ok", ok.body);
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
        try std.testing.expectEqual(@as(usize, 4), fake_net.dialled().len);

        client.closeIdleConnections();
        fake_net.lost_connects = 4;
        try std.testing.expectError(error.Unexpected, client.post("http://api.example/", &.{}, "x"));
        try std.testing.expect(!client.last_outcome.sent);
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    }
}

/// An Io that refuses random bytes from call number `refuse_from` on, and counts.
const refusing = struct {
    var table: std.Io.VTable = undefined;
    var real: std.Io = undefined;
    var refuse_from: usize = 0;
    var asked: usize = 0;
    var seeded_after: ?usize = null;

    fn io(from: std.Io, refuse: usize) std.Io {
        real = from;
        table = from.vtable.*;
        table.random = random;
        table.randomSecure = randomSecure;
        refuse_from = refuse;
        asked = 0;
        seeded_after = null;
        return .{ .userdata = from.userdata, .vtable = &table };
    }
    fn random(userdata: ?*anyopaque, buf: []u8) void {
        if (seeded_after == null) seeded_after = asked;
        real.vtable.random(userdata, buf);
    }
    fn randomSecure(userdata: ?*anyopaque, buf: []u8) std.Io.RandomSecureError!void {
        defer asked += 1;
        if (asked >= refuse_from) return error.EntropyUnavailable;
        return real.vtable.randomSecure(userdata, buf);
    }
};

test "no TLS connection is opened without random bytes from the system" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.startOptions(gpa, threaded.io(), &.{&.{.{ .respond = keep_alive_ok }}}, true);
    defer server.finish();
    // Refused at the first call, and between the first and the second.
    for ([_]usize{ 0, 1 }) |from| for ([_]http_client.AddressPolicy{ .default, .public_only }) |policy| {
        var answers = [_]fake_net.Answer{.{ .host = "secure.example", .answers = &.{&.{.{ 93, 184, 216, 34 }}} }};
        var client = HttpClient.initWithIo(gpa, refusing.io(fake_net.init(threaded.io(), &answers, server.port), from));
        defer client.deinit();
        client.address_policy = policy;
        // Every time, not only the first.
        for (0..2) |_| for ([_][]const u8{ "https://secure.example/", "HTTPS://secure.example/" }) |url|
            try std.testing.expectError(error.EntropyUnavailable, client.post(url, &.{}, "secret"));
        try std.testing.expectEqual(@as(?usize, if (from == 0) null else 1), refusing.seeded_after);
        // std would open these too.
        for ([_][]const u8{ "wss://secure.example/", "ws://secure.example/" }) |url|
            try std.testing.expectError(error.UnsupportedUriScheme, client.post(url, &.{}, "secret"));
        try std.testing.expect(!client.last_outcome.sent);
        try std.testing.expectEqual(0, fake_net.dialled().len);
    };
    // With them, `random` seeds itself between the two calls, which are made once. The server
    // speaks no TLS, so the connection fails.
    var answers = [_]fake_net.Answer{.{ .host = "secure.example", .answers = &.{&.{.{ 93, 184, 216, 34 }}} }};
    var client = HttpClient.initWithIo(gpa, refusing.io(fake_net.init(threaded.io(), &answers, server.port), std.math.maxInt(usize)));
    defer client.deinit();
    client.request_timeout_ns = 5 * std.time.ns_per_s;
    if (client.get("https://secure.example/", &.{})) |r| {
        var response = r;
        response.deinit();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expect(err != error.EntropyUnavailable);
    try std.testing.expectEqual(1, refusing.seeded_after);
    try std.testing.expect(client.randomness_checked.load(.acquire));
}

test "plain HTTP needs no random bytes" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.start(gpa, threaded.io(), &.{&.{.{ .respond = keep_alive_ok }}});
    defer server.finish();
    var client = HttpClient.initWithIo(gpa, refusing.io(threaded.io(), 0));
    defer client.deinit();
    var url: [64]u8 = undefined;
    var ok = try client.get(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/", .{server.port}), &.{});
    defer ok.deinit();
    try std.testing.expectEqualStrings("ok", ok.body);
}

test "nothing in the library seeds the generator of TLS keys without random bytes" {
    const common = @import("ai/common.zig");
    const multipart = @import("multipart.zig");
    const retry = @import("retry/retry.zig");
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = refusing.io(threaded.io(), 0);

    try std.testing.expectError(error.EntropyUnavailable, multipart.build(gpa, io, &.{.{ .name = "a", .data = "b" }}));
    // Ids are no secret: they are made all the same, and differ.
    const one = try common.generateId(gpa, io);
    defer gpa.free(one);
    const two = try common.generateId(gpa, io);
    defer gpa.free(two);
    try std.testing.expectEqual(32, one.len);
    try std.testing.expect(!std.mem.eql(u8, one, two));
    // So is the wait before a retry.
    try std.testing.expectEqual(0.5, retry.randomFraction(io));

    try std.testing.expectEqual(null, refusing.seeded_after);
}

test "a pending cancel does not cost a reply its id, and stays pending" {
    const common = @import("ai/common.zig");
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Task = struct {
        fn run(io_: std.Io, waiting: *std.Io.Event) ![]u8 {
            waiting.set(io_);
            io_.sleep(.fromSeconds(60), .awake) catch io_.recancel();
            const id = try common.generateId(gpa, io_);
            errdefer gpa.free(id);
            try std.testing.expectError(error.Canceled, io_.checkCancel());
            return id;
        }
    };
    var waiting: std.Io.Event = .unset;
    var task = try io.concurrent(Task.run, .{ io, &waiting });
    waiting.waitUncancelable(io);
    const id = try task.cancel(io);
    defer gpa.free(id);
    try std.testing.expectEqual(32, id.len);
}
