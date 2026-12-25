//! TLS 1.3 record protection (RFC 8446 section 5) over std.crypto's AEADs.

const std = @import("std");
const crypto = std.crypto;
const ks = @import("key_schedule.zig");
const Aes128Gcm = crypto.aead.aes_gcm.Aes128Gcm;
const Aes256Gcm = crypto.aead.aes_gcm.Aes256Gcm;
const ChaCha20Poly1305 = crypto.aead.chacha_poly.ChaCha20Poly1305;

pub const header_len = 5;
pub const tag_len = 16;
pub const max_plaintext = 1 << 14;
/// TLSInnerPlaintext expansion bound: RFC 8446 section 5.2.
pub const max_ciphertext = max_plaintext + 256;
pub const max_record = header_len + max_ciphertext;

pub const ContentType = enum(u8) {
    change_cipher_spec = 20,
    alert = 21,
    handshake = 22,
    application_data = 23,
    _,
};

/// One direction's key, IV and record counter.
pub const Protector = struct {
    suite: ks.CipherSuite,
    key: [32]u8,
    iv: [12]u8,
    seq: u64 = 0,

    pub fn init(suite: ks.CipherSuite, secret: []const u8) Protector {
        var p: Protector = .{ .suite = suite, .key = @splat(0), .iv = undefined };
        ks.expandLabel(suite.hash(), secret, "key", "", p.key[0..suite.keyLen()]);
        ks.expandLabel(suite.hash(), secret, "iv", "", &p.iv);
        return p;
    }

    pub fn wipe(p: *Protector) void {
        crypto.secureZero(u8, &p.key);
        crypto.secureZero(u8, &p.iv);
    }

    fn nonce(p: *const Protector) [12]u8 {
        var n = p.iv;
        var s: [8]u8 = undefined;
        std.mem.writeInt(u64, &s, p.seq, .big);
        for (n[4..], s) |*a, b| a.* ^= b;
        return n;
    }

    /// Bytes `seal` writes for `n` bytes of plaintext.
    pub fn sealedLen(n: usize) usize {
        return header_len + n + 1 + tag_len;
    }

    /// Write one whole record to `out`, which must hold `sealedLen(plain.len)`.
    pub fn seal(p: *Protector, kind: ContentType, plain: []const u8, out: []u8) usize {
        std.debug.assert(plain.len <= max_plaintext);
        const total = sealedLen(plain.len);
        const inner = plain.len + 1;
        out[0..3].* = .{ @backingInt(ContentType.application_data), 0x03, 0x03 };
        std.mem.writeInt(u16, out[3..5], @intCast(inner + tag_len), .big);
        const body = out[header_len..][0..inner];
        @memcpy(body[0..plain.len], plain);
        body[plain.len] = @backingInt(kind);
        const tag = out[header_len + inner ..][0..tag_len];
        const n = p.nonce();
        switch (p.suite) {
            .aes_128_gcm_sha256 => Aes128Gcm.encrypt(body, tag, body, out[0..header_len], n, p.key[0..16].*),
            .aes_256_gcm_sha384 => Aes256Gcm.encrypt(body, tag, body, out[0..header_len], n, p.key),
            .chacha20_poly1305_sha256 => ChaCha20Poly1305.encrypt(body, tag, body, out[0..header_len], n, p.key),
        }
        p.seq += 1; // rekeying (see Connection) keeps this far from wrapping
        return total;
    }

    pub const Inner = struct { kind: ContentType, data: []u8 };
    pub const OpenError = error{ BadRecordMac, UnexpectedMessage, RecordOverflow };

    /// Decrypt a record's body in place. On BadRecordMac the counter does not move and the body
    /// is destroyed.
    pub fn open(p: *Protector, header: *const [header_len]u8, body: []u8) OpenError!Inner {
        if (body.len < tag_len) return error.BadRecordMac;
        const ct = body[0 .. body.len - tag_len];
        const tag = body[body.len - tag_len ..][0..tag_len].*;
        const n = p.nonce();
        (switch (p.suite) {
            .aes_128_gcm_sha256 => Aes128Gcm.decrypt(ct, ct, tag, header, n, p.key[0..16].*),
            .aes_256_gcm_sha384 => Aes256Gcm.decrypt(ct, ct, tag, header, n, p.key),
            .chacha20_poly1305_sha256 => ChaCha20Poly1305.decrypt(ct, ct, tag, header, n, p.key),
        }) catch return error.BadRecordMac;
        p.seq += 1;
        // RFC 8446 section 5.4: content, type and padding together.
        if (ct.len > max_plaintext + 1) return error.RecordOverflow;
        var end = ct.len;
        while (end != 0 and ct[end - 1] == 0) end -= 1; // padding
        if (end == 0) return error.UnexpectedMessage; // no content type at all
        return .{ .kind = @fromBackingInt(@intCast(ct[end - 1])), .data = ct[0 .. end - 1] };
    }
};
