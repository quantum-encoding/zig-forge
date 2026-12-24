// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Externally anchored wire tests: HttpClient against a loopback server that
//! records the exact request bytes and replays fixed response bytes. The
//! response bytes and the expected results come from the specs and tools
//! named on each test, not from this library.

const std = @import("std");
const http_client = @import("http_client.zig");
const net_policy = @import("net_policy.zig");
const loopback = @import("testing/loopback.zig");
const HttpClient = http_client.HttpClient;

const gpa = std.testing.allocator;

const Fixture = struct {
    threaded: std.Io.Threaded,
    client: HttpClient,

    fn init(self: *Fixture) !void {
        self.threaded = std.Io.Threaded.init(gpa, .{});
        self.client = HttpClient.initWithIo(gpa, self.threaded.io());
    }
    fn deinit(self: *Fixture) void {
        self.client.deinit();
        self.threaded.deinit();
    }
    fn io(self: *Fixture) std.Io {
        return self.threaded.io();
    }
};

fn url(buf: []u8, server: *const loopback.Server, path: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}{s}", .{ server.port, path });
}

const ok_empty = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

// ---------------------------------------------------------------------------
// RFC 9112 message emission (https://www.rfc-editor.org/rfc/rfc9112)
// ---------------------------------------------------------------------------

test "RFC 9112 §3: request-line is method SP origin-form SP HTTP/1.1, and Host is sent" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const server = try loopback.Server.start(gpa, f.io(), &.{ok_empty});
    defer server.finish();

    var buf: [128]u8 = undefined;
    var resp = try f.client.get(try url(&buf, server, "/v1/items?q=a%20b&n=1"), &.{
        .{ .name = "Accept", .value = "application/json" },
    });
    defer resp.deinit();
    const req = server.request(0).?;
    // §3: request-line = method SP request-target SP HTTP-version
    // §3.2.1: origin-form = absolute-path [ "?" query ]
    try std.testing.expectEqualStrings("GET /v1/items?q=a%20b&n=1 HTTP/1.1", loopback.requestLine(req));
    // §3.2: a client MUST send a Host header field; RFC 9110 §7.2 host [":" port].
    var host_buf: [32]u8 = undefined;
    const want_host = try std.fmt.bufPrint(&host_buf, "127.0.0.1:{d}", .{server.port});
    try std.testing.expectEqualStrings(want_host, loopback.headerValue(req, "host").?);
    try std.testing.expectEqualStrings("application/json", loopback.headerValue(req, "accept").?);
}

test "RFC 9112 §6.2: a POST body is framed by a Content-Length equal to its octet count" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const server = try loopback.Server.start(gpa, f.io(), &.{ok_empty});
    defer server.finish();

    const body = "{\"model\":\"m\",\"input\":\"caf\xc3\xa9\"}";
    var buf: [128]u8 = undefined;
    var resp = try f.client.post(try url(&buf, server, "/post"), &.{
        .{ .name = "Content-Type", .value = "application/json" },
    }, body);
    defer resp.deinit();
    const req = server.request(0).?;
    try std.testing.expectEqualStrings("POST /post HTTP/1.1", loopback.requestLine(req));
    var len_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&len_buf, "{d}", .{body.len}), loopback.headerValue(req, "content-length").?);
    try std.testing.expectEqualStrings(body, loopback.requestBody(req));
}

test "RFC 9110 §5.1/§5.5: headers that are not field lines are refused before any connection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const server = try loopback.Server.start(gpa, f.io(), &.{ok_empty});
    defer server.finish();

    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/");
    try std.testing.expectError(error.InvalidHeader, f.client.get(target, &.{.{ .name = "X Foo", .value = "v" }}));
    try std.testing.expectError(error.InvalidHeader, f.client.get(target, &.{.{ .name = "X-Foo:", .value = "v" }}));
    try std.testing.expectError(error.InvalidHeader, f.client.get(target, &.{.{ .name = "X-Foo", .value = "a\r\nX-Injected: 1" }}));
    try std.testing.expectError(error.InvalidHeader, f.client.get(target, &.{.{ .name = "X-Foo", .value = "a\x00b" }}));
    server.unblock();
    server.join();
    try std.testing.expectEqualStrings(loopback.Server.marker_request, server.request(0).?);
}

