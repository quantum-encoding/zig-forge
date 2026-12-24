// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! `HttpClient.requestStream`: the head first, then the body. Damaged, cut-off and
//! silent responses are covered with the other ways of reading a body, in
//! connection_test.zig.

const std = @import("std");
const http_client = @import("http_client.zig");
const fake_net = @import("testing/fake_net.zig");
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

test "each redirect response is shown, with the URL that sent it, before the final head" {
    const Seen = struct {
        log: std.Io.Writer.Allocating = .init(gpa),
        body: std.Io.Writer.Allocating = .init(gpa),
        fn note(self: *@This(), what: []const u8, r: *const HttpClient.ResponseHead) void {
            const path = r.url[std.mem.indexOfScalarPos(u8, r.url, 8, '/').?..];
            self.log.writer.print("{s} {d} {s} {d} {s} {}\n", .{ what, @intFromEnum(r.status), path, r.redirects, r.header("location") orelse "-", std.mem.endsWith(u8, r.bytes, "\r\n\r\n") }) catch {};
        }
        fn redirect(r: *const HttpClient.ResponseHead, ctx: ?*anyopaque) void {
            note(@ptrCast(@alignCast(ctx)), "hop", r);
        }
        fn head(r: *const HttpClient.ResponseHead, ctx: ?*anyopaque) ?*std.Io.Writer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.note("end", r);
            return &self.body.writer;
        }
    };
    var f: Fixture = undefined;
    try f.init(&.{&.{
        .{ .respond = "HTTP/1.1 301 Moved\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n" },
        .{ .respond = "HTTP/1.1 303 See Other\r\nLocation: /c\r\nContent-Length: 0\r\n\r\n" },
        .{ .respond = ok },
        .{ .respond = "HTTP/1.1 302 Found\r\nLocation: ftp://a.example/\r\nContent-Length: 0\r\n\r\n" },
    }});
    defer f.deinit();
    var seen: Seen = .{};
    defer seen.log.deinit();
    defer seen.body.deinit();
    const receiver: HttpClient.Receiver = .{ .ctx = &seen, .head = Seen.head, .redirect = Seen.redirect };
    _ = try f.client.requestStream(.GET, f.url("/a"), &.{}, null, receiver, .{});
    // One that is not followed is shown all the same.
    try std.testing.expectError(error.UnsupportedUriScheme, f.client.requestStream(.GET, f.url("/d"), &.{}, null, receiver, .{}));
    try std.testing.expectEqualStrings(
        \\hop 301 /a 0 /b true
        \\hop 303 /b 1 /c true
        \\end 200 /c 2 - true
        \\hop 302 /d 0 ftp://a.example/ true
        \\
    , seen.log.written());
    try std.testing.expectEqualStrings("ok", seen.body.written());
}

test "DELETE may carry a body, framed once, and the connection is used again" {
    var f: Fixture = undefined;
    try f.init(&.{&.{ .{ .respond = ok }, .{ .respond = "HTTP/1.1 307 T\r\nLocation: /n\r\nContent-Length: 0\r\n\r\n" }, .{ .respond = ok }, .{ .respond = ok }, .{ .respond = ok } }});
    defer f.deinit();
    const json: []const std.http.Header = &.{ .{ .name = "Content-Type", .value = "application/json" }, .{ .name = "Content-Length", .value = "8" } };
    var one = try f.client.request(.DELETE, f.url("/a"), json, "{\"id\":7}", .{});
    one.deinit();
    var two = try f.client.request(.DELETE, f.url("/b"), json, "{\"id\":7}", .{});
    two.deinit();
    var empty = try f.client.request(.DELETE, f.url("/e"), &.{}, "", .{});
    empty.deinit();
    var none = try f.client.request(.DELETE, f.url("/z"), &.{}, null, .{});
    none.deinit();
    try std.testing.expectEqual(1, f.server.connectionCount());
    for ([_][]const u8{ "/a", "/b", "/n" }, 0..) |path, i| {
        const sent = f.server.request(i).bytes;
        try std.testing.expect(std.mem.startsWith(u8, sent, "DELETE "));
        try std.testing.expectEqualStrings(path, sent[7..9]);
        try std.testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\n{\"id\":7}"));
        try std.testing.expectEqualStrings("application/json", loopback.headerValue(sent, "content-type").?);
        try std.testing.expectEqual(1, countHeader(sent, "content-length"));
        try std.testing.expectEqualStrings("8", loopback.headerValue(sent, "content-length").?);
        try std.testing.expectEqual(0, countHeader(sent, "transfer-encoding"));
    }
    try std.testing.expectEqualStrings("0", loopback.headerValue(f.server.request(3).bytes, "content-length").?);
    try std.testing.expectEqual(0, countHeader(f.server.request(4).bytes, "content-length"));
    try std.testing.expectError(error.BodyNotAllowed, f.client.request(.HEAD, f.url("/"), &.{}, "x", .{}));
}

