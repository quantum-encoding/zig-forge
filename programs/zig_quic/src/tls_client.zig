//! The client side of the TLS 1.3 handshake, for QUIC only (RFC 8446 as profiled by RFC 9001):
//! CRYPTO bytes go in per level, ordered events come out, in the same shape as
//! `zig_tls.Handshake`. The key schedule is zig_tls's; signatures and certificate path checks
//! are std.crypto's. The server is always authenticated: there is no option to skip it.
//!
//! Not offered: pre-shared keys (so no resumption and no 0-RTT) and client certificates.
const std = @import("std");
const crypto = std.crypto;
const tls = @import("zig_tls");
const ks = tls.key_schedule;
const wire = @import("wire.zig");
const Certificate = crypto.Certificate;
const X25519 = crypto.dh.X25519;
const P256 = crypto.ecc.P256;

pub const Event = tls.Event;
pub const Level = tls.Level;

/// Bound on one handshake message, which in practice is the certificate chain.
const max_message = 64 * 1024;
const max_chain = 10;

const ext = struct {
    const server_name = 0;
    const supported_groups = 10;
    const signature_algorithms = 13;
    const alpn = 16;
    const supported_versions = 43;
    const cookie = 44;
    const key_share = 51;
    const quic_transport_parameters = 0x39;
};

const Group = enum(u16) { secp256r1 = 0x0017, x25519 = 0x001d };

/// What the client signs up to accept in CertificateVerify and in chains.
const signature_schemes = [_]u16{ 0x0403, 0x0503, 0x0807, 0x0804, 0x0805, 0x0806, 0x0401, 0x0501, 0x0601 };

pub const Config = struct {
    entropy: tls.Entropy,
    /// Who the server must prove to be: a DNS name, or an IP address literal, which is checked
    /// against the certificate but not sent as SNI (RFC 6066 section 3).
    server_name: []const u8,
    /// Offered in this order; the server must pick one (RFC 9001 section 8.1).
    alpn: []const []const u8,
    /// The trust anchors.
    roots: *const Certificate.Bundle,
    /// Wall clock, for certificate validity only.
    unix_seconds: i64,
    cipher_suites: []const tls.CipherSuite = &.{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 },
};

pub const Error = error{HandshakeFailed} || std.mem.Allocator.Error;

/// Internal errors, one per alert the client can send.
const Alert = error{
    UnexpectedMessage,
    HandshakeFailure,
    BadCertificate,
    UnsupportedCertificate,
    CertificateExpired,
    CertificateUnknown,
    IllegalParameter,
    UnknownCa,
    DecodeError,
    DecryptError,
    ProtocolVersion,
    InternalError,
    MissingExtension,
    UnsupportedExtension,
    NoApplicationProtocol,
};

fn alertCode(e: Alert) u8 {
    return switch (e) {
        error.UnexpectedMessage => 10,
        error.HandshakeFailure => 40,
        error.BadCertificate => 42,
        error.UnsupportedCertificate => 43,
        error.CertificateExpired => 45,
        error.CertificateUnknown => 46,
        error.IllegalParameter => 47,
        error.UnknownCa => 48,
        error.DecodeError => 50,
        error.DecryptError => 51,
        error.ProtocolVersion => 70,
        error.InternalError => 80,
        error.MissingExtension => 109,
        error.UnsupportedExtension => 110,
        error.NoApplicationProtocol => 120,
    };
}

const Internal = Alert || std.mem.Allocator.Error;

const PublicKey = union(enum) {
    p256: crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey,
    p384: crypto.sign.ecdsa.EcdsaP384Sha384.PublicKey,
    ed25519: crypto.sign.Ed25519.PublicKey,
    rsa: struct { key: Certificate.rsa.PublicKey, modulus_len: usize },
};

