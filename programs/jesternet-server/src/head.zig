//! What `std.http.Server` takes in a request head, but another reader in front of this server
//! may read differently. Such a request is refused, so that the two agree on where it ends.

const std = @import("std");
const http = std.http;

pub const Error = error{
    /// 400
    BadHead,
    /// 501
    UnknownCoding,
    /// 411
    Chunked,
};

/// `head` ends with its empty line.
pub fn check(head: []const u8) Error!void {
    if (!std.mem.endsWith(u8, head, "\r\n\r\n")) return error.BadHead;
    var lines = std.mem.splitSequence(u8, head[0 .. head.len - 4], "\r\n");
    const old = try checkFirst(lines.first());

    var hosts: usize = 0;
    var lengths: usize = 0;
    var codings: usize = 0;
    var logins: usize = 0;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadHead;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (name.len == 0) return error.BadHead;
        for (name) |c| if (!isNameChar(c)) return error.BadHead;
        for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return error.BadHead;

        if (std.ascii.eqlIgnoreCase(name, "host")) hosts += 1;
        if (std.ascii.eqlIgnoreCase(name, "authorization")) logins += 1;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            lengths += 1;
            if (value.len == 0 or value.len > 18) return error.BadHead;
            for (value) |c| if (!std.ascii.isDigit(c)) return error.BadHead;
        }
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            codings += 1;
            if (!std.mem.eql(u8, value, "chunked")) return error.UnknownCoding;
        }
    }
    if (hosts > 1 or (hosts == 0 and !old) or logins > 1) return error.BadHead;
    if (lengths + codings > 1 or (codings != 0 and old)) return error.BadHead;
    // `std` reads chunk sizes with digits up to Z, and one of 2^64-1 ends a safe build.
    if (codings != 0) return error.Chunked;
}

/// Whether it is HTTP/1.0.
fn checkFirst(line: []const u8) Error!bool {
    var words = std.mem.splitScalar(u8, line, ' ');
    const method = words.first();
    const target = words.next() orelse return error.BadHead;
    const version = words.next() orelse return error.BadHead;
    if (words.next() != null) return error.BadHead;
    if (target.len == 0) return error.BadHead;
    if (target[0] != '/' and !(std.mem.eql(u8, target, "*") and std.mem.eql(u8, method, "OPTIONS"))) return error.BadHead;
    for (target) |c| if (c <= ' ' or c >= 0x7f) return error.BadHead;
    return std.mem.eql(u8, version, "HTTP/1.0");
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

/// Whether the client will send another request after this one. `std` looks for `close` only as
/// the whole value, and in the last line of that name.
pub fn staysOpen(request: *const http.Server.Request) bool {
    // RFC 9112 §9.3: a proxy that knows only HTTP/1.0 may have passed a `keep-alive` on blindly.
    if (request.head.version == .@"HTTP/1.0") return false;
    var headers = request.iterateHeaders();
    while (headers.next()) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
        var words = std.mem.splitScalar(u8, h.value, ',');
        while (words.next()) |word| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, word, " \t"), "close")) return false;
    }
    return true;
}

const testing = std.testing;

test "heads with one reading" {
    for ([_][]const u8{
        "GET / HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET / HTTP/1.0\r\n\r\n",
        "OPTIONS * HTTP/1.1\r\nHost:\r\n\r\n",
        "POST /a?b HTTP/1.1\r\nhost: a\r\nContent-Length: 12\r\nX:\ta \xc3\xa9\t\r\n\r\n",
        "GET / HTTP/1.0\r\nHost: a\r\nAuthorization: x\r\n\r\n",
    }) |head| try check(head);
    try testing.expectError(error.Chunked, check("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"));
}

// RFC 9112 §3.2, §5.1, §5.2, §6.1, §6.3 and RFC 9110 §5.5
test "heads with more than one reading" {
    for ([_][]const u8{
        "GET / HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nHost: a\r\n\r\n",
        "GET / HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length : 1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: +1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1_0\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length:\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1234567890123456789\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nX\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\n: x\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\n X: x\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nX: a\nContent-Length: 1\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nX: a\rb\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nX: \x00\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nAuthorization: a\r\nAuthorization: b\r\n\r\n",
        "GET / HTTP/1.1 HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET  / HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET a HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET * HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /\t HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET / HTTP/1.1\nHost: a\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\n",
    }) |head| {
        errdefer std.debug.print("{s}", .{head});
        try testing.expectError(error.BadHead, check(head));
    }
    for ([_][]const u8{ "gzip", "gzip, chunked", "xchunked", "chunked, chunked", "" }) |coding| {
        var buf: [100]u8 = undefined;
        const head = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: {s}\r\n\r\n", .{coding});
        try testing.expectError(error.UnknownCoding, check(head));
    }
}
