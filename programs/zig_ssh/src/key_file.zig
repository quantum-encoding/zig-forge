//! Private key files as ssh-keygen writes them (OpenSSH's PROTOCOL.key): Ed25519 keys, in the
//! clear or under a passphrase (bcrypt with aes256-ctr or aes256-gcm@openssh.com).

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const Entropy = @import("entropy.zig").Entropy;
const Aes256 = std.crypto.core.aes.Aes256;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
const secureZero = std.crypto.secureZero;

const magic = "openssh-key-v1\x00";
const begin = "-----BEGIN OPENSSH PRIVATE KEY-----";
const end = "-----END OPENSSH PRIVATE KEY-----";
pub const max_file = 64 << 10;
/// Some seconds' work. ssh-keygen's default is 24.
pub const max_rounds = 4096;
pub const default_rounds = 24;

pub const Error = error{
    OutOfMemory,
    /// Not such a file, or a damaged one.
    NotAKey,
    /// A key of another kind than Ed25519, or more than one.
    UnsupportedKey,
    /// Encrypted in a way that is not supported.
    UnsupportedCipher,
    PassphraseNeeded,
    WrongPassphrase,
    TooManyRounds,
};

pub const Loaded = struct {
    key: keys.PrivateKey,
    comment: []u8,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        l.key.wipe();
        gpa.free(l.comment);
    }
};

const Header = struct {
    cipher: Cipher,
    kdf_options: []const u8,
    public: keys.PublicKey,
    private: []const u8,
    /// After the private part, with a cipher that authenticates.
    tag: []const u8,
};

const Cipher = enum {
    none,
    @"aes256-ctr",
    @"aes256-gcm@openssh.com",

    fn block(c: Cipher) usize {
        return if (c == .none) 8 else 16;
    }
};

/// The public key, which is in the clear even where the private one is not.
pub fn publicKey(gpa: Allocator, text: []const u8) Error!keys.PublicKey {
    const raw = try unarmor(gpa, text);
    defer wipeAndFree(gpa, raw);
    return (try parseHeader(raw)).public;
}

