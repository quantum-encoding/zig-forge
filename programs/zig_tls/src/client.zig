//! The client side of the TLS 1.3 handshake (RFC 8446) with no transport attached, in the same
//! shape as the server's `Handshake`: bytes go in per encryption level, ordered events come out.
//! `ClientConnection` drives it through records, a QUIC stack through CRYPTO frames (RFC 9001).
//! It performs no I/O, reads no clock and draws no randomness of its own.
//!
//! The server is always authenticated. Not offered: pre-shared keys (so no resumption and no
//! 0-RTT) and client certificates.

const std = @import("std");
const ks = @import("key_schedule.zig");
const m = @import("messages.zig");
const kx = @import("key_exchange.zig");
const wire = @import("wire.zig");
const trust = @import("trust.zig");
const flight = @import("flight.zig");
const handshake = @import("handshake.zig");

const Secret = ks.Secret;
const Level = flight.Level;
pub const Error = m.Error;

/// One connection's settings, or many connections' to the same server; never written.
/// Everything it points at must outlive them.
pub const ClientConfig = struct {
    entropy: handshake.Entropy,
    /// Who the server must prove to be: a DNS name, or an IP address literal, which is checked
    /// against the certificate but not sent as SNI (RFC 6066 section 3).
    server_name: []const u8,
    trust: trust.Policy,
    /// Unix seconds, for certificate validity only. The caller knows best how far its clock can
    /// be believed.
    now: i64,
    /// Offered in this order.
    alpn: []const []const u8 = &.{},
    /// Fail with NoApplicationProtocol when `alpn` is not empty and the server picks none. Off,
    /// `alpn()` is then null. Always on for QUIC.
    require_alpn: bool = true,
    cipher_suites: []const ks.CipherSuite = &.{ .aes_128_gcm_sha256, .aes_256_gcm_sha384, .chacha20_poly1305_sha256 },
    /// A share is sent for the first; the server may ask for any other.
    groups: []const m.NamedGroup = &.{ .x25519, .secp256r1, .secp384r1 },
    /// Bound on one handshake message, in practice the certificate chain.
    max_message_len: u24 = 64 * 1024,
    /// Smallest RSA key a server may have.
    min_rsa_bits: u16 = 2048,
};

/// Slices must stay valid until the handshake completes.
pub const ClientOptions = struct {
    transport: Transport = .tls,
    /// Look like a TLS 1.2 resumption to middleboxes (RFC 8446 appendix D.4). Never in QUIC.
    middlebox_compat: bool = true,
    /// Further extensions for the ClientHello. The server may then answer with the same types in
    /// EncryptedExtensions; the answers are not looked at.
    extensions: []const handshake.Extension = &.{},

    pub const Transport = union(enum) {
        tls,
        /// Our quic_transport_parameters body.
        quic: []const u8,
    };
};

