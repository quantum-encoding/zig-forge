//! The heads of HTTP/1.1 messages: read by the grammar of RFC 9112 and refused where two
//! servers could read them in two ways, and what a path may name.

const std = @import("std");

pub const max_headers = 100;

pub const Method = enum {
    GET,
    POST,
    PUT,
    DELETE,
    PATCH,
    HEAD,
    OPTIONS,
    CONNECT,
    TRACE,
    /// Any other. `Request.method_name` has it.
    UNKNOWN,

    pub fn fromString(str: []const u8) Method {
        return std.meta.stringToEnum(Method, str) orelse .UNKNOWN;
    }
};

pub const Version = enum { http_1_0, http_1_1 };

pub const Header = struct {
    name: []const u8,
    value: []const u8,

    pub fn is(self: Header, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.name, name);
    }
};

pub const Headers = struct {
    items: [max_headers]Header = undefined,
    len: usize = 0,

    pub fn slice(self: *const Headers) []const Header {
        return self.items[0..self.len];
    }

    /// The first with this name.
    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        for (self.slice()) |h| if (h.is(name)) return h.value;
        return null;
    }

    /// Whether a comma-separated header has this word.
    pub fn lists(self: *const Headers, name: []const u8, word: []const u8) bool {
        for (self.slice()) |h| {
            if (!h.is(name)) continue;
            var it = std.mem.splitScalar(u8, h.value, ',');
            while (it.next()) |part| if (std.ascii.eqlIgnoreCase(trim(part), word)) return true;
        }
        return false;
    }
};

/// How the body ends.
pub const Body = union(enum) {
    none,
    length: usize,
    chunked,
    /// Only for responses.
    until_close,
};

pub const Request = struct {
    method: Method = .GET,
    method_name: []const u8 = "GET",
    /// In origin form, or "*".
    target: []const u8 = "/",
    version: Version = .http_1_1,
    headers: Headers = .{},
    body: Body = .none,
    /// From an absolute target, or else from Host. Empty only in HTTP/1.0.
    host: []const u8 = "",
    /// What routes are matched with: see `routePath`.
    path: []const u8 = "/",
};

pub const Response = struct {
    version: Version = .http_1_1,
    status: u16 = 200,
    reason: []const u8 = "",
    headers: Headers = .{},
    body: Body = .none,
    /// The peer can take another request on the same connection.
    persistent: bool = false,
};

pub const ParseError = error{
    InvalidRequest,
    InvalidTarget,
    InvalidVersion,
    InvalidHeader,
    TooManyHeaders,
    InvalidHost,
    InvalidContentLength,
    ConflictingFraming,
    UnsupportedEncoding,
    InvalidResponse,
};

/// `head` ends with its empty line. `path_buf` has at least twice its length, and the result
/// points into both.
pub fn parseRequest(head: []const u8, path_buf: []u8) ParseError!Request {
    var lines: Lines = .{ .rest = head };
    const line = lines.next() orelse return error.InvalidRequest;
    var r: Request = .{};
    var parts = std.mem.splitScalar(u8, line, ' ');
    r.method_name = parts.first();
    if (!isToken(r.method_name)) return error.InvalidRequest;
    r.method = .fromString(r.method_name);
    r.target = parts.next() orelse return error.InvalidRequest;
    const version = parts.next() orelse return error.InvalidRequest;
    if (parts.next() != null) return error.InvalidRequest;
    r.version = try parseVersion(version);
    try parseHeaders(&lines, &r.headers);

    var hosts: usize = 0;
    for (r.headers.slice()) |h| if (h.is("Host")) {
        hosts += 1;
        r.host = h.value;
    };
    if (hosts > 1 or (hosts == 0 and r.version == .http_1_1)) return error.InvalidHost;

    const scheme = "http://";
    if (r.target.len > scheme.len and std.ascii.eqlIgnoreCase(r.target[0..scheme.len], scheme)) {
        const rest = r.target[scheme.len..];
        const end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        r.host = rest[0..end];
        hosts = 1;
        r.target = if (end == rest.len) "/" else rest[end..];
    }
    if (hosts == 1 and !isHost(r.host)) return error.InvalidHost;
    for (r.target) |c| if (c <= ' ' or c >= 0x7f or c == '#' or c == '\\') return error.InvalidTarget;
    if (std.mem.eql(u8, r.target, "*")) {
        if (r.method != .OPTIONS) return error.InvalidTarget;
        r.path = "*";
    } else {
        if (r.target.len == 0 or r.target[0] != '/') return error.InvalidTarget;
        const query = std.mem.indexOfScalar(u8, r.target, '?') orelse r.target.len;
        r.path = routePath(r.target[0..query], path_buf) orelse return error.InvalidTarget;
    }

    var codings: usize = 0;
    var length: ?usize = null;
    for (r.headers.slice()) |h| {
        if (h.is("Content-Length")) {
            if (length != null) return error.ConflictingFraming;
            length = parseDigits(h.value, 10) orelse return error.InvalidContentLength;
        } else if (h.is("Transfer-Encoding")) {
            codings += 1;
            if (!std.ascii.eqlIgnoreCase(h.value, "chunked")) return error.UnsupportedEncoding;
        }
    }
    if (codings > 1) return error.UnsupportedEncoding;
    // In HTTP/1.0 there is no such thing, and the next server may end the body elsewhere
    // (RFC 9112 section 6.1).
    if (codings == 1 and (length != null or r.version == .http_1_0)) return error.ConflictingFraming;
    r.body = if (codings == 1) .chunked else if (length) |n| .{ .length = n } else .none;
    return r;
}