// ---------------------------------------------------------------------------
// Response framing and content codings
// ---------------------------------------------------------------------------

test "RFC 9112 §7.1: chunked transfer coding, with chunk extensions and a trailer section" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The MDN Transfer-Encoding example body, plus §7.1.1 chunk-ext and a
    // §7.1.2 trailer field, which the decoder must skip.
    const wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
        "7\r\nMozilla\r\n" ++
        "11;name=value\r\nDeveloper Network\r\n" ++
        "0\r\nExpires: Wed, 21 Oct 2015 07:28:00 GMT\r\n\r\n";
    const server = try loopback.Server.start(gpa, f.io(), &.{wire});
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.get(try url(&buf, server, "/"), &.{});
    defer resp.deinit();
    try std.testing.expectEqualStrings("MozillaDeveloper Network", resp.body);
}

/// `printf 'RFC 1952 member, decoded by http_sentinel.\n' | gzip -n -9`,
/// Apple gzip 487.40.2, 2026-12-14.
const gzip_member = [_]u8{
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x03, 0x0b, 0x72,
    0x73, 0x56, 0x30, 0xb4, 0x34, 0x35, 0x52, 0xc8, 0x4d, 0xcd, 0x4d, 0x4a,
    0x2d, 0xd2, 0x51, 0x48, 0x49, 0x4d, 0xce, 0x4f, 0x49, 0x4d, 0x51, 0x48,
    0xaa, 0x54, 0xc8, 0x28, 0x29, 0x29, 0x88, 0x2f, 0x4e, 0xcd, 0x2b, 0xc9,
    0xcc, 0x4b, 0xcd, 0xd1, 0xe3, 0x02, 0x00, 0xa5, 0xa8, 0x00, 0x23, 0x2b,
    0x00, 0x00, 0x00,
};
const gzip_plain = "RFC 1952 member, decoded by http_sentinel.\n";

/// `zlib.compress(b'RFC 1950 stream, decoded by http_sentinel.\n', 9)`,
/// CPython 3.15.0 with zlib 1.2.12, 2026-12-14. RFC 9110 §8.4.1.2: the
/// "deflate" coding is a zlib (RFC 1950) stream.
const zlib_stream = [_]u8{
    0x78, 0xda, 0x0b, 0x72, 0x73, 0x56, 0x30, 0xb4, 0x34, 0x35, 0x50, 0x28,
    0x2e, 0x29, 0x4a, 0x4d, 0xcc, 0xd5, 0x51, 0x48, 0x49, 0x4d, 0xce, 0x4f,
    0x49, 0x4d, 0x51, 0x48, 0xaa, 0x54, 0xc8, 0x28, 0x29, 0x29, 0x88, 0x2f,
    0x4e, 0xcd, 0x2b, 0xc9, 0xcc, 0x4b, 0xcd, 0xd1, 0xe3, 0x02, 0x00, 0x29,
    0xf7, 0x0e, 0x5f,
};
const zlib_plain = "RFC 1950 stream, decoded by http_sentinel.\n";

fn encodedResponse(buf: []u8, coding: []const u8, body: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "HTTP/1.1 200 OK\r\nContent-Encoding: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ coding, body.len, body });
}

test "RFC 9110 §8.4.1.3 gzip: a member from the gzip tool is decoded" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var wire_buf: [512]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{try encodedResponse(&wire_buf, "gzip", &gzip_member)});
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.get(try url(&buf, server, "/"), &.{});
    defer resp.deinit();
    try std.testing.expectEqualStrings(gzip_plain, resp.body);
}

test "RFC 9110 §8.4.1.2 deflate: a zlib stream from CPython is decoded" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var wire_buf: [512]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{try encodedResponse(&wire_buf, "deflate", &zlib_stream)});
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.get(try url(&buf, server, "/"), &.{});
    defer resp.deinit();
    try std.testing.expectEqualStrings(zlib_plain, resp.body);
}

