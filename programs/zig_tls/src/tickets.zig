//! Stateless session tickets: the resumption PSK sealed under a server key the client cannot
//! read or alter. XChaCha20-Poly1305 with a random 192-bit nonce, so many workers may share a
//! key without coordinating.

const std = @import("std");
const crypto = std.crypto;
const Aead = crypto.aead.chacha_poly.XChaCha20Poly1305;
const ks = @import("key_schedule.zig");
const Entropy = @import("handshake.zig").Entropy;
const wire = @import("wire.zig");

/// RFC 8446 section 4.6.1: seven days.
pub const max_lifetime_s = 604_800;

pub const Key = struct {
    /// Public: tells the server which key sealed a ticket.
    name: [16]u8,
    secret: [Aead.key_length]u8,

    pub fn generate(entropy: Entropy) Key {
        var k: Key = undefined;
        entropy.fill(&k.name);
        entropy.fill(&k.secret);
        return k;
    }

    pub fn wipe(k: *Key) void {
        crypto.secureZero(u8, &k.secret);
    }
};

/// The keys a server knows. `current` seals; every key opens. To rotate, build a new ring with
/// the old key in `previous` and give new connections a config that points at it.
pub const Keyring = struct {
    current: Key,
    previous: ?Key = null,
    lifetime_s: u32 = 7200,

    fn find(r: *const Keyring, name: []const u8) ?*const Key {
        if (std.mem.eql(u8, name, &r.current.name)) return &r.current;
        if (r.previous) |*p| if (std.mem.eql(u8, name, &p.name)) return p;
        return null;
    }
};

pub const State = struct {
    suite: ks.CipherSuite,
    psk: ks.Secret,
    issued_ms: u64,
    /// The SNI of the original handshake; empty when there was none.
    server_name: []const u8,
};

const format_version = 1;
const overhead = 16 + Aead.nonce_length + Aead.tag_length;
const max_plain = 1 + 2 + 8 + 1 + ks.max_hash_len + 1 + 255;
pub const max_ticket_len = overhead + max_plain;

pub fn seal(ring: *const Keyring, entropy: Entropy, state: State, out: *[max_ticket_len]u8) []const u8 {
    var plain: [max_plain]u8 = undefined;
    defer crypto.secureZero(u8, &plain);
    plain[0] = format_version;
    std.mem.writeInt(u16, plain[1..3], @backingInt(state.suite), .big);
    std.mem.writeInt(u64, plain[3..11], state.issued_ms, .big);
    plain[11] = state.psk.len;
    var n: usize = 12;
    @memcpy(plain[n..][0..state.psk.len], state.psk.slice());
    n += state.psk.len;
    plain[n] = @intCast(state.server_name.len);
    n += 1;
    @memcpy(plain[n..][0..state.server_name.len], state.server_name);
    n += state.server_name.len;

    const key = &ring.current;
    out[0..16].* = key.name;
    const nonce = out[16..][0..Aead.nonce_length];
    entropy.fill(nonce);
    const ct = out[16 + Aead.nonce_length ..][0..n];
    var tag: [Aead.tag_length]u8 = undefined;
    Aead.encrypt(ct, &tag, plain[0..n], &key.name, nonce.*, key.secret);
    out[16 + Aead.nonce_length + n ..][0..Aead.tag_length].* = tag;
    return out[0 .. overhead + n];
}

/// Open a ticket the client sent back. Null for anything not sealed by this ring, expired, or
/// dated in the future: the handshake then simply runs in full. `scratch` backs the returned
/// server_name; the caller wipes it.
pub fn open(ring: *const Keyring, now_ms: u64, ticket: []const u8, scratch: *[max_ticket_len]u8) ?State {
    if (ticket.len <= overhead or ticket.len > max_ticket_len) return null;
    const key = ring.find(ticket[0..16]) orelse return null;
    const nonce = ticket[16..][0..Aead.nonce_length].*;
    const ct = ticket[16 + Aead.nonce_length .. ticket.len - Aead.tag_length];
    const tag = ticket[ticket.len - Aead.tag_length ..][0..Aead.tag_length].*;
    const plain = scratch[0..ct.len];
    Aead.decrypt(plain, ct, tag, &key.name, nonce, key.secret) catch return null;

    var r = wire.Reader.init(plain);
    return parse(&r, ring.lifetime_s, now_ms) catch null;
}

fn parse(r: *wire.Reader, lifetime_s: u32, now_ms: u64) error{DecodeError}!?State {
    if (try r.int(u8) != format_version) return null;
    const suite = ks.CipherSuite.fromInt(try r.int(u16)) orelse return null;
    const issued = std.mem.readInt(u64, (try r.take(8))[0..8], .big);
    const psk = try r.vector(u8);
    const name = try r.vector(u8);
    try r.finish();
    if (psk.len != suite.hash().len()) return null;
    if (now_ms < issued or now_ms - issued > @as(u64, @min(lifetime_s, max_lifetime_s)) * 1000) return null;
    return .{ .suite = suite, .psk = .fromSlice(psk), .issued_ms = issued, .server_name = name };
}
