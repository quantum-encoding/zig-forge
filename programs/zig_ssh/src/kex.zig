//! Key exchange: curve25519-sha256 (RFC 8731) and mlkem768x25519-sha256
//! (draft-ietf-sshm-mlkem-hybrid-kex), the exchange hash and the keys made from it (RFC 4253
//! section 7.2). Both methods hash with SHA-256.

const std = @import("std");
const ml_kem = @import("ml_kem");
const wire = @import("wire.zig");
const Entropy = @import("entropy.zig").Entropy;
const Sha256 = std.crypto.hash.sha2.Sha256;
const X25519 = std.crypto.dh.X25519;
const secureZero = std.crypto.secureZero;

pub const Method = enum {
    mlkem768x25519_sha256,
    curve25519_sha256,
    /// The name the same method had before RFC 8731.
    curve25519_sha256_libssh,

    pub fn name(m: Method) []const u8 {
        return switch (m) {
            .mlkem768x25519_sha256 => "mlkem768x25519-sha256",
            .curve25519_sha256 => "curve25519-sha256",
            .curve25519_sha256_libssh => "curve25519-sha256@libssh.org",
        };
    }

    pub fn fromName(text: []const u8) ?Method {
        for (std.enums.values(Method)) |m| if (std.mem.eql(u8, m.name(), text)) return m;
        return null;
    }

    pub const default_order: []const Method = &.{ .mlkem768x25519_sha256, .curve25519_sha256, .curve25519_sha256_libssh };
};

const ek_length = 1184;
const ct_length = 1088;
pub const max_init_length = ek_length + 32;
pub const max_reply_length = ct_length + 32;

pub const Error = error{KeyExchangeFailed};

/// The secret K as it enters the hashes: an mpint for curve25519-sha256, a string for the
/// hybrid.
pub const Shared = struct {
    buf: [4 + 33]u8 = undefined,
    len: usize = 0,

    pub fn encoded(s: *const Shared) []const u8 {
        return s.buf[0..s.len];
    }

    pub fn wipe(s: *Shared) void {
        secureZero(u8, &s.buf);
        s.len = 0;
    }

    fn fromMpint(secret: *const [32]u8) Error!Shared {
        var s: Shared = .{};
        var w: wire.Writer = .init(&s.buf);
        w.mpint(secret) catch return error.KeyExchangeFailed;
        s.len = w.pos;
        return s;
    }

    fn fromHybrid(pq: *const [32]u8, classical: *const [32]u8) Error!Shared {
        var h = Sha256.init(.{});
        h.update(pq);
        h.update(classical);
        var k: [32]u8 = undefined;
        defer secureZero(u8, &k);
        h.final(&k);
        var s: Shared = .{};
        var w: wire.Writer = .init(&s.buf);
        w.string(&k) catch return error.KeyExchangeFailed;
        s.len = w.pos;
        return s;
    }
};

/// The client's half, between its message and the server's answer.
pub const Client = struct {
    method: Method,
    x_secret: [32]u8,
    dk: ml_kem.DecapsulationKey768,
    init_buf: [max_init_length]u8,
    init_len: usize,

    pub fn start(c: *Client, method: Method, entropy: Entropy) Error!void {
        c.method = method;
        entropy.fill(&c.x_secret);
        const x_public = X25519.recoverPublicKey(c.x_secret);
        switch (method) {
            .curve25519_sha256, .curve25519_sha256_libssh => {
                c.init_buf[0..32].* = x_public;
                c.init_len = 32;
            },
            .mlkem768x25519_sha256 => {
                var seeds: [64]u8 = undefined;
                defer secureZero(u8, &seeds);
                entropy.fill(&seeds);
                var pair = ml_kem.keyGenInternal768(seeds[0..32], seeds[32..64]) catch return error.KeyExchangeFailed;
                defer secureZero(u8, &pair.dk.data);
                c.dk = pair.dk;
                c.init_buf[0..ek_length].* = pair.ek.data;
                c.init_buf[ek_length..][0..32].* = x_public;
                c.init_len = max_init_length;
            },
        }
    }

    pub fn initMessage(c: *const Client) []const u8 {
        return c.init_buf[0..c.init_len];
    }

    pub fn finish(c: *const Client, reply: []const u8) Error!Shared {
        switch (c.method) {
            .curve25519_sha256, .curve25519_sha256_libssh => {
                if (reply.len != 32) return error.KeyExchangeFailed;
                var k = try agree(&c.x_secret, reply[0..32]);
                defer secureZero(u8, &k);
                return .fromMpint(&k);
            },
            .mlkem768x25519_sha256 => {
                if (reply.len != max_reply_length) return error.KeyExchangeFailed;
                var pq = ml_kem.decaps768(&c.dk, &.{ .data = reply[0..ct_length].* });
                defer secureZero(u8, &pq);
                var k = try agree(&c.x_secret, reply[ct_length..][0..32]);
                defer secureZero(u8, &k);
                return .fromHybrid(&pq, &k);
            },
        }
    }

    pub fn wipe(c: *Client) void {
        secureZero(u8, &c.x_secret);
        secureZero(u8, &c.dk.data);
    }
};