test "M4: a gzip body that fails to decode is an error, never the raw bytes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // RFC 1952 §2.3.1: the trailer's CRC32 covers the uncompressed data.
    var bad_crc = gzip_member;
    bad_crc[bad_crc.len - 8] ^= 0xff;
    var w1: [512]u8 = undefined;
    var w2: [512]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{
        try encodedResponse(&w1, "gzip", &bad_crc),
        try encodedResponse(&w2, "gzip", "this is not a gzip member"),
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/");
    for (0..2) |_| {
        if (f.client.get(target, &.{})) |resp| {
            var r = resp;
            std.debug.print("FAIL M4: undecodable gzip returned {d} bytes as a body\n", .{r.body.len});
            r.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "max_body_size: an oversized body is an error, never silently truncated" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n0123456789";
    var w2: [512]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{ wire, try encodedResponse(&w2, "gzip", &gzip_member) });
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/");
    try std.testing.expectError(error.StreamTooLong, f.client.getWithOptions(target, &.{}, .{ .max_body_size = 9 }));
    // The cap applies to the decoded size: 43 decoded bytes from a 63-byte member.
    try std.testing.expectError(error.StreamTooLong, f.client.getWithOptions(target, &.{}, .{ .max_body_size = gzip_plain.len - 1 }));
}

// ---------------------------------------------------------------------------
// Redirects: RFC 9110 §15.4, and the curl advisories that define when
// credentials must not follow one (CVE-2018-1000007: custom Authorization is
// sent only to the original host; CVE-2022-27776: the check covers port and
// protocol too).
// ---------------------------------------------------------------------------

fn redirect(buf: []u8, status: []const u8, location: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "HTTP/1.1 {s}\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{ status, location });
}

const final_ok = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nfinal";

test "RFC 9110 §15.4.3: 302 with a relative Location is followed on the same origin, credentials kept" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r1: [256]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{ try redirect(&r1, "302 Found", "/final?x=1"), final_ok });
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.get(try url(&buf, server, "/start"), &.{
        .{ .name = "Authorization", .value = "Bearer same-origin" },
    });
    defer resp.deinit();
    try std.testing.expectEqualStrings("final", resp.body);
    const second = server.request(1).?;
    try std.testing.expectEqualStrings("GET /final?x=1 HTTP/1.1", loopback.requestLine(second));
    try std.testing.expectEqualStrings("Bearer same-origin", loopback.headerValue(second, "authorization").?);
}

test "RFC 9110 §15.4.8/§15.4.9: 307 and 308 keep the method and the body" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r1: [256]u8 = undefined;
    var r2: [256]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{
        try redirect(&r1, "307 Temporary Redirect", "/b"),
        try redirect(&r2, "308 Permanent Redirect", "/c"),
        final_ok,
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.post(try url(&buf, server, "/a"), &.{.{ .name = "Content-Type", .value = "text/plain" }}, "payload");
    defer resp.deinit();
    for ([_][]const u8{ "POST /b HTTP/1.1", "POST /c HTTP/1.1" }, 1..) |line, i| {
        const req = server.request(i).?;
        try std.testing.expectEqualStrings(line, loopback.requestLine(req));
        try std.testing.expectEqualStrings("payload", loopback.requestBody(req));
        try std.testing.expectEqualStrings("text/plain", loopback.headerValue(req, "content-type").?);
    }
}

test "RFC 9110 §15.4.4 + §15.4: 303 turns POST into GET and drops the content and its Content-* fields" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r1: [256]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{ try redirect(&r1, "303 See Other", "/result"), final_ok });
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.post(try url(&buf, server, "/submit"), &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Content-Language", .value = "en" },
    }, "{}");
    defer resp.deinit();
    const req = server.request(1).?;
    try std.testing.expectEqualStrings("GET /result HTTP/1.1", loopback.requestLine(req));
    try std.testing.expect(loopback.headerValue(req, "content-type") == null);
    try std.testing.expect(loopback.headerValue(req, "content-language") == null);
    try std.testing.expectEqualStrings("", loopback.requestBody(req));
}