fn countHeader(request: []const u8, name: []const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitSequence(u8, request[0..std.mem.indexOf(u8, request, "\r\n\r\n").?], "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) n += 1;
    }
    return n;
}

test "RFC 9112 §11.2: a caller cannot frame the message differently from the client" {
    var f: Fixture = undefined;
    try f.init(&.{&.{ .{ .respond = ok }, .{ .respond = ok } }});
    defer f.deinit();
    var right = try f.client.post(f.url("/"), &.{.{ .name = "content-length", .value = "2" }}, "ab");
    right.deinit();
    try std.testing.expectEqual(1, countHeader(f.server.request(0).bytes, "content-length"));
    for ([_]std.http.Header{
        .{ .name = "Content-Length", .value = "1" },
        .{ .name = "Content-Length", .value = "2, 2" },
        .{ .name = "Transfer-Encoding", .value = "chunked" },
    }) |h| {
        try std.testing.expectError(error.InvalidHeader, f.client.post(f.url("/"), &.{h}, "ab"));
        try std.testing.expectError(error.InvalidHeader, f.client.get(f.url("/"), &.{h}));
    }
    var zero = try f.client.get(f.url("/"), &.{.{ .name = "Content-Length", .value = "0" }});
    zero.deinit();
    try std.testing.expectEqual(0, countHeader(f.server.request(1).bytes, "content-length"));
    try std.testing.expectEqual(2, f.server.requestCount());
}

