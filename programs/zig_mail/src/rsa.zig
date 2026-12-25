//! RSASSA-PKCS1-v1_5 with SHA-256 (RFC 8017 section 8.2), which is what DKIM uses. All
//! arithmetic is std.crypto.ff's: the private exponent goes through its constant-time power.

const std = @import("std");
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;

const max_bits = 4096;
const max_len = max_bits / 8;
const Modulus = crypto.ff.Modulus(max_bits);
const Fe = Modulus.Fe;

comptime {
    // Without them ff branches on the bits of the private exponent.
    if (std.options.side_channels_mitigations == .none) @compileError("zig_mail signs with RSA: side_channels_mitigations must not be .none");
}

pub const KeyError = error{BadKey};

const digest_info = "\x30\x31\x30\x0d\x06\x09\x60\x86\x48\x01\x65\x03\x04\x02\x01\x05\x00\x04\x20";
const oid_rsa = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";

pub const PublicKey = struct {
    n: Modulus,
    len: usize,
    bits: usize,
    e: [4]u8,

    fn init(n: []const u8, e: []const u8) KeyError!PublicKey {
        const modulus = try positive(n);
        const exponent = try positive(e);
        if (modulus.len < 64 or modulus.len > max_len or modulus[modulus.len - 1] & 1 == 0) return error.BadKey;
        if (exponent.len > 4 or exponent[exponent.len - 1] & 1 == 0 or exponent.len == 1 and exponent[0] == 1) return error.BadKey;
        var k: PublicKey = .{ .n = Modulus.fromBytes(modulus, .big) catch return error.BadKey, .len = modulus.len, .bits = modulus.len * 8 - @clz(modulus[0]), .e = @splat(0) };
        @memcpy(k.e[4 - exponent.len ..], exponent);
        return k;
    }

    /// DER, either SubjectPublicKeyInfo or, as RFC 6376 has it, RSAPublicKey alone.
    pub fn fromDer(der: []const u8) KeyError!PublicKey {
        var outer: Der = .{ .s = der };
        var in: Der = .{ .s = try outer.element(0x30) };
        if (outer.i != der.len) return error.BadKey;
        if (in.i < in.s.len and in.s[in.i] == 0x30) {
            var algorithm: Der = .{ .s = try in.element(0x30) };
            if (!std.mem.eql(u8, try algorithm.element(0x06), oid_rsa)) return error.BadKey;
            const bits = try in.element(0x03);
            if (in.i != in.s.len or bits.len == 0 or bits[0] != 0) return error.BadKey;
            outer = .{ .s = bits[1..] };
            in = .{ .s = try outer.element(0x30) };
            if (outer.i != outer.s.len) return error.BadKey;
        }
        const n = try in.element(0x02);
        const e = try in.element(0x02);
        if (in.i != in.s.len) return error.BadKey;
        return init(n, e);
    }

    pub fn verify(k: *const PublicKey, digest: *const [32]u8, signature: []const u8) bool {
        if (signature.len != k.len) return false;
        const s = Fe.fromBytes(k.n, signature, .big) catch return false;
        const m = k.n.powWithEncodedPublicExponent(s, &k.e, .big) catch return false;
        var got: [Fe.encoded_bytes]u8 = undefined;
        m.toBytes(&got, .big) catch return false;
        var want: [max_len]u8 = undefined;
        const em = encode(want[0..k.len], digest) catch return false;
        // zig-lens-ignore: EQL-FOR-SECRETS both sides follow from the public key and the signature
        return std.mem.eql(u8, em, got[got.len - k.len ..]) and std.mem.allEqual(u8, got[0 .. got.len - k.len], 0);
    }
};

/// 0x00 0x01 0xff... 0x00 DigestInfo hash
fn encode(em: []u8, digest: *const [32]u8) KeyError![]const u8 {
    const tail = digest_info.len + digest.len;
    if (em.len < tail + 11) return error.BadKey;
    @memset(em, 0xff);
    em[0] = 0;
    em[1] = 1;
    em[em.len - tail - 1] = 0;
    @memcpy(em[em.len - tail ..][0..digest_info.len], digest_info);
    @memcpy(em[em.len - digest.len ..], digest);
    return em;
}

