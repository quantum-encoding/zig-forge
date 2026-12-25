// Minimal HTTP/1.1 request parser + response builder.
//
// Scope: just enough to be a fast, correct HTTP/1.1 server for JSON APIs —
// request line + headers, Content-Length bodies, keep-alive. No chunked
// request bodies (responses use Content-Length). The parser is
// allocation-free: it returns slices into the caller's read buffer.
//
// It takes only what RFC 9112's grammar allows. Where the RFC lets a server repair a
// message, this one refuses: whatever is in front of it may have repaired it differently,
// and then the two disagree on where the request ends.

const std = @import("std");

pub const Method = enum {
    GET,
    POST,
    PUT,
    DELETE,
    HEAD,
    OPTIONS,
    PATCH,
    OTHER,
};

pub const Request = struct {
    method: Method,
    /// Raw method token (valid for OTHER, and cheap for known ones too).
    method_raw: []const u8,
    /// Request target including any query string (slice into the read buffer).
    target: []const u8,
    /// Path component of the target: up to '?', and without `http://host` when the client
    /// sent the absolute form. "*" for `OPTIONS *`. Not percent-decoded.
    path: []const u8,
    http_11: bool,
    keep_alive: bool,
    content_length: usize,
    /// The client may be waiting for a 100 before it sends the body.
    expect_continue: bool,
    /// Total request size on the wire (head + body). The caller advances its
    /// buffer by this many bytes once the body has fully arrived.
    total_len: usize,

    pub fn pathEquals(self: Request, p: []const u8) bool {
        return std.mem.eql(u8, self.path, p);
    }
};

pub const Parsed = union(enum) {
    /// A full request head is present (body may still be arriving — check
    /// total_len against the buffer length).
    ok: Request,
    /// Not enough bytes yet; read more and retry.
    incomplete,
    /// Malformed: answer 400 and close the connection.
    invalid,
    /// Understood, but not served: answer with this status and close the connection, since
    /// where the request ends is not known.
    refused: u16,
};

/// Parse the request head from `buf`. Returns `.incomplete` until the
/// CRLFCRLF header terminator is present. The body is NOT required to be
/// present for `.ok` — `total_len` tells the caller how many bytes the full
/// request occupies so it can wait for the body.
pub fn parse(buf: []const u8) Parsed {
    // RFC 9112 §2.2: empty lines before the request line are skipped.
    var start: usize = 0;
    while (std.mem.startsWith(u8, buf[start..], "\r\n")) start += 2;
    const term = std.mem.indexOfPos(u8, buf, start, "\r\n\r\n") orelse {
        // Defensive cap for direct callers of the public `parse` on a large
        // buffer. The server core enforces a tighter limit (its READ_CAP) and
        // answers an oversized head with `431` before `buf` ever reaches this
        // size, so in the shipped server this branch is the outer backstop.
        if (buf.len > 64 * 1024) return .invalid;
        return .incomplete;
    };
    const body_start = term + 4;

    var lines = std.mem.splitSequence(u8, buf[start..term], "\r\n");
    const line = lines.first();

    // Request line: METHOD SP TARGET SP VERSION
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method_raw = parts.first();
    const target = parts.next() orelse return .invalid;
    const version = parts.next() orelse return .invalid;
    if (parts.next() != null or !isToken(method_raw)) return .invalid;

    const http_11 = std.mem.eql(u8, version, "HTTP/1.1");
    if (!http_11 and !std.mem.eql(u8, version, "HTTP/1.0")) return .invalid;

    var close = false;
    var keep = false;
    var expect_continue = false;
    var content_length: ?usize = null;
    var hosts: usize = 0;
    var coding: ?[]const u8 = null;
    while (lines.next()) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse return .invalid;
        const name = h[0..colon];
        const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
        // Also refuses a blank before the colon and a folded line (§5.1, §5.2).
        if (!isToken(name) or !isValue(value)) return .invalid;
        if (std.ascii.eqlIgnoreCase(name, "connection")) {
            var options = std.mem.splitScalar(u8, value, ',');
            while (options.next()) |o| {
                const option = std.mem.trim(u8, o, " \t");
                if (std.ascii.eqlIgnoreCase(option, "close")) close = true;
                if (std.ascii.eqlIgnoreCase(option, "keep-alive")) keep = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (content_length != null) return .invalid;
            content_length = parseLength(value) orelse return .invalid;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (coding != null) return .invalid;
            coding = value;
        } else if (std.ascii.eqlIgnoreCase(name, "host")) {
            hosts += 1;
            if (!isAuthority(value)) return .invalid;
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            expect_continue = http_11 and std.ascii.eqlIgnoreCase(value, "100-continue");
        }
    }
    if (hosts > 1 or (hosts == 0 and http_11)) return .invalid; // §3.2
    if (coding) |t| {
        // §6.1: both lengths, or a coding in HTTP/1.0, is how requests are smuggled.
        if (content_length != null or !http_11) return .invalid;
        return .{ .refused = if (std.ascii.eqlIgnoreCase(t, "chunked")) 411 else 501 };
    }
    // A 2xx answer would start a tunnel.
    if (std.mem.eql(u8, method_raw, "CONNECT")) return .{ .refused = 501 };

    const method = parseMethod(method_raw);
    const length = content_length orelse 0;
    return .{ .ok = .{
        .method = method,
        .method_raw = method_raw,
        .target = target,
        .path = pathOf(target, method) orelse return .invalid,
        .http_11 = http_11,
        .keep_alive = !close and (http_11 or keep),
        .content_length = length,
        .expect_continue = expect_continue,
        .total_len = body_start +| length,
    } };
}

