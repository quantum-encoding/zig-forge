//! Post-quantum keys: age1pq1... and AGE-SECRET-KEY-PQ-1...
//!
//! HPKE's base mode (RFC 9180) with the KEM MLKEM768-X25519, which is X-Wing, as
//! filippo.io/hpke-pq fixes it for age.

const std = @import("std");
const Allocator = std.mem.Allocator;
const X25519 = std.crypto.dh.X25519;
const sha3 = std.crypto.hash.sha3;
const ml_kem = @import("ml_kem");
const types = @import("types.zig");
const wrap = @import("wrap.zig");
const secret = @import("secret.zig");
const bech32 = @import("bech32.zig");
const header = @import("header.zig");
const Hkdf = wrap.Hkdf;

pub const stanza_type = "mlkem768x25519";
const info = "age-encryption.org/mlkem768x25519";
const recipient_hrp = "age1pq";
const identity_hrp = "AGE-SECRET-KEY-PQ-";

const kem_public = 1184;
const kem_ciphertext = 1088;
pub const public_length = kem_public + 32;
pub const enc_length = kem_ciphertext + 32;

pub const Recipient = struct {
    public: [public_length]u8,

    pub const text_length = bech32.encodedLength(recipient_hrp.len, public_length);

    pub fn parse(text: []const u8) error{MalformedKey}!Recipient {
        var r: Recipient = undefined;
        const d = bech32.decode(&r.public, text) catch return error.MalformedKey;
        if (!std.mem.eql(u8, d.hrp, recipient_hrp) or d.data.len != public_length) return error.MalformedKey;
        if (!ml_kem.validateEncapsulationKey768(&.{ .data = r.public[0..kem_public].* })) return error.MalformedKey;
        return r;
    }

    pub fn toText(r: *const Recipient) [text_length]u8 {
        var out: [text_length]u8 = undefined;
        _ = bech32.encode(&out, recipient_hrp, &r.public);
        return out;
    }

    pub fn recipient(r: *const Recipient) types.Recipient {
        return .{ .context = r, .mixing = .post_quantum, .wrapFn = wrapFileKey };
    }

    fn wrapFileKey(context: *const anyopaque, _: Allocator, entropy: types.Entropy, file_key: *const types.FileKey, out: *std.Io.Writer) types.WrapError!void {
        const r: *const Recipient = @ptrCast(@alignCast(context));
        var ephemeral: [32]u8 = undefined;
        defer secret.wipe(&ephemeral);
        try entropy.fill(&ephemeral);
        var message: [32]u8 = undefined;
        defer secret.wipe(&message);
        try entropy.fill(&message);
        var e = encapsulate(&r.public, &ephemeral, &message) catch return error.InvalidRecipient;
        defer secret.wipe(&e.shared);
        var k = schedule(&e.shared, info);
        defer secret.wipe(&k);
        try header.writeStanza(out, &.{ stanza_type, &wrap.encodeArgument(enc_length, &e.enc) }, &wrap.seal(file_key, &k.key, k.nonce));
    }
};