/// Holds no pointers. Wipe it with `wipe`.
pub const PrivateKey = struct {
    public: PublicKey,
    /// Big endian, with zeros in front to the length of the modulus.
    d: [max_len]u8,

    /// `BEGIN PRIVATE KEY` (PKCS#8) or `BEGIN RSA PRIVATE KEY` (PKCS#1). At least 1024 bits.
    pub fn fromPem(pem: []const u8) KeyError!PrivateKey {
        var buf: [4096]u8 = undefined;
        defer crypto.secureZero(u8, &buf);
        if (pemBody(pem, "RSA PRIVATE KEY", &buf)) |der| return fromPkcs1(der) else |_| {}
        const der = try pemBody(pem, "PRIVATE KEY", &buf);
        var outer: Der = .{ .s = der };
        var in: Der = .{ .s = try outer.element(0x30) };
        _ = try in.element(0x02);
        var algorithm: Der = .{ .s = try in.element(0x30) };
        if (!std.mem.eql(u8, try algorithm.element(0x06), oid_rsa)) return error.BadKey;
        return fromPkcs1(try in.element(0x04));
    }

    fn fromPkcs1(der: []const u8) KeyError!PrivateKey {
        var outer: Der = .{ .s = der };
        var in: Der = .{ .s = try outer.element(0x30) };
        if (!std.mem.eql(u8, try in.element(0x02), &.{0})) return error.BadKey;
        const n = try in.element(0x02);
        const e = try in.element(0x02);
        const d = try positive(try in.element(0x02));
        var k: PrivateKey = .{ .public = try .init(n, e), .d = @splat(0) };
        if (k.public.bits < 1024 or d.len > k.public.len) return error.BadKey;
        @memcpy(k.d[k.public.len - d.len ..][0..d.len], d);
        return k;
    }

    /// Writes the signature and returns it. The result is checked with the public key before it
    /// gets out: a signature made wrong by a fault gives the key away.
    pub fn sign(k: *const PrivateKey, digest: *const [32]u8, out: *[max_len]u8) KeyError![]const u8 {
        const len = k.public.len;
        var em: [max_len]u8 = undefined;
        const m = Fe.fromBytes(k.public.n, try encode(em[0..len], digest), .big) catch return error.BadKey;
        const s = k.public.n.powWithEncodedExponent(m, k.d[0..len], .big) catch return error.BadKey;
        var full: [Fe.encoded_bytes]u8 = undefined;
        s.toBytes(&full, .big) catch return error.BadKey;
        const signature = full[full.len - len ..];
        if (!k.public.verify(digest, signature)) return error.BadKey;
        @memcpy(out[0..len], signature);
        return out[0..len];
    }

    pub fn wipe(k: *PrivateKey) void {
        crypto.secureZero(u8, &k.d);
    }
};

/// The base64 between the lines of one PEM block, decoded into `buf`.
pub fn pemBody(pem: []const u8, comptime label: []const u8, buf: []u8) KeyError![]const u8 {
    const head = "-----BEGIN " ++ label ++ "-----";
    const start = (std.mem.indexOf(u8, pem, head) orelse return error.BadKey) + head.len;
    const end = std.mem.indexOfPos(u8, pem, start, "-----END " ++ label ++ "-----") orelse return error.BadKey;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    return buf[0 .. decoder.decode(buf, pem[start..end]) catch return error.BadKey];
}

/// An INTEGER's bytes without the zero in front. Negative and zero are errors.
fn positive(s: []const u8) KeyError![]const u8 {
    if (s.len == 0 or s[0] & 0x80 != 0) return error.BadKey;
    const v = std.mem.trimStart(u8, s, &.{0});
    return if (v.len == 0) error.BadKey else v;
}

/// Just enough DER for keys: definite lengths of at most two bytes.
const Der = struct {
    s: []const u8,
    i: usize = 0,

    fn element(d: *Der, tag: u8) KeyError![]const u8 {
        const rest = d.s[d.i..];
        if (rest.len < 2 or rest[0] != tag) return error.BadKey;
        var head: usize = 2;
        var len: usize = rest[1];
        if (len >= 0x80) {
            const n = len - 0x80;
            if (n == 0 or n > 2 or rest.len < 2 + n) return error.BadKey;
            len = 0;
            for (rest[2..][0..n]) |b| len = len << 8 | b;
            head += n;
        }
        if (len > rest.len - head) return error.BadKey;
        d.i += head + len;
        return rest[head..][0..len];
    }
};

pub fn sha256(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(bytes, &out, .{});
    return out;
}

