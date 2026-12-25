//! QUIC packet protection (RFC 9001 section 5): keys from TLS secrets, header protection, AEAD
//! sealing and opening, key update secrets and the Retry integrity tag. Every primitive is
//! std.crypto's.
const std = @import("std");
const crypto = std.crypto;
const packet = @import("packet.zig");
const wire = @import("wire.zig");

pub const tag_len = 16;
pub const sample_len = 16;
pub const max_secret_len = 48;

const Aes128Gcm = crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = crypto.aead.aes_gcm.Aes256Gcm;
const ChaCha20Poly1305 = crypto.aead.chacha_poly.ChaCha20Poly1305;
const HkdfSha256 = crypto.kdf.hkdf.HkdfSha256;
const HkdfSha384 = crypto.kdf.hkdf.Hkdf(crypto.auth.hmac.sha2.HmacSha384);

pub const Suite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    aes_256_gcm_sha384 = 0x1302,
    chacha20_poly1305_sha256 = 0x1303,

    pub fn keyLen(s: Suite) usize {
        return if (s == .aes_128_gcm_sha256) 16 else 32;
    }

    pub fn hashLen(s: Suite) usize {
        return if (s == .aes_256_gcm_sha384) 48 else 32;
    }

    /// Packets one key may protect (RFC 9001 section 6.6).
    pub fn confidentialityLimit(s: Suite) u64 {
        return switch (s) {
            .aes_128_gcm_sha256, .aes_256_gcm_sha384 => 1 << 23,
            // Larger than the number of packets a connection can send.
            .chacha20_poly1305_sha256 => 1 << 62,
        };
    }

    /// Failed openings, over all keys of a connection, after which it must close.
    pub fn integrityLimit(s: Suite) u64 {
        return switch (s) {
            .aes_128_gcm_sha256, .aes_256_gcm_sha384 => 1 << 52,
            .chacha20_poly1305_sha256 => 1 << 36,
        };
    }
};

/// A TLS traffic secret; `len` is the suite's hash length.
pub const Secret = struct {
    buf: [max_secret_len]u8,
    len: u8,

    pub fn from(b: []const u8) Secret {
        var s: Secret = .{ .buf = @splat(0), .len = @intCast(b.len) };
        @memcpy(s.buf[0..b.len], b);
        return s;
    }

    pub fn slice(s: *const Secret) []const u8 {
        return s.buf[0..s.len];
    }

    pub fn wipe(s: *Secret) void {
        crypto.secureZero(u8, &s.buf);
    }
};

const max_label_len = 16;

/// HKDF-Expand-Label (RFC 8446 section 7.1) with an empty context. `label` is one of this
/// library's own, at most `max_label_len` bytes.
pub fn expandLabel(suite: Suite, secret: []const u8, label: []const u8, out: []u8) void {
    const prefix = "tls13 ";
    // uint16 length, opaque label<7..255>, opaque context<0..255> (empty).
    var info: [2 + 1 + prefix.len + max_label_len + 1]u8 = @splat(0);
    const label_len = prefix.len + label.len;
    std.mem.writeInt(u16, info[0..2], @intCast(out.len), .big);
    info[2] = @intCast(label_len);
    @memcpy(info[3..][0..prefix.len], prefix);
    @memcpy(info[3 + prefix.len ..][0..label.len], label);
    const hkdf_label = info[0 .. 3 + label_len + 1];
    switch (suite) {
        .aes_256_gcm_sha384 => HkdfSha384.expand(out, hkdf_label, secret[0..48].*),
        else => HkdfSha256.expand(out, hkdf_label, secret[0..32].*),
    }
}

/// The header protection key, which a key update leaves alone (RFC 9001 section 6.1).
pub const HeaderKey = struct {
    suite: Suite,
    key: [32]u8,

    pub fn derive(suite: Suite, secret: *const Secret) HeaderKey {
        var k: HeaderKey = .{ .suite = suite, .key = @splat(0) };
        expandLabel(suite, secret.slice(), "quic hp", k.key[0..suite.keyLen()]);
        return k;
    }

    /// Section 5.4.3 and 5.4.4.
    pub fn mask(k: *const HeaderKey, sample: [sample_len]u8) [5]u8 {
        switch (k.suite) {
            .aes_128_gcm_sha256 => {
                var out: [16]u8 = undefined;
                crypto.core.aes.Aes128.initEnc(k.key[0..16].*).encrypt(&out, &sample);
                return out[0..5].*;
            },
            .aes_256_gcm_sha384 => {
                var out: [16]u8 = undefined;
                crypto.core.aes.Aes256.initEnc(k.key).encrypt(&out, &sample);
                return out[0..5].*;
            },
            .chacha20_poly1305_sha256 => {
                var out: [5]u8 = @splat(0);
                const counter = std.mem.readInt(u32, sample[0..4], .little);
                crypto.stream.chacha.ChaCha20IETF.xor(&out, &out, counter, k.key, sample[4..16].*);
                return out;
            },
        }
    }

    pub fn wipe(k: *HeaderKey) void {
        crypto.secureZero(u8, &k.key);
    }
};