test "RFC 3986 §3.2.2: an IPv6 address in brackets is dialled, and named in Host" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.start(gpa, threaded.io(), &.{
        &.{ .{ .respond = ok }, .{ .respond = "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n" }, .{ .respond = ok } },
        &.{.{ .respond = ok }},
        &.{.{ .respond = "HTTP/1.1 302 Found\r\nLocation: http://[fd00::1]/\r\nContent-Length: 0\r\n\r\n" }},
    });
    defer server.finish();
    var client = HttpClient.initWithIo(gpa, fake_net.init(threaded.io(), &.{}, server.port));
    defer client.deinit();
    client.request_timeout_ns = 5 * std.time.ns_per_s;

    // std's Uri resolves no redirect that has such a host before Zig 0.17.
    const redirects = @import("builtin").zig_version.order(.{ .major = 0, .minor = 17, .patch = 0 }) != .lt;

    var first = try client.get("http://[2001:db8::7]:8080/a", &.{});
    first.deinit();
    // The same address in another spelling (RFC 5952): the same connection.
    if (client.get("http://[2001:DB8:0:0:0:0:0:7]:8080/b", &.{})) |response| {
        var next = response;
        next.deinit();
        try std.testing.expect(redirects);
        try std.testing.expect(std.mem.startsWith(u8, server.request(2).bytes, "GET /next "));
    } else |err| {
        try std.testing.expectEqual(error.HttpRedirectLocationInvalid, err);
        try std.testing.expect(!redirects);
    }
    try std.testing.expectEqual(1, fake_net.dialled().len);
    const dialled = fake_net.dialled()[0].ip6;
    try std.testing.expectEqualSlices(u8, &.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 }, &dialled.bytes);
    try std.testing.expectEqual(8080, dialled.port);
    try std.testing.expectEqualStrings("[2001:db8::7]:8080", loopback.headerValue(server.request(0).bytes, "host").?);

    // Its own policy: a global address passes, others do not, and a redirect
    // from a global one may not lead inside.
    client.address_policy = .public_only;
    var global = try client.get("http://[2606:4700:4700::1111]/", &.{});
    global.deinit();
    try std.testing.expectEqual(2, fake_net.dialled().len);
    for ([_][]const u8{ "http://[::1]/", "http://[fd00::1]/", "http://[::ffff:127.0.0.1]/", "http://[fe80::1%25en0]/" }) |url|
        try std.testing.expectError(error.SsrfBlocked, client.get(url, &.{}));
    client.address_policy = .default;
    client.closeIdleConnections();
    try std.testing.expectError(if (redirects) error.SsrfBlocked else error.HttpRedirectLocationInvalid, client.get("http://[2606:4700:4700::1111]/", &.{}));
    try std.testing.expectEqual(3, fake_net.dialled().len);

    // Brackets hold an IPv6 address and nothing else; a zone is refused, not dropped.
    for ([_][]const u8{ "http://[127.0.0.1]/", "http://[a.example]/", "http://[fe80::1%25en0]/", "http://[]/", "http://[::1/" }) |url| {
        errdefer std.debug.print("accepted: {s}\n", .{url});
        try std.testing.expect(std.meta.isError(client.get(url, &.{})));
    }
    try std.testing.expectEqual(3, fake_net.dialled().len);
}

/// A body source over memory that counts how often it is opened.
const Source = struct {
    data: []const u8,
    /// Opens allowed.
    allowed: usize = 9,
    opened: usize = 0,
    fails_after: ?usize = null,
    given: usize = 0,
    /// Pause for longer than a stall once `at` bytes were given.
    nap: ?struct { io: std.Io, at: usize } = null,
    /// One byte: a source needs no larger buffer.
    buffer: [1]u8 = undefined,
    reader: std.Io.Reader = undefined,

    fn body(self: *Source, length: u64) HttpClient.BodySource {
        return .{ .length = length, .ctx = self, .open = open };
    }
    fn open(ctx: ?*anyopaque) error{BodyUnavailable}!*std.Io.Reader {
        const self: *Source = @ptrCast(@alignCast(ctx));
        if (self.opened == self.allowed) return error.BodyUnavailable;
        self.opened += 1;
        self.given = 0;
        self.reader = .{ .vtable = &.{ .stream = stream }, .buffer = &self.buffer, .seek = 0, .end = 0 };
        return &self.reader;
    }
    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Source = @fieldParentPtr("reader", r);
        if (self.nap) |nap| if (self.given >= nap.at) {
            self.nap = null;
            nap.io.sleep(.fromMilliseconds(900), .awake) catch return error.ReadFailed;
        };
        const end = self.fails_after orelse self.data.len;
        if (self.given == end) return if (self.fails_after == null) error.EndOfStream else error.ReadFailed;
        const n = try w.write(limit.sliceConst(self.data[self.given..end]));
        self.given += n;
        return n;
    }
};

fn bodyOf(sent: []const u8) []const u8 {
    const end = std.mem.indexOf(u8, sent, "\r\n\r\n") orelse return "no head";
    return sent[end + 4 ..];
}