/// RFC 9110 §5.6.2
fn isToken(s: []const u8) bool {
    for (s) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9' => {},
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
        else => return false,
    };
    return s.len != 0;
}

/// RFC 9110 §5.5: no control but tab.
fn isValue(s: []const u8) bool {
    for (s) |ch| if ((ch < 0x20 and ch != '\t') or ch == 0x7f) return false;
    return true;
}

/// host[:port], possibly empty; no userinfo, and nothing that would end the authority of a URI.
fn isAuthority(s: []const u8) bool {
    for (s) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9' => {},
        '-', '.', '_', '~', '%', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '[', ']' => {},
        else => return false,
    };
    return true;
}

/// Digits only: no sign, no '_', no list. A length past what a usize holds stays the largest
/// one, which no buffer has room for.
fn parseLength(s: []const u8) ?usize {
    if (s.len == 0) return null;
    var n: usize = 0;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        n = n *| 10 +| (ch - '0');
    }
    return n;
}

/// The path in a request target (RFC 9112 §3.2), or null when it has none of the forms.
fn pathOf(target: []const u8, method: Method) ?[]const u8 {
    for (target) |ch| if (ch <= 0x20 or ch == 0x7f or ch == '#') return null;
    if (std.mem.eql(u8, target, "*")) return if (method == .OPTIONS) target else null;
    var rest = target;
    if (!std.mem.startsWith(u8, target, "/")) {
        const scheme_end = std.mem.indexOf(u8, target, "://") orelse return null;
        const scheme = target[0..scheme_end];
        if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return null;
        const after = target[scheme_end + 3 ..];
        const end = std.mem.indexOfAny(u8, after, "/?") orelse after.len;
        if (end == 0 or !isAuthority(after[0..end])) return null;
        rest = after[end..];
        if (rest.len == 0 or rest[0] == '?') return "/";
    }
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '?') orelse rest.len];
}