test "RFC 9110 §15.4.2/§15.4.3: 301 and 302 turn POST into GET" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r1: [256]u8 = undefined;
    var r2: [256]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{
        try redirect(&r1, "301 Moved Permanently", "/one"), final_ok,
        try redirect(&r2, "302 Found", "/two"),             final_ok,
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/p");
    var a = try f.client.post(target, &.{}, "x");
    a.deinit();
    var b = try f.client.post(target, &.{}, "x");
    b.deinit();
    try std.testing.expectEqualStrings("GET /one HTTP/1.1", loopback.requestLine(server.request(1).?));
    try std.testing.expectEqualStrings("GET /two HTTP/1.1", loopback.requestLine(server.request(3).?));
}

test "curl CVE-2022-27776 / CVE-2018-1000007: a redirect to another port drops every credential header" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const target_server = try loopback.Server.start(gpa, f.io(), &.{final_ok});
    defer target_server.finish();
    var loc_buf: [128]u8 = undefined;
    const location = try url(&loc_buf, target_server, "/landing");
    var r1: [256]u8 = undefined;
    const origin_server = try loopback.Server.start(gpa, f.io(), &.{try redirect(&r1, "302 Found", location)});
    defer origin_server.finish();

    var buf: [128]u8 = undefined;
    var resp = try f.client.get(try url(&buf, origin_server, "/start"), &.{
        .{ .name = "Authorization", .value = "Bearer secret" },
        .{ .name = "Cookie", .value = "session=secret" },
        .{ .name = "Proxy-Authorization", .value = "Basic secret" },
        .{ .name = "x-api-key", .value = "secret" },
        .{ .name = "x-goog-api-key", .value = "secret" },
        .{ .name = "anthropic-version", .value = "2023-06-01" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Accept-Encoding", .value = "identity" },
        .{ .name = "User-Agent", .value = "http-sentinel-test" },
    });
    defer resp.deinit();
    const landed = target_server.request(0).?;
    try std.testing.expectEqualStrings("GET /landing HTTP/1.1", loopback.requestLine(landed));
    for ([_][]const u8{ "authorization", "cookie", "proxy-authorization", "x-api-key", "x-goog-api-key", "anthropic-version" }) |name| {
        if (loopback.headerValue(landed, name)) |v| {
            std.debug.print("FAIL: {s}: {s} followed a cross-origin redirect\n", .{ name, v });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqualStrings("application/json", loopback.headerValue(landed, "accept").?);
    try std.testing.expectEqualStrings("http-sentinel-test", loopback.headerValue(landed, "user-agent").?);
    try std.testing.expectEqualStrings("identity", loopback.headerValue(landed, "accept-encoding").?);
    // Nothing is in the secret's place anywhere in the landed request.
    try std.testing.expect(std.mem.indexOf(u8, landed, "secret") == null);
}

test "RFC 9110 §5.3: a caller header std also emits is sent once, with the caller's value" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const server = try loopback.Server.start(gpa, f.io(), &.{ok_empty});
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.post(try url(&buf, server, "/"), &.{
        .{ .name = "User-Agent", .value = "caller-agent" },
        .{ .name = "Accept-Encoding", .value = "identity" },
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "Authorization", .value = "Bearer t" },
    }, "{}");
    defer resp.deinit();
    const req = server.request(0).?;
    const head = req[0 .. std.mem.indexOf(u8, req, "\r\n\r\n").? + 2];
    for ([_][2][]const u8{
        .{ "user-agent", "caller-agent" },
        .{ "accept-encoding", "identity" },
        .{ "content-type", "application/json" },
        .{ "authorization", "Bearer t" },
    }) |want| {
        var count: usize = 0;
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], want[0])) count += 1;
        }
        if (count != 1) {
            std.debug.print("FAIL: {s} sent {d} times\n{s}\n", .{ want[0], count, head });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualStrings(want[1], loopback.headerValue(req, want[0]).?);
    }
}

