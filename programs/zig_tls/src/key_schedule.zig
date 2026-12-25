//! RFC 8446 section 7: the HKDF key schedule, for the two hashes TLS 1.3 uses. Everything is
//! composed from std.crypto (SHA-2, HMAC, HKDF); no primitive is implemented here.

const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const Sha384 = crypto.hash.sha2.Sha384;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const HmacSha384 = crypto.auth.hmac.sha2.HmacSha384;
const HkdfSha256 = crypto.kdf.hkdf.Hkdf(HmacSha256);
const HkdfSha384 = crypto.kdf.hkdf.Hkdf(HmacSha384);

pub const max_hash_len = 48;

pub const CipherSuite = enum(u16) {
    aes_128_gcm_sha256 = 0x1301,
    aes_256_gcm_sha384 = 0x1302,
    chacha20_poly1305_sha256 = 0x1303,

    pub fn hash(s: CipherSuite) Hash {
        return switch (s) {
            .aes_256_gcm_sha384 => .sha384,
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => .sha256,
        };
    }

    pub fn keyLen(s: CipherSuite) usize {
        return switch (s) {
            .aes_128_gcm_sha256 => 16,
            .aes_256_gcm_sha384, .chacha20_poly1305_sha256 => 32,
        };
    }

    pub fn fromInt(v: u16) ?CipherSuite {
        return switch (v) {
            0x1301 => .aes_128_gcm_sha256,
            0x1302 => .aes_256_gcm_sha384,
            0x1303 => .chacha20_poly1305_sha256,
            else => null,
        };
    }
};

pub const Hash = enum {
    sha256,
    sha384,

    pub fn len(h: Hash) usize {
        return switch (h) {
            .sha256 => 32,
            .sha384 => 48,
        };
    }

    pub fn digest(h: Hash, bytes: []const u8) Secret {
        var t = Transcript.init(h);
        t.update(bytes);
        return t.peek();
    }
};

