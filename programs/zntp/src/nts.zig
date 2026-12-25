//! Network Time Security (RFC 8915): the key establishment messages and the protection of NTP
//! packets, for AEAD_AES_SIV_CMAC_256.
//!
//! The TLS 1.3 connection is the caller's (the program's is `ke.zig`). It must offer and require
//! the ALPN protocol `alpn`, verify the server's certificate, and export keys (RFC 8446 §7.5)
//! with `exporter_label` and `exporterContext`.

const std = @import("std");
const packet = @import("packet.zig");
const config = @import("config.zig");
const Siv = std.crypto.aead.aes_siv.Aes128Siv;

pub const alpn = "ntske/1";
pub const ke_port = 4460;
pub const exporter_label = "EXPORTER-network-time-security";
/// AEAD_AES_SIV_CMAC_256 in the IANA AEAD registry.
pub const aead_siv_cmac_256 = 15;
pub const key_len = Siv.key_length;
pub const Key = [key_len]u8;

pub const max_cookies = 8;
pub const max_cookie_len = 256;
/// Clients should accept responses up to this size (RFC 8915 §4).
pub const max_response = 65536;

pub const Direction = enum(u8) { client_to_server = 0, server_to_client = 1 };

/// The per-association context for the TLS exporter (RFC 8915 §5.1).
pub fn exporterContext(direction: Direction) [5]u8 {
    return .{ 0, 0, 0, aead_siv_cmac_256, @intFromEnum(direction) };
}

// ---- key establishment ----

const Record = enum(u15) {
    end = 0,
    next_protocol = 1,
    err = 2,
    warning = 3,
    aead = 4,
    cookie = 5,
    server = 6,
    port = 7,
    _,
};

/// The request: NTPv4, AES-SIV-CMAC-256, end.
pub const request = [_]u8{
    0x80, 0x01, 0, 2, 0, 0,
    0x80, 0x04, 0, 2, 0, aead_siv_cmac_256,
    0x80, 0x00, 0, 0,
};

pub const Cookie = struct {
    bytes: [max_cookie_len]u8 = undefined,
    len: u16 = 0,

    pub fn slice(c: *const Cookie) []const u8 {
        return c.bytes[0..c.len];
    }

    /// Null for a length no NTP extension field can carry unchanged.
    fn from(body: []const u8) ?Cookie {
        if (body.len < 12 or body.len > max_cookie_len or body.len % 4 != 0) return null;
        var c: Cookie = .{ .len = @intCast(body.len) };
        @memcpy(c.bytes[0..body.len], body);
        return c;
    }
};

pub const Response = struct {
    cookies: [max_cookies]Cookie = undefined,
    cookie_count: usize = 0,
    /// Host to ask for the time; null means the one that established the keys. Points into the
    /// message.
    server: ?[]const u8 = null,
    /// Null: the usual one.
    port: ?u16 = null,
};

pub const ResponseError = error{
    /// No End of Message yet: read more.
    Incomplete,
    Malformed,
    /// The server reported an error or a warning.
    ServerError,
    /// The server does not do NTPv4, or not with this algorithm.
    NotOffered,
    UnknownCritical,
    NoCookies,
};

/// Check a whole response. `bytes` is all that was received so far.
pub fn parseResponse(bytes: []const u8) ResponseError!Response {
    var r: Response = .{};
    var ntp: ?bool = null;
    var aead: ?bool = null;
    var port_seen = false;
    var pos: usize = 0;
    while (true) {
        const left = bytes[pos..];
        if (left.len < 4) return error.Incomplete;
        const word = std.mem.readInt(u16, left[0..2], .big);
        const critical = word & 0x8000 != 0;
        const len = std.mem.readInt(u16, left[2..4], .big);
        if (left.len - 4 < len) return error.Incomplete;
        const body = left[4..][0..len];
        pos += 4 + @as(usize, len);
        switch (@as(Record, @enumFromInt(@as(u15, @truncate(word))))) {
            .end => {
                if (!critical or len != 0 or pos != bytes.len) return error.Malformed;
                break;
            },
            .next_protocol => {
                // Only what was offered may come back, and that is one protocol.
                if (ntp != null or !critical or (len != 0 and len != 2)) return error.Malformed;
                ntp = len == 2 and std.mem.readInt(u16, body[0..2], .big) == 0;
            },
            .err, .warning => return error.ServerError,
            .aead => {
                if (aead != null or (len != 0 and len != 2)) return error.Malformed;
                aead = len == 2 and std.mem.readInt(u16, body[0..2], .big) == aead_siv_cmac_256;
            },
            .cookie => if (r.cookie_count < max_cookies) if (Cookie.from(body)) |c| {
                r.cookies[r.cookie_count] = c;
                r.cookie_count += 1;
            },
            .server => {
                if (r.server != null or !config.validHost(body)) return error.Malformed;
                r.server = body;
            },
            .port => {
                if (port_seen or len != 2) return error.Malformed;
                port_seen = true;
                const port = std.mem.readInt(u16, body[0..2], .big);
                if (port == 0) return error.Malformed;
                r.port = port;
            },
            _ => if (critical) return error.UnknownCritical,
        }
    }
    if (!(ntp orelse return error.Malformed)) return error.NotOffered;
    if (!(aead orelse return error.Malformed)) return error.NotOffered;
    if (r.cookie_count == 0) return error.NoCookies;
    return r;
}

/// Seconds to wait after the nth failure in a row, n from 1 (RFC 8915 §4.2).
pub fn retryDelay(n: u32) u32 {
    var t: f64 = 10;
    var i: u32 = 1;
    while (i < n and t < 432_000) : (i += 1) t *= 1.5;
    return @intFromFloat(@min(t, 432_000));
}

