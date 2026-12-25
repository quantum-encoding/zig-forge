//! mac1, mac2 and cookie replies (whitepaper section 5.4.4 and 5.4.7).

const std = @import("std");
const crypto = std.crypto;
const wire = @import("wire.zig");
const Blake2s256 = crypto.hash.blake2.Blake2s256;
const Blake2s128 = crypto.hash.blake2.Blake2s128;
const XAead = crypto.aead.chacha_poly.XChaCha20Poly1305;

pub const Mac = [wire.mac_size]u8;

pub fn mac(key: []const u8, data: []const u8) Mac {
    var out: Mac = undefined;
    Blake2s128.hash(data, &out, .{ .key = key });
    return out;
}

/// The two keys everyone who knows a public key can derive.
pub const PublicKeys = struct {
    mac1: [32]u8,
    cookie: [32]u8,

    pub fn init(public: *const [32]u8) PublicKeys {
        return .{ .mac1 = label("mac1----", public), .cookie = label("cookie--", public) };
    }

    fn label(comptime text: *const [8]u8, public: *const [32]u8) [32]u8 {
        var out: [32]u8 = undefined;
        Blake2s256.hash(text ++ public.*, &out, .{});
        return out;
    }
};

fn macFields(message: []const u8) struct { body: []const u8, mac1: Mac, mac2: Mac } {
    const n = message.len;
    return .{ .body = message[0 .. n - 32], .mac1 = message[n - 32 ..][0..16].*, .mac2 = message[n - 16 ..][0..16].* };
}

/// The receiving side: checks macs and hands out cookies.
pub const Checker = struct {
    keys: PublicKeys,
    secret: [32]u8 = @splat(0),
    secret_set: ?u64 = null,

    pub fn init(own_public: *const [32]u8) Checker {
        return .{ .keys = .init(own_public) };
    }

    pub fn checkMac1(c: *const Checker, message: []const u8) bool {
        const f = macFields(message);
        return crypto.timing_safe.eql(Mac, mac(&c.keys.mac1, f.body), f.mac1);
    }

    fn secretFresh(c: *const Checker, now: u64) bool {
        const set = c.secret_set orelse return false;
        return now -| set < wire.cookie_refresh_time;
    }

    fn cookieFor(c: *const Checker, from: wire.Endpoint) Mac {
        var buf: [18]u8 = undefined;
        return mac(&c.secret, from.cookieBytes(&buf));
    }

    pub fn checkMac2(c: *const Checker, now: u64, message: []const u8, from: wire.Endpoint) bool {
        if (!c.secretFresh(now)) return false;
        const f = macFields(message);
        const cookie = c.cookieFor(from);
        return crypto.timing_safe.eql(Mac, mac(&cookie, message[0 .. message.len - 16]), f.mac2);
    }

    /// Builds the reply that tells `from` its cookie. `random.fill` supplies the secret, when
    /// it is time for a new one, and the nonce.
    pub fn reply(c: *Checker, now: u64, random: anytype, message: []const u8, sender: u32, from: wire.Endpoint, out: *[wire.cookie_reply_size]u8) !void {
        if (!c.secretFresh(now)) {
            try random.fill(&c.secret);
            c.secret_set = now;
        }
        const f = macFields(message);
        std.mem.writeInt(u32, out[0..4], 3, .little);
        std.mem.writeInt(u32, out[4..8], sender, .little);
        try random.fill(out[8..32]);
        const cookie = c.cookieFor(from);
        XAead.encrypt(out[32..48], out[48..64], &cookie, &f.mac1, out[8..32].*, c.keys.cookie);
    }
};

/// The sending side: puts macs on our handshake messages and remembers the peer's cookie.
pub const Stamper = struct {
    keys: PublicKeys,
    /// The mac1 a cookie reply must answer; taken by the first valid one.
    last_mac1: ?Mac = null,
    cookie: Mac = @splat(0),
    cookie_set: ?u64 = null,

    pub fn init(peer_public: *const [32]u8) Stamper {
        return .{ .keys = .init(peer_public) };
    }

    pub fn stamp(s: *Stamper, now: u64, message: []u8) void {
        const n = message.len;
        const m1 = mac(&s.keys.mac1, message[0 .. n - 32]);
        message[n - 32 ..][0..16].* = m1;
        s.last_mac1 = m1;
        const fresh = if (s.cookie_set) |t| now -| t < wire.cookie_refresh_time else false;
        message[n - 16 ..][0..16].* = if (fresh) mac(&s.cookie, message[0 .. n - 16]) else @splat(0);
    }

    pub fn consume(s: *Stamper, now: u64, message: *const [wire.cookie_reply_size]u8) bool {
        const ad = s.last_mac1 orelse return false;
        var cookie: Mac = undefined;
        XAead.decrypt(&cookie, message[32..48], message[48..64].*, &ad, message[8..32].*, s.keys.cookie) catch return false;
        s.cookie = cookie;
        s.cookie_set = now;
        s.last_mac1 = null;
        return true;
    }
};