pub const Handshake = struct {
    gpa: std.mem.Allocator,
    config: *const Config,
    /// Our encoded transport parameters; must stay valid until the handshake completes.
    transport_parameters: []const u8,

    state: State = .start,
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    /// The first ClientHello, kept until the transcript hash is known.
    hello: std.ArrayList(u8) = .empty,
    queue: [8]Queued = undefined,
    queue_len: usize = 0,
    queue_pos: usize = 0,

    client_random: [32]u8 = undefined,
    private_key: [32]u8 = @splat(0),
    group: Group = .x25519,
    cookie: []u8 = "",
    retried: bool = false,
    suite: tls.CipherSuite = .aes_128_gcm_sha256,
    transcript: ks.Transcript = undefined,
    schedule: ks.KeySchedule = undefined,
    client_hs: tls.Secret = .{},
    server_hs: tls.Secret = .{},
    client_app: tls.Secret = .{},
    server_app: tls.Secret = .{},
    server_key: ?PublicKey = null,
    chosen_alpn: ?[]const u8 = null,
    peer_params: ?[]u8 = null,
    /// Set when the server asked for a client certificate; answered with an empty one.
    certificate_requested: bool = false,
    failure: ?u8 = null,

    const State = enum { start, server_hello, encrypted_extensions, certificate_or_request, certificate, certificate_verify, finished, connected, failed };

    const Queued = union(enum) {
        peer_transport_parameters,
        write: struct { level: Level, start: usize, end: usize },
        secret: struct { level: Level, side: tls.Side, secret: *const tls.Secret },
        complete,
    };

    pub fn init(gpa: std.mem.Allocator, config: *const Config, transport_parameters: []const u8) Handshake {
        return .{ .gpa = gpa, .config = config, .transport_parameters = transport_parameters };
    }

    pub fn deinit(hs: *Handshake) void {
        hs.wipeSecrets();
        hs.in.deinit(hs.gpa);
        hs.out.deinit(hs.gpa);
        hs.hello.deinit(hs.gpa);
        hs.gpa.free(hs.cookie);
        if (hs.peer_params) |p| hs.gpa.free(p);
        hs.* = undefined;
    }

    fn wipeSecrets(hs: *Handshake) void {
        crypto.secureZero(u8, &hs.private_key);
        inline for (.{ "client_hs", "server_hs", "client_app", "server_app" }) |f| @field(hs, f).wipe();
        switch (hs.state) {
            .start, .server_hello => {},
            else => hs.schedule.wipe(),
        }
    }

    /// Queue the ClientHello. Call once, then drain `nextEvent`.
    pub fn start(hs: *Handshake) Error!void {
        std.debug.assert(hs.state == .start);
        hs.config.entropy.fill(&hs.client_random);
        hs.sendClientHello() catch |e| return hs.fail(e);
        hs.state = .server_hello;
    }

    /// Handshake bytes the server sent at `level`, in order, cut anywhere. Drain `nextEvent`
    /// before the next call. After an error the handshake is dead and `alert` has the code.
    pub fn feed(hs: *Handshake, level: Level, bytes: []const u8) Error!void {
        if (hs.state == .failed) return error.HandshakeFailed;
        std.debug.assert(hs.queue_pos == hs.queue_len);
        hs.queue_len = 0;
        hs.queue_pos = 0;
        hs.out.clearRetainingCapacity();
        hs.feedInner(level, bytes) catch |e| return hs.fail(e);
    }

    fn feedInner(hs: *Handshake, level: Level, bytes: []const u8) Internal!void {
        var rest = bytes;
        while (rest.len != 0) {
            if (level != hs.readLevel()) return error.UnexpectedMessage;
            const have = hs.in.items.len;
            const want = if (have < 4) 4 else 4 + try hs.messageLen();
            const n = @min(want - have, rest.len);
            try hs.in.appendSlice(hs.gpa, rest[0..n]);
            rest = rest[n..];
            if (hs.in.items.len < 4 or hs.in.items.len < 4 + try hs.messageLen()) continue;
            const before = hs.readLevel();
            try hs.onMessage(hs.in.items[0], hs.in.items);
            hs.in.clearRetainingCapacity();
            // No message may share a flight with the key change before it (RFC 8446 section 5.1).
            if (hs.readLevel() != before and rest.len != 0) return error.UnexpectedMessage;
        }
    }

    pub fn readLevel(hs: *const Handshake) Level {
        return switch (hs.state) {
            .start, .server_hello => .initial,
            .encrypted_extensions, .certificate_or_request, .certificate, .certificate_verify, .finished => .handshake,
            .connected, .failed => .application,
        };
    }

    fn messageLen(hs: *const Handshake) Alert!usize {
        const len = std.mem.readInt(u24, hs.in.items[1..4], .big);
        if (len > max_message) return error.DecodeError;
        return len;
    }

    pub fn nextEvent(hs: *Handshake) ?Event {
        if (hs.queue_pos == hs.queue_len) return null;
        defer hs.queue_pos += 1;
        return switch (hs.queue[hs.queue_pos]) {
            .peer_transport_parameters => .{ .peer_transport_parameters = hs.peer_params.? },
            .write => |w| .{ .write = .{ .level = w.level, .bytes = hs.out.items[w.start..w.end] } },
            .secret => |s| .{ .secret = .{ .level = s.level, .side = s.side, .suite = hs.suite, .secret = s.secret } },
            .complete => .complete,
        };
    }

    fn push(hs: *Handshake, q: Queued) void {
        hs.queue[hs.queue_len] = q;
        hs.queue_len += 1;
    }

    fn fail(hs: *Handshake, e: Internal) Error {
        hs.wipeSecrets();
        hs.queue_len = 0;
        hs.queue_pos = 0;
        hs.state = .failed;
        switch (e) {
            error.OutOfMemory => {
                hs.failure = alertCode(error.InternalError);
                return error.OutOfMemory;
            },
            else => |a| hs.failure = alertCode(a),
        }
        return error.HandshakeFailed;
    }

    /// The TLS alert, once `feed` has failed.
    pub fn alert(hs: *const Handshake) ?u8 {
        return hs.failure;
    }

    pub fn isComplete(hs: *const Handshake) bool {
        return hs.state == .connected;
    }

    /// The protocol the server chose; points into `Config.alpn`.
    pub fn alpn(hs: *const Handshake) ?[]const u8 {
        return hs.chosen_alpn;
    }

    // ---- ClientHello ----

    fn sendClientHello(hs: *Handshake) Internal!void {
        const cfg = hs.config;
        var public_buf: [65]u8 = undefined;
        const public = try hs.newKeyShare(&public_buf);

        var b: Builder = .{ .gpa = hs.gpa, .out = &hs.out };
        const from = hs.out.items.len;
        try b.int(u8, 1);
        const msg = try b.open(u24);
        try b.int(u16, 0x0303);
        try b.raw(&hs.client_random);
        // RFC 9001 section 8.4: no middlebox compatibility mode, so an empty session id.
        try b.int(u8, 0);
        const suites = try b.open(u16);
        for (cfg.cipher_suites) |s| try b.int(u16, @backingInt(s));
        try b.close(u16, suites);
        try b.raw(&.{ 1, 0 });

        const exts = try b.open(u16);
        if (!isIpLiteral(cfg.server_name)) {
            const e = try b.openExt(ext.server_name);
            const list = try b.open(u16);
            try b.int(u8, 0);
            try b.vector(u16, cfg.server_name);
            try b.close(u16, list);
            try b.close(u16, e);
        }
        {
            const e = try b.openExt(ext.supported_groups);
            const list = try b.open(u16);
            for ([_]Group{ .x25519, .secp256r1 }) |g| try b.int(u16, @backingInt(g));
            try b.close(u16, list);
            try b.close(u16, e);
        }
        {
            const e = try b.openExt(ext.signature_algorithms);
            const list = try b.open(u16);
            for (signature_schemes) |s| try b.int(u16, s);
            try b.close(u16, list);
            try b.close(u16, e);
        }
        {
            const e = try b.openExt(ext.alpn);
            const list = try b.open(u16);
            for (cfg.alpn) |name| try b.vector(u8, name);
            try b.close(u16, list);
            try b.close(u16, e);
        }
        {
            const e = try b.openExt(ext.supported_versions);
            try b.raw(&.{ 2, 0x03, 0x04 });
            try b.close(u16, e);
        }
        {
            const e = try b.openExt(ext.key_share);
            const list = try b.open(u16);
            try b.int(u16, @backingInt(hs.group));
            try b.vector(u16, public);
            try b.close(u16, list);
            try b.close(u16, e);
        }
        if (hs.cookie.len != 0) {
            const e = try b.openExt(ext.cookie);
            try b.vector(u16, hs.cookie);
            try b.close(u16, e);
        }
        {
            const e = try b.openExt(ext.quic_transport_parameters);
            try b.raw(hs.transport_parameters);
            try b.close(u16, e);
        }
        try b.close(u16, exts);
        try b.close(u24, msg);

        const bytes = hs.out.items[from..];
        if (hs.retried) {
            hs.transcript.update(bytes);
        } else {
            try hs.hello.appendSlice(hs.gpa, bytes);
        }
        hs.push(.{ .write = .{ .level = .initial, .start = from, .end = hs.out.items.len } });
    }

    fn newKeyShare(hs: *Handshake, out: *[65]u8) Alert![]const u8 {
        switch (hs.group) {
            .x25519 => {
                hs.config.entropy.fill(&hs.private_key);
                out[0..32].* = X25519.recoverPublicKey(hs.private_key);
                return out[0..32];
            },
            .secp256r1 => {
                // One draw in 2^32 is out of range; repeated misses mean a broken source.
                for (0..16) |_| {
                    hs.config.entropy.fill(&hs.private_key);
                    P256.scalar.rejectNonCanonical(hs.private_key, .big) catch continue;
                    const p = P256.basePoint.mul(hs.private_key, .big) catch continue;
                    out.* = p.toUncompressedSec1();
                    return out;
                }
                return error.InternalError;
            },
        }
    }

    // ---- server messages ----

    fn onMessage(hs: *Handshake, kind: u8, msg: []const u8) Internal!void {
        const body = msg[4..];
        switch (hs.state) {
            .server_hello => {
                if (kind != 2) return error.UnexpectedMessage;
                try hs.onServerHello(msg);
            },
            .encrypted_extensions => {
                if (kind != 8) return error.UnexpectedMessage;
                try hs.onEncryptedExtensions(body);
                hs.transcript.update(msg);
                hs.state = .certificate_or_request;
            },
            .certificate_or_request, .certificate => {
                if (kind == 13 and hs.state == .certificate_or_request) {
                    // CertificateRequest: only its context matters, and must be empty here.
                    var r: Parser = .{ .buf = body };
                    if ((try r.vector(u8)).len != 0) return error.IllegalParameter;
                    _ = try r.vector(u16);
                    try r.end();
                    hs.certificate_requested = true;
                    hs.state = .certificate;
                } else {
                    if (kind != 11) return error.UnexpectedMessage;
                    try hs.onCertificate(body);
                    hs.state = .certificate_verify;
                }
                hs.transcript.update(msg);
            },
            .certificate_verify => {
                if (kind != 15) return error.UnexpectedMessage;
                try hs.onCertificateVerify(body);
                hs.transcript.update(msg);
                hs.state = .finished;
            },
            .finished => {
                if (kind != 20) return error.UnexpectedMessage;
                try hs.onFinished(msg);
            },
            // NewSessionTicket, which this client has no use for. A KeyUpdate here is
            // forbidden in QUIC (RFC 9001 section 6).
            .connected => if (kind != 4) return error.UnexpectedMessage else try checkTicket(body),
            .start, .failed => return error.UnexpectedMessage,
        }
    }

    fn onServerHello(hs: *Handshake, msg: []const u8) Internal!void {
        var r: Parser = .{ .buf = msg[4..] };
        if (try r.int(u16) != 0x0303) return error.IllegalParameter;
        const random = try r.take(32);
        if ((try r.vector(u8)).len != 0) return error.IllegalParameter;
        const suite_id = try r.int(u16);
        if (try r.int(u8) != 0) return error.IllegalParameter;
        const suite = for (hs.config.cipher_suites) |s| {
            if (@backingInt(s) == suite_id) break s;
        } else return error.IllegalParameter;
        const is_retry = std.mem.eql(u8, random, &crypto.tls.hello_retry_request_sequence);

        var version: ?u16 = null;
        var share: ?struct { group: u16, key: []const u8 } = null;
        var cookie: ?[]const u8 = null;
        var it: Extensions = .{ .r = .{ .buf = try r.vector(u16) } };
        try r.end();
        while (try it.next()) |e| {
            var x: Parser = .{ .buf = e.data };
            switch (e.type) {
                ext.supported_versions => version = try x.int(u16),
                ext.key_share => {
                    const group = try x.int(u16);
                    share = .{ .group = group, .key = if (is_retry) "" else try x.vector(u16) };
                },
                ext.cookie => {
                    if (!is_retry) return error.UnsupportedExtension;
                    cookie = try x.vector(u16);
                },
                else => return error.UnsupportedExtension,
            }
            try x.end();
        }
        if (version != 0x0304) return error.ProtocolVersion;

        if (is_retry) {
            if (hs.retried) return error.UnexpectedMessage;
            // It must ask for something that changes the ClientHello.
            if (share == null and cookie == null) return error.IllegalParameter;
            if (share) |s| {
                // Only P-256 was offered without a share.
                if (s.group != @backingInt(Group.secp256r1)) return error.IllegalParameter;
                hs.group = .secp256r1;
            }
            if (cookie) |c| {
                if (c.len == 0) return error.DecodeError;
                hs.cookie = try hs.gpa.dupe(u8, c);
            }
            hs.suite = suite;
            hs.retried = true;
            hs.transcript = .initRetry(suite.hash(), hs.hello.items);
            hs.transcript.update(msg);
            return hs.sendClientHello();
        }

        if (hs.retried) {
            if (suite != hs.suite) return error.IllegalParameter;
        } else {
            hs.transcript = .init(suite.hash());
            hs.transcript.update(hs.hello.items);
        }
        hs.suite = suite;
        hs.hello.clearAndFree(hs.gpa);
        const s = share orelse return error.MissingExtension;
        if (s.group != @backingInt(hs.group)) return error.IllegalParameter;
        var shared = try hs.sharedSecret(s.key);
        defer crypto.secureZero(u8, &shared);
        crypto.secureZero(u8, &hs.private_key);

        hs.transcript.update(msg);
        const digest = hs.transcript.peek();
        hs.schedule = .init(suite.hash(), null);
        hs.schedule.advance(&shared);
        hs.client_hs = hs.schedule.derive("c hs traffic", digest.slice());
        hs.server_hs = hs.schedule.derive("s hs traffic", digest.slice());
        hs.state = .encrypted_extensions;
        hs.push(.{ .secret = .{ .level = .handshake, .side = .server, .secret = &hs.server_hs } });
        hs.push(.{ .secret = .{ .level = .handshake, .side = .client, .secret = &hs.client_hs } });
    }

    fn sharedSecret(hs: *const Handshake, peer: []const u8) Alert![32]u8 {
        switch (hs.group) {
            .x25519 => {
                if (peer.len != 32) return error.IllegalParameter;
                // Fails on an all-zero result, as RFC 8446 section 7.4.2 requires.
                return X25519.scalarmult(hs.private_key, peer[0..32].*) catch return error.IllegalParameter;
            },
            .secp256r1 => {
                if (peer.len != 65 or peer[0] != 4) return error.IllegalParameter;
                const point = P256.fromSec1(peer) catch return error.IllegalParameter;
                const q = point.mul(hs.private_key, .big) catch return error.IllegalParameter;
                return q.affineCoordinates().x.toBytes(.big);
            },
        }
    }

    fn onEncryptedExtensions(hs: *Handshake, body: []const u8) Internal!void {
        var r: Parser = .{ .buf = body };
        var it: Extensions = .{ .r = .{ .buf = try r.vector(u16) } };
        try r.end();
        while (try it.next()) |e| {
            var x: Parser = .{ .buf = e.data };
            switch (e.type) {
                ext.server_name => {
                    if (isIpLiteral(hs.config.server_name)) return error.UnsupportedExtension;
                    if (e.data.len != 0) return error.DecodeError;
                },
                ext.supported_groups => {},
                ext.alpn => {
                    var list: Parser = .{ .buf = try x.vector(u16) };
                    try x.end();
                    const name = try list.vector(u8);
                    try list.end();
                    hs.chosen_alpn = for (hs.config.alpn) |a| {
                        if (std.mem.eql(u8, a, name)) break a;
                    } else return error.IllegalParameter;
                },
                ext.quic_transport_parameters => {
                    hs.peer_params = try hs.gpa.dupe(u8, e.data);
                },
                else => return error.UnsupportedExtension,
            }
        }
        if (hs.chosen_alpn == null) return error.NoApplicationProtocol;
        // RFC 9001 section 8.2.
        if (hs.peer_params == null) return error.MissingExtension;
        hs.push(.peer_transport_parameters);
    }

    fn onCertificate(hs: *Handshake, body: []const u8) Alert!void {
        var r: Parser = .{ .buf = body };
        if ((try r.vector(u8)).len != 0) return error.IllegalParameter;
        var list: Parser = .{ .buf = try r.vector(u24) };
        try r.end();
        if (list.buf.len == 0) return error.DecodeError;

        const now = hs.config.unix_seconds;
        var trusted = false;
        var prev: ?Certificate.Parsed = null;
        var intermediates: u32 = 0;
        var count: usize = 0;
        while (list.pos < list.buf.len) : (count += 1) {
            if (count == max_chain) return error.BadCertificate;
            const der = try list.vector(u24);
            _ = try list.vector(u16);
            // Certificates after the one a root vouches for are only read past.
            if (trusted) continue;
            const cert: Certificate = .{ .buffer = der, .index = 0 };
            const subject = cert.parse() catch return error.BadCertificate;
            if (!subject.server_auth) return error.UnsupportedCertificate;
            if (prev) |p| {
                p.verify(subject, now) catch |e| return pathError(e);
                if (subject.basic_constraints.path_len) |max| {
                    if (intermediates > max) return error.BadCertificate;
                }
                if (!subject.isSelfIssued()) intermediates += 1;
            } else {
                subject.verifyHostName(hs.config.server_name) catch return error.BadCertificate;
                hs.server_key = try publicKey(&subject);
            }
            if (hs.config.roots.verify(subject, now)) {
                trusted = true;
            } else |e| switch (e) {
                error.CertificateIssuerNotFound => {},
                else => |other| return pathError(other),
            }
            prev = subject;
        }
        if (!trusted) return error.UnknownCa;
    }

    fn onCertificateVerify(hs: *Handshake, body: []const u8) Alert!void {
        var r: Parser = .{ .buf = body };
        const scheme = try r.int(u16);
        const sig = try r.vector(u16);
        try r.end();
        const digest = hs.transcript.peek();
        const prefix: [64]u8 = @splat(' ');
        const parts = [_][]const u8{ &prefix, "TLS 1.3, server CertificateVerify\x00", digest.slice() };
        try verifySignature(&hs.server_key.?, scheme, sig, &parts);
    }

    fn onFinished(hs: *Handshake, msg: []const u8) Internal!void {
        const h = hs.suite.hash();
        var digest = hs.transcript.peek();
        const want = ks.finishedMac(h, hs.server_hs.slice(), digest.slice());
        if (!want.eql(msg[4..])) return error.DecryptError;
        hs.transcript.update(msg);
        digest = hs.transcript.peek();
        hs.schedule.advance(null);
        hs.client_app = hs.schedule.derive("c ap traffic", digest.slice());
        hs.server_app = hs.schedule.derive("s ap traffic", digest.slice());

        const from = hs.out.items.len;
        if (hs.certificate_requested) {
            const none = [_]u8{ 11, 0, 0, 4, 0, 0, 0, 0 };
            try hs.out.appendSlice(hs.gpa, &none);
            hs.transcript.update(&none);
            digest = hs.transcript.peek();
        }
        const mac = ks.finishedMac(h, hs.client_hs.slice(), digest.slice());
        try hs.out.appendSlice(hs.gpa, &.{ 20, 0, 0, mac.len });
        try hs.out.appendSlice(hs.gpa, mac.slice());
        hs.push(.{ .write = .{ .level = .handshake, .start = from, .end = hs.out.items.len } });
        hs.push(.{ .secret = .{ .level = .application, .side = .server, .secret = &hs.server_app } });
        hs.push(.{ .secret = .{ .level = .application, .side = .client, .secret = &hs.client_app } });
        hs.push(.complete);
        hs.state = .connected;
    }
};