test "redirect limit: one hop past max_redirects is an error; getNoRedirect returns the 3xx itself" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: [4][256]u8 = undefined;
    // A fifth response is scripted so a client that follows one hop too many
    // gets an answer and fails the assertion instead of waiting forever.
    const server = try loopback.Server.start(gpa, f.io(), &.{
        try redirect(&r[0], "302 Found", "/1"),
        try redirect(&r[1], "302 Found", "/2"),
        try redirect(&r[2], "302 Found", "/3"),
        try redirect(&r[3], "302 Found", "/4"),
        final_ok,
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/0");
    try std.testing.expectError(error.TooManyRedirects, f.client.get(target, &.{}));

    var r2: [256]u8 = undefined;
    const meta = try loopback.Server.start(gpa, f.io(), &.{try redirect(&r2, "302 Found", "http://127.0.0.1:9/elsewhere")});
    defer meta.finish();
    var mbuf: [128]u8 = undefined;
    var resp = try f.client.getNoRedirect(try url(&mbuf, meta, "/token"), &.{.{ .name = "Metadata-Flavor", .value = "Google" }});
    defer resp.deinit();
    try std.testing.expectEqual(std.http.Status.found, resp.status);
}

test "redirect targets: https may not fall back to http; only http(s) is followed" {
    const https_a = try std.Uri.parse("https://api.example.com/a");
    try std.testing.expectError(error.InsecureRedirect, http_client.checkRedirectTarget(https_a, try std.Uri.parse("http://api.example.com/b")));
    try std.testing.expectError(error.UnsupportedUriScheme, http_client.checkRedirectTarget(https_a, try std.Uri.parse("file:///etc/passwd")));
    try std.testing.expectError(error.UnsupportedUriScheme, http_client.checkRedirectTarget(try std.Uri.parse("http://a/"), try std.Uri.parse("gopher://a/")));
    try http_client.checkRedirectTarget(https_a, try std.Uri.parse("https://cdn.example.com/b"));
    try http_client.checkRedirectTarget(try std.Uri.parse("http://a/"), try std.Uri.parse("https://a/"));
}

// ---------------------------------------------------------------------------
// H4: address policy applies to every entry point, before any connection.
// ---------------------------------------------------------------------------

fn streamNoop(_: *const HttpClient.ResponseHead, _: ?*anyopaque) ?*std.Io.Writer {
    return null;
}

fn sseNoop(_: HttpClient.SseEvent, _: ?*anyopaque) bool {
    return true;
}

test "H4: public_only refuses a special-purpose target on every entry point, before connecting" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.client.address_policy = .public_only;
    const server = try loopback.Server.start(gpa, f.io(), &.{ok_empty});
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/");
    var sink_buf: [64]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&sink_buf);
    const E = error.SsrfBlocked;
    const t = std.testing;
    try t.expectError(E, f.client.get(target, &.{}));
    try t.expectError(E, f.client.getWithOptions(target, &.{}, .{}));
    try t.expectError(E, f.client.getNoRedirect(target, &.{}));
    try t.expectError(E, f.client.getFull(target, &.{}, .{}));
    try t.expectError(E, f.client.head(target, &.{}));
    try t.expectError(E, f.client.post(target, &.{}, "x"));
    try t.expectError(E, f.client.postWithOptions(target, &.{}, "x", .{}));
    try t.expectError(E, f.client.postExtractHeader(target, &.{}, "x", "location"));
    try t.expectError(E, f.client.postStreaming(target, &.{}, "x"));
    try t.expectError(E, f.client.postSseStream(target, &.{}, "x", sseNoop, null));
    try t.expectError(E, f.client.put(target, &.{}, "x"));
    try t.expectError(E, f.client.putWithOptions(target, &.{}, "x", .{}));
    try t.expectError(E, f.client.patch(target, &.{}, "x"));
    try t.expectError(E, f.client.patchWithOptions(target, &.{}, "x", .{}));
    try t.expectError(E, f.client.delete(target, &.{}));
    try t.expectError(E, f.client.deleteWithOptions(target, &.{}, .{}));
    try t.expectError(E, f.client.downloadLargeFile(target, &.{}, .{}));
    try t.expectError(E, f.client.getStreamToWriter(target, &.{}, &sink, .{}));
    try t.expectError(E, f.client.postStreamToWriter(target, &.{}, "x", &sink, .{}));
    try t.expectError(E, f.client.putStreamToWriter(target, &.{}, "x", &sink, .{}));
    try t.expectError(E, f.client.patchStreamToWriter(target, &.{}, "x", &sink, .{}));
    try t.expectError(E, f.client.deleteStreamToWriter(target, &.{}, &sink, .{}));
    try t.expectError(E, f.client.requestStream(.GET, target, &.{}, null, .{ .head = streamNoop }, .{}));
    try t.expectError(E, f.client.get("http://localhost:9/", &.{}));
    try t.expectError(E, f.client.get("http://0x7f.1:9/", &.{}));
    server.unblock();
    server.join();
    try t.expectEqualStrings(loopback.Server.marker_request, server.request(0).?);
}