/// The AEAD key and IV of one direction in one key phase.
pub const PacketKey = struct {
    suite: Suite,
    key: [32]u8,
    iv: [12]u8,

    pub fn derive(suite: Suite, secret: *const Secret) PacketKey {
        var k: PacketKey = .{ .suite = suite, .key = @splat(0), .iv = undefined };
        expandLabel(suite, secret.slice(), "quic key", k.key[0..suite.keyLen()]);
        expandLabel(suite, secret.slice(), "quic iv", &k.iv);
        return k;
    }

    fn nonce(k: *const PacketKey, pn: u64) [12]u8 {
        var n = k.iv;
        var be: [8]u8 = undefined;
        std.mem.writeInt(u64, &be, pn, .big);
        for (n[4..], be) |*a, b| a.* ^= b;
        return n;
    }

    /// Encrypt `buf[header_len..][0..payload_len]` in place and append the tag.
    pub fn seal(k: *const PacketKey, pn: u64, buf: []u8, header_len: usize, payload_len: usize) void {
        const ad = buf[0..header_len];
        const m = buf[header_len..][0..payload_len];
        const tag = buf[header_len + payload_len ..][0..tag_len];
        const n = k.nonce(pn);
        switch (k.suite) {
            .aes_128_gcm_sha256 => Aes128Gcm.encrypt(m, tag, m, ad, n, k.key[0..16].*),
            .aes_256_gcm_sha384 => Aes256Gcm.encrypt(m, tag, m, ad, n, k.key),
            .chacha20_poly1305_sha256 => ChaCha20Poly1305.encrypt(m, tag, m, ad, n, k.key),
        }
    }

    /// Authenticate and decrypt in place; returns the plaintext payload. After an error the
    /// ciphertext bytes are unspecified, the trailing tag is untouched.
    pub fn open(k: *const PacketKey, pn: u64, buf: []u8, header_len: usize) error{AuthenticationFailed}![]u8 {
        if (buf.len < header_len + tag_len) return error.AuthenticationFailed;
        const ad = buf[0..header_len];
        const m = buf[header_len .. buf.len - tag_len];
        const tag = buf[buf.len - tag_len ..][0..tag_len].*;
        const n = k.nonce(pn);
        switch (k.suite) {
            .aes_128_gcm_sha256 => try Aes128Gcm.decrypt(m, m, tag, ad, n, k.key[0..16].*),
            .aes_256_gcm_sha384 => try Aes256Gcm.decrypt(m, m, tag, ad, n, k.key),
            .chacha20_poly1305_sha256 => try ChaCha20Poly1305.decrypt(m, m, tag, ad, n, k.key),
        }
        return m;
    }

    pub fn wipe(k: *PacketKey) void {
        crypto.secureZero(u8, &k.key);
        crypto.secureZero(u8, &k.iv);
    }
};

/// Both keys of one direction at one encryption level.
pub const Keys = struct {
    packet: PacketKey,
    header: HeaderKey,

    pub fn derive(suite: Suite, secret: *const Secret) Keys {
        return .{ .packet = .derive(suite, secret), .header = .derive(suite, secret) };
    }

    pub fn wipe(k: *Keys) void {
        k.packet.wipe();
        k.header.wipe();
    }
};

/// The secret after a key update (section 6.1).
pub fn nextSecret(suite: Suite, secret: *const Secret) Secret {
    var next: Secret = .{ .buf = @splat(0), .len = secret.len };
    expandLabel(suite, secret.slice(), "quic ku", next.buf[0..secret.len]);
    return next;
}

const initial_salt = [_]u8{
    0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17,
    0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a,
};

pub const InitialSecrets = struct { client: Secret, server: Secret };

/// Initial secrets from the client's first Destination Connection ID (section 5.2).
pub fn initialSecrets(dcid: []const u8) InitialSecrets {
    const prk = HkdfSha256.extract(&initial_salt, dcid);
    var s: InitialSecrets = .{
        .client = .{ .buf = @splat(0), .len = 32 },
        .server = .{ .buf = @splat(0), .len = 32 },
    };
    expandLabel(.aes_128_gcm_sha256, &prk, "client in", s.client.buf[0..32]);
    expandLabel(.aes_128_gcm_sha256, &prk, "server in", s.server.buf[0..32]);
    return s;
}