fn parseMethod(m: []const u8) Method {
    return switch (m.len) {
        3 => if (std.mem.eql(u8, m, "GET")) .GET else if (std.mem.eql(u8, m, "PUT")) .PUT else .OTHER,
        4 => if (std.mem.eql(u8, m, "POST")) .POST else if (std.mem.eql(u8, m, "HEAD")) .HEAD else .OTHER,
        5 => if (std.mem.eql(u8, m, "PATCH")) .PATCH else .OTHER,
        6 => if (std.mem.eql(u8, m, "DELETE")) .DELETE else .OTHER,
        7 => if (std.mem.eql(u8, m, "OPTIONS")) .OPTIONS else .OTHER,
        else => .OTHER,
    };
}

// ── Response ─────────────────────────────────────────────────────────

/// A handler fills this in; the server serializes it onto the wire.
pub const Response = struct {
    status: u16 = 200,
    content_type: []const u8 = "application/json",
    body: []const u8 = "",

    pub fn json(self: *Response, body: []const u8) void {
        self.status = 200;
        self.content_type = "application/json";
        self.body = body;
    }
    pub fn text(self: *Response, body: []const u8) void {
        self.status = 200;
        self.content_type = "text/plain; charset=utf-8";
        self.body = body;
    }
    pub fn status_(self: *Response, code: u16, body: []const u8) void {
        self.status = code;
        self.body = body;
    }
    pub fn notFound(self: *Response) void {
        self.status = 404;
        self.content_type = "application/json";
        self.body = "{\"error\":\"not_found\"}";
    }
};

/// `writeResponseTo` for a request that was not HEAD.
pub fn writeResponse(out: []u8, res: *const Response, keep_alive: bool) ?usize {
    return writeResponseTo(out, res, keep_alive, .GET);
}

/// Serialize the answer to a `method` request into `out` (a connection's write buffer).
/// Returns the number of bytes written, or null if it doesn't fit or is not a final
/// response. Pure formatting, no alloc.
pub fn writeResponseTo(out: []u8, res: *const Response, keep_alive: bool, method: Method) ?usize {
    if (res.status < 200 or res.status > 999) return null;
    // Response-header-injection guard. `content_type` is the only
    // caller-influenced value interpolated into the head; a handler that set it
    // from request-derived data could otherwise smuggle a CRLF and split the
    // response (inject headers / a second response). Refuse rather than emit a
    // corrupt head. `reason` comes from a fixed table and needs no check.
    if (!isValue(res.content_type)) return null;

    const reason = reasonPhrase(res.status);
    const conn = if (keep_alive) "keep-alive" else "close";
    var length: [40]u8 = undefined;
    const head = std.fmt.bufPrint(out, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\n{s}Connection: {s}\r\n\r\n", .{
        res.status,
        reason,
        res.content_type,
        // RFC 9110 §8.6: never with 204.
        if (res.status == 204) "" else std.fmt.bufPrint(&length, "Content-Length: {d}\r\n", .{res.body.len}) catch return null,
        conn,
    }) catch return null;
    // RFC 9112 §6.3: these end with the head, and octets after it would be read as the next
    // response.
    if (method == .HEAD or res.status == 204 or res.status == 304) return head.len;
    if (res.body.len > out.len - head.len) return null;
    @memcpy(out[head.len..][0..res.body.len], res.body);
    return head.len + res.body.len;
}

fn reasonPhrase(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        411 => "Length Required",
        413 => "Content Too Large",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        503 => "Service Unavailable",
        else => "", // the phrase may be empty (RFC 9112 §4)
    };
}

// ── Tests ────────────────────────────────────────────────────────────

test "parse simple GET keep-alive" {
    const raw = "GET /api/devices?x=1 HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const p = parse(raw);
    try std.testing.expect(p == .ok);
    const r = p.ok;
    try std.testing.expectEqual(Method.GET, r.method);
    try std.testing.expectEqualStrings("/api/devices", r.path);
    try std.testing.expectEqualStrings("/api/devices?x=1", r.target);
    try std.testing.expect(r.keep_alive);
    try std.testing.expectEqual(@as(usize, 0), r.content_length);
    try std.testing.expectEqual(raw.len, r.total_len);
}