// ---- NTP packets ----

const field_unique_id = 0x0104;
const field_cookie = 0x0204;
const field_placeholder = 0x0304;
const field_authenticator = 0x0404;

const unique_id_len = 32;
const nonce_len = 16;
const authenticator_len = 4 + 4 + nonce_len + Siv.tag_length;

pub const Verdict = enum {
    /// Made by the server for this request: pass it on as verified.
    authentic,
    /// An unprotected kiss-o'-death carrying this request's unique identifier. Whoever saw the
    /// request can make one: for `Client.unprotectedKiss`, and the protected answer may still come.
    kiss,
    /// Drop it.
    bad,
};

/// Keys and cookies for one server.
pub const Session = struct {
    c2s: Key,
    s2c: Key,
    cookies: [max_cookies]Cookie = undefined,
    count: usize = 0,
    unique_id: [unique_id_len]u8 = undefined,
    outstanding: bool = false,

    pub fn init(c2s: Key, s2c: Key, established: *const Response) Session {
        return .{ .c2s = c2s, .s2c = s2c, .cookies = established.cookies, .count = established.cookie_count };
    }

    /// Protect a request. Uses up one cookie, and asks for as many as make eight again, or as
    /// fit a datagram.
    pub fn protect(s: *Session, header: *const [packet.header_len]u8, random: std.Random, out: *[packet.max_datagram]u8) error{NoCookies}![]u8 {
        if (s.count == 0) return error.NoCookies;
        s.count -= 1;
        const cookie = s.cookies[s.count];
        random.bytes(&s.unique_id);

        out[0..packet.header_len].* = header.*;
        var pos: usize = packet.header_len;
        pos = putField(out, pos, field_unique_id, &s.unique_id);
        pos = putField(out, pos, field_cookie, cookie.slice());
        const zeros: [max_cookie_len]u8 = @splat(0);
        for (s.count + 1..max_cookies) |_| {
            if (pos + 4 + cookie.len + authenticator_len > out.len) break;
            pos = putField(out, pos, field_placeholder, zeros[0..cookie.len]);
        }

        const at = out[pos..][0..authenticator_len];
        std.mem.writeInt(u16, at[0..2], field_authenticator, .big);
        std.mem.writeInt(u16, at[2..4], authenticator_len, .big);
        std.mem.writeInt(u16, at[4..6], nonce_len, .big);
        std.mem.writeInt(u16, at[6..8], Siv.tag_length, .big);
        random.bytes(at[8..][0..nonce_len]);
        Siv.encrypt(&.{}, at[8 + nonce_len ..][0..Siv.tag_length], &.{}, out[0..pos], at[8..][0..nonce_len], s.c2s);
        s.outstanding = true;
        return out[0 .. pos + authenticator_len];
    }

    /// Check an answer and take its new cookies. Nothing changes unless it is genuine.
    pub fn verify(s: *Session, datagram: []const u8) Verdict {
        if (!s.outstanding or datagram.len < packet.header_len or datagram.len > packet.max_datagram) return .bad;
        var fields: packet.Fields = .{ .bytes = datagram, .pos = packet.header_len };
        var mine = false;
        while (fields.next() catch return .bad) |f| switch (f.type) {
            field_unique_id => {
                if (mine or f.body.len != unique_id_len) return .bad;
                if (!std.crypto.timing_safe.eql([unique_id_len]u8, f.body[0..unique_id_len].*, s.unique_id)) return .bad;
                mine = true;
            },
            field_authenticator => {
                if (!mine or !s.open(datagram[0..f.start], f.body)) return .bad;
                // Whatever follows is not authenticated, and is not looked at.
                s.outstanding = false;
                return .authentic;
            },
            else => {},
        };
        const h = packet.Header.decode(datagram[0..packet.header_len]);
        return if (mine and packet.kiss(h) != null) .kiss else .bad;
    }

    fn open(s: *Session, associated: []const u8, body: []const u8) bool {
        if (body.len < 4) return false;
        const n_len: usize = std.mem.readInt(u16, body[0..2], .big);
        const c_len: usize = std.mem.readInt(u16, body[2..4], .big);
        const c_start = 4 + std.mem.alignForward(usize, n_len, 4);
        if (n_len == 0 or c_len < Siv.tag_length or c_start + c_len > body.len) return false;
        const nonce = body[4..][0..n_len];
        const tag = body[c_start..][0..Siv.tag_length];
        const cipher = body[c_start + Siv.tag_length ..][0 .. c_len - Siv.tag_length];
        var buf: [packet.max_datagram]u8 = undefined;
        const plain = buf[0..cipher.len];
        Siv.decrypt(plain, cipher, tag.*, associated, nonce, s.s2c) catch return false;

        var inner: packet.Fields = .{ .bytes = plain, .pos = 0, .min_len = 4 };
        while (inner.next() catch return true) |f| {
            if (f.type != field_cookie or s.count == max_cookies) continue;
            s.cookies[s.count] = Cookie.from(f.body) orelse continue;
            s.count += 1;
        }
        return true;
    }
};

fn putField(out: []u8, pos: usize, kind: u16, body: []const u8) usize {
    std.debug.assert(body.len % 4 == 0);
    const end = pos + 4 + body.len;
    std.mem.writeInt(u16, out[pos..][0..2], kind, .big);
    std.mem.writeInt(u16, out[pos + 2 ..][0..2], @intCast(4 + body.len), .big);
    @memcpy(out[pos + 4 .. end], body);
    return end;
}