test "H4: resolver answers are refused if any one is special-purpose (DNS rebinding)" {
    const public: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 93, 184, 216, 34 }, .port = 443 } };
    const metadata: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 169, 254, 169, 254 }, .port = 443 } };
    const ula: std.Io.net.IpAddress = .{ .ip6 = .{ .bytes = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = 443 } };
    try std.testing.expectError(error.SsrfBlocked, net_policy.pickGlobal(&.{ public, metadata }));
    try std.testing.expectError(error.SsrfBlocked, net_policy.pickGlobal(&.{ metadata, public }));
    try std.testing.expectError(error.SsrfBlocked, net_policy.pickGlobal(&.{ public, ula }));
    try std.testing.expectError(error.NoAddressReturned, net_policy.pickGlobal(&.{}));
    const picked = try net_policy.pickGlobal(&.{public});
    try std.testing.expectEqual(public.ip4.bytes, picked.ip4.bytes);
}

test "H4: the connection goes to the address that was checked" {
    var ip_buf: [64]u8 = undefined;
    const v4: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 93, 184, 216, 34 }, .port = 443 } };
    try std.testing.expectEqualStrings("93.184.216.34", try net_policy.formatAddress(v4, &ip_buf));
    const v6 = try std.Io.net.IpAddress.parse("2606:4700:4700::1111", 443);
    const text = try net_policy.formatAddress(v6, &ip_buf);
    // The text must parse back to the same address without any DNS query.
    const back = try std.Io.net.IpAddress.parse(text, 443);
    try std.testing.expectEqual(v6.ip6.bytes, back.ip6.bytes);
}

// ---------------------------------------------------------------------------
// SSE over the wire, and the other entry points end to end.
// ---------------------------------------------------------------------------

const SseCollect = struct {
    events: [8][64]u8 = undefined,
    lens: [8]usize = @splat(0),
    names: [8][32]u8 = undefined,
    name_lens: [8]usize = @splat(0),
    n: usize = 0,

    fn cb(ev: HttpClient.SseEvent, ctx: ?*anyopaque) bool {
        const self: *SseCollect = @ptrCast(@alignCast(ctx.?));
        @memcpy(self.events[self.n][0..ev.data.len], ev.data);
        self.lens[self.n] = ev.data.len;
        @memcpy(self.names[self.n][0..ev.event.len], ev.event);
        self.name_lens[self.n] = ev.event.len;
        self.n += 1;
        return true;
    }
};

test "postSseStream: WHATWG example streams arrive as events over a chunked response" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // WHATWG HTML §9.2.6 example 1, then an Anthropic-style named event, then
    // the OpenAI-style [DONE] sentinel, which ends the stream.
    const events = "data: YHOO\r\ndata: +2\r\ndata: 10\r\n\r\nevent: message_stop\ndata: {}\n\ndata: [DONE]\n\ndata: after-done\n\n";
    var wire_buf: [512]u8 = undefined;
    const wire = try std.fmt.bufPrint(&wire_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ events.len, events });
    const server = try loopback.Server.start(gpa, f.io(), &.{wire});
    defer server.finish();
    var buf: [128]u8 = undefined;
    var c: SseCollect = .{};
    const status = try f.client.postSseStream(try url(&buf, server, "/stream"), &.{}, "{}", SseCollect.cb, &c);
    try std.testing.expectEqual(std.http.Status.ok, status);
    try std.testing.expectEqual(@as(usize, 3), c.n);
    try std.testing.expectEqualStrings("YHOO\n+2\n10", c.events[0][0..c.lens[0]]);
    try std.testing.expectEqualStrings("message_stop", c.names[1][0..c.name_lens[1]]);
    try std.testing.expectEqualStrings("[DONE]", c.events[2][0..c.lens[2]]);
}