/// `to_head`: it answers a HEAD request.
pub fn parseResponse(head: []const u8, to_head: bool) ParseError!Response {
    var lines: Lines = .{ .rest = head };
    const line = lines.next() orelse return error.InvalidResponse;
    if (line.len < 12 or line[8] != ' ' or (line.len > 12 and line[12] != ' ')) return error.InvalidResponse;
    var r: Response = .{ .version = try parseVersion(line[0..8]) };
    r.status = @intCast(parseDigits(line[9..12], 10) orelse return error.InvalidResponse);
    if (r.status < 100 or r.status > 599) return error.InvalidResponse;
    if (line.len > 13) r.reason = line[13..];
    if (!isText(r.reason)) return error.InvalidResponse;
    try parseHeaders(&lines, &r.headers);

    var codings: usize = 0;
    var length: ?usize = null;
    for (r.headers.slice()) |h| {
        if (h.is("Content-Length")) {
            const n = parseDigits(h.value, 10) orelse return error.InvalidContentLength;
            if (length != null and length.? != n) return error.InvalidContentLength;
            length = n;
        } else if (h.is("Transfer-Encoding")) {
            codings += 1;
            if (!std.ascii.eqlIgnoreCase(h.value, "chunked")) return error.UnsupportedEncoding;
        }
    }
    if (codings > 1) return error.UnsupportedEncoding;
    if (codings == 1 and (length != null or r.version == .http_1_0)) return error.ConflictingFraming;
    r.body = if (to_head or r.status < 200 or r.status == 204 or r.status == 304)
        .none
    else if (codings == 1)
        .chunked
    else if (length) |n|
        .{ .length = n }
    else
        .until_close;
    r.persistent = r.version == .http_1_1 and r.body != .until_close and !r.headers.lists("Connection", "close");
    return r;
}

/// Headers that are for one connection (RFC 9110 section 7.6.1), or that the proxy writes
/// itself.
pub fn staysBehind(headers: *const Headers, name: []const u8) bool {
    const own = [_][]const u8{
        "Connection",     "Keep-Alive", "Proxy-Connection",  "Proxy-Authenticate", "Proxy-Authorization", "TE",
        "Trailer",        "Upgrade",    "Transfer-Encoding", "Content-Length",     "Expect",              "Host",
        "HTTP2-Settings",
    };
    for (own) |o| if (std.ascii.eqlIgnoreCase(name, o)) return true;
    return headers.lists("Connection", name);
}

const Lines = struct {
    rest: []const u8,

    fn next(self: *Lines) ?[]const u8 {
        const end = std.mem.indexOf(u8, self.rest, "\r\n") orelse return null;
        defer self.rest = self.rest[end + 2 ..];
        return self.rest[0..end];
    }
};

fn parseHeaders(lines: *Lines, out: *Headers) ParseError!void {
    while (true) {
        const line = lines.next() orelse return error.InvalidHeader;
        if (line.len == 0) break;
        const h = try parseHeader(line);
        if (out.len == max_headers) return error.TooManyHeaders;
        out.items[out.len] = h;
        out.len += 1;
    }
    if (lines.rest.len != 0) return error.InvalidHeader;
}

/// A line that continues the one before begins with a blank, which is in no name.
pub fn parseHeader(line: []const u8) ParseError!Header {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
    const h: Header = .{ .name = line[0..colon], .value = trim(line[colon + 1 ..]) };
    if (!isToken(h.name) or !isText(h.value)) return error.InvalidHeader;
    return h;
}