test "a body is read while it is sent, once per time it is sent, and framed by its length" {
    const big = try gpa.alloc(u8, 1_000_003);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 251);
    const again = "HTTP/1.1 307 T\r\nLocation: /n\r\nContent-Length: 0\r\n\r\n";
    const see_other = "HTTP/1.1 303 S\r\nLocation: /n\r\nContent-Length: 0\r\n\r\n";
    var f: Fixture = undefined;
    // std closes the connection after a redirected POST or PUT.
    try f.init(&.{
        &.{ .{ .respond = ok }, .{ .respond = again } },
        &.{ .{ .respond = ok }, .{ .respond = ok }, .{ .respond = see_other } },
        &.{ .{ .respond = ok }, .{ .respond = ok } },
    });
    defer f.deinit();
    var r: Recorder = .{};
    defer r.deinit();

    var source: Source = .{ .data = big };
    _ = try f.client.requestStreamFrom(.PUT, f.url("/f"), &.{}, source.body(big.len), r.receiver(), .{});
    try std.testing.expectEqual(1, source.opened);
    _ = try f.client.requestStreamFrom(.POST, f.url("/f"), &.{}, source.body(big.len), r.receiver(), .{});
    try std.testing.expectEqual(3, source.opened);
    _ = try f.client.requestStreamFrom(.DELETE, f.url("/f"), &.{}, source.body(big.len), r.receiver(), .{});
    for (0..4) |i| {
        const sent = f.server.request(i).bytes;
        try std.testing.expect(std.mem.eql(u8, big, bodyOf(sent)));
        try std.testing.expectEqual(1, countHeader(sent, "content-length"));
        try std.testing.expectEqual(0, countHeader(sent, "transfer-encoding"));
    }
    // 303 turns the POST into a GET without a body.
    source.opened = 0;
    _ = try f.client.requestStreamFrom(.POST, f.url("/f"), &.{}, source.body(5), r.receiver(), .{});
    try std.testing.expectEqual(1, source.opened);
    // `length` is the limit of what is sent, and may be nothing.
    try std.testing.expectEqualSlices(u8, big[0..5], bodyOf(f.server.request(4).bytes));
    try std.testing.expectEqualStrings("", bodyOf(f.server.request(5).bytes));
    _ = try f.client.requestStreamFrom(.POST, f.url("/f"), &.{}, source.body(0), r.receiver(), .{});
    try std.testing.expectEqualStrings("0", loopback.headerValue(f.server.request(6).bytes, "content-length").?);
    try std.testing.expectEqual(3, f.server.connectionCount());

    try std.testing.expectError(error.BodyNotAllowed, f.client.requestStreamFrom(.GET, f.url("/f"), &.{}, source.body(5), r.receiver(), .{}));
    try std.testing.expectError(error.InvalidHeader, f.client.requestStreamFrom(.PUT, f.url("/f"), &.{.{ .name = "Content-Length", .value = "4" }}, source.body(5), r.receiver(), .{}));
}

test "a source that fails, ends early or cannot start over ends the call and the connection" {
    var f: Fixture = undefined;
    const again = "HTTP/1.1 308 P\r\nLocation: /n\r\nContent-Length: 0\r\n\r\n";
    try f.init(&.{ &.{.{ .respond = ok }}, &.{.{ .respond = ok }}, &.{.{ .respond = again }}, &.{.{ .respond = ok }}, &.{.{ .respond = ok }} });
    defer f.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    var fails: Source = .{ .data = "0123456789", .fails_after = 4 };
    try std.testing.expectError(error.BodyReadFailed, f.client.requestStreamFrom(.PUT, f.url("/"), &.{}, fails.body(10), r.receiver(), .{}));
    try std.testing.expectEqual(1, fails.opened);
    var short: Source = .{ .data = "0123" };
    try std.testing.expectError(error.BodyTooShort, f.client.requestStreamFrom(.PUT, f.url("/"), &.{}, short.body(10), r.receiver(), .{}));
    var once: Source = .{ .data = "0123", .allowed = 1 };
    try std.testing.expectError(error.BodyUnavailable, f.client.requestStreamFrom(.PUT, f.url("/"), &.{}, once.body(4), r.receiver(), .{}));
    try std.testing.expectEqual(0, r.calls);
    try std.testing.expectEqual(0, f.client.client.connection_pool.free_len);
    // The cut-off requests never reached the next one.
    var fine: Source = .{ .data = "0123" };
    _ = try f.client.requestStreamFrom(.PUT, f.url("/"), &.{}, fine.body(4), r.receiver(), .{});
    try std.testing.expectEqual(5, f.server.connectionCount());
}

