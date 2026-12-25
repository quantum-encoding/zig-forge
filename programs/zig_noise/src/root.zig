//! Noise Protocol Framework (revision 34) handshakes NK, XX, IK and IKpsk2 with 25519,
//! ChaChaPoly and BLAKE2s or SHA-256.
//!
//! Sans-I/O and allocation-free: every message is written into and read from caller buffers,
//! and the caller supplies the random bytes for the ephemeral key. Primitives come from
//! `std.crypto`; this file only composes them.
//!
//! Section numbers in comments refer to https://noiseprotocol.org/noise.html, revision 34.

const std = @import("std");
const crypto = std.crypto;
const X25519 = crypto.dh.X25519;
const Aead = crypto.aead.chacha_poly.ChaCha20Poly1305;

pub const key_length = 32;
pub const tag_length = Aead.tag_length;
pub const hash_length = 32;
/// Section 3: a Noise message is at most 65535 bytes, tag included.
pub const max_message_length = 65535;

pub const Role = enum { initiator, responder };

pub const HashFunction = enum { blake2s, sha256 };

/// The handshake patterns this library implements. Nothing else is accepted by name.
pub const Pattern = enum {
    NK,
    XX,
    IK,
    IKpsk2,

    /// The initiator must know the responder's static key before the first message.
    pub fn responderStaticKnown(p: Pattern) bool {
        return p != .XX;
    }

    pub fn initiatorHasStatic(p: Pattern) bool {
        return p != .NK;
    }

    pub fn usesPsk(p: Pattern) bool {
        return p == .IKpsk2;
    }

    fn messages(comptime p: Pattern) []const []const Token {
        return switch (p) {
            .NK => &.{ &.{ .e, .es }, &.{ .e, .ee } },
            .XX => &.{ &.{.e}, &.{ .e, .ee, .s, .es }, &.{ .s, .se } },
            .IK => &.{ &.{ .e, .es, .s, .ss }, &.{ .e, .ee, .se } },
            .IKpsk2 => &.{ &.{ .e, .es, .s, .ss }, &.{ .e, .ee, .se, .psk } },
        };
    }
};

const Token = enum { e, s, ee, es, se, ss, psk };

pub const KeyPair = struct {
    secret: [key_length]u8,
    public: [key_length]u8,

    pub fn fromSecret(secret: [key_length]u8) KeyPair {
        return .{ .secret = secret, .public = X25519.recoverPublicKey(secret) };
    }

    pub fn wipe(kp: *KeyPair) void {
        crypto.secureZero(u8, &kp.secret);
    }
};

pub const DhError = error{InvalidPublicKey};

/// X25519, refusing a public key of small order. Section 12.1 lets an implementation signal
/// an error for an all-zero output instead of continuing with it; WireGuard requires it.
pub fn dh(secret: *const [key_length]u8, public: *const [key_length]u8) DhError![key_length]u8 {
    return X25519.scalarmult(secret.*, public.*) catch return error.InvalidPublicKey;
}

pub const CipherError = error{ AuthenticationFailed, NonceExhausted, BufferTooSmall, MessageTooShort, MessageTooLong };