fn parseVersion(text: []const u8) ParseError!Version {
    if (std.mem.eql(u8, text, "HTTP/1.1")) return .http_1_1;
    if (std.mem.eql(u8, text, "HTTP/1.0")) return .http_1_0;
    return error.InvalidVersion;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

fn isToken(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    return text.len != 0;
}

/// No control characters: above all no CR, LF or NUL, at which other servers end a line.
pub fn isText(text: []const u8) bool {
    for (text) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
    return true;
}

/// A name or address, and perhaps a port.
fn isHost(text: []const u8) bool {
    var rest = text;
    if (rest.len != 0 and rest[0] == '[') {
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return false;
        for (rest[1..end]) |c| if (!std.ascii.isHex(c) and c != ':' and c != '.') return false;
        rest = rest[end + 1 ..];
        if (end == 1) return false;
    } else {
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        for (rest[0..end]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return false;
        if (end == 0) return false;
        rest = rest[end..];
    }
    if (rest.len == 0) return true;
    if (rest[0] != ':') return false;
    const port = parseDigits(rest[1..], 10) orelse return false;
    return port <= 65535;
}

/// Content-Length and chunk sizes are digits and nothing else (RFC 9112 §6.2, §7.1).
/// `std.fmt.parseInt` also takes a sign and underscores, which the next server may read as
/// another number or not at all.
pub fn parseDigits(text: []const u8, base: u8) ?usize {
    if (text.len == 0) return null;
    var n: usize = 0;
    for (text) |ch| {
        const digit = std.fmt.charToDigit(ch, base) catch return null;
        n = std.math.mul(usize, n, base) catch return null;
        n = std.math.add(usize, n, digit) catch return null;
    }
    return n;
}

/// The path as the most lenient backend would read it, so that no spelling of it gets past a
/// route: percent-encoding undone, also of slashes, `\` as `/`, one slash for several, and no
/// `;parameters`. Null if it has dot segments, however spelt, or control characters: what
/// they lead to differs between servers.
/// `out` has at least twice the length of `path`.
pub fn routePath(path: []const u8, out: []u8) ?[]const u8 {
    const decoded = out[path.len..];
    var len = path.len;
    @memcpy(decoded[0..len], path);
    var result: ?[]const u8 = null;
    // Again, in case a backend decodes twice. Only the first reading is the result.
    for (0..3) |_| {
        len = decode(decoded[0..len], result == null) orelse return null;
        if (hasDots(decoded[0..len])) return null;
        if (result == null) {
            @memcpy(out[0..len], decoded[0..len]);
            result = squeeze(out, len);
        }
        if (std.mem.indexOfScalar(u8, decoded[0..len], '%') == null) break;
    }
    return result;
}

/// In place. The new length. Unless `strict`, what is no escape is left as it is.
fn decode(buf: []u8, strict: bool) ?usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < buf.len) : (len += 1) {
        var c = buf[i];
        i += 1;
        if (c == '%') {
            const value = if (buf.len - i < 2) null else parseDigits(buf[i..][0..2], 16);
            if (value) |v| {
                c = @intCast(v);
                i += 2;
            } else if (strict) return null;
        }
        if (c < ' ' or c == 0x7f) return null;
        buf[len] = if (c == '\\') '/' else c;
    }
    return len;
}

fn hasDots(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        const name = segment[0 .. std.mem.indexOfScalar(u8, segment, ';') orelse segment.len];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return true;
    }
    return false;
}