fn checkTicket(body: []const u8) Alert!void {
    var r: Parser = .{ .buf = body };
    _ = try r.take(8);
    _ = try r.vector(u8);
    if ((try r.vector(u16)).len == 0) return error.DecodeError;
    _ = try r.vector(u16);
    try r.end();
}

fn pathError(e: Certificate.Bundle.VerifyError) Alert {
    return switch (e) {
        error.CertificateExpired, error.CertificateNotYetValid => error.CertificateExpired,
        error.CertificateIssuerNotFound => error.UnknownCa,
        error.CertificateSignatureAlgorithmUnsupported,
        error.CertificateSignatureNamedCurveUnsupported,
        error.CertificateSignatureUnsupportedBitCount,
        => error.UnsupportedCertificate,
        else => error.BadCertificate,
    };
}

fn publicKey(cert: *const Certificate.Parsed) Alert!PublicKey {
    const bytes = cert.pubKey();
    switch (cert.pub_key_algo) {
        .X9_62_id_ecPublicKey => |curve| switch (curve) {
            .X9_62_prime256v1 => return .{ .p256 = crypto.sign.ecdsa.EcdsaP256Sha256.PublicKey.fromSec1(bytes) catch return error.BadCertificate },
            .secp384r1 => return .{ .p384 = crypto.sign.ecdsa.EcdsaP384Sha384.PublicKey.fromSec1(bytes) catch return error.BadCertificate },
            else => return error.UnsupportedCertificate,
        },
        .curveEd25519 => {
            if (bytes.len != 32) return error.BadCertificate;
            return .{ .ed25519 = crypto.sign.Ed25519.PublicKey.fromBytes(bytes[0..32].*) catch return error.BadCertificate };
        },
        .rsaEncryption => {
            const parts = Certificate.rsa.PublicKey.parseDer(bytes) catch return error.BadCertificate;
            return .{ .rsa = .{
                .key = Certificate.rsa.PublicKey.fromBytes(parts.exponent, parts.modulus) catch return error.BadCertificate,
                .modulus_len = parts.modulus.len,
            } };
        },
        .rsassa_pss => return error.UnsupportedCertificate,
    }
}