pub const Reply = struct {
    buf: [max_reply_length]u8 = undefined,
    len: usize = 0,

    pub fn message(r: *const Reply) []const u8 {
        return r.buf[0..r.len];
    }
};

/// The server's half, done in one step.
pub fn respond(method: Method, entropy: Entropy, init: []const u8, reply: *Reply) Error!Shared {
    var x_secret: [32]u8 = undefined;
    defer secureZero(u8, &x_secret);
    entropy.fill(&x_secret);
    const x_public = X25519.recoverPublicKey(x_secret);
    switch (method) {
        .curve25519_sha256, .curve25519_sha256_libssh => {
            if (init.len != 32) return error.KeyExchangeFailed;
            reply.buf[0..32].* = x_public;
            reply.len = 32;
            var k = try agree(&x_secret, init[0..32]);
            defer secureZero(u8, &k);
            return .fromMpint(&k);
        },
        .mlkem768x25519_sha256 => {
            if (init.len != max_init_length) return error.KeyExchangeFailed;
            var m: [32]u8 = undefined;
            defer secureZero(u8, &m);
            entropy.fill(&m);
            // Refuses a key that fails the check of FIPS 203 section 7.2.
            var enc = ml_kem.encapsInternal768(&.{ .data = init[0..ek_length].* }, &m) catch
                return error.KeyExchangeFailed;
            defer secureZero(u8, &enc.K);
            reply.buf[0..ct_length].* = enc.c.data;
            reply.buf[ct_length..][0..32].* = x_public;
            reply.len = max_reply_length;
            var k = try agree(&x_secret, init[ek_length..][0..32]);
            defer secureZero(u8, &k);
            return .fromHybrid(&enc.K, &k);
        },
    }
}

/// RFC 8731 section 3: a result of all zeros, from a point of small order, ends the exchange.
fn agree(secret: *const [32]u8, public: *const [32]u8) Error![32]u8 {
    const k = X25519.scalarmult(secret.*, public.*) catch return error.KeyExchangeFailed;
    if (std.crypto.timing_safe.eql([32]u8, k, @splat(0))) return error.KeyExchangeFailed;
    return k;
}

pub const Transcript = struct {
    client_version: []const u8,
    server_version: []const u8,
    client_kexinit: []const u8,
    server_kexinit: []const u8,
    host_key: []const u8,
    init: []const u8,
    reply: []const u8,

    fn fields(t: *const Transcript) [7][]const u8 {
        return .{ t.client_version, t.server_version, t.client_kexinit, t.server_kexinit, t.host_key, t.init, t.reply };
    }

    /// The text that `hash` is the SHA-256 of. It has the secret in it.
    pub fn write(t: *const Transcript, shared: *const Shared, w: *wire.Writer) wire.Writer.Full!void {
        for (t.fields()) |field| try w.string(field);
        try w.bytes(shared.encoded());
    }

    pub fn hash(t: *const Transcript, shared: *const Shared) [32]u8 {
        var h = Sha256.init(.{});
        for (t.fields()) |field| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(field.len), .big);
            h.update(&len);
            h.update(field);
        }
        h.update(shared.encoded());
        return h.finalResult();
    }
};

/// The hash of a text of `Transcript.write`, if it is of an exchange with this host key. The key has the same
/// place in it whatever the method.
pub fn hashFor(text: []const u8, host_key: []const u8) ?[32]u8 {
    var r: wire.Reader = .init(text);
    for (0..4) |_| _ = r.string() catch return null;
    if (!std.mem.eql(u8, r.string() catch return null, host_key)) return null;
    var h: [32]u8 = undefined;
    Sha256.hash(text, &h, .{});
    return h;
}

/// RFC 4253 section 7.2. `letter` is 'A' to 'F'.
pub fn deriveKey(out: []u8, shared: *const Shared, exchange_hash: *const [32]u8, letter: u8, session_id: *const [32]u8) void {
    var block: [32]u8 = undefined;
    defer secureZero(u8, &block);
    var done: usize = 0;
    while (done < out.len) {
        var h = Sha256.init(.{});
        h.update(shared.encoded());
        h.update(exchange_hash);
        if (done == 0) {
            h.update(&.{letter});
            h.update(session_id);
        } else {
            h.update(out[0..done]);
        }
        h.final(&block);
        const n = @min(block.len, out.len - done);
        @memcpy(out[done..][0..n], block[0..n]);
        done += n;
    }
}