/// What removing header protection reveals.
pub const Unmasked = struct {
    first: u8,
    pn_len: u3,
    truncated_pn: u32,
};

/// Remove header protection in place (section 5.4). `pkt` is exactly one packet and holds at
/// least `packet.min_protected_len` bytes from `pn_offset`, which `packet.parse` checked.
pub fn unmask(key: *const HeaderKey, pkt: []u8, pn_offset: usize) Unmasked {
    const mask = key.mask(pkt[pn_offset + 4 ..][0..sample_len].*);
    pkt[0] ^= mask[0] & firstByteBits(pkt[0]);
    const pn_len: u3 = @as(u3, @as(u2, @truncate(pkt[0]))) + 1;
    var pn: u32 = 0;
    for (pkt[pn_offset..][0..pn_len], mask[1..][0..pn_len]) |*b, m| {
        b.* ^= m;
        pn = (pn << 8) | b.*;
    }
    return .{ .first = pkt[0], .pn_len = pn_len, .truncated_pn = pn };
}

/// Seal a packet whose header and plaintext payload are in `buf` and apply header protection.
/// Returns the packet length. The payload must be long enough to be sampled: pn_len plus
/// payload_len at least 4 (section 5.4.2).
pub fn protect(keys: *const Keys, pn: u64, buf: []u8, pn_offset: usize, pn_len: u3, payload_len: usize) usize {
    std.debug.assert(pn_len + payload_len >= 4);
    const header_len = pn_offset + pn_len;
    keys.packet.seal(pn, buf, header_len, payload_len);
    const mask = keys.header.mask(buf[pn_offset + 4 ..][0..sample_len].*);
    buf[0] ^= mask[0] & firstByteBits(buf[0]);
    for (buf[pn_offset..][0..pn_len], mask[1..][0..pn_len]) |*b, m| b.* ^= m;
    return header_len + payload_len + tag_len;
}

fn firstByteBits(first: u8) u8 {
    return if (first & 0x80 != 0) 0x0f else 0x1f;
}

const retry_key = [16]u8{ 0xbe, 0x0c, 0x69, 0x0b, 0x9f, 0x66, 0x57, 0x5a, 0x1d, 0x76, 0x6b, 0x54, 0xe3, 0x68, 0xc8, 0x4e };
const retry_nonce = [12]u8{ 0x46, 0x15, 0x99, 0xd3, 0x5d, 0x63, 0x2b, 0xf2, 0x23, 0x98, 0x25, 0xbb };
const max_retry = 1 + 20 + 1500;

/// The Retry Integrity Tag (section 5.8) over a Retry packet without its tag. Null when the
/// packet is larger than any this library sends or accepts.
pub fn retryTag(odcid: []const u8, retry_without_tag: []const u8) ?[tag_len]u8 {
    var buf: [max_retry]u8 = undefined;
    var w: wire.Writer = .init(&buf);
    w.byte(@intCast(odcid.len)) catch return null;
    w.bytes(odcid) catch return null;
    w.bytes(retry_without_tag) catch return null;
    var tag: [tag_len]u8 = undefined;
    Aes128Gcm.encrypt(&.{}, &tag, &.{}, w.written(), retry_nonce, retry_key);
    return tag;
}

/// Whether a received Retry packet was made by someone who saw our Initial.
pub fn retryValid(odcid: []const u8, retry: []const u8) bool {
    if (retry.len < tag_len) return false;
    const want = retryTag(odcid, retry[0 .. retry.len - tag_len]) orelse return false;
    return crypto.timing_safe.eql([tag_len]u8, want, retry[retry.len - tag_len ..][0..tag_len].*);
}

/// Write a complete Retry packet answering an Initial sent to `odcid`.
pub fn writeRetry(w: *wire.Writer, odcid: []const u8, dcid: packet.ConnId, scid: packet.ConnId, token: []const u8) wire.WriteError!void {
    const start = w.pos;
    try w.byte(0xf0);
    try w.int(u32, packet.version_1);
    try w.byte(dcid.len);
    try w.bytes(dcid.slice());
    try w.byte(scid.len);
    try w.bytes(scid.slice());
    try w.bytes(token);
    const tag = retryTag(odcid, w.buf[start..w.pos]) orelse return error.NoSpace;
    try w.bytes(&tag);
}