/// CertificateVerify: only schemes TLS 1.3 allows there, so never RSA PKCS#1 v1.5.
fn verifySignature(key: *const PublicKey, scheme: u16, sig: []const u8, parts: []const []const u8) Alert!void {
    switch (key.*) {
        .p256 => |k| {
            if (scheme != 0x0403) return error.IllegalParameter;
            try verifyEcdsa(crypto.sign.ecdsa.EcdsaP256Sha256, k, sig, parts);
        },
        .p384 => |k| {
            if (scheme != 0x0503) return error.IllegalParameter;
            try verifyEcdsa(crypto.sign.ecdsa.EcdsaP384Sha384, k, sig, parts);
        },
        .ed25519 => |k| {
            if (scheme != 0x0807) return error.IllegalParameter;
            if (sig.len != 64) return error.DecryptError;
            var v = crypto.sign.Ed25519.Signature.fromBytes(sig[0..64].*).verifier(k) catch return error.DecryptError;
            for (parts) |p| v.update(p);
            v.verify() catch return error.DecryptError;
        },
        .rsa => |k| switch (scheme) {
            0x0804 => try verifyPss(crypto.hash.sha2.Sha256, k.key, k.modulus_len, sig, parts),
            0x0805 => try verifyPss(crypto.hash.sha2.Sha384, k.key, k.modulus_len, sig, parts),
            0x0806 => try verifyPss(crypto.hash.sha2.Sha512, k.key, k.modulus_len, sig, parts),
            else => return error.IllegalParameter,
        },
    }
}