test "a source is opened again when a kept connection was closed, for PUT and not for POST" {
    for ([_]std.http.Method{ .PUT, .POST }) |method| {
        var f: Fixture = undefined;
        try f.init(&.{ &.{ .{ .respond = ok }, .drop }, &.{.{ .respond = ok }} });
        defer f.deinit();
        var r: Recorder = .{};
        defer r.deinit();
        var first = try f.client.get(f.url("/"), &.{});
        first.deinit();
        var source: Source = .{ .data = "0123" };
        const result = f.client.requestStreamFrom(method, f.url("/"), &.{}, source.body(4), r.receiver(), .{});
        if (method == .PUT) {
            _ = try result;
            try std.testing.expectEqual(2, source.opened);
            try std.testing.expectEqualStrings("0123", bodyOf(f.server.request(2).bytes));
        } else {
            if (result) |_| return error.TestUnexpectedResult else |_| {}
            try std.testing.expectEqual(1, source.opened);
        }
    }
}

/// More than the socket buffers on both ends hold.
const too_much = 64 * 1024 * 1024;

test "a refused upload brings the server's answer, whether it closes or just stops reading" {
    const big = try gpa.alloc(u8, too_much);
    defer gpa.free(big);
    @memset(big, 'x');
    const refusal = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 413 Too Large\r\nContent-Length: 7\r\n\r\ntoo big";
    const elsewhere = "HTTP/1.1 307 T\r\nLocation: /n\r\nContent-Length: 0\r\n\r\n";
    for ([_]script.Step{ .{ .refuse = refusal }, .{ .refuse_then_hold = refusal }, .{ .refuse = elsewhere }, .{ .refuse_then_hold = elsewhere } }, 0..) |step, i| {
        for ([_]std.http.Method{ .PUT, .POST, .DELETE }) |method| {
            var f: Fixture = undefined;
            try f.init(&.{ &.{step}, &.{ .{ .respond = ok }, .{ .respond = ok } } });
            defer f.deinit();
            var r: Recorder = .{};
            defer r.deinit();
            var source: Source = .{ .data = big };
            const result = try f.client.requestStreamFrom(method, f.url("/f"), &.{}, source.body(big.len), r.receiver(), .{ .send_stall_ns = 300 * std.time.ns_per_ms });
            try std.testing.expectEqual(if (i < 2) std.http.Status.payload_too_large else .temporary_redirect, result.status);
            try std.testing.expectEqualStrings(if (i < 2) "too big" else "", r.body.written());
            try std.testing.expect(f.client.last_outcome.body_cut);
            // Not sent again by itself, there or elsewhere, and the connection is gone.
            try std.testing.expectEqual(1, source.opened);
            try std.testing.expectEqual(1, f.server.requestCount());
            try std.testing.expectEqual(0, f.client.client.connection_pool.free_len);
            // The same for a body in memory; the next upload is a new story.
            var next = try f.client.request(method, f.url("/f"), &.{}, "small", .{});
            defer next.deinit();
            try std.testing.expectEqual(.ok, next.status);
            try std.testing.expect(!f.client.last_outcome.body_cut);
            try std.testing.expectEqual(2, f.server.connectionCount());
        }
    }
    var f: Fixture = undefined;
    try f.init(&.{&.{.{ .refuse = refusal }}});
    defer f.deinit();
    var response = try f.client.post(f.url("/"), &.{}, big);
    defer response.deinit();
    try std.testing.expectEqual(.payload_too_large, response.status);
    try std.testing.expectEqualStrings("too big", response.body);
}

