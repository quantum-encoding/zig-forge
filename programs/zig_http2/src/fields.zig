//! What makes a header list a valid HTTP/2 message, RFC 9113 §8.2 and §8.3. A list that fails
//! is malformed, a stream error (§8.1.1).
//!
//! This is the defence against request smuggling: a field that HTTP/1.1 would read as framing
//! or as the end of a line must not reach anything that writes HTTP/1.1. So the checks are the
//! full RFC 9110 grammar for names and values, not only the minimum of §8.2.1, and what is
//! ambiguous (two Content-Lengths, a Host that disagrees with :authority) is refused.

const std = @import("std");
const Field = @import("hpack.zig").Field;

const eql = std.mem.eql;

pub const Error = error{Malformed};

/// Slices point into the field list.
pub const Request = struct {
    method: []const u8,
    /// Empty for CONNECT.
    scheme: []const u8 = "",
    /// From :authority, or Host when there is no :authority. Empty only for a scheme other than
    /// http and https.
    authority: []const u8 = "",
    /// Empty for CONNECT.
    path: []const u8 = "",
    content_length: ?u64 = null,

    pub fn isHead(r: Request) bool {
        return eql(u8, r.method, "HEAD");
    }
    pub fn isConnect(r: Request) bool {
        return eql(u8, r.method, "CONNECT");
    }
};

pub const Response = struct {
    /// 100..999, never 101 (§8.6).
    status: u16,
    content_length: ?u64 = null,

    pub fn isInformational(r: Response) bool {
        return r.status < 200;
    }
};

/// RFC 9110 §5.6.2 `tchar`.
fn isTokenChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn isToken(s: []const u8) bool {
    for (s) |c| if (!isTokenChar(c)) return false;
    return s.len != 0;
}

/// A regular field's name: a token without upper-case letters (§8.2.1).
fn validName(s: []const u8) bool {
    for (s) |c| if (!isTokenChar(c) or std.ascii.isUpper(c)) return false;
    return s.len != 0;
}

/// No controls but tab, and no space or tab at either end (§8.2.1, RFC 9110 §5.5).
fn validValue(s: []const u8) bool {
    if (s.len == 0) return true;
    for (s) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    return !isBlank(s[0]) and !isBlank(s[s.len - 1]);
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// host[:port]. No userinfo (§8.3.1) and nothing that ends the authority of a URI.
fn validAuthority(s: []const u8) bool {
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => {},
        '-', '.', '_', '~', '%', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', ':', '[', ']' => {},
        else => return false,
    };
    return true;
}

/// Visible octets without a fragment. Octets over 0x7f are passed on: clients do send them
/// and they delimit nothing.
fn validPath(s: []const u8) bool {
    for (s) |c| if (c <= 0x20 or c == 0x7f or c == '#') return false;
    return true;
}

/// Digits only: no sign, no list, no blanks.
fn parseLength(s: []const u8) Error!u64 {
    if (s.len == 0) return error.Malformed;
    var n: u64 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return error.Malformed;
        n = std.math.mul(u64, n, 10) catch return error.Malformed;
        n = std.math.add(u64, n, c - '0') catch return error.Malformed;
    }
    return n;
}

const Regular = struct {
    content_length: ?u64 = null,
    host: ?[]const u8 = null,

    fn add(r: *Regular, f: Field) Error!void {
        if (!validName(f.name) or !validValue(f.value)) return error.Malformed;
        // §8.2.2: fields about one HTTP/1.1 connection.
        for ([_][]const u8{ "connection", "proxy-connection", "keep-alive", "transfer-encoding", "upgrade" }) |n| {
            if (eql(u8, f.name, n)) return error.Malformed;
        }
        if (eql(u8, f.name, "te") and !std.ascii.eqlIgnoreCase(f.value, "trailers")) return error.Malformed;
        if (eql(u8, f.name, "content-length")) {
            if (r.content_length != null) return error.Malformed;
            r.content_length = try parseLength(f.value);
        }
        if (eql(u8, f.name, "host")) {
            if (r.host != null or !validAuthority(f.value)) return error.Malformed;
            r.host = f.value;
        }
    }
};

/// Set `slot` once.
fn once(slot: *?[]const u8, value: []const u8) Error!void {
    if (slot.* != null) return error.Malformed;
    slot.* = value;
}

pub fn request(list: []const Field) Error!Request {
    var method: ?[]const u8 = null;
    var scheme: ?[]const u8 = null;
    var authority: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var regular: Regular = .{};
    var seen_regular = false;
    for (list) |f| {
        if (f.name.len == 0 or f.name[0] != ':') {
            seen_regular = true;
            try regular.add(f);
            continue;
        }
        if (seen_regular) return error.Malformed; // §8.3
        if (eql(u8, f.name, ":method")) {
            try once(&method, f.value);
        } else if (eql(u8, f.name, ":scheme")) {
            try once(&scheme, f.value);
        } else if (eql(u8, f.name, ":authority")) {
            try once(&authority, f.value);
        } else if (eql(u8, f.name, ":path")) {
            try once(&path, f.value);
        } else return error.Malformed;
    }

    var r: Request = .{ .method = method orelse return error.Malformed, .content_length = regular.content_length };
    if (!isToken(r.method)) return error.Malformed;
    if (authority) |a| {
        if (a.len == 0 or !validAuthority(a)) return error.Malformed;
        // §8.3.1: they must name the same thing, or a proxy and an origin may differ on whose
        // request this is.
        if (regular.host) |h| if (!std.ascii.eqlIgnoreCase(h, a)) return error.Malformed;
        r.authority = a;
    } else if (regular.host) |h| r.authority = h;

    if (r.isConnect()) { // §8.5
        if (scheme != null or path != null or authority == null) return error.Malformed;
        return r;
    }
    r.scheme = scheme orelse return error.Malformed;
    r.path = path orelse return error.Malformed;
    if (r.scheme.len == 0 or !std.ascii.isAlphabetic(r.scheme[0])) return error.Malformed;
    for (r.scheme) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return error.Malformed;
    // RFC 9110 §4.2: an http URI without a host is invalid. HTTP/1.1 would have no Host for it.
    if (r.authority.len == 0 and (std.ascii.eqlIgnoreCase(r.scheme, "http") or std.ascii.eqlIgnoreCase(r.scheme, "https"))) return error.Malformed;
    const asterisk = eql(u8, r.path, "*") and eql(u8, r.method, "OPTIONS");
    if (!asterisk and (r.path.len == 0 or r.path[0] != '/')) return error.Malformed;
    if (!validPath(r.path)) return error.Malformed;
    return r;
}

pub fn response(list: []const Field) Error!Response {
    var status: ?[]const u8 = null;
    var regular: Regular = .{};
    var seen_regular = false;
    for (list) |f| {
        if (f.name.len == 0 or f.name[0] != ':') {
            seen_regular = true;
            try regular.add(f);
            continue;
        }
        if (seen_regular or !eql(u8, f.name, ":status")) return error.Malformed;
        try once(&status, f.value);
    }
    const s = status orelse return error.Malformed;
    if (s.len != 3) return error.Malformed;
    const n: u16 = @intCast(try parseLength(s));
    if (n < 100 or n == 101) return error.Malformed;
    return .{ .status = n, .content_length = regular.content_length };
}

/// §8.1: no pseudo-header fields. RFC 9110 §6.5.1: nor what frames or routes a message, which
/// was decided before the content.
pub fn trailers(list: []const Field) Error!void {
    var regular: Regular = .{};
    for (list) |f| try regular.add(f); // a name with ':' is no token
    if (regular.content_length != null or regular.host != null) return error.Malformed;
}