fn verifyEcdsa(comptime Ecdsa: type, key: Ecdsa.PublicKey, sig: []const u8, parts: []const []const u8) Alert!void {
    const s = Ecdsa.Signature.fromDer(sig) catch return error.DecryptError;
    var v = s.verifier(key) catch return error.DecryptError;
    for (parts) |p| v.update(p);
    v.verify() catch return error.DecryptError;
}

fn verifyPss(comptime Hash: type, key: Certificate.rsa.PublicKey, modulus_len: usize, sig: []const u8, parts: []const []const u8) Alert!void {
    switch (modulus_len) {
        inline 256, 384, 512 => |n| {
            if (sig.len != n) return error.DecryptError;
            Certificate.rsa.PSSSignature.concatVerify(n, sig[0..n], parts, key, Hash) catch return error.DecryptError;
        },
        // 1024-bit keys and odd sizes.
        else => return error.UnsupportedCertificate,
    }
}

fn isIpLiteral(name: []const u8) bool {
    if (std.mem.findScalar(u8, name, ':') != null) return true;
    if (std.Io.net.Ip4Address.parse(name, 0)) |_| return true else |_| return false;
}

// ---- TLS presentation language ----

const Parser = struct {
    buf: []const u8,
    pos: usize = 0,

    fn take(p: *Parser, n: usize) Alert![]const u8 {
        if (n > p.buf.len - p.pos) return error.DecodeError;
        defer p.pos += n;
        return p.buf[p.pos..][0..n];
    }

    fn int(p: *Parser, comptime T: type) Alert!T {
        const n = @divExact(@bitSizeOf(T), 8);
        return std.mem.readInt(T, (try p.take(n))[0..n], .big);
    }

    fn vector(p: *Parser, comptime Len: type) Alert![]const u8 {
        return p.take(try p.int(Len));
    }

    fn end(p: *const Parser) Alert!void {
        if (p.pos != p.buf.len) return error.DecodeError;
    }
};