test "parse POST with body + connection close" {
    const raw = "POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    const p = parse(raw);
    try std.testing.expect(p == .ok);
    const r = p.ok;
    try std.testing.expectEqual(Method.POST, r.method);
    try std.testing.expect(!r.keep_alive);
    try std.testing.expectEqual(@as(usize, 5), r.content_length);
    try std.testing.expectEqual(raw.len, r.total_len);
}

test "parse incomplete head" {
    try std.testing.expect(parse("GET / HTTP/1.1\r\nHost: x") == .incomplete);
}

test "writeResponse" {
    var buf: [256]u8 = undefined;
    var res = Response{};
    res.json("{\"ok\":true}");
    const n = writeResponse(&buf, &res, true).?;
    const out = buf[0..n];
    try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "Content-Length: 11\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "\r\n\r\n{\"ok\":true}"));
}

// ── External-anchored conformance ────────────────────────────────────
//
// Inputs and expected fields are taken from the HTTP/1.1 specs, not authored
// round-trips: the request-message example is RFC 7230 §2.1 verbatim, the
// version-defaulting rules are RFC 9112 §9.3 / RFC 7230 §6.3, and the exact
// serialized response bytes below match the RFC 9112 §2.1 message grammar.

test "RFC 7230 §2.1 example request parses field-for-field" {
    // The worked example from RFC 7230 "Message Format", verbatim.
    const raw =
        "GET /hello.txt HTTP/1.1\r\n" ++
        "User-Agent: curl/7.16.3 libcurl/7.16.3 OpenSSL/0.9.7l zlib/1.2.3\r\n" ++
        "Host: www.example.com\r\n" ++
        "Accept-Language: en, mi\r\n\r\n";
    const p = parse(raw);
    try std.testing.expect(p == .ok);
    const r = p.ok;
    try std.testing.expectEqual(Method.GET, r.method);
    try std.testing.expectEqualStrings("/hello.txt", r.target);
    try std.testing.expectEqualStrings("/hello.txt", r.path);
    try std.testing.expect(r.http_11);
    try std.testing.expect(r.keep_alive); // 1.1 default persistent (RFC 9112 §9.3)
    try std.testing.expectEqual(@as(usize, 0), r.content_length);
    try std.testing.expectEqual(raw.len, r.total_len);
}

test "HTTP/1.0 defaults to close; keep-alive opts back in (RFC 7230 §6.3)" {
    {
        const p = parse("GET / HTTP/1.0\r\nHost: x\r\n\r\n");
        try std.testing.expect(p == .ok);
        try std.testing.expect(!p.ok.keep_alive); // 1.0 default: close
        try std.testing.expect(!p.ok.http_11);
    }
    {
        const p = parse("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n");
        try std.testing.expect(p == .ok);
        try std.testing.expect(p.ok.keep_alive); // explicit opt-in
    }
}

test "case-insensitive header names (RFC 9110 §5.1)" {
    const p = parse("POST /x HTTP/1.1\r\nhOST: x\r\nCONTENT-LENGTH: 3\r\nCoNnEcTiOn: CLOSE\r\n\r\nabc");
    try std.testing.expect(p == .ok);
    try std.testing.expectEqual(@as(usize, 3), p.ok.content_length);
    try std.testing.expect(!p.ok.keep_alive);
}