pub const ClientHandshake = struct {
    gpa: std.mem.Allocator,
    config: *const ClientConfig,
    options: ClientOptions,
    state: State = .start,

    in: std.ArrayListUnmanaged(u8) = .empty,
    flight: flight.Flight = .{},
    /// The ClientHello the server has yet to answer: which hash covers it is not known before.
    hello: std.ArrayListUnmanaged(u8) = .empty,

    client_random: [32]u8 = @splat(0),
    session_id: [32]u8 = undefined,
    session_id_len: u8 = 0,
    key: ?kx.KeyPair = null,
    group: m.NamedGroup = .x25519,
    cookie: []u8 = &.{},
    retried: bool = false,
    suite: ks.CipherSuite = .aes_128_gcm_sha256,
    transcript: ks.Transcript = undefined,
    schedule: ?ks.KeySchedule = null,

    client_hs: Secret = .{},
    server_hs: Secret = .{},
    client_app: Secret = .{},
    server_app: Secret = .{},
    exporter: Secret = .{},

    server_key: ?trust.PublicKey = null,
    /// The SignatureScheme of the server's CertificateVerify.
    peer_scheme: u16 = 0,
    chosen_alpn: ?[]const u8 = null,
    peer_params: ?[]u8 = null,
    /// The server asked for a client certificate, and gets an empty one.
    certificate_requested: bool = false,
    key_update_unsent: bool = false,
    failure: ?m.AlertDescription = null,

    const State = enum { start, server_hello, encrypted_extensions, certificate_or_request, certificate, certificate_verify, finished, connected, failed };

    /// Allocates nothing yet.
    pub fn init(gpa: std.mem.Allocator, config: *const ClientConfig, options: ClientOptions) ClientHandshake {
        return .{ .gpa = gpa, .config = config, .options = options };
    }

    pub fn deinit(hs: *ClientHandshake) void {
        hs.wipeSecrets();
        hs.in.deinit(hs.gpa);
        hs.flight.out.deinit(hs.gpa);
        hs.hello.deinit(hs.gpa);
        hs.gpa.free(hs.cookie);
        if (hs.peer_params) |p| hs.gpa.free(p);
        hs.* = undefined;
    }

    fn wipeSecrets(hs: *ClientHandshake) void {
        inline for (.{ "client_hs", "server_hs", "client_app", "server_app", "exporter" }) |f| @field(hs, f).wipe();
        if (hs.schedule) |*s| s.wipe();
        if (hs.key) |*k| k.wipe();
    }

    /// Queue the ClientHello. Call once, then drain `nextEvent`.
    pub fn start(hs: *ClientHandshake) Error!void {
        if (hs.state != .start) return hs.fail(error.InternalError);
        const cfg = hs.config;
        const quic = hs.options.transport == .quic;
        if (cfg.groups.len == 0 or cfg.cipher_suites.len == 0 or !validName(cfg.server_name)) return hs.fail(error.InternalError);
        // RFC 9001 section 8.1.
        if (quic and cfg.alpn.len == 0) return hs.fail(error.InternalError);
        cfg.entropy.fill(&hs.client_random);
        if (hs.options.middlebox_compat and !quic) {
            cfg.entropy.fill(&hs.session_id);
            hs.session_id_len = 32;
        }
        hs.group = cfg.groups[0];
        hs.sendClientHello() catch |e| return hs.fail(e);
        hs.state = .server_hello;
    }

    /// Handshake bytes the server sent at `level`, in order, cut anywhere. Drain `nextEvent`
    /// before the next call. After an error the handshake is dead: `alert` says what to tell
    /// the server, and events queued by the failing call are dropped.
    pub fn feed(hs: *ClientHandshake, level: Level, bytes: []const u8) Error!void {
        if (hs.state == .failed) return error.UnexpectedMessage;
        // Undrained events would be overwritten: a bug in the caller, not in the server.
        if (!hs.flight.drained()) return hs.fail(error.InternalError);
        hs.flight.reset();
        hs.feedInner(level, bytes) catch |e| return hs.fail(e);
    }

    fn feedInner(hs: *ClientHandshake, level: Level, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            if (level != hs.readLevel()) return error.UnexpectedMessage;
            const have = hs.in.items.len;
            const want = if (have < 4) 4 else 4 + try hs.messageLen();
            const n = @min(want - have, rest.len);
            try hs.in.appendSlice(hs.gpa, rest[0..n]);
            rest = rest[n..];
            if (hs.in.items.len < 4) return;
            if (hs.in.items.len < 4 + try hs.messageLen()) continue;

            const keys_changed = try hs.onMessage(hs.in.items);
            hs.in.clearRetainingCapacity();
            // RFC 8446 section 5.1: a message before a key change ends its record.
            if (keys_changed and rest.len != 0) return error.UnexpectedMessage;
        }
    }

    pub fn readLevel(hs: *const ClientHandshake) Level {
        return switch (hs.state) {
            .start, .server_hello => .initial,
            .encrypted_extensions, .certificate_or_request, .certificate, .certificate_verify, .finished => .handshake,
            .connected, .failed => .application,
        };
    }

    /// True between the pieces of one handshake message: nothing else may arrive then.
    pub fn midMessage(hs: *const ClientHandshake) bool {
        return hs.in.items.len != 0;
    }

    /// Judge type and length before buffering the body.
    fn messageLen(hs: *const ClientHandshake) Error!usize {
        const kind: m.HandshakeType = @fromBackingInt(@intCast(hs.in.items[0]));
        const expected = switch (hs.state) {
            .start, .failed => false,
            .server_hello => kind == .server_hello,
            .encrypted_extensions => kind == .encrypted_extensions,
            .certificate_or_request => kind == .certificate or kind == .certificate_request,
            .certificate => kind == .certificate,
            .certificate_verify => kind == .certificate_verify,
            .finished => kind == .finished,
            // RFC 9001 section 6: QUIC has its own key update.
            .connected => kind == .new_session_ticket or (kind == .key_update and hs.options.transport == .tls),
        };
        if (!expected) return error.UnexpectedMessage;
        const len = std.mem.readInt(u24, hs.in.items[1..4], .big);
        const max: u24 = switch (kind) {
            .finished => ks.max_hash_len,
            .key_update => 1,
            else => hs.config.max_message_len,
        };
        if (len > max) return error.DecodeError;
        return len;
    }

    pub fn nextEvent(hs: *ClientHandshake) ?flight.Event {
        return hs.flight.next(hs.suite, hs.peer_params);
    }

    fn fail(hs: *ClientHandshake, e: Error) Error {
        hs.flight.reset();
        hs.wipeSecrets();
        hs.state = .failed;
        hs.failure = m.alertFor(e);
        return e;
    }

    // ---- what was negotiated ----

    pub fn alert(hs: *const ClientHandshake) ?m.AlertDescription {
        return hs.failure;
    }

    pub fn isComplete(hs: *const ClientHandshake) bool {
        return hs.state == .connected;
    }

    /// The protocol the server chose; points into `ClientConfig.alpn`.
    pub fn alpn(hs: *const ClientHandshake) ?[]const u8 {
        return hs.chosen_alpn;
    }

    /// Keying material for the application (RFC 8446 section 7.5). Only once complete.
    pub fn exportKeyingMaterial(hs: *const ClientHandshake, label: []const u8, context: []const u8, out: []u8) error{ NotComplete, InvalidLength }!void {
        if (hs.state != .connected) return error.NotComplete;
        return ks.exportKeyingMaterial(hs.suite.hash(), hs.exporter.slice(), label, context, out);
    }

    // ---- ClientHello ----

    fn sendClientHello(hs: *ClientHandshake) Error!void {
        const cfg = hs.config;
        if (hs.key == null or hs.key.?.group != hs.group) hs.key = try kx.KeyPair.generate(hs.group, cfg.entropy);
        const w = hs.flight.writer(hs.gpa);
        const from = hs.flight.out.items.len;
        try w.int(u8, @backingInt(m.HandshakeType.client_hello));
        const message = try w.open(u24);
        try w.int(u16, 0x0303);
        try w.raw(&hs.client_random);
        try w.vector(u8, hs.session_id[0..hs.session_id_len]);
        const suites = try w.open(u16);
        for (cfg.cipher_suites) |s| try w.int(u16, @backingInt(s));
        try w.close(u16, suites);
        try w.vector(u8, &.{0});

        const extensions = try w.open(u16);
        if (!isIpLiteral(cfg.server_name)) {
            const e = try openExtension(w, m.ext.server_name);
            const list = try w.open(u16);
            try w.int(u8, 0);
            try w.vector(u16, cfg.server_name);
            try w.close(u16, list);
            try w.close(u16, e);
        }
        {
            const e = try openExtension(w, m.ext.supported_versions);
            try w.vector(u8, &.{ 0x03, 0x04 });
            try w.close(u16, e);
        }
        {
            const e = try openExtension(w, m.ext.supported_groups);
            const list = try w.open(u16);
            for (cfg.groups) |g| try w.int(u16, @backingInt(g));
            try w.close(u16, list);
            try w.close(u16, e);
        }
        {
            const e = try openExtension(w, m.ext.signature_algorithms);
            const list = try w.open(u16);
            for (trust.accepted_schemes) |s| try w.int(u16, s);
            try w.close(u16, list);
            try w.close(u16, e);
        }
        if (cfg.alpn.len != 0) {
            const e = try openExtension(w, m.ext.alpn);
            const list = try w.open(u16);
            for (cfg.alpn) |name| {
                if (name.len == 0) return error.InternalError;
                try w.vector(u8, name);
            }
            try w.close(u16, list);
            try w.close(u16, e);
        }
        {
            const e = try openExtension(w, m.ext.key_share);
            const list = try w.open(u16);
            try w.int(u16, @backingInt(hs.group));
            try w.vector(u16, hs.key.?.publicSlice());
            try w.close(u16, list);
            try w.close(u16, e);
        }
        if (hs.cookie.len != 0) {
            const e = try openExtension(w, m.ext.cookie);
            try w.vector(u16, hs.cookie);
            try w.close(u16, e);
        }
        for (hs.options.extensions) |x| {
            try w.int(u16, x.type);
            try w.vector(u16, x.data);
        }
        switch (hs.options.transport) {
            .tls => {},
            .quic => |params| {
                try w.int(u16, m.ext.quic_transport_parameters);
                try w.vector(u16, params);
            },
        }
        try w.close(u16, extensions);
        try w.close(u24, message);

        hs.hello.clearRetainingCapacity();
        try hs.hello.appendSlice(hs.gpa, hs.flight.out.items[from..]);
        hs.flight.pushWrite(.initial, from);
    }

    // ---- server messages ----

    /// Returns whether the server's sending keys changed.
    fn onMessage(hs: *ClientHandshake, msg: []const u8) Error!bool {
        const body = msg[4..];
        switch (@as(m.HandshakeType, @fromBackingInt(@intCast(msg[0])))) {
            .server_hello => {
                try hs.onServerHello(msg);
                return true;
            },
            .encrypted_extensions => {
                try hs.onEncryptedExtensions(body);
                hs.state = .certificate_or_request;
            },
            .certificate_request => {
                try onCertificateRequest(body);
                hs.certificate_requested = true;
                hs.state = .certificate;
            },
            .certificate => {
                try hs.onCertificate(body);
                hs.state = .certificate_verify;
            },
            .certificate_verify => {
                try hs.onCertificateVerify(body);
                hs.state = .finished;
            },
            .finished => {
                try hs.onFinished(msg);
                return true;
            },
            .new_session_ticket => {
                try checkTicket(body);
                return false; // of no use without resumption
            },
            .key_update => {
                try hs.onKeyUpdate(body);
                return true;
            },
            else => return error.UnexpectedMessage,
        }
        hs.transcript.update(msg);
        return false;
    }

    fn onServerHello(hs: *ClientHandshake, msg: []const u8) Error!void {
        var r = wire.Reader.init(msg[4..]);
        const legacy_version = try r.int(u16);
        const random = try r.take(32);
        const session_id = try r.vector(u8);
        const suite_id = try r.int(u16);
        const compression = try r.int(u8);
        // Servers before TLS 1.3 may end here.
        const extensions = if (r.remaining() == 0) "" else try r.vector(u16);
        try r.finish();
        const is_retry = std.mem.eql(u8, random, &m.hello_retry_random);

        var version: ?u16 = null;
        var share: ?struct { group: u16, key: []const u8 } = null;
        var cookie: ?[]const u8 = null;
        var unknown = false;
        var it: m.ExtensionIterator = .{ .r = .init(extensions) };
        while (try it.next()) |e| {
            var x = wire.Reader.init(e.data);
            switch (e.type) {
                m.ext.supported_versions => version = try x.int(u16),
                m.ext.key_share => {
                    const group = try x.int(u16);
                    share = .{ .group = group, .key = if (is_retry) "" else try x.vector(u16) };
                },
                m.ext.cookie => {
                    if (!is_retry) return error.UnsupportedExtension;
                    cookie = try x.vector(u16);
                    if (cookie.?.len == 0) return error.DecodeError;
                },
                else => {
                    unknown = true;
                    continue;
                },
            }
            try x.finish();
        }
        // Without supported_versions this is an older server, whose other extensions are not
        // ours to judge.
        if (version == null) return error.ProtocolVersion;
        if (version != 0x0304 or legacy_version != 0x0303) return error.IllegalParameter;
        if (unknown) return error.UnsupportedExtension;
        if (compression != 0 or !std.mem.eql(u8, session_id, hs.session_id[0..hs.session_id_len])) return error.IllegalParameter;
        const suite = for (hs.config.cipher_suites) |s| {
            if (@backingInt(s) == suite_id) break s;
        } else return error.IllegalParameter;

        if (is_retry) {
            if (hs.retried) return error.UnexpectedMessage;
            // It must ask for something that changes the ClientHello.
            if (share == null and cookie == null) return error.IllegalParameter;
            if (share) |s| {
                const group = for (hs.config.groups) |g| {
                    if (@backingInt(g) == s.group) break g;
                } else return error.IllegalParameter;
                if (group == hs.group) return error.IllegalParameter; // it has that share already
                hs.group = group;
            }
            if (cookie) |c| hs.cookie = try hs.gpa.dupe(u8, c);
            hs.suite = suite;
            hs.retried = true;
            hs.transcript = .initRetry(suite.hash(), hs.hello.items);
            hs.transcript.update(msg);
            return hs.sendClientHello();
        }

        if (!hs.retried) hs.transcript = .init(suite.hash()) else if (suite != hs.suite) return error.IllegalParameter;
        hs.suite = suite;
        hs.transcript.update(hs.hello.items);
        hs.transcript.update(msg);
        hs.hello.clearAndFree(hs.gpa);
        const s = share orelse return error.MissingExtension;
        if (s.group != @backingInt(hs.group)) return error.IllegalParameter;
        var shared = try hs.key.?.agree(s.key);
        defer shared.wipe();
        hs.key.?.wipe();

        const th = hs.transcript.peek();
        hs.schedule = .init(suite.hash(), null);
        hs.schedule.?.advance(shared.slice());
        hs.client_hs = hs.schedule.?.derive("c hs traffic", th.slice());
        hs.server_hs = hs.schedule.?.derive("s hs traffic", th.slice());
        hs.flight.push(.{ .secret = .{ .level = .handshake, .side = .server, .secret = &hs.server_hs } });
        hs.flight.push(.{ .secret = .{ .level = .handshake, .side = .client, .secret = &hs.client_hs } });
        hs.state = .encrypted_extensions;
    }

    fn onEncryptedExtensions(hs: *ClientHandshake, body: []const u8) Error!void {
        var r = wire.Reader.init(body);
        var it: m.ExtensionIterator = .{ .r = .init(try r.vector(u16)) };
        try r.finish();
        const quic = hs.options.transport == .quic;
        while (try it.next()) |e| switch (e.type) {
            m.ext.server_name => {
                if (isIpLiteral(hs.config.server_name)) return error.UnsupportedExtension;
                if (e.data.len != 0) return error.DecodeError;
            },
            // Allowed here for information (RFC 8446 section 4.2.7); must still be well formed.
            m.ext.supported_groups => {
                var x = wire.Reader.init(e.data);
                const list = try x.vector(u16);
                try x.finish();
                if (list.len == 0 or list.len % 2 != 0) return error.DecodeError;
            },
            m.ext.alpn => {
                if (hs.config.alpn.len == 0) return error.UnsupportedExtension;
                var x = wire.Reader.init(e.data);
                var list = wire.Reader.init(try x.vector(u16));
                try x.finish();
                const name = try list.vector(u8);
                try list.finish(); // exactly one
                if (name.len == 0) return error.DecodeError;
                hs.chosen_alpn = for (hs.config.alpn) |ours| {
                    if (std.mem.eql(u8, ours, name)) break ours;
                } else return error.IllegalParameter;
            },
            m.ext.quic_transport_parameters => {
                if (!quic) return error.UnsupportedExtension;
                hs.peer_params = try hs.gpa.dupe(u8, e.data);
            },
            // Offered, but at home in another message.
            m.ext.supported_versions, m.ext.key_share, m.ext.signature_algorithms => return error.IllegalParameter,
            else => for (hs.options.extensions) |x| {
                if (x.type == e.type) break;
            } else return error.UnsupportedExtension,
        };
        if (hs.chosen_alpn == null and hs.config.alpn.len != 0 and (quic or hs.config.require_alpn)) return error.NoApplicationProtocol;
        if (quic) {
            if (hs.peer_params == null) return error.MissingExtension; // RFC 9001 section 8.2
            hs.flight.push(.peer_transport_parameters);
        }
    }

    fn onCertificateRequest(body: []const u8) Error!void {
        var r = wire.Reader.init(body);
        if ((try r.vector(u8)).len != 0) return error.IllegalParameter;
        var it: m.ExtensionIterator = .{ .r = .init(try r.vector(u16)) };
        try r.finish();
        var has_schemes = false;
        while (try it.next()) |e| if (e.type == m.ext.signature_algorithms) {
            var x = wire.Reader.init(e.data);
            const list = try x.vector(u16);
            try x.finish();
            if (list.len == 0 or list.len % 2 != 0) return error.DecodeError;
            has_schemes = true;
        };
        if (!has_schemes) return error.MissingExtension; // RFC 8446 section 4.3.2
    }

    fn onCertificate(hs: *ClientHandshake, body: []const u8) Error!void {
        var r = wire.Reader.init(body);
        if ((try r.vector(u8)).len != 0) return error.IllegalParameter;
        var list = wire.Reader.init(try r.vector(u24));
        try r.finish();
        var chain: [trust.max_chain_len][]const u8 = undefined;
        var n: usize = 0;
        while (list.remaining() != 0) : (n += 1) {
            if (n == chain.len) return error.BadCertificate;
            chain[n] = try list.vector(u24);
            if (chain[n].len == 0) return error.DecodeError;
            var it: m.ExtensionIterator = .{ .r = .init(try list.vector(u16)) };
            // Stapled answers and the like were not asked for.
            while (try it.next()) |_| return error.UnsupportedExtension;
        }
        if (n == 0) return error.DecodeError; // RFC 8446 section 4.4.2.4
        try trust.verify(hs.config.trust, chain[0..n], hs.config.server_name, hs.config.now);
        hs.server_key = try trust.PublicKey.fromCertificate(chain[0], hs.config.min_rsa_bits);
    }

    fn onCertificateVerify(hs: *ClientHandshake, body: []const u8) Error!void {
        var r = wire.Reader.init(body);
        const scheme = try r.int(u16);
        const sig = try r.vector(u16);
        try r.finish();
        const th = hs.transcript.peek();
        const spaces: [64]u8 = @splat(' ');
        try hs.server_key.?.verifySignature(scheme, sig, &.{ &spaces, "TLS 1.3, server CertificateVerify\x00", th.slice() });
        hs.peer_scheme = scheme;
    }

    fn onFinished(hs: *ClientHandshake, msg: []const u8) Error!void {
        const h = hs.suite.hash();
        if (msg.len != 4 + h.len()) return error.DecodeError;
        var th = hs.transcript.peek();
        const want = ks.finishedMac(h, hs.server_hs.slice(), th.slice());
        if (!want.eql(msg[4..])) return error.DecryptError;
        hs.transcript.update(msg);

        th = hs.transcript.peek();
        const schedule = &hs.schedule.?;
        schedule.advance(null);
        hs.client_app = schedule.derive("c ap traffic", th.slice());
        hs.server_app = schedule.derive("s ap traffic", th.slice());
        hs.exporter = schedule.derive("exp master", th.slice());
        schedule.wipe();

        const w = hs.flight.writer(hs.gpa);
        const start_at = hs.flight.out.items.len;
        if (hs.certificate_requested) {
            try w.raw(&.{ @backingInt(m.HandshakeType.certificate), 0, 0, 4, 0, 0, 0, 0 });
            hs.transcript.update(hs.flight.out.items[start_at..]);
            th = hs.transcript.peek();
        }
        const mac = ks.finishedMac(h, hs.client_hs.slice(), th.slice());
        try w.int(u8, @backingInt(m.HandshakeType.finished));
        try w.vector(u24, mac.slice());
        hs.flight.pushWrite(.handshake, start_at);
        hs.flight.push(.{ .secret = .{ .level = .application, .side = .server, .secret = &hs.server_app } });
        hs.flight.push(.{ .secret = .{ .level = .application, .side = .client, .secret = &hs.client_app } });
        hs.flight.push(.complete);
        hs.client_hs.wipe();
        hs.server_hs.wipe();
        hs.state = .connected;
    }

    fn onKeyUpdate(hs: *ClientHandshake, body: []const u8) Error!void {
        if (body.len != 1) return error.DecodeError;
        if (body[0] > 1) return error.IllegalParameter;
        hs.server_app = ks.nextTrafficSecret(hs.suite.hash(), hs.server_app.slice());
        hs.flight.push(.{ .secret = .{ .level = .application, .side = .server, .secret = &hs.server_app } });
        // One answer covers any number of requests that arrive before it is sent.
        if (body[0] == 1 and !hs.key_update_unsent) try hs.queueKeyUpdate(false);
    }

    fn queueKeyUpdate(hs: *ClientHandshake, ask_peer: bool) Error!void {
        const from = hs.flight.out.items.len;
        try hs.flight.writer(hs.gpa).raw(&.{ @backingInt(m.HandshakeType.key_update), 0, 0, 1, @intFromBool(ask_peer) });
        hs.flight.pushWrite(.application, from);
        hs.client_app = ks.nextTrafficSecret(hs.suite.hash(), hs.client_app.slice());
        hs.flight.push(.{ .secret = .{ .level = .application, .side = .client, .secret = &hs.client_app } });
        hs.key_update_unsent = true;
    }

    /// Replace our sending keys, and with `ask_peer` have the server replace its own. TLS only.
    pub fn updateKeys(hs: *ClientHandshake, ask_peer: bool) Error!void {
        if (hs.state != .connected or hs.options.transport != .tls or !hs.flight.drained()) return hs.fail(error.InternalError);
        hs.flight.reset();
        hs.queueKeyUpdate(ask_peer) catch |e| return hs.fail(e);
    }

    /// The transport has handed every KeyUpdate so far to the network.
    pub fn keyUpdateSent(hs: *ClientHandshake) void {
        hs.key_update_unsent = false;
    }
};

fn openExtension(w: wire.Writer, kind: u16) Error!usize {
    try w.int(u16, kind);
    return w.open(u16);
}

fn checkTicket(body: []const u8) Error!void {
    var r = wire.Reader.init(body);
    _ = try r.take(8); // lifetime, age_add
    _ = try r.vector(u8);
    if ((try r.vector(u16)).len == 0) return error.DecodeError;
    var it: m.ExtensionIterator = .{ .r = .init(try r.vector(u16)) };
    try r.finish();
    while (try it.next()) |_| {}
}

fn isIpLiteral(name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, ':') != null) return true;
    return if (std.Io.net.Ip4Address.parse(name, 0)) |_| true else |_| false;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > m.max_server_name_len) return false;
    for (name) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}