/// Extensions of one message; a repeated type is refused (RFC 8446 section 4.2).
const Extensions = struct {
    r: Parser,
    seen: [16]u16 = undefined,
    seen_len: usize = 0,

    fn next(it: *Extensions) Alert!?struct { type: u16, data: []const u8 } {
        if (it.r.pos == it.r.buf.len) return null;
        const t = try it.r.int(u16);
        const data = try it.r.vector(u16);
        if (std.mem.findScalar(u16, it.seen[0..it.seen_len], t) != null) return error.IllegalParameter;
        if (it.seen_len == it.seen.len) return error.DecodeError;
        it.seen[it.seen_len] = t;
        it.seen_len += 1;
        return .{ .type = t, .data = data };
    }
};

const Builder = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),

    const BuildError = Alert || std.mem.Allocator.Error;

    fn raw(b: Builder, bytes: []const u8) BuildError!void {
        try b.out.appendSlice(b.gpa, bytes);
    }

    fn int(b: Builder, comptime T: type, v: T) BuildError!void {
        var tmp: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .big);
        try b.raw(&tmp);
    }

    fn vector(b: Builder, comptime Len: type, bytes: []const u8) BuildError!void {
        try b.int(Len, std.math.cast(Len, bytes.len) orelse return error.InternalError);
        try b.raw(bytes);
    }

    fn open(b: Builder, comptime Len: type) BuildError!usize {
        try b.int(Len, 0);
        return b.out.items.len;
    }

    fn close(b: Builder, comptime Len: type, mark: usize) BuildError!void {
        const len = std.math.cast(Len, b.out.items.len - mark) orelse return error.InternalError;
        const n = @divExact(@bitSizeOf(Len), 8);
        std.mem.writeInt(Len, b.out.items[mark - n ..][0..n], len, .big);
    }

    fn openExt(b: Builder, t: u16) BuildError!usize {
        try b.int(u16, t);
        return b.open(u16);
    }
};