test "postSseStream: an error status captures the body instead of parsing it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const wire = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 24\r\nConnection: close\r\n\r\n{\"error\":\"invalid key\"}\n";
    const server = try loopback.Server.start(gpa, f.io(), &.{wire});
    defer server.finish();
    var buf: [128]u8 = undefined;
    var c: SseCollect = .{};
    const status = try f.client.postSseStream(try url(&buf, server, "/stream"), &.{}, "{}", SseCollect.cb, &c);
    try std.testing.expectEqual(std.http.Status.unauthorized, status);
    try std.testing.expectEqual(@as(usize, 0), c.n);
    try std.testing.expectEqualStrings("{\"error\":\"invalid key\"}\n", f.client.last_sse_error_body.?);
}

test "postExtractHeader, the *StreamToWriter family and PUT/PATCH/DELETE carry method, body and result" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const with_header = "HTTP/1.1 200 OK\r\nX-Goog-Upload-URL: https://upload.example/x\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
    var w: [512]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{
        with_header,
        try encodedResponse(&w, "gzip", &gzip_member),
        final_ok,
        final_ok,
        final_ok,
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/r");

    var extracted = try f.client.postExtractHeader(target, &.{}, "meta", "x-goog-upload-url");
    defer extracted.deinit();
    try std.testing.expectEqualStrings("https://upload.example/x", extracted.header_value.?);
    try std.testing.expectEqualStrings("ok", extracted.body);

    var out_buf: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    const streamed = try f.client.getStreamToWriter(target, &.{}, &out, .{});
    try std.testing.expectEqual(@as(u64, gzip_plain.len), streamed.bytes_written);
    try std.testing.expectEqualStrings(gzip_plain, out.buffered());

    var put = try f.client.put(target, &.{}, "put-body");
    put.deinit();
    var patch = try f.client.patch(target, &.{}, "patch-body");
    patch.deinit();
    var del = try f.client.delete(target, &.{});
    del.deinit();
    try std.testing.expectEqualStrings("PUT /r HTTP/1.1", loopback.requestLine(server.request(2).?));
    try std.testing.expectEqualStrings("put-body", loopback.requestBody(server.request(2).?));
    try std.testing.expectEqualStrings("PATCH /r HTTP/1.1", loopback.requestLine(server.request(3).?));
    try std.testing.expectEqualStrings("patch-body", loopback.requestBody(server.request(3).?));
    try std.testing.expectEqualStrings("DELETE /r HTTP/1.1", loopback.requestLine(server.request(4).?));
}

// ---------------------------------------------------------------------------
// Every remaining public entry point, positively: RFC 9112 §3 request-line
// method, §6.2 body framing, the RFC 9110 status the server sent.
// ---------------------------------------------------------------------------

fn statusResponse(buf: []u8, status: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "HTTP/1.1 {s}\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok", .{status});
}

