//! ssh-ed25519 (RFC 8709): public keys, signatures, fingerprints, and signing.

const std = @import("std");
const wire = @import("wire.zig");
const kex = @import("kex.zig");
const Ed25519 = std.crypto.sign.Ed25519;

pub const algorithm = "ssh-ed25519";
/// `string "ssh-ed25519"` and the length of what follows.
const key_head = "\x00\x00\x00\x0b" ++ algorithm ++ "\x00\x00\x00\x20";
const signature_head = "\x00\x00\x00\x0b" ++ algorithm ++ "\x00\x00\x00\x40";
pub const blob_length = key_head.len + 32;
pub const signature_blob_length = signature_head.len + 64;

pub const PublicKey = struct {
    bytes: [32]u8,

    /// `string "ssh-ed25519", string key`, and nothing after it.
    pub fn fromBlob(b: []const u8) wire.Error!PublicKey {
        var r: wire.Reader = .init(b);
        if (!std.mem.eql(u8, try r.string(), algorithm)) return error.Malformed;
        const key = try r.stringOf(32);
        try r.end();
        return .{ .bytes = key };
    }

    pub fn blob(k: PublicKey) [blob_length]u8 {
        return key_head.* ++ k.bytes;
    }

    pub fn eql(a: PublicKey, b: PublicKey) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn verify(k: PublicKey, message: []const u8, signature_blob: []const u8) error{BadSignature}!void {
        const sig = parseSignature(signature_blob) catch return error.BadSignature;
        const pk = Ed25519.PublicKey.fromBytes(k.bytes) catch return error.BadSignature;
        Ed25519.Signature.fromBytes(sig).verify(message, pk) catch return error.BadSignature;
    }

    /// As `ssh-keygen -l` prints it: `SHA256:` and unpadded base64.
    pub fn fingerprint(k: PublicKey) [50]u8 {
        return blobFingerprint(&k.blob());
    }

    pub const line_length = algorithm.len + 1 + std.base64.standard.Encoder.calcSize(blob_length);

    /// The key as a line of `authorized_keys` or `known_hosts` has it, without a comment.
    pub fn line(k: PublicKey) [line_length]u8 {
        var out: [line_length]u8 = undefined;
        out[0 .. algorithm.len + 1].* = (algorithm ++ " ").*;
        _ = std.base64.standard.Encoder.encode(out[algorithm.len + 1 ..], &k.blob());
        return out;
    }

    /// Reads `ssh-ed25519 base64 [comment]`.
    pub fn fromLine(text: []const u8) wire.Error!PublicKey {
        var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
        if (!std.mem.eql(u8, it.next() orelse return error.Malformed, algorithm)) return error.Malformed;
        return fromBase64(it.next() orelse return error.Malformed);
    }

    pub fn fromBase64(text: []const u8) wire.Error!PublicKey {
        var out: [blob_length]u8 = undefined;
        const n = std.base64.standard.Decoder.calcSizeForSlice(text) catch return error.Malformed;
        if (n != blob_length) return error.Malformed;
        std.base64.standard.Decoder.decode(&out, text) catch return error.Malformed;
        return fromBlob(&out);
    }
};

/// Of any kind of key.
pub fn blobFingerprint(blob: []const u8) [50]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(blob, &digest, .{});
    var out: [50]u8 = undefined;
    out[0..7].* = "SHA256:".*;
    _ = std.base64.standard_no_pad.Encoder.encode(out[7..], &digest);
    return out;
}

pub fn parseSignature(blob: []const u8) wire.Error![64]u8 {
    var r: wire.Reader = .init(blob);
    // zig-lens-ignore: EQL-FOR-SECRETS the name of a public algorithm
    if (!std.mem.eql(u8, try r.string(), algorithm)) return error.Malformed;
    const sig = try r.stringOf(64);
    try r.end();
    return sig;
}

pub fn signatureBlob(signature: [64]u8) [signature_blob_length]u8 {
    return signature_head.* ++ signature;
}

/// What a user signs to log in with a key (RFC 4252 section 7); null for a name longer than any server takes.
pub fn proofOf(buf: *[512]u8, session_id: *const [32]u8, user: []const u8, key: PublicKey) ?[]const u8 {
    var w: wire.Writer = .init(buf);
    write(&w, session_id, user, key) catch return null;
    return w.written();
}

fn write(w: *wire.Writer, session_id: *const [32]u8, user: []const u8, key: PublicKey) wire.Writer.Full!void {
    try w.string(session_id);
    try w.byte(50); // SSH_MSG_USERAUTH_REQUEST
    try w.string(user);
    try w.string("ssh-connection");
    try w.string("publickey");
    try w.boolean(true);
    try w.string(algorithm);
    try w.string(&key.blob());
}

/// Whoever holds a private key. The key itself may live elsewhere.
pub const Signer = struct {
    public: PublicKey,
    context: *const anyopaque,
    signFn: *const fn (*const anyopaque, []const u8) error{SigningFailed}![64]u8,
    /// For a host key: is given the whole exchange, whose hash it is to sign. Without it `signFn` gets the hash.
    exchangeFn: ?*const fn (*const anyopaque, *const kex.Transcript, *const kex.Shared) error{SigningFailed}![64]u8 = null,

    pub fn sign(s: Signer, message: []const u8) error{SigningFailed}![64]u8 {
        return s.signFn(s.context, message);
    }
};

pub const PrivateKey = struct {
    pair: Ed25519.KeyPair,

    pub fn fromSeed(seed: [32]u8) error{WeakKey}!PrivateKey {
        return .{ .pair = Ed25519.KeyPair.generateDeterministic(seed) catch return error.WeakKey };
    }

    pub fn publicKey(k: *const PrivateKey) PublicKey {
        return .{ .bytes = k.pair.public_key.toBytes() };
    }

    pub fn wipe(k: *PrivateKey) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&k.pair.secret_key));
    }

    /// Valid as long as the key stays where it is.
    pub fn signer(k: *const PrivateKey) Signer {
        return .{ .public = k.publicKey(), .context = k, .signFn = signWith };
    }

    fn signWith(context: *const anyopaque, message: []const u8) error{SigningFailed}![64]u8 {
        const k: *const PrivateKey = @ptrCast(@alignCast(context));
        const sig = k.pair.sign(message, null) catch return error.SigningFailed;
        return sig.toBytes();
    }
};