test "paddings that are not the one" {
    const t = std.testing;
    const k = try PrivateKey.fromPem(@embedFile("rfc_auth.txt")); // RFC 8463 appendix A
    const digest = sha256("x");
    var buf: [max_len]u8 = undefined;
    const good = try k.sign(&digest, &buf);
    const len = k.public.len;
    try t.expect(k.public.verify(&digest, good));
    try t.expect(!k.public.verify(&sha256("y"), good));
    try t.expect(!k.public.verify(&digest, good[0 .. len - 1]) and !k.public.verify(&digest, good[1..]) and !k.public.verify(&digest, ""));
    var longer: [max_len + 1]u8 = @splat(0);
    @memcpy(longer[1..][0..len], good);
    try t.expect(!k.public.verify(&digest, longer[0 .. len + 1]));
    // The signature of this text starts with a zero, which may not be left out.
    const zero = sha256("193");
    const s = try k.sign(&zero, &buf);
    try t.expectEqual(0, s[0]);
    try t.expect(k.public.verify(&zero, s) and !k.public.verify(&zero, s[1..]));

    var other = k;
    other.d[len - 1] ^= 2;
    try t.expectError(error.BadKey, other.sign(&digest, &buf));

    var em: [max_len]u8 = undefined;
    _ = try encode(em[0..len], &digest);
    const start = len - 32 - digest_info.len; // of DigestInfo
    for (0..6) |case| {
        var bad = em;
        switch (case) {
            0 => bad[1] = 2,
            1 => bad[5] = 0xfe,
            2 => bad[start - 1] = 1,
            3 => bad[start + 18] = 31,
            4 => { // Bleichenbacher 2006: short padding, the hash early, anything behind it
                std.mem.copyForwards(u8, bad[11..], em[start - 1 .. len]);
                @memset(bad[11 + len - start + 1 .. len], 7);
            },
            else => bad[0] = 0, // unchanged: the way these are made is right
        }
        const m = try Fe.fromBytes(k.public.n, bad[0..len], .big);
        var full: [Fe.encoded_bytes]u8 = undefined;
        try (try k.public.n.powWithEncodedExponent(m, k.d[0..len], .big)).toBytes(&full, .big);
        try t.expectEqual(case == 5, k.public.verify(&digest, full[full.len - len ..]));
    }
}

test "keys that are none" {
    const t = std.testing;
    // 1024 bits with e = 1, e = 2, n even; 1016 bits; 512 bits are read, for others to judge.
    var n: [130]u8 = @splat(0xff);
    n[0] = 0;
    try t.expectEqual(1024, (try PublicKey.init(n[0..129], &.{3})).bits);
    for ([_][]const u8{ &.{1}, &.{2}, &.{}, &.{0}, &.{0x83}, &.{ 1, 0, 0, 0, 1 } }) |e| try t.expectError(error.BadKey, PublicKey.init(n[0..129], e));
    n[128] = 0xfe;
    try t.expectError(error.BadKey, PublicKey.init(n[0..129], &.{3}));
    try t.expectError(error.BadKey, PublicKey.init(n[0..60], &.{3}));
    // RSAPublicKey: n = 2^512 - 1, e = 3, then a length that lies and a byte too many.
    var small: [72]u8 = @splat(0xff);
    small[0..5].* = .{ 0x30, 70, 0x02, 65, 0 };
    small[69..72].* = .{ 0x02, 1, 3 };
    try t.expectEqual(512, (try PublicKey.fromDer(&small)).bits);
    var tail: [73]u8 = @splat(0);
    tail[0..72].* = small;
    try t.expectError(error.BadKey, PublicKey.fromDer(&tail));
    for (0..small.len) |i| try t.expectError(error.BadKey, PublicKey.fromDer(small[0..i]));
    small[1] = 71;
    try t.expectError(error.BadKey, PublicKey.fromDer(&small));
    small[1] = 70;
    small[70] = 2;
    try t.expectError(error.BadKey, PublicKey.fromDer(&small));

    // A private key of 512 bits.
    var private: [148]u8 = @splat(0xff);
    private[0..10].* = .{ 0x30, 0x81, 145, 0x02, 1, 0, 0x02, 65, 0, 0xff };
    private[73..76].* = .{ 0x02, 1, 3 };
    private[76..80].* = .{ 0x02, 65, 0, 0x7f };
    private[143..148].* = .{ 0x02, 1, 1, 0x02, 0 };
    try t.expectError(error.BadKey, PrivateKey.fromPkcs1(&private));
}