test "every *WithOptions and *StreamToWriter entry point sends its method and body and reports the server's status" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var w: [8][128]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{
        try statusResponse(&w[0], "201 Created"), // postWithOptions
        try statusResponse(&w[1], "200 OK"), // putWithOptions
        try statusResponse(&w[2], "202 Accepted"), // patchWithOptions
        try statusResponse(&w[3], "204 No Content"), // deleteWithOptions (204 carries no body)
        try statusResponse(&w[4], "201 Created"), // postStreamToWriter
        try statusResponse(&w[5], "200 OK"), // putStreamToWriter
        try statusResponse(&w[6], "202 Accepted"), // patchStreamToWriter
        try statusResponse(&w[7], "410 Gone"), // deleteStreamToWriter
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    const target = try url(&buf, server, "/e");
    const c = &f.client;

    var r0 = try c.postWithOptions(target, &.{}, "p0", .{});
    defer r0.deinit();
    var r1 = try c.putWithOptions(target, &.{}, "p1", .{});
    defer r1.deinit();
    var r2 = try c.patchWithOptions(target, &.{}, "p2", .{});
    defer r2.deinit();
    var r3 = try c.deleteWithOptions(target, &.{}, .{});
    defer r3.deinit();
    try std.testing.expectEqual(std.http.Status.created, r0.status);
    try std.testing.expectEqual(std.http.Status.ok, r1.status);
    try std.testing.expectEqual(std.http.Status.accepted, r2.status);
    try std.testing.expectEqual(std.http.Status.no_content, r3.status);

    var out_buf: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    const s4 = try c.postStreamToWriter(target, &.{}, "p4", &out, .{});
    const s5 = try c.putStreamToWriter(target, &.{}, "p5", &out, .{});
    const s6 = try c.patchStreamToWriter(target, &.{}, "p6", &out, .{});
    const s7 = try c.deleteStreamToWriter(target, &.{}, &out, .{});
    try std.testing.expectEqual(std.http.Status.created, s4.status);
    try std.testing.expectEqual(std.http.Status.ok, s5.status);
    try std.testing.expectEqual(std.http.Status.accepted, s6.status);
    try std.testing.expectEqual(std.http.Status.gone, s7.status);
    try std.testing.expectEqualStrings("okokokok", out.buffered());

    const want = [_][2][]const u8{
        .{ "POST /e HTTP/1.1", "p0" },  .{ "PUT /e HTTP/1.1", "p1" },
        .{ "PATCH /e HTTP/1.1", "p2" }, .{ "DELETE /e HTTP/1.1", "" },
        .{ "POST /e HTTP/1.1", "p4" },  .{ "PUT /e HTTP/1.1", "p5" },
        .{ "PATCH /e HTTP/1.1", "p6" }, .{ "DELETE /e HTTP/1.1", "" },
    };
    for (want, 0..) |wv, i| {
        const req = server.request(i).?;
        try std.testing.expectEqualStrings(wv[0], loopback.requestLine(req));
        try std.testing.expectEqualStrings(wv[1], loopback.requestBody(req));
    }
}

test "postStreaming buffers an event stream and yields the WHATWG example events" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const events = "data: YHOO\ndata: +2\ndata: 10\n\ndata: [DONE]\n\n";
    var wire_buf: [256]u8 = undefined;
    const wire = try std.fmt.bufPrint(&wire_buf, "HTTP/1.1 202 Accepted\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ events.len, events });
    const server = try loopback.Server.start(gpa, f.io(), &.{wire});
    defer server.finish();
    var buf: [128]u8 = undefined;
    const stream = try f.client.postStreaming(try url(&buf, server, "/s"), &.{}, "{}");
    defer stream.deinit();
    try std.testing.expectEqual(std.http.Status.accepted, stream.status);
    try std.testing.expectEqualStrings("YHOO\n+2\n10", stream.next().?.data);
    try std.testing.expect(stream.next().?.done);
    try std.testing.expect(stream.next() == null);
}

test "downloadLargeFile follows more redirects than the default three" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r: [4][256]u8 = undefined;
    const server = try loopback.Server.start(gpa, f.io(), &.{
        try redirect(&r[0], "301 Moved Permanently", "/1"),
        try redirect(&r[1], "302 Found", "/2"),
        try redirect(&r[2], "307 Temporary Redirect", "/3"),
        try redirect(&r[3], "308 Permanent Redirect", "/4"),
        final_ok,
    });
    defer server.finish();
    var buf: [128]u8 = undefined;
    var resp = try f.client.downloadLargeFile(try url(&buf, server, "/0"), &.{}, .{});
    defer resp.deinit();
    try std.testing.expectEqualStrings("final", resp.body);
    try std.testing.expectEqualStrings("GET /4 HTTP/1.1", loopback.requestLine(server.request(4).?));
}

test "captureError keeps one copy of the latest error body" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.client.captureError("first");
    f.client.captureError("{\"error\":\"second\"}");
    try std.testing.expectEqualStrings("{\"error\":\"second\"}", f.client.last_sse_error_body.?);
}
