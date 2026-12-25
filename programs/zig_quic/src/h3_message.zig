//! What makes an HTTP/3 message well-formed (RFC 9114 sections 4.1.2 to 4.4): used on what
//! arrives and on what the application sends.
const std = @import("std");
const Field = @import("qpack.zig").Field;

pub const Error = error{Malformed};

/// What the rest of an exchange depends on.
pub const Head = struct { is_head: bool, is_connect: bool };

const Pseudo = enum { method, scheme, authority, path, status };

const pseudo_names = std.StaticStringMap(Pseudo).initComptime(.{
    .{ ":method", .method },
    .{ ":scheme", .scheme },
    .{ ":authority", .authority },
    .{ ":path", .path },
    .{ ":status", .status },
});

/// RFC 9110 section 5.6.2, without upper case, which HTTP/3 forbids.
fn isNameByte(b: u8) bool {
    return switch (b) {
        'a'...'z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn isToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| if (!isNameByte(std.ascii.toLower(b))) return false;
    return true;
}

/// RFC 9110 section 5.5: no CR, LF or NUL, and no other control but tab; no blank at the ends.
fn checkValue(v: []const u8) Error!void {
    for (v) |b| if ((b < 0x20 and b != '\t') or b == 0x7f) return error.Malformed;
    if (v.len > 0 and (isBlank(v[0]) or isBlank(v[v.len - 1]))) return error.Malformed;
}

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t';
}

fn checkRegular(f: Field) Error!void {
    if (f.name.len == 0) return error.Malformed;
    for (f.name) |b| if (!isNameByte(b)) return error.Malformed;
    try checkValue(f.value);
    // Section 4.2: these belong to a connection, which here is QUIC's.
    for ([_][]const u8{ "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade" }) |n| {
        if (std.mem.eql(u8, f.name, n)) return error.Malformed;
    }
    if (std.mem.eql(u8, f.name, "te") and !std.mem.eql(u8, f.value, "trailers")) return error.Malformed;
}

const Parsed = struct {
    pseudo: std.EnumMap(Pseudo, []const u8) = .{},
    host: ?[]const u8 = null,
    content_length: ?u64 = null,
};

fn parse(fields: []const Field) Error!Parsed {
    var p: Parsed = .{};
    var regular = false;
    for (fields) |f| {
        if (f.name.len > 0 and f.name[0] == ':') {
            // Before every other field, known, and once (section 4.3).
            if (regular) return error.Malformed;
            const which = pseudo_names.get(f.name) orelse return error.Malformed;
            if (p.pseudo.contains(which)) return error.Malformed;
            try checkValue(f.value);
            p.pseudo.put(which, f.value);
            continue;
        }
        regular = true;
        try checkRegular(f);
        if (std.mem.eql(u8, f.name, "content-length")) {
            const n = try contentLength(f.value);
            if (p.content_length) |old| if (old != n) return error.Malformed;
            p.content_length = n;
        } else if (std.mem.eql(u8, f.name, "host")) {
            if (p.host != null) return error.Malformed;
            p.host = f.value;
        }
    }
    return p;
}

fn contentLength(v: []const u8) Error!u64 {
    if (v.len == 0 or v.len > 19) return error.Malformed;
    var n: u64 = 0;
    for (v) |b| {
        if (!std.ascii.isDigit(b)) return error.Malformed;
        n = n * 10 + (b - '0');
    }
    return n;
}

/// No blank, control byte or DEL: they are in no URI, and would change the meaning of a request
/// line that this is copied into.
fn checkTarget(v: []const u8) Error!void {
    for (v) |b| if (b <= ' ' or b == 0x7f) return error.Malformed;
}