fn squeeze(buf: []u8, len: usize) []const u8 {
    var n: usize = 0;
    var parameters = false;
    for (buf[0..len]) |c| {
        if (c == '/') parameters = false;
        if (c == ';') parameters = true;
        if (parameters or (c == '/' and n != 0 and buf[n - 1] == '/')) continue;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

// ── Tests ──

const testing = std.testing;

fn request(head: []const u8) ParseError!Request {
    const S = struct {
        var buf: [8192]u8 = undefined;
    };
    return parseRequest(head, &S.buf);
}

test "a request" {
    const r = try request("GET /a/b?x=/../y HTTP/1.1\r\nHost: example.com:80\r\nAccept:  */* \t\r\nEmpty:\r\n\r\n");
    try testing.expectEqual(.GET, r.method);
    try testing.expectEqualStrings("/a/b?x=/../y", r.target);
    try testing.expectEqualStrings("/a/b", r.path);
    try testing.expectEqualStrings("example.com:80", r.host);
    try testing.expectEqualStrings("*/*", r.headers.get("accept").?);
    try testing.expectEqualStrings("", r.headers.get("empty").?);
    try testing.expectEqual(Body.none, r.body);
    try testing.expectEqualStrings("PROPFIND", (try request("PROPFIND / HTTP/1.1\r\nHost: a\r\n\r\n")).method_name);
    try testing.expectEqualStrings("*", (try request("OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n")).path);
    try testing.expectEqualStrings("", (try request("GET / HTTP/1.0\r\n\r\n")).host);
    // RFC 9112 section 3.2.2: Host is not looked at then.
    const absolute = try request("GET http://www.example.org/x?q HTTP/1.1\r\nHost: a\r\n\r\n");
    try testing.expectEqualStrings("/x?q", absolute.target);
    try testing.expectEqualStrings("www.example.org", absolute.host);
}

test "requests that two servers could read in two ways are refused" {
    const start = "POST / HTTP/1.1\r\nHost: a\r\n";
    const cases = [_]struct { ParseError, []const u8 }{
        // RFC 9112 section 3
        .{ error.InvalidRequest, "GET /  HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidRequest, "GET / HTTP/1.1 \r\nHost: a\r\n\r\n" },
        .{ error.InvalidRequest, "GET /\r\nHost: a\r\n\r\n" },
        .{ error.InvalidRequest, "\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidRequest, "G\x0bT / HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidRequest, "GET\t/\tHTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidVersion, "GET / HTTP/2.0\r\nHost: a\r\n\r\n" },
        .{ error.InvalidVersion, "GET / HTTP/1.10\r\nHost: a\r\n\r\n" },
        .{ error.InvalidVersion, "GET / http/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET http://a?q HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET a HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET * HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET /a#b HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET /a\\b HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET /a\nb HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "GET /\xc3\xa4 HTTP/1.1\r\nHost: a\r\n\r\n" },
        .{ error.InvalidTarget, "CONNECT a:443 HTTP/1.1\r\nHost: a\r\n\r\n" },
        // section 3.2
        .{ error.InvalidHost, "GET / HTTP/1.1\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost:\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost: a b\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost: a:80x\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost: a:65536\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost: a/b\r\n\r\n" },
        .{ error.InvalidHost, "GET / HTTP/1.1\r\nHost: u@a\r\n\r\n" },
        .{ error.InvalidHost, "GET http://u@b/ HTTP/1.1\r\nHost: a\r\n\r\n" },
        // section 5
        .{ error.InvalidHeader, start ++ "Content-Length : 5\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "X: 1\r\n Transfer-Encoding: chunked\r\n\r\n" },
        .{ error.InvalidHeader, start ++ " Y: 1\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "X\r\n\r\n" },
        .{ error.InvalidHeader, start ++ ": 1\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "X: 1\nContent-Length: 5\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "X: 1\rContent-Length: 5\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "X: 1\x00\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "\x0bContent-Length: 5\r\n\r\n" },
        .{ error.InvalidHeader, start ++ "\r\nX: 1\r\n\r\n" },
        // section 6
        .{ error.ConflictingFraming, start ++ "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n" },
        .{ error.ConflictingFraming, start ++ "Content-Length: 5\r\nContent-Length: 5\r\n\r\n" },
        .{ error.ConflictingFraming, "POST / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n" },
        .{ error.UnsupportedEncoding, start ++ "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n" },
        .{ error.UnsupportedEncoding, start ++ "Transfer-Encoding: gzip, chunked\r\n\r\n" },
        .{ error.UnsupportedEncoding, start ++ "Transfer-Encoding: xchunked\r\n\r\n" },
        .{ error.UnsupportedEncoding, start ++ "Transfer-Encoding: identity\r\n\r\n" },
        .{ error.UnsupportedEncoding, start ++ "Transfer-Encoding:\r\n\r\n" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectError(case[0], request(case[1]));
    }
    inline for (.{ "", "+5", "-0", "1_0", "0x5", "5 5", "5,5", "5a", "99999999999999999999999" }) |value|
        try testing.expectError(error.InvalidContentLength, request(start ++ "Content-Length: " ++ value ++ "\r\n\r\n"));
    try testing.expectEqual(10, (try request(start ++ "Content-Length: 010\r\n\r\n")).body.length);
    try testing.expectEqual(Body.chunked, (try request(start ++ "Transfer-Encoding: Chunked\r\n\r\n")).body);
    try testing.expectError(error.TooManyHeaders, request(start ++ comptime repeat("X: 1\r\n", max_headers) ++ "\r\n"));
}

fn repeat(comptime text: []const u8, comptime n: usize) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (0..n) |_| out = out ++ text;
        return out;
    }
}

test "how a response ends: RFC 9112 section 6.3" {
    const ok = "HTTP/1.1 200 OK\r\n";
    const cases = [_]struct { []const u8, bool, Body, bool }{
        .{ ok ++ "Content-Length: 5\r\n\r\n", false, .{ .length = 5 }, true },
        .{ ok ++ "Content-Length: 5\r\nContent-Length: 5\r\n\r\n", false, .{ .length = 5 }, true },
        .{ ok ++ "Content-Length: 5\r\n\r\n", true, .none, true },
        .{ ok ++ "Transfer-Encoding: chunked\r\n\r\n", false, .chunked, true },
        .{ ok ++ "Transfer-Encoding: chunked\r\nConnection: x, Close\r\n\r\n", false, .chunked, false },
        .{ ok ++ "\r\n", false, .until_close, false },
        .{ "HTTP/1.0 200\r\nContent-Length: 0\r\n\r\n", false, .{ .length = 0 }, false },
        .{ "HTTP/1.1 304 \r\nContent-Length: 5\r\n\r\n", false, .none, true },
        .{ "HTTP/1.1 204 No Content\r\n\r\n", false, .none, true },
    };
    for (cases) |case| {
        const r = try parseResponse(case[0], case[1]);
        try testing.expectEqual(case[2], r.body);
        try testing.expectEqual(case[3], r.persistent);
    }
    const bad = [_]struct { ParseError, []const u8 }{
        .{ error.InvalidResponse, "HTTP/1.1 2000 OK\r\n\r\n" },
        .{ error.InvalidResponse, "HTTP/1.1 +20 OK\r\n\r\n" },
        .{ error.InvalidResponse, "HTTP/1.1 099 OK\r\n\r\n" },
        .{ error.InvalidResponse, "HTTP/1.1 200 O\nK: 1\r\n\r\n" },
        .{ error.InvalidVersion, "HTTP/2.0 200 OK\r\n\r\n" },
        .{ error.InvalidContentLength, ok ++ "Content-Length: 5\r\nContent-Length: 6\r\n\r\n" },
        .{ error.InvalidContentLength, ok ++ "Content-Length: +5\r\n\r\n" },
        .{ error.ConflictingFraming, ok ++ "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n" },
        .{ error.UnsupportedEncoding, ok ++ "Transfer-Encoding: gzip, chunked\r\n\r\n" },
        .{ error.InvalidHeader, ok ++ "X: 1\nSet-Cookie: a\r\n\r\n" },
    };
    for (bad) |case| try testing.expectError(case[0], parseResponse(case[1], false));
}

test "routePath: no spelling of a path gets past a route" {
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "/admin", "/admin" },
        .{ "/%61dmin", "/admin" },
        .{ "//admin", "/admin" },
        .{ "/%2Fadmin", "/admin" },
        .{ "/%5cadmin//x/", "/admin/x/" },
        .{ "/admin;a=b/x;y", "/admin/x" },
        .{ "/a/...", "/a/..." },
        .{ "/a/.b", "/a/.b" },
        .{ "/100%25", "/100%" },
        .{ "/%C3%A4", "/\xc3\xa4" },
        .{ "/a/../admin", null },
        .{ "/a/./admin", null },
        .{ "/a/..", null },
        .{ "/a/%2e%2E/admin", null },
        .{ "/a%2f..%2fadmin", null },
        .{ "/a/..;x/admin", null },
        .{ "/a/%2e.%5cadmin", null },
        .{ "/a/%252e%252e/admin", null },
        .{ "/a%252f..%252fadmin", null },
        .{ "/a;%255c../admin", null },
        .{ "/%2525", "/%25" },
        .{ "/%25/%252e%252e/admin", null },
        .{ "/a%00", null },
        .{ "/a%0d%0aX", null },
        .{ "/a%", null },
        .{ "/a%4", null },
        .{ "/a%zz", null },
        .{ "/a%+1", null },
    };
    var buf: [128]u8 = undefined;
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const got = routePath(case[0], &buf);
        if (case[1]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expectEqual(null, got);
    }
}

test "headers that stay behind" {
    const r = try request("GET / HTTP/1.1\r\nHost: a\r\nConnection: close, X-Hop\r\nX-Hop: 1\r\nX-End: 1\r\n\r\n");
    for ([_][]const u8{ "connection", "x-hop", "Upgrade", "transfer-encoding", "Content-Length", "te" }) |name| try testing.expect(staysBehind(&r.headers, name));
    try testing.expect(!staysBehind(&r.headers, "X-End"));
}
