// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! `HttpClient.requestStream`: the head first, then the body. Damaged, cut-off and
//! silent responses are covered with the other ways of reading a body, in
//! connection_test.zig.

const std = @import("std");
const http_client = @import("http_client.zig");
const loopback = @import("testing/loopback.zig");
const script = @import("testing/script_server.zig");
const HttpClient = http_client.HttpClient;

const gpa = std.testing.allocator;

/// Records the head it is given and takes the body, unless `refuse_errors` and
/// the status is one.
const Recorder = struct {
    body: std.Io.Writer.Allocating = .init(gpa),
    /// "name: value\n" for every field, then the URL.
    seen: std.Io.Writer.Allocating = .init(gpa),
    bytes: std.Io.Writer.Allocating = .init(gpa),
    calls: usize = 0,
    redirects: u8 = 0,
    has_body: bool = false,
    refuse_errors: bool = false,
    limited: ?*std.Io.Writer = null,

    fn deinit(self: *Recorder) void {
        self.body.deinit();
        self.seen.deinit();
        self.bytes.deinit();
    }

    fn receiver(self: *Recorder) HttpClient.Receiver {
        return .{ .ctx = self, .head = head };
    }

    fn head(response: *const HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.redirects = response.redirects;
        self.has_body = response.has_body;
        for (response.headers) |h| self.seen.writer.print("{s}: {s}\n", .{ h.name, h.value }) catch return null;
        self.seen.writer.writeAll(response.url) catch return null;
        self.bytes.writer.writeAll(response.bytes) catch return null;
        if (self.refuse_errors and @intFromEnum(response.status) >= 400) return null;
        return self.limited orelse &self.body.writer;
    }
};

const Fixture = struct {
    threaded: std.Io.Threaded,
    client: HttpClient,
    server: *script.Server,
    url_buf: [128]u8,

    fn init(self: *Fixture, scripts: []const []const script.Step) !void {
        self.threaded = .init(gpa, .{});
        errdefer self.threaded.deinit();
        self.client = .initWithIo(gpa, self.threaded.io());
        self.client.request_timeout_ns = 5 * std.time.ns_per_s;
        self.server = try script.Server.start(gpa, self.threaded.io(), scripts);
    }
    fn deinit(self: *Fixture) void {
        self.server.finish();
        self.client.deinit();
        self.threaded.deinit();
    }
    fn url(self: *Fixture, path: []const u8) []const u8 {
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}{s}", .{ self.server.port, path }) catch "";
    }
};

const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

test "the head comes with every field line, the raw bytes, the final URL and the redirect count" {
    const last = "HTTP/1.1 200 Fine\r\nSet-Cookie: a=1\r\nset-cookie: b=2\r\nX-Empty:\r\nContent-Length: 3\r\n\r\n";
    var f: Fixture = undefined;
    try f.init(&.{&.{
        .{ .respond = "HTTP/1.1 302 Found\r\nLocation: /b/c?x=1\r\nContent-Length: 0\r\n\r\n" },
        .{ .respond = "HTTP/1.1 307 Temporary Redirect\r\nLocation: d\r\nContent-Length: 0\r\n\r\n" },
        .{ .respond = "HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n" ++ last ++ "end" },
        .{ .respond = ok },
    }});
    defer f.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    const result = try f.client.requestStream(.GET, f.url("/a"), &.{}, null, r.receiver(), .{});
    try std.testing.expectEqual(HttpClient.StreamResult{ .status = .ok, .bytes_written = 3, .complete = true }, result);
    try std.testing.expectEqualStrings("end", r.body.written());
    try std.testing.expectEqual(1, r.calls);
    try std.testing.expectEqual(2, r.redirects);
    try std.testing.expect(r.has_body);
    try std.testing.expectEqualStrings(last, r.bytes.written());
    var want_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&want_buf, "Set-Cookie: a=1\nset-cookie: b=2\nX-Empty: \nContent-Length: 3\nhttp://127.0.0.1:{d}/b/d", .{f.server.port}),
        r.seen.written(),
    );
    // A complete body leaves the connection for the next request.
    var next = try f.client.get(f.url("/"), &.{});
    next.deinit();
    try std.testing.expectEqual(1, f.server.connectionCount());
}