test "what is no answer to a cut-off upload: a 2xx, half a head, a malformed one, or nothing" {
    const big = try gpa.alloc(u8, too_much);
    defer gpa.free(big);
    @memset(big, 'x');
    for ([_][]const u8{ ok, "HTTP/1.1 413 Too Large\r\nContent-Le", "HTTP/1.1 413 Too Large\r\nno colon\r\n\r\n", "HTTP/1.1 100 Continue\r\n\r\n", "" }) |answer| {
        for ([_]bool{ true, false }) |closes| {
            var f: Fixture = undefined;
            try f.init(&.{&.{if (closes) .{ .refuse = answer } else .{ .refuse_then_hold = answer }}});
            defer f.deinit();
            var r: Recorder = .{};
            defer r.deinit();
            var source: Source = .{ .data = big };
            const result = f.client.requestStreamFrom(.PUT, f.url("/f"), &.{}, source.body(big.len), r.receiver(), .{ .send_stall_ns = 300 * std.time.ns_per_ms });
            try std.testing.expectError(if (closes) error.WriteFailed else error.Timeout, result);
            try std.testing.expectEqual(0, r.calls);
            try std.testing.expect(!f.client.last_outcome.body_cut);
            try std.testing.expectEqual(1, source.opened);
        }
    }
}

test "a stalled upload shows the answer just before the call's deadline" {
    const big = try gpa.alloc(u8, too_much);
    defer gpa.free(big);
    @memset(big, 'x');
    var f: Fixture = undefined;
    try f.init(&.{&.{.{ .refuse_then_hold = "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n" }}});
    defer f.deinit();
    const start = std.Io.Timestamp.now(f.client.io_handle, .awake);
    var response = try f.client.postWithOptions(f.url("/"), &.{}, big, .{ .timeout_ns = 3 * std.time.ns_per_s, .send_stall_ns = 0 });
    defer response.deinit();
    try std.testing.expectEqual(.service_unavailable, response.status);
    const waited = start.untilNow(f.client.io_handle, .awake).toMilliseconds();
    try std.testing.expect(waited >= 1_200 and waited < 3_000);
}

test "a slow source is no stall, and a kept connection's 408 answers no upload" {
    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'x');
    var f: Fixture = undefined;
    try f.init(&.{&.{.{ .respond = ok }}});
    defer f.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    var slow: Source = .{ .data = big, .nap = .{ .io = f.client.io_handle, .at = 100_000 } };
    _ = try f.client.requestStreamFrom(.PUT, f.url("/f"), &.{}, slow.body(big.len), r.receiver(), .{ .send_stall_ns = 300 * std.time.ns_per_ms });
    try std.testing.expectEqualSlices(u8, big, bodyOf(f.server.request(0).bytes));

    const huge = try gpa.alloc(u8, too_much);
    defer gpa.free(huge);
    @memset(huge, 'x');
    var g: Fixture = undefined;
    try g.init(&.{ &.{ .{ .respond = ok }, .{ .refuse = "HTTP/1.1 408 T\r\nConnection: close\r\nContent-Length: 0\r\n\r\n" } }, &.{.{ .respond = ok }} });
    defer g.deinit();
    var first = try g.client.get(g.url("/"), &.{});
    first.deinit();
    var source: Source = .{ .data = huge };
    const result = try g.client.requestStreamFrom(.PUT, g.url("/f"), &.{}, source.body(huge.len), r.receiver(), .{});
    try std.testing.expectEqual(.ok, result.status);
    try std.testing.expectEqual(2, source.opened);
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
            var source: Source = .{ .data = "0123" };
            _ = try client.requestStreamFrom(.PUT, url, &.{}, source.body(4), r.receiver(), .{});
        }
    }.run, .{ threaded.io(), server.port });
}