test "malformed corpus is rejected" {
    // Request line missing the HTTP-version token → invalid.
    try std.testing.expect(parse("GET /\r\n\r\n") == .invalid);
    // Unsupported/other HTTP version → invalid.
    try std.testing.expect(parse("GET / HTTP/2.0\r\n\r\n") == .invalid);
    // Non-numeric Content-Length → invalid (can't frame the body).
    try std.testing.expect(parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: xyz\r\n\r\n") == .invalid);
    // A field line without a colon is no field line → invalid.
    try std.testing.expect(parse("GET / HTTP/1.1\r\nGarbageNoColon\r\nHost: x\r\n\r\n") == .invalid);
}

test "pipelined batch: total_len frames the first request only" {
    const first = "GET /a HTTP/1.1\r\nHost: x\r\n\r\n";
    const second = "GET /b HTTP/1.1\r\nHost: x\r\n\r\n";
    const p = parse(first ++ second);
    try std.testing.expect(p == .ok);
    // The first request occupies exactly `first.len` bytes; the server shifts
    // the remainder and re-parses `second`.
    try std.testing.expectEqual(first.len, p.ok.total_len);
    try std.testing.expect(p.ok.total_len < (first ++ second).len);
}

test "writeResponse emits exact RFC 9112 message bytes (golden)" {
    var buf: [256]u8 = undefined;
    var res = Response{};
    res.json("{\"ok\":true}");
    const n = writeResponse(&buf, &res, true).?;
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Content-Length: 11\r\n" ++
            "Connection: keep-alive\r\n\r\n" ++
            "{\"ok\":true}",
        buf[0..n],
    );
}

test "writeResponse rejects CRLF-injected content_type (header injection)" {
    var buf: [256]u8 = undefined;
    var res = Response{};
    res.content_type = "text/plain\r\nX-Injected: 1";
    res.body = "hi";
    try std.testing.expect(writeResponse(&buf, &res, true) == null);
}

test "error status lines carry a reason phrase" {
    var buf: [256]u8 = undefined;
    inline for (.{
        .{ @as(u16, 413), "413 Content Too Large" },
        .{ @as(u16, 431), "431 Request Header Fields Too Large" },
        .{ @as(u16, 400), "400 Bad Request" },
    }) |case| {
        var res = Response{};
        res.status = case[0];
        res.content_type = "text/plain; charset=utf-8";
        const n = writeResponse(&buf, &res, false).?;
        try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "HTTP/1.1 " ++ case[1] ++ "\r\n"));
        try std.testing.expect(std.mem.indexOf(u8, buf[0..n], "Connection: close\r\n") != null);
    }
}

// ── RFC 9112 / 9110 message rules ────────────────────────────────────
//
// Each case names the clause that decides it.

fn expectRefused(raw: []const u8, status: u16) !void {
    const p = parse(raw);
    errdefer std.debug.print("case: {f}\n", .{std.ascii.hexEscape(raw, .lower)});
    const got: u16 = switch (p) {
        .invalid => 400,
        .refused => |s| s,
        else => 0,
    };
    try std.testing.expectEqual(status, got);
}