test "the head and the first bytes arrive while the body is still on its way" {
    var f: Fixture = undefined;
    try f.init(&.{&.{.{ .respond_then_hold = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc" }}});
    defer f.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try std.testing.expectError(error.Timeout, f.client.requestStream(.GET, f.url("/"), &.{}, null, r.receiver(), .{ .timeout_ns = 100 * std.time.ns_per_ms }));
    try std.testing.expectEqual(1, r.calls);
    try std.testing.expectEqualStrings("abc", r.body.written());
}

test "a receiver that refuses gets no body, and the connection is not reused" {
    var f: Fixture = undefined;
    // The body never ends: reading any more of it would time out.
    try f.init(&.{ &.{.{ .respond_then_hold = "HTTP/1.1 404 Not Found\r\nContent-Length: 1000000\r\n\r\nno" }}, &.{.{ .respond = ok }} });
    defer f.deinit();
    var r: Recorder = .{ .refuse_errors = true };
    defer r.deinit();
    const result = try f.client.requestStream(.GET, f.url("/"), &.{}, null, r.receiver(), .{});
    try std.testing.expectEqual(HttpClient.StreamResult{ .status = .not_found, .bytes_written = 0, .complete = false }, result);
    try std.testing.expectEqual(0, r.body.written().len);
    const again = try f.client.requestStream(.GET, f.url("/"), &.{}, null, r.receiver(), .{});
    try std.testing.expect(again.complete);
    try std.testing.expectEqualStrings("ok", r.body.written());
    try std.testing.expectEqual(2, f.server.connectionCount());
}

test "a writer that fails ends the call part-way and closes the connection" {
    var f: Fixture = undefined;
    try f.init(&.{ &.{.{ .respond_then_hold = "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n0123456789" }}, &.{.{ .respond = ok }} });
    defer f.deinit();
    var small: [4]u8 = undefined;
    var full: std.Io.Writer = .fixed(&small);
    var r: Recorder = .{ .limited = &full };
    defer r.deinit();
    try std.testing.expectError(error.WriteFailed, f.client.requestStream(.GET, f.url("/"), &.{}, null, r.receiver(), .{}));
    var next = try f.client.get(f.url("/"), &.{});
    next.deinit();
    try std.testing.expectEqual(2, f.server.connectionCount());
}

test "canceling the task while the body arrives ends the call with error.Canceled" {
    for ([_]u64{ 0, 30 * std.time.ns_per_s }) |timeout_ns| {
        var f: Fixture = undefined;
        try f.init(&.{&.{.{ .respond_then_hold = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc" }}});
        defer f.deinit();
        f.client.request_timeout_ns = 0;
        var arrived: std.Io.Event = .unset;
        const Waiting = struct {
            io: std.Io,
            arrived: *std.Io.Event,
            body: std.Io.Writer.Discarding = .init(&.{}),
            fn head(_: *const HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.arrived.set(self.io);
                return &self.body.writer;
            }
            fn run(self: *@This(), client: *HttpClient, url: []const u8, ns: u64) anyerror!void {
                _ = try client.requestStream(.GET, url, &.{}, null, .{ .ctx = self, .head = head }, .{ .timeout_ns = ns });
            }
        };
        const io = f.threaded.io();
        var waiting: Waiting = .{ .io = io, .arrived = &arrived };
        var task = try io.concurrent(Waiting.run, .{ &waiting, &f.client, f.url("/"), timeout_ns });
        arrived.waitUncancelable(io);
        try std.testing.expectError(error.Canceled, task.cancel(io));
        try std.testing.expectEqual(0, f.client.client.connection_pool.free_len);
    }
}

test "a writer without a buffer takes plain, chunked and compressed bodies, up to the cap" {
    const Counting = struct {
        writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
        data: std.ArrayList(u8) = .empty,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("writer", w));
            // At most three bytes a time: a short write is not the end.
            if (data.len == 1 and splat == 0) return 0;
            const part = data[0];
            const n = @min(part.len, 3);
            self.data.appendSlice(gpa, part[0..n]) catch return error.WriteFailed;
            return n;
        }
    };
    var f: Fixture = undefined;
    try f.init(&.{&.{
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nas sent\n" },
        .{ .respond = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nas se\r\n3\r\nnt\n\r\n0\r\n\r\n" },
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 28\r\n\r\n" ++ gzip_member },
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nas sent\n" },
    }});
    defer f.deinit();
    for (0..4) |i| {
        var out: Counting = .{};
        defer out.data.deinit(gpa);
        var r: Recorder = .{ .limited = &out.writer };
        defer r.deinit();
        const result = f.client.requestStream(.GET, f.url("/"), &.{}, null, r.receiver(), .{ .max_stream_size = if (i == 3) 7 else 8 });
        if (i == 3) {
            try std.testing.expectError(error.StreamTooLong, result);
            try std.testing.expectEqualStrings("as sent", out.data.items);
        } else {
            try std.testing.expectEqual(8, (try result).bytes_written);
            try std.testing.expectEqualStrings("as sent\n", out.data.items);
        }
    }
}

test "HEAD, 204 and 304 have no body, whatever Content-Length says" {
    var f: Fixture = undefined;
    try f.init(&.{&.{
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Length: 1234\r\n\r\n" },
        .{ .respond = "HTTP/1.1 204 No Content\r\n\r\n" },
        .{ .respond = "HTTP/1.1 304 Not Modified\r\nContent-Length: 1234\r\n\r\n" },
        .{ .respond = "HTTP/1.1 404 Not Found\r\nContent-Length: 1234\r\n\r\n" },
        .{ .respond = ok },
    }});
    defer f.deinit();
    for ([_]std.http.Method{ .HEAD, .DELETE, .GET, .HEAD }) |method| {
        var r: Recorder = .{ .refuse_errors = true };
        defer r.deinit();
        const result = try f.client.requestStream(method, f.url("/"), &.{}, null, r.receiver(), .{});
        try std.testing.expect(result.complete);
        try std.testing.expect(!r.has_body);
        try std.testing.expectEqual(1, r.calls);
    }
    var next = try f.client.get(f.url("/"), &.{});
    next.deinit();
    try std.testing.expectEqual(1, f.server.connectionCount());
}

test "each method is sent with its body, and none where RFC 9110 §9.3 defines none" {
    var f: Fixture = undefined;
    try f.init(&.{&.{ .{ .respond = ok }, .{ .respond = ok }, .{ .respond = ok }, .{ .respond = ok }, .{ .respond = ok } }});
    defer f.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    for ([_]std.http.Method{ .POST, .PUT, .PATCH, .DELETE, .OPTIONS }, 0..) |method, i| {
        const body: ?[]const u8 = if (i < 3) "a=1" else null;
        _ = try f.client.requestStream(method, f.url("/m"), &.{}, body, r.receiver(), .{});
        const sent = f.server.request(i).bytes;
        try std.testing.expect(std.mem.startsWith(u8, sent, @tagName(method)));
        try std.testing.expectEqual(i < 3, std.mem.endsWith(u8, sent, "\r\n\r\na=1"));
    }
    try std.testing.expectError(error.BodyNotAllowed, f.client.requestStream(.GET, f.url("/m"), &.{}, "x", r.receiver(), .{}));
}

/// `printf 'as sent\n' | gzip -n`: an RFC 1952 member from gzip 1.15.
const gzip_member = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x4b\x2c\x56\x28\x4e\xcd\x2b\xe1\x02\x00\x24\x9e\x0a\xf8\x08\x00\x00\x00";

test "decode_body: false asks for nothing and delivers what was sent" {
    const coded = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{gzip_member.len}) ++ "\r\n\r\n" ++ gzip_member;
    var f: Fixture = undefined;
    try f.init(&.{&.{
        .{ .respond = coded },
        .{ .respond = coded },
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nContent-Length: 3\r\n\r\n\x01\x02\x03" },
        .{ .respond = coded },
        .{ .respond = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nConnection: close\r\nContent-Length: 9\r\n\r\nshort" },
    }});
    defer f.deinit();
    const as_sent: HttpClient.RequestOptions = .{ .decode_body = false };

    var plain: Recorder = .{};
    defer plain.deinit();
    _ = try f.client.requestStream(.GET, f.url("/"), &.{}, null, plain.receiver(), .{});
    try std.testing.expectEqualStrings("as sent\n", plain.body.written());
    try std.testing.expect(loopback.headerValue(f.server.request(0).bytes, "accept-encoding") != null);

    var raw: Recorder = .{};
    defer raw.deinit();
    _ = try f.client.requestStream(.GET, f.url("/"), &.{}, null, raw.receiver(), as_sent);
    try std.testing.expectEqualStrings(gzip_member, raw.body.written());
    try std.testing.expectEqual(null, loopback.headerValue(f.server.request(1).bytes, "accept-encoding"));

    // A coding this client cannot undo is no obstacle; and a caller's own header stays.
    var other = try f.client.getFull(f.url("/"), &.{.{ .name = "Accept-Encoding", .value = "zstd" }}, as_sent);
    defer other.deinit();
    try std.testing.expectEqualStrings("\x01\x02\x03", other.body);
    try std.testing.expectEqualStrings("zstd", loopback.headerValue(f.server.request(2).bytes, "accept-encoding").?);

    var buffered = try f.client.getWithOptions(f.url("/"), &.{}, as_sent);
    defer buffered.deinit();
    try std.testing.expectEqualStrings(gzip_member, buffered.body);
    try std.testing.expectError(error.IncompleteBody, f.client.getWithOptions(f.url("/"), &.{}, as_sent));
}

test "as sent, a compressed Transfer-Encoding is refused: it is not part of the body" {
    // curl's test 1122 and 1125 have these heads.
    for ([_][]const u8{ "gzip\r\nContent-Length: 28", "gzip, chunked" }) |coding| {
        var wire: [256]u8 = undefined;
        var f: Fixture = undefined;
        try f.init(&.{&.{.{ .respond = try std.fmt.bufPrint(&wire, "HTTP/1.1 200 OK\r\nTransfer-Encoding: {s}\r\n\r\n1c\r\n{s}\r\n0\r\n\r\n", .{ coding, gzip_member }) }}});
        defer f.deinit();
        try std.testing.expectError(error.HttpTransferEncodingUnsupported, f.client.getWithOptions(f.url("/"), &.{}, .{ .decode_body = false }));
    }
    // curl's test 1493.
    var f: Fixture = undefined;
    try f.init(&.{&.{.{ .respond = "HTTP/1.1 200 OK\r\nTransfer-Encoding: identity, chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n" }}});
    defer f.deinit();
    var plain = try f.client.getWithOptions(f.url("/"), &.{}, .{ .decode_body = false });
    defer plain.deinit();
    try std.testing.expectEqualStrings("ok", plain.body);
}

test "a head curl refuses is refused: its tests 262, 398 and 1430 to 1432, and a bare LF or CR in a field" {
    for ([_][]const u8{
        "200 OK\x00\r\nServer: a",
        "200 OK\r\nETag: \"21025\"\x00",
        "200 OK\r\nServer test-server/fake",
        "-12 OK\r\nServer: a",
        "2 OK\r\nServer: a",
        "0123456789 OK\r\nServer: a",
        "2000 OK\r\nServer: a",
        "200 OK\r\nA: b\nSet-Cookie: c",
        "200 OK\r\nA: b\rSet-Cookie: c",
    }) |start| {
        var wire: [256]u8 = undefined;
        var f: Fixture = undefined;
        try f.init(&.{&.{.{ .respond = try std.fmt.bufPrint(&wire, "HTTP/1.1 {s}\r\nContent-Length: 0\r\n\r\n", .{start}) }}});
        defer f.deinit();
        var r: Recorder = .{};
        defer r.deinit();
        errdefer std.debug.print("accepted: {s}\n", .{start});
        try std.testing.expectError(error.HttpHeadersInvalid, f.client.requestStream(.GET, f.url("/"), &.{}, null, r.receiver(), .{}));
        try std.testing.expectEqual(0, r.calls);
    }
    // No reason phrase, with and without the space RFC 9112 §4 asks for.
    for ([_][]const u8{ "HTTP/1.1 200\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 \r\nContent-Length: 0\r\n\r\n" }) |plain| {
        var f: Fixture = undefined;
        try f.init(&.{&.{.{ .respond = plain }}});
        defer f.deinit();
        var response = try f.client.get(f.url("/"), &.{});
        response.deinit();
    }
}

test "nothing leaks when any allocation fails" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.startOptions(gpa, threaded.io(), &.{&.{.{ .respond = "HTTP/1.1 200 OK\r\nA: 1\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok" }}}, true);
    defer server.finish();
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(allocator: std.mem.Allocator, io: std.Io, port: u16) !void {
            var url_buf: [64]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
            var client = HttpClient.initWithIo(allocator, io);
            defer client.deinit();
            var r: Recorder = .{};
            defer r.deinit();
            _ = try client.requestStream(.GET, url, &.{}, null, r.receiver(), .{});
        }
    }.run, .{ threaded.io(), server.port });
}