/// Section 5.1. A key with its 64-bit message counter.
pub const CipherState = struct {
    key: [key_length]u8,
    nonce: u64 = 0,

    /// Section 5.1: 2^64-1 is reserved and never used for a message.
    pub const reserved_nonce = std.math.maxInt(u64);

    /// Section 12.3: 32 zero bits, then the counter little-endian.
    fn nonceBytes(n: u64) [12]u8 {
        var out: [12]u8 = @splat(0);
        std.mem.writeInt(u64, out[4..12], n, .little);
        return out;
    }

    /// Encrypts `plaintext` into `out` (tag appended) and returns the bytes written.
    /// `out` must not overlap `plaintext`.
    pub fn encrypt(c: *CipherState, ad: []const u8, plaintext: []const u8, out: []u8) CipherError!usize {
        if (plaintext.len > max_message_length - tag_length) return error.MessageTooLong;
        if (out.len < plaintext.len + tag_length) return error.BufferTooSmall;
        if (c.nonce == reserved_nonce) return error.NonceExhausted;
        Aead.encrypt(out[0..plaintext.len], out[plaintext.len..][0..tag_length], plaintext, ad, nonceBytes(c.nonce), c.key);
        c.nonce += 1;
        return plaintext.len + tag_length;
    }

    /// Decrypts `ciphertext` (tag last) into `out` and returns the plaintext length. On any
    /// error the counter does not move, so a forged message does not desynchronise the peers.
    pub fn decrypt(c: *CipherState, ad: []const u8, ciphertext: []const u8, out: []u8) CipherError!usize {
        if (ciphertext.len > max_message_length) return error.MessageTooLong;
        if (ciphertext.len < tag_length) return error.MessageTooShort;
        const n = ciphertext.len - tag_length;
        if (out.len < n) return error.BufferTooSmall;
        if (c.nonce == reserved_nonce) return error.NonceExhausted;
        Aead.decrypt(out[0..n], ciphertext[0..n], ciphertext[n..][0..tag_length].*, ad, nonceBytes(c.nonce), c.key) catch
            return error.AuthenticationFailed;
        c.nonce += 1;
        return n;
    }

    pub fn wipe(c: *CipherState) void {
        crypto.secureZero(u8, &c.key);
    }
};

/// The two directions of a finished handshake, already ordered for the caller's role.
pub const Transport = struct {
    send: CipherState,
    recv: CipherState,

    pub fn wipe(t: *Transport) void {
        t.send.wipe();
        t.recv.wipe();
    }
};

pub const InitError = error{
    MissingStaticKey,
    MissingRemoteStaticKey,
    /// A key was supplied that the pattern would never use, so the caller's idea of the
    /// handshake is wrong (an ignored PSK would silently lose its protection).
    UnexpectedStaticKey,
    UnexpectedRemoteStaticKey,
    UnexpectedPsk,
};

pub const HandshakeError = DhError || CipherError || error{
    WrongTurn,
    HandshakeFinished,
    HandshakeNotFinished,
    MissingPsk,
};