test "Content-Length is one plain number (RFC 9110 §8.6, RFC 9112 §6.3)" {
    for ([_][]const u8{ "+5", "-5", "5_0", "0x5", "5, 5", "5 5", "", "5;q=1", "5.0" }) |v| {
        var buf: [128]u8 = undefined;
        try expectRefused(try std.fmt.bufPrint(&buf, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: {s}\r\n\r\nhello", .{v}), 400);
    }
    try expectRefused("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nContent-Length: 0\r\n\r\nhello", 400);
    // Larger than any buffer, up to and past what a u64 holds: a length, only never a small one.
    for ([_][]const u8{ "18446744073709551615", "18446744073709551616", "99999999999999999999999999" }) |v| {
        var buf: [128]u8 = undefined;
        const p = parse(try std.fmt.bufPrint(&buf, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: {s}\r\n\r\n", .{v}));
        try std.testing.expectEqual(std.math.maxInt(usize), p.ok.total_len);
    }
}

test "a request with Transfer-Encoding is refused, never framed without it (RFC 9112 §6.1)" {
    try expectRefused("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 411);
    try expectRefused("POST / HTTP/1.1\r\nHost: x\r\ntransfer-encoding: Chunked\r\nContent-Length: 4\r\n\r\n0\r\n\r\n", 400);
    try expectRefused("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 400);
    try expectRefused("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", 501);
    try expectRefused("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n", 400);
}

test "field lines: no blank before the colon, no folding, no stray CR, LF or NUL (RFC 9112 §2.2, §5)" {
    for ([_][]const u8{
        "Content-Length : 5\r\n", "Content-Length\t: 5\r\n", " Content-Length: 5\r\n",      "X: a\r\n Content-Length: 5\r\n",
        "NoColon\r\n",            ": v\r\n",                 "X: a\nContent-Length: 5\r\n", "X: a\rContent-Length: 5\r\n",
        "X: a\x00b\r\n",          "X: a\x7fb\r\n",           "X y: a\r\n",                  "X(: a\r\n",
    }) |line| {
        var buf: [128]u8 = undefined;
        try expectRefused(try std.fmt.bufPrint(&buf, "POST / HTTP/1.1\r\nHost: x\r\n{s}\r\n", .{line}), 400);
    }
    try std.testing.expect(parse("GET / HTTP/1.1\r\nHost: x\r\nX:\t a\tb\xc3\xa9 \t\r\nY:\r\n\r\n") == .ok);
}

test "request line: three parts, one space between (RFC 9112 §3)" {
    for ([_][]const u8{
        "GET  / HTTP/1.1", "GET / HTTP/1.1 ",    " GET / HTTP/1.1",  "GET / x HTTP/1.1",      "GET /\tHTTP/1.1",       "GET / HTTP/1.1 x",
        "GET / http/1.1",  "GET / HTTP/1.10",    "GET / HTTP/01.1",  "G(T / HTTP/1.1",        "GET x HTTP/1.1",        "GET * HTTP/1.1",
        "GET /# HTTP/1.1", "GET /\x01 HTTP/1.1", "GET /\n HTTP/1.1", "GET ftp://h/ HTTP/1.1", "GET http:/// HTTP/1.1",
    }) |line| {
        var buf: [128]u8 = undefined;
        try expectRefused(try std.fmt.bufPrint(&buf, "{s}\r\nHost: x\r\n\r\n", .{line}), 400);
    }
    // §2.2: empty lines before the request line are skipped, and counted.
    const raw = "\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n";
    try std.testing.expectEqual(raw.len, parse(raw).ok.total_len);
    try std.testing.expect(parse("\r\n\r\n") == .incomplete);
}

test "request target forms (RFC 9112 §3.2)" {
    for ([_][2][]const u8{
        .{ "GET http://www.example.org/pub/WWW/TheProject.html HTTP/1.1", "/pub/WWW/TheProject.html" }, // §3.2.2's example
        .{ "GET HTTP://example.org?a=/b HTTP/1.1", "/" },
        .{ "GET /where?q=now HTTP/1.1", "/where" }, // §3.2.1's example
        .{ "OPTIONS * HTTP/1.1", "*" }, // §3.2.4's example
    }) |case| {
        var buf: [128]u8 = undefined;
        const p = parse(try std.fmt.bufPrint(&buf, "{s}\r\nHost: www.example.org\r\n\r\n", .{case[0]}));
        try std.testing.expectEqualStrings(case[1], p.ok.path);
    }
    // §3.2.3's example. A 2xx to CONNECT would begin a tunnel (RFC 9110 §9.3.6).
    try expectRefused("CONNECT www.example.com:80 HTTP/1.1\r\nHost: www.example.com\r\n\r\n", 501);
}

test "Host: exactly one in HTTP/1.1, and valid (RFC 9112 §3.2)" {
    try expectRefused("GET / HTTP/1.1\r\n\r\n", 400);
    try expectRefused("GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n", 400);
    try expectRefused("GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n", 400);
    for ([_][]const u8{ "a b", "a/b", "u@a", "a?b", "a,b/" }) |h| {
        var buf: [128]u8 = undefined;
        try expectRefused(try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{h}), 400);
    }
    for ([_][]const u8{ "", "a:80", "[::1]:8080" }) |h| {
        var buf: [128]u8 = undefined;
        try std.testing.expect(parse(try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{h})) == .ok);
    }
}

test "Connection is a list of tokens, and close wins (RFC 9110 §7.6.1, RFC 9112 §9.3)" {
    for ([_]struct { []const u8, bool }{
        .{ "HTTP/1.1\r\nHost: x\r\nConnection: TE, Close\r\n", false },
        .{ "HTTP/1.1\r\nHost: x\r\nConnection: close\r\nConnection: keep-alive\r\n", false },
        .{ "HTTP/1.1\r\nHost: x\r\nConnection: keep-alive, close\r\n", false },
        .{ "HTTP/1.1\r\nHost: x\r\nConnection: closed\r\n", true },
        .{ "HTTP/1.0\r\nConnection: x ,Keep-Alive\r\n", true },
    }) |case| {
        var buf: [128]u8 = undefined;
        try std.testing.expectEqual(case[1], parse(try std.fmt.bufPrint(&buf, "GET / {s}\r\n", .{case[0]})).ok.keep_alive);
    }
}

test "Expect: 100-continue is reported to HTTP/1.1 only (RFC 9110 §10.1.1)" {
    try std.testing.expect(parse("PUT / HTTP/1.1\r\nHost: x\r\nExpect: 100-Continue\r\nContent-Length: 1\r\n\r\n").ok.expect_continue);
    try std.testing.expect(!parse("PUT / HTTP/1.0\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\n").ok.expect_continue);
}

test "no content after HEAD, 204 and 304 (RFC 9112 §6.3), and no length with 204 (RFC 9110 §8.6)" {
    var buf: [256]u8 = undefined;
    var res = Response{ .body = "hello" };
    const head = buf[0..writeResponseTo(&buf, &res, true, .HEAD).?];
    try std.testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n") and std.mem.indexOf(u8, head, "Content-Length: 5\r\n") != null);
    res.status = 304;
    try std.testing.expect(std.mem.endsWith(u8, buf[0..writeResponse(&buf, &res, true).?], "\r\n\r\n"));
    res.status = 204;
    const none = buf[0..writeResponse(&buf, &res, true).?];
    try std.testing.expect(std.mem.endsWith(u8, none, "\r\n\r\n") and std.mem.indexOf(u8, none, "Content-Length") == null);
    // An interim or impossible status is not a response.
    for ([_]u16{ 0, 100, 101, 199, 1000 }) |s| {
        res.status = s;
        try std.testing.expect(writeResponse(&buf, &res, true) == null);
    }
}

test "fuzz: parse agrees with itself on every prefix and never frames past what it says" {
    var prng = std.Random.DefaultPrng.init(0x9112);
    const r = prng.random();
    const bits = [_][]const u8{
        "GET",                  "POST", " ",       "/",                   "a",                     "HTTP/1.1", "HTTP/1.0", "\r\n", "\r",       "\n", ":",        "Host: x\r\n",              "Content-Length: ",
        "5",                    "\t",   "chunked", "Transfer-Encoding: ", "Connection: close\r\n", ",",        "\x00",     "\xff", "http://h", "*",  "\r\n\r\n", "Expect: 100-continue\r\n", "GET / HTTP/1.1\r\nHost: x\r\n",
        "18446744073709551615",
    };
    var buf: [512]u8 = undefined;
    for (0..200_000) |_| {
        var n: usize = 0;
        for (0..r.uintLessThan(usize, 14)) |_| {
            const b = bits[r.uintLessThan(usize, bits.len)];
            if (n + b.len > buf.len) break;
            @memcpy(buf[n..][0..b.len], b);
            n += b.len;
        }
        const whole = parse(buf[0..n]);
        if (whole != .ok) continue;
        const q = whole.ok;
        const head_len = q.total_len - q.content_length;
        // A request is only ever accepted at its own end, not before.
        if (head_len <= n) for (0..head_len) |k| try std.testing.expect(parse(buf[0..k]) != .ok);
    }
}