pub const Identity = struct {
    seed: [32]u8,
    /// What the seed stands for.
    kem_secret: ml_kem.DecapsulationKey768,
    scalar: [32]u8,
    public: [public_length]u8,

    pub const text_length = bech32.encodedLength(identity_hrp.len, 32);

    pub fn generate(entropy: types.Entropy) error{EntropyUnavailable}!Identity {
        var seed: [32]u8 = undefined;
        defer secret.wipe(&seed);
        try entropy.fill(&seed);
        return fromSeed(&seed);
    }

    pub fn fromSeed(seed: *const [32]u8) Identity {
        return secret.burning(expand, .{seed});
    }

    fn expand(seed: *const [32]u8) Identity {
        var expanded: [96]u8 = undefined;
        defer secret.wipe(&expanded);
        sha3.Shake256.hash(seed, &expanded, .{});
        // zig-lens-ignore: CATCH-UNREACHABLE making a key from a seed has no error path
        var pair = ml_kem.keyGenInternal768(expanded[0..32], expanded[32..64]) catch unreachable;
        defer secret.wipe(&pair);
        const scalar = expanded[64..96];
        return .{
            .seed = seed.*,
            .kem_secret = pair.dk,
            .scalar = scalar.*,
            .public = pair.ek.data ++ wrap.publicKey(scalar),
        };
    }

    pub fn parse(text: []const u8) error{MalformedKey}!Identity {
        var seed: [32]u8 = undefined;
        defer secret.wipe(&seed);
        const d = bech32.decode(&seed, text) catch return error.MalformedKey;
        if (!std.mem.eql(u8, d.hrp, identity_hrp) or d.data.len != 32) return error.MalformedKey;
        return fromSeed(&seed);
    }

    /// Secret, like the identity.
    pub fn toText(id: *const Identity) [text_length]u8 {
        var out: [text_length]u8 = undefined;
        for (bech32.encode(&out, identity_hrp, &id.seed)) |*c| c.* = std.ascii.toUpper(c.*);
        return out;
    }

    pub fn wipe(id: *Identity) void {
        secret.wipe(id);
    }

    pub fn toRecipient(id: *const Identity) Recipient {
        return .{ .public = id.public };
    }

    pub fn identity(id: *const Identity) types.Identity {
        return .{ .context = id, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, _: Allocator, stanzas: []const types.Stanza, out: *types.FileKey) types.UnwrapError!bool {
        const id: *const Identity = @ptrCast(@alignCast(context));
        for (stanzas) |s| {
            if (!std.mem.eql(u8, s.type, stanza_type)) continue;
            if (s.args.len != 1) return error.InvalidStanza;
            const enc = try wrap.decodeArgument(enc_length, s.args[0]);
            var shared = id.decapsulate(&enc) catch return error.InvalidStanza;
            defer secret.wipe(&shared);
            var k = schedule(&shared, info);
            defer secret.wipe(&k);
            if (try wrap.open(out, s.body, &k.key, k.nonce)) return true;
        }
        return false;
    }

    /// Another key's ciphertext gives a shared secret too, only not the sender's.
    pub fn decapsulate(id: *const Identity, enc: *const [enc_length]u8) error{WeakShare}![32]u8 {
        const share = enc[kem_ciphertext..];
        var shared_t = X25519.scalarmult(id.scalar, share.*) catch return error.WeakShare;
        defer secret.wipe(&shared_t);
        var shared_pq = ml_kem.decaps768(&id.kem_secret, &.{ .data = enc[0..kem_ciphertext].* });
        defer secret.wipe(&shared_pq);
        return combine(&shared_pq, &shared_t, share, id.public[kem_public..]);
    }
};

pub const Encapsulated = struct { shared: [32]u8, enc: [enc_length]u8 };

/// The two secrets have to be random and used once.
pub fn encapsulate(public: *const [public_length]u8, ephemeral: *const [32]u8, message: *const [32]u8) error{InvalidKey}!Encapsulated {
    const their_share = public[kem_public..];
    const share = wrap.publicKey(ephemeral);
    var shared_t = X25519.scalarmult(ephemeral.*, their_share.*) catch return error.InvalidKey;
    defer secret.wipe(&shared_t);
    var pq = ml_kem.encapsInternal768(&.{ .data = public[0..kem_public].* }, message) catch return error.InvalidKey;
    defer secret.wipe(&pq);
    return .{ .shared = combine(&pq.K, &shared_t, &share, their_share), .enc = pq.c.data ++ share };
}

fn combine(shared_pq: *const [32]u8, shared_t: *const [32]u8, share: *const [32]u8, public: *const [32]u8) [32]u8 {
    var h: sha3.Sha3_256 = .init(.{});
    defer secret.wipe(&h);
    for ([_][]const u8{ shared_pq, shared_t, share, public, "\\.//^\\" }) |part| h.update(part);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// KEM 0x647a, KDF HKDF-SHA256, AEAD ChaCha20Poly1305.
const suite = "HPKE\x64\x7a\x00\x01\x00\x03";

pub const Schedule = struct { key: [32]u8, nonce: [12]u8 };

/// RFC 9180, section 5.1, in base mode.
pub fn schedule(shared: *const [32]u8, application_info: []const u8) Schedule {
    const context = "\x00" ++ labeledExtract("", "psk_id_hash", "") ++ labeledExtract("", "info_hash", application_info);
    var prk = labeledExtract(shared, "secret", "");
    defer secret.wipe(&prk);
    return .{
        .key = labeledExpand(32, prk, "key", context),
        .nonce = labeledExpand(12, prk, "base_nonce", context),
    };
}

fn labeledExtract(salt: []const u8, comptime label: []const u8, ikm: []const u8) [32]u8 {
    var h: std.crypto.auth.hmac.sha2.HmacSha256 = .init(salt);
    defer secret.wipe(&h);
    h.update("HPKE-v1" ++ suite ++ label);
    h.update(ikm);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

fn labeledExpand(comptime n: u8, prk: [32]u8, comptime label: []const u8, context: *const [65]u8) [n]u8 {
    var out: [n]u8 = undefined;
    Hkdf.expand(&out, "\x00" ++ [1]u8{n} ++ "HPKE-v1" ++ suite ++ label ++ context, prk);
    return out;
}