/// One concrete protocol, e.g. `Protocol(.IKpsk2, .blake2s)`.
pub fn Protocol(comptime pattern: Pattern, comptime hash_function: HashFunction) type {
    return struct {
        pub const name = "Noise_" ++ @tagName(pattern) ++ "_25519_ChaChaPoly_" ++ switch (hash_function) {
            .blake2s => "BLAKE2s",
            .sha256 => "SHA256",
        };
        pub const Hash = switch (hash_function) {
            .blake2s => crypto.hash.blake2.Blake2s256,
            .sha256 => crypto.hash.sha2.Sha256,
        };
        pub const message_count = pattern.messages().len;

        /// Section 4.3 defines HKDF with HMAC and an empty info string: RFC 5869's.
        const Hkdf = crypto.kdf.hkdf.Hkdf(crypto.auth.hmac.Hmac(Hash));

        /// Section 5.2.
        const SymmetricState = struct {
            ck: [hash_length]u8,
            h: [hash_length]u8,
            cipher: ?CipherState = null,

            fn init() SymmetricState {
                var h: [hash_length]u8 = @splat(0);
                if (name.len <= hash_length) {
                    @memcpy(h[0..name.len], name);
                } else {
                    Hash.hash(name, &h, .{});
                }
                return .{ .ck = h, .h = h };
            }

            fn mixHash(ss: *SymmetricState, data: []const u8) void {
                var st = Hash.init(.{});
                st.update(&ss.h);
                st.update(data);
                st.final(&ss.h);
            }

            fn hkdf(ss: *const SymmetricState, ikm: []const u8, out: []u8) void {
                var prk = Hkdf.extract(&ss.ck, ikm);
                defer crypto.secureZero(u8, &prk);
                Hkdf.expand(out, "", prk);
            }

            fn mixKey(ss: *SymmetricState, ikm: []const u8) void {
                var okm: [64]u8 = undefined;
                defer crypto.secureZero(u8, &okm);
                ss.hkdf(ikm, &okm);
                ss.ck = okm[0..32].*;
                ss.cipher = .{ .key = okm[32..64].* };
            }

            fn mixKeyAndHash(ss: *SymmetricState, ikm: []const u8) void {
                var okm: [96]u8 = undefined;
                defer crypto.secureZero(u8, &okm);
                ss.hkdf(ikm, &okm);
                ss.ck = okm[0..32].*;
                ss.mixHash(okm[32..64]);
                ss.cipher = .{ .key = okm[64..96].* };
            }

            fn encryptAndHash(ss: *SymmetricState, plaintext: []const u8, out: []u8) CipherError!usize {
                const n = if (ss.cipher) |*c| try c.encrypt(&ss.h, plaintext, out) else n: {
                    if (out.len < plaintext.len) return error.BufferTooSmall;
                    @memcpy(out[0..plaintext.len], plaintext);
                    break :n plaintext.len;
                };
                ss.mixHash(out[0..n]);
                return n;
            }

            fn decryptAndHash(ss: *SymmetricState, data: []const u8, out: []u8) CipherError!usize {
                const n = if (ss.cipher) |*c| try c.decrypt(&ss.h, data, out) else n: {
                    if (out.len < data.len) return error.BufferTooSmall;
                    @memcpy(out[0..data.len], data);
                    break :n data.len;
                };
                ss.mixHash(data);
                return n;
            }

            fn sealedLength(ss: *const SymmetricState, n: usize) usize {
                return if (ss.cipher != null) n + tag_length else n;
            }
        };

        pub const Options = struct {
            role: Role,
            /// Bytes both sides must agree on; a mismatch fails the handshake.
            prologue: []const u8 = "",
            /// 32 fresh bytes from a cryptographic random source, never used before. Reusing
            /// them for two handshakes breaks the protocol's secrecy.
            ephemeral_secret: [key_length]u8,
            static: ?KeyPair = null,
            /// The responder's static key, for the initiator of NK, IK and IKpsk2.
            remote_static: ?[key_length]u8 = null,
            /// IKpsk2 only. A responder may leave it out and call `setPsk` once the first
            /// message has said who the initiator is.
            psk: ?[key_length]u8 = null,
        };

        /// Section 5.3. `writeMessage` and `readMessage` either succeed or leave the state
        /// exactly as it was, so a forged message cannot destroy a handshake in progress.
        pub const Handshake = struct {
            symmetric: SymmetricState,
            role: Role,
            s: ?KeyPair,
            /// Our ephemeral secret. The public key is computed when it is written, so refusing a
            /// message costs a responder no key generation.
            e: [key_length]u8,
            rs: ?[key_length]u8,
            re: ?[key_length]u8 = null,
            psk: ?[key_length]u8,
            step: u8 = 0,

            pub fn init(o: Options) InitError!Handshake {
                const needs_static = o.role == .responder or pattern.initiatorHasStatic();
                if (needs_static and o.static == null) return error.MissingStaticKey;
                if (!needs_static and o.static != null) return error.UnexpectedStaticKey;
                const needs_remote = o.role == .initiator and pattern.responderStaticKnown();
                if (needs_remote and o.remote_static == null) return error.MissingRemoteStaticKey;
                if (!needs_remote and o.remote_static != null) return error.UnexpectedRemoteStaticKey;
                if (!pattern.usesPsk() and o.psk != null) return error.UnexpectedPsk;

                var hs: Handshake = .{
                    .symmetric = .init(),
                    .role = o.role,
                    .s = o.static,
                    .e = o.ephemeral_secret,
                    .rs = o.remote_static,
                    .psk = o.psk,
                };
                hs.symmetric.mixHash(o.prologue);
                if (pattern.responderStaticKnown()) {
                    const responder_static = if (o.role == .initiator) o.remote_static.? else o.static.?.public;
                    hs.symmetric.mixHash(&responder_static);
                }
                return hs;
            }

            pub fn setPsk(hs: *Handshake, psk: [key_length]u8) error{UnexpectedPsk}!void {
                if (!pattern.usesPsk()) return error.UnexpectedPsk;
                hs.psk = psk;
            }

            /// No more messages: every one has been written or read, or the state was wiped.
            pub fn finished(hs: *const Handshake) bool {
                return hs.step >= message_count;
            }

            /// The peer's static key: known from the start, or received (and proven to be the
            /// peer's once the message carrying it has been read). XX proves only that the
            /// peer holds this key; whether that key is an acceptable one is the caller's
            /// decision, and without that decision XX authenticates nobody.
            pub fn remoteStatic(hs: *const Handshake) ?[key_length]u8 {
                return hs.rs;
            }

            /// Section 11.2: the channel-binding value, equal on both sides of a finished handshake.
            pub fn handshakeHash(hs: *const Handshake) error{HandshakeNotFinished}![hash_length]u8 {
                if (hs.step != message_count) return error.HandshakeNotFinished;
                return hs.symmetric.h;
            }

            fn myTurn(hs: *const Handshake) bool {
                return (hs.step % 2 == 0) == (hs.role == .initiator);
            }

            /// How many bytes the next message adds to its payload.
            pub fn overhead(hs: *const Handshake) error{HandshakeFinished}!usize {
                inline for (comptime pattern.messages(), 0..) |tokens, i| {
                    if (hs.step == i) {
                        var keyed = hs.symmetric.cipher != null;
                        var n: usize = 0;
                        inline for (tokens) |t| switch (t) {
                            .e => {
                                n += key_length;
                                // Section 9.2: in a PSK handshake the ephemeral key keys the cipher too.
                                if (pattern.usesPsk()) keyed = true;
                            },
                            .s => {
                                n += key_length;
                                if (keyed) n += tag_length;
                            },
                            .ee, .es, .se, .ss, .psk => keyed = true,
                        };
                        if (keyed) n += tag_length;
                        return n;
                    }
                }
                return error.HandshakeFinished;
            }

            fn mixDh(hs: *Handshake, comptime token: Token) HandshakeError!void {
                // The first letter is the initiator's key, the second the responder's.
                const initiator = hs.role == .initiator;
                const mine_ephemeral = switch (token) {
                    .ee => true,
                    .ss => false,
                    .es => initiator,
                    .se => !initiator,
                    else => comptime unreachable,
                };
                const theirs_ephemeral = switch (token) {
                    .ee => true,
                    .ss => false,
                    .es => !initiator,
                    .se => initiator,
                    else => comptime unreachable,
                };
                const mine = if (mine_ephemeral) &hs.e else &hs.s.?.secret;
                const theirs = if (theirs_ephemeral) &hs.re.? else &hs.rs.?;
                var shared = try dh(mine, theirs);
                defer crypto.secureZero(u8, &shared);
                hs.symmetric.mixKey(&shared);
            }

            fn mixEphemeral(hs: *Handshake, public: *const [key_length]u8) void {
                hs.symmetric.mixHash(public);
                if (pattern.usesPsk()) hs.symmetric.mixKey(public);
            }

            fn mixPsk(hs: *Handshake) HandshakeError!void {
                if (hs.psk) |*psk| hs.symmetric.mixKeyAndHash(psk) else return error.MissingPsk;
            }

            /// Writes the next handshake message carrying `payload` and returns its length.
            /// `out` must not overlap `payload`. How well the payload is protected depends on
            /// the pattern and message (section 7.7): XX's first payload is sent in clear.
            pub fn writeMessage(hs: *Handshake, payload: []const u8, out: []u8) HandshakeError!usize {
                if (hs.finished()) return error.HandshakeFinished;
                if (!hs.myTurn()) return error.WrongTurn;
                const extra = try hs.overhead();
                if (payload.len > max_message_length - extra) return error.MessageTooLong;
                if (out.len < payload.len + extra) return error.BufferTooSmall;

                var next = hs.*;
                defer next.wipe();
                var pos: usize = 0;
                inline for (comptime pattern.messages(), 0..) |tokens, i| {
                    if (hs.step == i) inline for (tokens) |t| switch (t) {
                        .e => {
                            const public = KeyPair.fromSecret(next.e).public;
                            out[pos..][0..key_length].* = public;
                            pos += key_length;
                            next.mixEphemeral(&public);
                        },
                        .s => pos += try next.symmetric.encryptAndHash(&next.s.?.public, out[pos..]),
                        .psk => try next.mixPsk(),
                        else => try next.mixDh(t),
                    };
                }
                pos += try next.symmetric.encryptAndHash(payload, out[pos..]);
                next.step += 1;
                hs.* = next;
                return pos;
            }

            /// Reads the next handshake message, writes its payload to `payload_out` and
            /// returns the payload's length. `payload_out` must not overlap `message`, and
            /// `message.len` bytes are always enough.
            pub fn readMessage(hs: *Handshake, message: []const u8, payload_out: []u8) HandshakeError!usize {
                if (hs.finished()) return error.HandshakeFinished;
                if (hs.myTurn()) return error.WrongTurn;
                if (message.len > max_message_length) return error.MessageTooLong;
                const extra = try hs.overhead();
                if (message.len < extra) return error.MessageTooShort;
                if (payload_out.len < message.len - extra) return error.BufferTooSmall;

                var next = hs.*;
                defer next.wipe();
                var rest = message;
                inline for (comptime pattern.messages(), 0..) |tokens, i| {
                    if (hs.step == i) inline for (tokens) |t| switch (t) {
                        .e => {
                            next.re = rest[0..key_length].*;
                            rest = rest[key_length..];
                            next.mixEphemeral(&next.re.?);
                        },
                        .s => {
                            const n = next.symmetric.sealedLength(key_length);
                            var rs: [key_length]u8 = undefined;
                            _ = try next.symmetric.decryptAndHash(rest[0..n], &rs);
                            next.rs = rs;
                            rest = rest[n..];
                        },
                        .psk => try next.mixPsk(),
                        else => try next.mixDh(t),
                    };
                }
                const n = try next.symmetric.decryptAndHash(rest, payload_out);
                next.step += 1;
                hs.* = next;
                return n;
            }

            /// Section 5.2 `Split`, ordered by role. The handshake keeps its hash for channel
            /// binding; call `wipe` when that is no longer needed.
            pub fn split(hs: *const Handshake) error{HandshakeNotFinished}!Transport {
                if (hs.step != message_count) return error.HandshakeNotFinished;
                var okm: [64]u8 = undefined;
                defer crypto.secureZero(u8, &okm);
                hs.symmetric.hkdf("", &okm);
                const i_to_r: CipherState = .{ .key = okm[0..32].* };
                const r_to_i: CipherState = .{ .key = okm[32..64].* };
                return switch (hs.role) {
                    .initiator => .{ .send = i_to_r, .recv = r_to_i },
                    .responder => .{ .send = r_to_i, .recv = i_to_r },
                };
            }

            const wiped_step = std.math.maxInt(u8);

            /// Overwrites every key the state holds. Afterwards every call that would use one is
            /// an error; `split` in particular must not derive keys from the zeros left behind.
            pub fn wipe(hs: *Handshake) void {
                crypto.secureZero(u8, std.mem.asBytes(hs));
                hs.step = wiped_step;
            }
        };
    };
}

test {
    _ = @import("tests.zig");
}