pub fn parse(gpa: Allocator, text: []const u8, passphrase: ?[]const u8) Error!Loaded {
    const raw = try unarmor(gpa, text);
    defer wipeAndFree(gpa, raw);
    const h = try parseHeader(raw);
    if (h.private.len == 0 or h.private.len % h.cipher.block() != 0) return error.NotAKey;
    const private = try gpa.alloc(u8, h.private.len);
    defer wipeAndFree(gpa, private);
    if (h.cipher == .none) {
        @memcpy(private, h.private);
    } else {
        var r: wire.Reader = .init(h.kdf_options);
        const salt = r.string() catch return error.NotAKey;
        const rounds = r.int() catch return error.NotAKey;
        r.end() catch return error.NotAKey;
        if (salt.len == 0 or rounds == 0) return error.NotAKey;
        if (rounds > max_rounds) return error.TooManyRounds;
        const pass = passphrase orelse return error.PassphraseNeeded;
        if (pass.len == 0) return error.PassphraseNeeded;
        var tag: [16]u8 = @splat(0);
        @memcpy(tag[0..h.tag.len], h.tag);
        try crypt(h.cipher, .decrypt, private, h.private, &tag, pass, salt, rounds);
    }
    return parsePrivate(gpa, private, h.public) catch |e| switch (e) {
        error.Malformed => error.NotAKey,
        error.Mismatch => if (h.cipher == .none) error.NotAKey else error.WrongPassphrase,
        error.UnsupportedKey => error.UnsupportedKey,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn wipeAndFree(gpa: Allocator, buf: []u8) void {
    secureZero(u8, buf);
    gpa.free(buf);
}

fn unarmor(gpa: Allocator, text: []const u8) Error![]u8 {
    if (text.len > max_file) return error.NotAKey;
    const from = std.mem.indexOf(u8, text, begin) orelse return error.NotAKey;
    const body = text[from + begin.len ..];
    const to = std.mem.indexOf(u8, body, end) orelse return error.NotAKey;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const out = try gpa.alloc(u8, decoder.calcSizeUpperBound(to));
    defer wipeAndFree(gpa, out);
    const n = decoder.decode(out, body[0..to]) catch return error.NotAKey;
    return gpa.dupe(u8, out[0..n]);
}

fn parseHeader(raw: []const u8) Error!Header {
    return readHeader(raw) catch |e| switch (e) {
        error.Malformed => error.NotAKey,
        else => |other| other,
    };
}

fn readHeader(raw: []const u8) (Error || wire.Error)!Header {
    if (!std.mem.startsWith(u8, raw, magic)) return error.NotAKey;
    var r: wire.Reader = .init(raw[magic.len..]);
    const cipher = std.meta.stringToEnum(Cipher, try r.string()) orelse return error.UnsupportedCipher;
    const kdf = try r.string();
    if (!std.mem.eql(u8, kdf, if (cipher == .none) "none" else "bcrypt")) return error.UnsupportedCipher;
    const kdf_options = try r.string();
    if (try r.int() != 1) return error.UnsupportedKey;
    const public = keys.PublicKey.fromBlob(try r.string()) catch return error.UnsupportedKey;
    const private = try r.string();
    const tag = try r.bytes(if (cipher == .@"aes256-gcm@openssh.com") 16 else 0);
    try r.end();
    return .{ .cipher = cipher, .kdf_options = kdf_options, .public = public, .private = private, .tag = tag };
}

fn parsePrivate(gpa: Allocator, private: []const u8, public: keys.PublicKey) (wire.Error || error{ Mismatch, UnsupportedKey, OutOfMemory })!Loaded {
    var r: wire.Reader = .init(private);
    if (try r.int() != try r.int()) return error.Mismatch;
    if (!std.mem.eql(u8, try r.string(), keys.algorithm)) return error.UnsupportedKey;
    const own_public = try r.stringOf(32);
    var secret = try r.stringOf(64);
    defer secureZero(u8, &secret);
    const comment = try r.string();
    for (r.rest(), 1..) |byte, n| if (byte != n & 0xff) return error.Malformed;

    // A signature made with one public key in mind and another in the hash gives the private
    // key away: all of them have to be the seed's.
    var key = keys.PrivateKey.fromSeed(secret[0..32].*) catch return error.Malformed;
    errdefer key.wipe();
    const right = key.publicKey().bytes;
    const repeated = secret[32..];
    if (!std.mem.eql(u8, &right, &own_public) or !std.mem.eql(u8, &right, repeated) or !std.mem.eql(u8, &right, &public.bytes))
        return error.Malformed;
    return .{ .key = key, .comment = try gpa.dupe(u8, comment) };
}

fn crypt(cipher: Cipher, direction: enum { encrypt, decrypt }, out: []u8, in: []const u8, tag: *[16]u8, pass: []const u8, salt: []const u8, rounds: u32) Error!void {
    var material: [48]u8 = undefined;
    defer secureZero(u8, &material);
    const used: usize = if (cipher == .@"aes256-gcm@openssh.com") 32 + 12 else 32 + 16;
    std.crypto.pwhash.bcrypt.opensshKdf(pass, salt, material[0..used], rounds) catch return error.NotAKey;
    switch (cipher) {
        .none => {},
        .@"aes256-ctr" => {
            const aes = Aes256.initEnc(material[0..32].*);
            std.crypto.core.modes.ctr(@TypeOf(aes), aes, out, in, material[32..48].*, .big);
        },
        .@"aes256-gcm@openssh.com" => switch (direction) {
            .encrypt => Aes256Gcm.encrypt(out, tag, in, "", material[32..44].*, material[0..32].*),
            .decrypt => Aes256Gcm.decrypt(out, in, tag.*, "", material[32..44].*, material[0..32].*) catch return error.WrongPassphrase,
        },
    }
}

pub const max_comment = 1024;

/// The file for a key, for the caller to free, and to wipe if there is no passphrase. An empty
/// passphrase is none.
pub fn write(gpa: Allocator, entropy: Entropy, key: *const keys.PrivateKey, comment: []const u8, passphrase: []const u8, rounds: u32) (Error || wire.Writer.Full)![]u8 {
    if (comment.len > max_comment) return error.MessageTooLong;
    if (rounds > max_rounds) return error.TooManyRounds;
    const cipher: Cipher = if (passphrase.len == 0) .none else .@"aes256-ctr";

    var private: [512 + max_comment]u8 = undefined;
    defer secureZero(u8, &private);
    var p: wire.Writer = .init(&private);
    var check: [4]u8 = undefined;
    entropy.fill(&check);
    try p.bytes(&check);
    try p.bytes(&check);
    try p.string(keys.algorithm);
    try p.string(&key.publicKey().bytes);
    try p.string(&key.pair.secret_key.toBytes());
    try p.string(comment);
    var n: u8 = 1;
    while (p.pos % cipher.block() != 0) : (n += 1) try p.byte(n);

    var raw: [1024 + max_comment]u8 = undefined;
    defer secureZero(u8, &raw);
    var w: wire.Writer = .init(&raw);
    try w.bytes(magic);
    try w.string(@tagName(cipher));
    if (cipher == .none) {
        try w.string("none");
        try w.string("");
    } else {
        var salt: [16]u8 = undefined;
        entropy.fill(&salt);
        try w.string("bcrypt");
        try w.int(4 + salt.len + 4);
        try w.string(&salt);
        try w.int(rounds);
        var no_tag: [16]u8 = undefined;
        try crypt(cipher, .encrypt, p.written(), p.written(), &no_tag, passphrase, &salt, rounds);
    }
    try w.int(1);
    try w.string(&key.publicKey().blob());
    try w.string(p.written());

    const line = 70;
    const encoder = std.base64.standard.Encoder;
    var body: [encoder.calcSize(raw.len)]u8 = undefined;
    defer secureZero(u8, &body);
    const text = encoder.encode(&body, w.written());
    const lines = std.math.divCeil(usize, text.len, line) catch return error.MessageTooLong;
    const out = try gpa.alloc(u8, begin.len + 1 + text.len + lines + end.len + 1);
    var o: wire.Writer = .init(out);
    errdefer wipeAndFree(gpa, out);
    try o.bytes(begin ++ "\n");
    var it = std.mem.window(u8, text, line, line);
    while (it.next()) |part| {
        try o.bytes(part);
        try o.byte('\n');
    }
    try o.bytes(end ++ "\n");
    return out;
}