/// Up to 48 bytes of hash-sized output: a secret, a transcript hash or a MAC.
pub const Secret = struct {
    buf: [max_hash_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(s: *const Secret) []const u8 {
        return s.buf[0..s.len];
    }

    pub fn fromSlice(b: []const u8) Secret {
        var s: Secret = .{ .len = @intCast(b.len) };
        @memcpy(s.buf[0..b.len], b);
        return s;
    }

    pub fn wipe(s: *Secret) void {
        crypto.secureZero(u8, &s.buf);
        s.len = 0;
    }

    /// Constant-time in the contents; the lengths are public.
    pub fn eql(s: *const Secret, other: []const u8) bool {
        if (other.len != s.len) return false;
        var o: [max_hash_len]u8 = @splat(0);
        @memcpy(o[0..other.len], other);
        return crypto.timing_safe.eql([max_hash_len]u8, s.buf, o);
    }
};

/// The running hash of the handshake messages.
pub const Transcript = union(Hash) {
    sha256: Sha256,
    sha384: Sha384,

    pub fn init(h: Hash) Transcript {
        return switch (h) {
            .sha256 => .{ .sha256 = Sha256.init(.{}) },
            .sha384 => .{ .sha384 = Sha384.init(.{}) },
        };
    }

    pub fn update(t: *Transcript, bytes: []const u8) void {
        switch (t.*) {
            inline else => |*h| h.update(bytes),
        }
    }

    /// The hash of everything so far; the transcript carries on.
    pub fn peek(t: *const Transcript) Secret {
        var copy = t.*;
        var out: Secret = .{};
        switch (copy) {
            inline else => |*h| {
                const n = @TypeOf(h.*).digest_length;
                h.final(out.buf[0..n]);
                out.len = n;
            },
        }
        return out;
    }

    /// RFC 8446 section 4.4.1: after a HelloRetryRequest the first ClientHello is replaced by a
    /// synthetic message_hash message.
    pub fn initRetry(h: Hash, first_hello: []const u8) Transcript {
        const d = h.digest(first_hello);
        var t = init(h);
        t.update(&.{ 254, 0, 0, d.len });
        t.update(d.slice());
        return t;
    }
};

fn extract(h: Hash, salt: []const u8, ikm: []const u8) Secret {
    var out: Secret = .{ .len = @intCast(h.len()) };
    switch (h) {
        .sha256 => out.buf[0..32].* = HkdfSha256.extract(salt, ikm),
        .sha384 => out.buf[0..48].* = HkdfSha384.extract(salt, ikm),
    }
    return out;
}

pub fn hmac(h: Hash, key: []const u8, msg: []const u8) Secret {
    var out: Secret = .{ .len = @intCast(h.len()) };
    switch (h) {
        .sha256 => HmacSha256.create(out.buf[0..32], msg, key),
        .sha384 => HmacSha384.create(out.buf[0..48], msg, key),
    }
    return out;
}

/// HKDF-Expand-Label (RFC 8446 section 7.1). `label` is without the "tls13 " prefix; QUIC's
/// "quic key", "quic iv", "quic hp" and "quic ku" go through here too. `secret` must be
/// `h.len()` bytes, `label` at most 249, `context` at most 255 and `out` at most 255 hashes.
pub fn expandLabel(h: Hash, secret: []const u8, label: []const u8, context: []const u8, out: []u8) void {
    const prefix = "tls13 ";
    std.debug.assert(secret.len == h.len());
    std.debug.assert(label.len <= 255 - prefix.len and context.len <= 255 and out.len <= 255 * h.len());
    var info: [2 + 1 + 255 + 1 + 255]u8 = undefined;
    std.mem.writeInt(u16, info[0..2], @intCast(out.len), .big);
    info[2] = @intCast(prefix.len + label.len);
    var n: usize = 3;
    for ([_][]const u8{ prefix, label }) |part| {
        @memcpy(info[n..][0..part.len], part);
        n += part.len;
    }
    info[n] = @intCast(context.len);
    n += 1;
    @memcpy(info[n..][0..context.len], context);
    n += context.len;
    switch (h) {
        .sha256 => HkdfSha256.expand(out, info[0..n], secret[0..32].*),
        .sha384 => HkdfSha384.expand(out, info[0..n], secret[0..48].*),
    }
}

/// Derive-Secret with the transcript hash already computed.
pub fn deriveSecret(h: Hash, secret: []const u8, label: []const u8, transcript_hash: []const u8) Secret {
    var out: Secret = .{ .len = @intCast(h.len()) };
    expandLabel(h, secret, label, transcript_hash, out.buf[0..h.len()]);
    return out;
}

/// The ladder early -> handshake -> master. `current` is the secret of the rung stood on.
pub const KeySchedule = struct {
    hash: Hash,
    current: Secret,

    pub fn init(h: Hash, psk: ?[]const u8) KeySchedule {
        const zeros: [max_hash_len]u8 = @splat(0);
        return .{ .hash = h, .current = extract(h, &.{}, psk orelse zeros[0..h.len()]) };
    }

    pub fn derive(ks: *const KeySchedule, label: []const u8, transcript_hash: []const u8) Secret {
        return deriveSecret(ks.hash, ks.current.slice(), label, transcript_hash);
    }

    /// Step up one rung, mixing in the (EC)DHE secret or, for the master secret, zeros.
    pub fn advance(ks: *KeySchedule, ikm: ?[]const u8) void {
        const zeros: [max_hash_len]u8 = @splat(0);
        const empty = ks.hash.digest("");
        var salt = ks.derive("derived", empty.slice());
        defer salt.wipe();
        ks.current = extract(ks.hash, salt.slice(), ikm orelse zeros[0..ks.hash.len()]);
    }

    pub fn wipe(ks: *KeySchedule) void {
        ks.current.wipe();
    }
};

/// The Finished MAC (RFC 8446 section 4.4.4), also used for PSK binders.
pub fn finishedMac(h: Hash, base_key: []const u8, transcript_hash: []const u8) Secret {
    var key = deriveSecret(h, base_key, "finished", "");
    defer key.wipe();
    return hmac(h, key.slice(), transcript_hash);
}

/// The next application traffic secret after a KeyUpdate (RFC 8446 section 7.2).
pub fn nextTrafficSecret(h: Hash, secret: []const u8) Secret {
    return deriveSecret(h, secret, "traffic upd", "");
}

/// Keying material for the application (RFC 8446 section 7.5) from the exporter master secret.
pub fn exportKeyingMaterial(h: Hash, exporter_master: []const u8, label: []const u8, context: []const u8, out: []u8) error{InvalidLength}!void {
    if (label.len > 249 or out.len > 255 * h.len()) return error.InvalidLength;
    const empty = h.digest("");
    var secret = deriveSecret(h, exporter_master, label, empty.slice());
    defer secret.wipe();
    const ctx = h.digest(context);
    expandLabel(h, secret.slice(), "exporter", ctx.slice(), out);
}

/// The PSK a NewSessionTicket stands for (RFC 8446 section 4.6.1).
pub fn resumptionPsk(h: Hash, resumption_master: []const u8, nonce: []const u8) Secret {
    return deriveSecret(h, resumption_master, "resumption", nonce);
}