fn requestHead(p: *const Parsed) Error!Head {
    if (p.pseudo.contains(.status)) return error.Malformed;
    const method = p.pseudo.get(.method) orelse return error.Malformed;
    if (!isToken(method)) return error.Malformed;
    const authority = p.pseudo.get(.authority);
    for ([_]Pseudo{ .scheme, .authority, .path }) |x| if (p.pseudo.get(x)) |v| try checkTarget(v);
    if (std.mem.eql(u8, method, "CONNECT")) {
        // Section 4.4. Extended CONNECT was not offered.
        if (p.pseudo.contains(.scheme) or p.pseudo.contains(.path)) return error.Malformed;
        if (authority == null or authority.?.len == 0) return error.Malformed;
        return .{ .is_head = false, .is_connect = true };
    }
    const scheme = p.pseudo.get(.scheme) orelse return error.Malformed;
    const path = p.pseudo.get(.path) orelse return error.Malformed;
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https")) {
        if (path.len == 0) return error.Malformed;
        if (path[0] != '/' and !(std.mem.eql(u8, method, "OPTIONS") and std.mem.eql(u8, path, "*"))) return error.Malformed;
        // Section 4.3.1: one of the two, not empty, and the same if both.
        const who = authority orelse p.host orelse return error.Malformed;
        if (who.len == 0) return error.Malformed;
        if (authority != null and p.host != null and !std.mem.eql(u8, authority.?, p.host.?)) return error.Malformed;
    }
    return .{ .is_head = std.mem.eql(u8, method, "HEAD"), .is_connect = false };
}

fn responseStatus(p: *const Parsed) Error!u16 {
    for ([_]Pseudo{ .method, .scheme, .authority, .path }) |x| if (p.pseudo.contains(x)) return error.Malformed;
    const s = p.pseudo.get(.status) orelse return error.Malformed;
    if (s.len != 3 or s[0] < '1' or s[0] > '9') return error.Malformed;
    for (s) |b| if (!std.ascii.isDigit(b)) return error.Malformed;
    const status = @as(u16, s[0] - '0') * 100 + @as(u16, s[1] - '0') * 10 + (s[2] - '0');
    // Section 4.5: there is no Upgrade in HTTP/3.
    if (status == 101) return error.Malformed;
    return status;
}

pub fn checkRequest(fields: []const Field) Error!Head {
    return requestHead(&try parse(fields));
}

pub fn checkResponse(fields: []const Field) Error!u16 {
    return responseStatus(&try parse(fields));
}

pub fn checkTrailers(fields: []const Field) Error!void {
    for (fields) |f| {
        if (f.name.len > 0 and f.name[0] == ':') return error.Malformed;
        try checkRegular(f);
    }
}

/// Follows one incoming message from its headers to its end.
pub const Checker = struct {
    kind: enum { request, response },
    /// For a response: what was asked.
    head: Head = .{ .is_head = false, .is_connect = false },
    content_length: ?u64 = null,
    /// A response that never has content, whatever its fields say (RFC 9110 section 6.4.1).
    no_content: bool = false,
    /// CONNECT, accepted when this is a response: from here on there is only DATA (section 4.4).
    tunnel: bool = false,
    got: u64 = 0,

    pub fn init(kind: @FieldType(Checker, "kind")) Checker {
        return .{ .kind = kind };
    }

    pub fn initResponse(head: Head) Checker {
        return .{ .kind = .response, .head = head };
    }

    /// Returns whether these are the final headers; false for an interim response.
    pub fn onHeaders(c: *Checker, fields: []const Field) Error!bool {
        const p = try parse(fields);
        switch (c.kind) {
            .request => c.tunnel = (try requestHead(&p)).is_connect,
            .response => {
                const status = try responseStatus(&p);
                if (status < 200) return false;
                c.no_content = c.head.is_head or status == 204 or status == 304;
                c.tunnel = c.head.is_connect and status < 300;
            },
        }
        // RFC 9110 section 9.3.6: a length says nothing about a tunnel.
        c.content_length = if (c.tunnel) null else p.content_length;
        return true;
    }

    /// A DATA frame of `len` bytes begins.
    pub fn onData(c: *Checker, len: u64) Error!void {
        c.got += len;
        if (c.no_content) {
            if (c.got > 0) return error.Malformed;
        } else if (c.content_length) |n| {
            if (c.got > n) return error.Malformed;
        }
    }

    pub fn finish(c: *const Checker) Error!void {
        if (c.no_content) return;
        if (c.content_length) |n| if (c.got != n) return error.Malformed;
    }
};
