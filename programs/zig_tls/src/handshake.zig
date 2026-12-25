//! The TLS 1.3 server handshake (RFC 8446) with no transport attached: handshake bytes go in
//! per encryption level, ordered events come out (bytes to send, traffic secrets, progress).
//! `Connection` drives it through TLS records; a QUIC stack drives it through CRYPTO frames
//! (RFC 9001). It performs no I/O, reads no clock and draws no randomness of its own.
//!
//!     var hs = try Handshake.init(gpa, &config, .{});
//!     defer hs.deinit();
//!     hs.feed(level, bytes) catch return sendAlert(hs.alert().?);
//!     while (hs.nextEvent()) |ev| switch (ev) { ... };

const std = @import("std");
const crypto = std.crypto;
const ks = @import("key_schedule.zig");
const m = @import("messages.zig");
const wire = @import("wire.zig");
const kx = @import("key_exchange.zig");
const cred = @import("credentials.zig");
const tickets = @import("tickets.zig");

pub const CipherSuite = ks.CipherSuite;
pub const Secret = ks.Secret;
pub const Error = m.Error;

/// A cryptographically secure random source supplied by the caller. It must not fail: a
/// caller that cannot get randomness must not run a handshake.
pub const Entropy = struct {
    ctx: ?*anyopaque = null,
    fillFn: *const fn (ctx: ?*anyopaque, out: []u8) void,

    pub fn fill(e: Entropy, out: []u8) void {
        e.fillFn(e.ctx, out);
    }
};

/// Milliseconds on any clock that does not step back while a ticket key is in use. Only
/// tickets use it.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (ctx: ?*anyopaque) u64,

    pub fn now(c: Clock) u64 {
        return c.nowFn(c.ctx);
    }
};

/// Shared by any number of connections and never written by them. Everything it points at must
/// outlive them.
pub const Config = struct {
    entropy: Entropy,
    /// In order of preference. A name match (SNI) wins over order.
    credentials: []const cred.Credential,
    /// In order of the server's preference.
    cipher_suites: []const CipherSuite = &.{ .aes_128_gcm_sha256, .chacha20_poly1305_sha256, .aes_256_gcm_sha384 },
    /// In order of the server's preference, after any group the client already sent a share for.
    groups: []const m.NamedGroup = &.{ .x25519, .secp256r1 },
    /// In order of the server's preference; empty turns ALPN off.
    alpn: []const []const u8 = &.{},
    /// Refuse a client that offers no ALPN at all. Always on for QUIC.
    require_alpn: bool = false,
    /// Refuse a name no credential answers for, instead of serving the first credential.
    strict_sni: bool = false,
    /// Set both to issue and accept session tickets.
    ticket_keys: ?*const tickets.Keyring = null,
    clock: ?Clock = null,
    tickets_per_connection: u8 = 2,
    /// Bound on one handshake message from the client, and so on what is buffered.
    max_message_len: u24 = 32 * 1024,
};

pub const Extension = struct { type: u16, data: []const u8 };

/// Per-connection settings. Slices must stay valid until the handshake completes.
pub const Options = struct {
    transport: Transport = .tls,
    /// Put in EncryptedExtensions, in this order, each only if the client offered its type.
    encrypted_extensions: []const Extension = &.{},
    /// Sent in a HelloRetryRequest, and then required back unchanged.
    retry_cookie: ?[]const u8 = null,

    pub const Transport = union(enum) {
        tls,
        quic: Quic,
    };

    pub const Quic = struct {
        /// The quic_transport_parameters body. Null pauses the handshake once the ClientHello
        /// is accepted, until `setTransportParameters`.
        transport_parameters: ?[]const u8 = null,
    };
};

pub const Level = enum { initial, handshake, application };
pub const Side = enum { client, server };

pub const Event = union(enum) {
    /// QUIC only: the client's quic_transport_parameters body. Valid until `deinit`.
    peer_transport_parameters: []const u8,
    /// QUIC only: call `setTransportParameters` to go on.
    need_transport_parameters,
    /// Handshake bytes to send at `level`. Valid until the next call that takes `*Handshake`
    /// other than `nextEvent`.
    write: struct { level: Level, bytes: []const u8 },
    /// The traffic secret for what `side` sends at `level`, from this point in the event order
    /// on. Copy or use it before the next `feed`; it may be replaced or wiped then.
    secret: struct { level: Level, side: Side, suite: CipherSuite, secret: *const Secret },
    /// The client's Finished checked out: the peer holds the keys and saw the same handshake.
    complete,
};

pub const Handshake = struct {
    gpa: std.mem.Allocator,
    config: *const Config,
    options: Options,
    state: State = .client_hello,

    in: std.ArrayListUnmanaged(u8) = .empty,
    out: std.ArrayListUnmanaged(u8) = .empty,
    queue: [12]Queued = undefined,
    queue_len: usize = 0,
    queue_pos: usize = 0,

    suite: CipherSuite = .aes_128_gcm_sha256,
    group: m.NamedGroup = .x25519,
    transcript: ks.Transcript = undefined,
    /// What a second ClientHello may not change.
    first_hello: [32]u8 = undefined,

    client_hs: Secret = .{},
    server_hs: Secret = .{},
    client_app: Secret = .{},
    server_app: Secret = .{},
    exporter: Secret = .{},
    /// The master secret, kept only until the client's Finished.
    master: Secret = .{},

    failure: ?m.AlertDescription = null,
    retried: bool = false,
    resumed: bool = false,
    early_data_offered: bool = false,
    client_takes_tickets: bool = false,
    key_update_unsent: bool = false,
    session_id: [32]u8 = undefined,
    session_id_len: u8 = 0,
    client_random: [32]u8 = @splat(0),
    chosen_alpn: ?[]const u8 = null,
    name_buf: [m.max_server_name_len]u8 = undefined,
    name_len: u8 = 0,
    peer_params: ?[]u8 = null,

    const State = enum { client_hello, retry_hello, transport_parameters, client_finished, connected, failed };

    const Queued = union(enum) {
        peer_transport_parameters,
        need_transport_parameters,
        write: struct { level: Level, start: usize, end: usize },
        secret: struct { level: Level, side: Side, secret: *const Secret },
        complete,
    };

    /// Allocates nothing yet.
    pub fn init(gpa: std.mem.Allocator, config: *const Config, options: Options) Handshake {
        return .{ .gpa = gpa, .config = config, .options = options };
    }

    pub fn deinit(hs: *Handshake) void {
        hs.wipeSecrets();
        hs.in.deinit(hs.gpa);
        hs.out.deinit(hs.gpa);
        if (hs.peer_params) |p| hs.gpa.free(p);
        hs.* = undefined;
    }

    fn wipeSecrets(hs: *Handshake) void {
        inline for (.{ "client_hs", "server_hs", "client_app", "server_app", "exporter", "master" }) |f| {
            @field(hs, f).wipe();
        }
    }

    // ---- input ----

    /// Handshake bytes the client sent at `level`, in order, cut anywhere. Drain `nextEvent`
    /// before the next call. After an error the handshake is dead: `alert` says what to tell
    /// the client, and events queued by the failing call are dropped.
    pub fn feed(hs: *Handshake, level: Level, bytes: []const u8) Error!void {
        if (hs.state == .failed) return error.UnexpectedMessage;
        // Undrained events would be overwritten: a bug in the caller, not in the client.
        if (hs.queue_pos != hs.queue_len) return hs.fail(error.InternalError);
        hs.resetEvents();
        hs.feedInner(level, bytes) catch |e| return hs.fail(e);
    }

    fn feedInner(hs: *Handshake, level: Level, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            if (hs.state == .transport_parameters or level != hs.readLevel()) return error.UnexpectedMessage;
            const have = hs.in.items.len;
            const want = if (have < 4) 4 else 4 + try hs.messageLen();
            const n = @min(want - have, rest.len);
            try hs.in.appendSlice(hs.gpa, rest[0..n]);
            rest = rest[n..];
            if (hs.in.items.len < 4) return;
            if (hs.in.items.len < 4 + try hs.messageLen()) continue;

            const keys_changed = try hs.onMessage(hs.in.items);
            if (hs.state != .transport_parameters) hs.in.clearRetainingCapacity();
            // RFC 8446 section 5.1: a message before a key change ends its record.
            if (keys_changed and rest.len != 0) return error.UnexpectedMessage;
        }
    }

    /// The level client bytes are expected at now.
    pub fn readLevel(hs: *const Handshake) Level {
        return switch (hs.state) {
            .client_hello, .retry_hello, .transport_parameters => .initial,
            .client_finished => .handshake,
            .connected, .failed => .application,
        };
    }

    /// True between the pieces of one handshake message: nothing else may arrive then.
    pub fn midMessage(hs: *const Handshake) bool {
        return hs.in.items.len != 0 and hs.state != .transport_parameters;
    }

    fn messageLen(hs: *const Handshake) Error!usize {
        const len = std.mem.readInt(u24, hs.in.items[1..4], .big);
        // Judge type and length before buffering the body, so nothing is held for a message
        // that could never be accepted.
        const max: u24 = switch (@as(m.HandshakeType, @fromBackingInt(@intCast(hs.in.items[0])))) {
            .client_hello => if (hs.readLevel() == .initial) hs.config.max_message_len else return error.UnexpectedMessage,
            .finished => if (hs.state == .client_finished) ks.max_hash_len else return error.UnexpectedMessage,
            .key_update => if (hs.state == .connected and hs.options.transport == .tls) 1 else return error.UnexpectedMessage,
            else => return error.UnexpectedMessage,
        };
        if (len > max) return error.DecodeError;
        return len;
    }

    /// Returns whether the client's sending keys changed.
    fn onMessage(hs: *Handshake, msg: []const u8) Error!bool {
        switch (@as(m.HandshakeType, @fromBackingInt(@intCast(msg[0])))) {
            .client_hello => {
                try hs.onClientHello(msg);
                return true;
            },
            .finished => {
                try hs.onFinished(msg);
                return true;
            },
            .key_update => {
                try hs.onKeyUpdate(msg);
                return true;
            },
            else => return error.UnexpectedMessage,
        }
    }

    // ---- output ----

    pub fn nextEvent(hs: *Handshake) ?Event {
        if (hs.queue_pos == hs.queue_len) return null;
        defer hs.queue_pos += 1;
        return switch (hs.queue[hs.queue_pos]) {
            .peer_transport_parameters => .{ .peer_transport_parameters = hs.peer_params.? },
            .need_transport_parameters => .need_transport_parameters,
            .write => |w| .{ .write = .{ .level = w.level, .bytes = hs.out.items[w.start..w.end] } },
            .secret => |s| .{ .secret = .{ .level = s.level, .side = s.side, .suite = hs.suite, .secret = s.secret } },
            .complete => .complete,
        };
    }

    fn push(hs: *Handshake, q: Queued) void {
        hs.queue[hs.queue_len] = q; // sized for the longest flight; tickets are bounded in `sendTickets`
        hs.queue_len += 1;
    }

    fn pushWrite(hs: *Handshake, level: Level, start: usize) void {
        hs.push(.{ .write = .{ .level = level, .start = start, .end = hs.out.items.len } });
    }

    fn resetEvents(hs: *Handshake) void {
        hs.queue_len = 0;
        hs.queue_pos = 0;
        hs.out.clearRetainingCapacity();
    }

    fn fail(hs: *Handshake, e: Error) Error {
        hs.resetEvents();
        hs.wipeSecrets();
        hs.state = .failed;
        hs.failure = m.alertFor(e);
        return e;
    }

    // ---- what was negotiated ----

    /// Set once `feed` has failed. QUIC sends it as CONNECTION_CLOSE 0x0100 + the code.
    pub fn alert(hs: *const Handshake) ?m.AlertDescription {
        return hs.failure;
    }

    pub fn isComplete(hs: *const Handshake) bool {
        return hs.state == .connected;
    }

    /// Valid from the first `secret` event on; points into `Config.alpn`.
    pub fn alpn(hs: *const Handshake) ?[]const u8 {
        return hs.chosen_alpn;
    }

    /// The name the client asked for, whether or not a credential answers for it.
    pub fn serverName(hs: *const Handshake) ?[]const u8 {
        return if (hs.name_len == 0) null else hs.name_buf[0..hs.name_len];
    }

    /// Keying material for the application (RFC 8446 section 7.5). Only once complete.
    pub fn exportKeyingMaterial(hs: *const Handshake, label: []const u8, context: []const u8, out: []u8) error{ NotComplete, InvalidLength }!void {
        if (hs.state != .connected) return error.NotComplete;
        const h = hs.suite.hash();
        if (label.len > 249 or out.len > 255 * 32) return error.InvalidLength;
        const empty = h.digest("");
        var s = ks.deriveSecret(h, hs.exporter.slice(), label, empty.slice());
        defer s.wipe();
        const ctx = h.digest(context);
        ks.expandLabel(h, s.slice(), "exporter", ctx.slice(), out);
    }

    // ---- ClientHello to server Finished ----

    /// QUIC: supply the server's transport parameters after `need_transport_parameters`, then
    /// drain events. The slice must stay valid until the handshake completes.
    pub fn setTransportParameters(hs: *Handshake, params: []const u8) Error!void {
        if (hs.state != .transport_parameters or hs.queue_pos != hs.queue_len) return hs.fail(error.InternalError);
        hs.resetEvents();
        hs.options.transport.quic.transport_parameters = params;
        hs.state = if (hs.retried) .retry_hello else .client_hello;
        hs.onClientHello(hs.in.items) catch |e| return hs.fail(e);
        hs.in.clearRetainingCapacity();
    }

    fn onClientHello(hs: *Handshake, msg: []const u8) Error!void {
        const cfg = hs.config;
        const ch = try m.ClientHello.parse(msg);
        const versions = ch.supported_versions orelse return error.ProtocolVersion;
        if (!versions.contains(0x0304)) return error.ProtocolVersion;
        if (ch.compression_methods.len != 1 or ch.compression_methods[0] != 0) return error.IllegalParameter;
        const quic = hs.options.transport == .quic;
        // RFC 9001 section 8.4: QUIC forbids the middlebox compatibility mode.
        if (quic and ch.session_id.len != 0) return error.IllegalParameter;
        // RFC 9001 section 8.2: over anything but QUIC this extension is an error.
        if (!quic and ch.extension(m.ext.quic_transport_parameters) != null) return error.UnsupportedExtension;

        const suite = for (cfg.cipher_suites) |s| {
            if (ch.cipher_suites.contains(@backingInt(s))) break s;
        } else return error.HandshakeFailure;

        // RFC 8446 section 9.2. This server always does (EC)DHE, so both are required.
        const groups = ch.supported_groups orelse return error.MissingExtension;
        if (ch.key_shares == null) return error.MissingExtension;
        if (ch.psk != null and ch.psk_modes == null) return error.MissingExtension;

        const identity = helloIdentity(&ch);
        if (hs.state == .retry_hello) {
            if (suite != hs.suite or !std.mem.eql(u8, &identity, &hs.first_hello)) return error.IllegalParameter;
            // Exactly the share that was asked for, and no early data after a retry.
            if (ch.keyShareCount() != 1 or ch.early_data) return error.IllegalParameter;
            const cookie = ch.cookie orelse "";
            if (!std.mem.eql(u8, cookie, hs.options.retry_cookie orelse "")) return error.IllegalParameter;
        }
        const share: []const u8 = found: {
            var wanted: ?m.NamedGroup = null;
            for (cfg.groups) |g| {
                if (hs.state == .retry_hello and g != hs.group) continue;
                const offered = groups.contains(@backingInt(g));
                if (try ch.keyShare(g)) |s| {
                    // RFC 8446 section 4.2.8: a share for a group not in supported_groups.
                    if (!offered) return error.IllegalParameter;
                    hs.group = g;
                    break :found s;
                }
                if (offered and wanted == null) wanted = g;
            }
            if (hs.state == .retry_hello) return error.IllegalParameter;
            hs.group = wanted orelse return error.HandshakeFailure;
            hs.suite = suite;
            hs.first_hello = identity;
            hs.early_data_offered = ch.early_data;
            return hs.sendRetry(&ch);
        };
        hs.suite = suite;
        hs.early_data_offered = hs.early_data_offered or ch.early_data;
        hs.client_random = ch.random.*;
        hs.name_len = 0;
        if (ch.server_name) |n| {
            @memcpy(hs.name_buf[0..n.len], n);
            hs.name_len = @intCast(n.len);
        }
        hs.chosen_alpn = null;
        if (ch.alpn != null) {
            for (cfg.alpn) |name| {
                if (ch.offersAlpn(name)) {
                    hs.chosen_alpn = name;
                    break;
                }
            } else if (cfg.alpn.len != 0) return error.NoApplicationProtocol;
        }
        if ((cfg.require_alpn or quic) and hs.chosen_alpn == null) return error.NoApplicationProtocol;

        if (quic) {
            const theirs = ch.extension(m.ext.quic_transport_parameters) orelse return error.MissingExtension;
            if (hs.peer_params == null) {
                hs.peer_params = try hs.gpa.dupe(u8, theirs);
                hs.push(.peer_transport_parameters);
            }
            if (hs.options.transport.quic.transport_parameters == null) {
                hs.push(.need_transport_parameters);
                hs.retried = hs.state == .retry_hello;
                hs.state = .transport_parameters;
                return;
            }
        }
        try hs.sendFlight(&ch, share);
    }

    /// The parts of a ClientHello that must not change across a HelloRetryRequest.
    fn helloIdentity(ch: *const m.ClientHello) [32]u8 {
        var h = crypto.hash.sha2.Sha256.init(.{});
        h.update(ch.random);
        for ([_][]const u8{ ch.session_id, ch.cipher_suites.bytes, ch.server_name orelse "" }) |part| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(part.len), .big);
            h.update(&len);
            h.update(part);
        }
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }

    fn writer(hs: *Handshake) wire.Writer {
        return .{ .gpa = hs.gpa, .list = &hs.out };
    }

    fn sendRetry(hs: *Handshake, ch: *const m.ClientHello) Error!void {
        hs.transcript = .initRetry(hs.suite.hash(), ch.raw);
        hs.rememberSession(ch);
        const w = hs.writer();
        const start = hs.out.items.len;
        const body = try hs.openServerHello(&m.hello_retry_random);
        try w.int(u16, m.ext.key_share);
        try w.vector(u16, &std.mem.toBytes(std.mem.nativeToBig(u16, @backingInt(hs.group))));
        if (hs.options.retry_cookie) |c| {
            try w.int(u16, m.ext.cookie);
            const e = try w.open(u16);
            try w.vector(u16, c);
            try w.close(u16, e);
        }
        try hs.closeServerHello(body);
        hs.transcript.update(hs.out.items[start..]);
        hs.pushWrite(.initial, start);
        hs.retried = true;
        hs.state = .retry_hello;
    }

    fn rememberSession(hs: *Handshake, ch: *const m.ClientHello) void {
        @memcpy(hs.session_id[0..ch.session_id.len], ch.session_id);
        hs.session_id_len = @intCast(ch.session_id.len);
    }

    const HelloMarks = struct { message: usize, extensions: usize };

    fn openServerHello(hs: *Handshake, random: *const [32]u8) Error!HelloMarks {
        const w = hs.writer();
        try w.int(u8, @backingInt(m.HandshakeType.server_hello));
        const message = try w.open(u24);
        try w.int(u16, 0x0303);
        try w.raw(random);
        try w.vector(u8, hs.session_id[0..hs.session_id_len]);
        try w.int(u16, @backingInt(hs.suite));
        try w.int(u8, 0);
        return .{ .message = message, .extensions = try w.open(u16) };
    }

    fn closeServerHello(hs: *Handshake, marks: HelloMarks) Error!void {
        const w = hs.writer();
        try w.int(u16, m.ext.supported_versions);
        try w.vector(u16, &.{ 0x03, 0x04 });
        try w.close(u16, marks.extensions);
        try w.close(u24, marks.message);
    }

    fn sendFlight(hs: *Handshake, ch: *const m.ClientHello, share: []const u8) Error!void {
        const h = hs.suite.hash();
        const w = hs.writer();
        if (hs.state == .client_hello) hs.transcript = .init(h);
        hs.rememberSession(ch);

        var offered = try hs.acceptPsk(ch);
        defer if (offered) |*p| p.psk.wipe();
        hs.resumed = offered != null;
        hs.client_takes_tickets = ch.offersPskDhe();
        // Without a PSK the certificate must be one the client can verify; find out first.
        const chosen: ?*const cred.Credential = if (offered != null) null else try cred.select(
            hs.config.credentials,
            hs.serverName(),
            ch.signature_algorithms orelse return error.MissingExtension,
            hs.config.strict_sni,
        );
        hs.transcript.update(ch.raw);

        var random: [32]u8 = undefined;
        hs.config.entropy.fill(&random);
        var dh = try kx.exchange(hs.group, share, hs.config.entropy);
        defer dh.wipe();

        // ServerHello
        var start = hs.out.items.len;
        const marks = try hs.openServerHello(&random);
        try w.int(u16, m.ext.key_share);
        const ks_ext = try w.open(u16);
        try w.int(u16, @backingInt(hs.group));
        try w.vector(u16, dh.publicSlice());
        try w.close(u16, ks_ext);
        if (offered) |p| {
            try w.int(u16, m.ext.pre_shared_key);
            try w.int(u16, 2);
            try w.int(u16, p.index);
        }
        try hs.closeServerHello(marks);
        hs.transcript.update(hs.out.items[start..]);
        hs.pushWrite(.initial, start);

        // Handshake keys
        var schedule = ks.KeySchedule.init(h, if (offered) |*p| p.psk.slice() else null);
        defer schedule.wipe();
        schedule.advance(&dh.shared);
        var th = hs.transcript.peek();
        hs.client_hs = schedule.derive("c hs traffic", th.slice());
        hs.server_hs = schedule.derive("s hs traffic", th.slice());
        hs.push(.{ .secret = .{ .level = .handshake, .side = .server, .secret = &hs.server_hs } });
        hs.push(.{ .secret = .{ .level = .handshake, .side = .client, .secret = &hs.client_hs } });

        // EncryptedExtensions .. Finished
        start = hs.out.items.len;
        try hs.writeEncryptedExtensions(ch);
        hs.transcript.update(hs.out.items[start..]);
        if (chosen) |c| try hs.writeCertificate(c);
        const fin_start = hs.out.items.len;
        th = hs.transcript.peek();
        const mac = ks.finishedMac(h, hs.server_hs.slice(), th.slice());
        try w.int(u8, @backingInt(m.HandshakeType.finished));
        try w.vector(u24, mac.slice());
        hs.transcript.update(hs.out.items[fin_start..]);
        hs.pushWrite(.handshake, start);

        // Application keys
        schedule.advance(null);
        th = hs.transcript.peek();
        hs.client_app = schedule.derive("c ap traffic", th.slice());
        hs.server_app = schedule.derive("s ap traffic", th.slice());
        hs.exporter = schedule.derive("exp master", th.slice());
        hs.master = schedule.current;
        hs.push(.{ .secret = .{ .level = .application, .side = .server, .secret = &hs.server_app } });
        hs.state = .client_finished;
    }

    fn writeEncryptedExtensions(hs: *Handshake, ch: *const m.ClientHello) Error!void {
        const w = hs.writer();
        try w.int(u8, @backingInt(m.HandshakeType.encrypted_extensions));
        const message = try w.open(u24);
        const list = try w.open(u16);
        // RFC 8446 section 4.2: never answer with an extension the client did not offer.
        for (hs.options.encrypted_extensions) |e| {
            if (ch.extension(e.type) == null) continue;
            try w.int(u16, e.type);
            try w.vector(u16, e.data);
        }
        switch (hs.options.transport) {
            .tls => {},
            .quic => |q| {
                try w.int(u16, m.ext.quic_transport_parameters);
                try w.vector(u16, q.transport_parameters.?);
            },
        }
        if (hs.chosen_alpn) |name| {
            try w.int(u16, m.ext.alpn);
            const e = try w.open(u16);
            const names = try w.open(u16);
            try w.vector(u8, name);
            try w.close(u16, names);
            try w.close(u16, e);
        }
        // RFC 6066 section 3: acknowledged when it had a say in the certificate, and never on
        // resumption.
        if (ch.server_name != null and !hs.resumed) {
            try w.int(u16, m.ext.server_name);
            try w.int(u16, 0);
        }
        try w.close(u16, list);
        try w.close(u24, message);
    }

    fn writeCertificate(hs: *Handshake, c: *const cred.Credential) Error!void {
        const w = hs.writer();
        var start = hs.out.items.len;
        try w.int(u8, @backingInt(m.HandshakeType.certificate));
        const message = try w.open(u24);
        try w.int(u8, 0); // certificate_request_context
        const list = try w.open(u24);
        for (c.chain) |der| {
            try w.vector(u24, der);
            try w.int(u16, 0);
        }
        try w.close(u24, list);
        try w.close(u24, message);
        hs.transcript.update(hs.out.items[start..]);

        const th = hs.transcript.peek();
        const context = "TLS 1.3, server CertificateVerify";
        var content: [64 + context.len + 1 + ks.max_hash_len]u8 = undefined;
        @memset(content[0..64], ' ');
        content[64..][0..context.len].* = context.*;
        content[64 + context.len] = 0;
        @memcpy(content[64 + context.len + 1 ..][0..th.len], th.slice());
        var noise: [32]u8 = undefined;
        hs.config.entropy.fill(&noise);
        defer crypto.secureZero(u8, &noise);
        var sig_buf: [cred.max_signature_len]u8 = undefined;
        const sig = c.key.sign(content[0 .. 64 + context.len + 1 + th.len], noise, &sig_buf) catch return error.InternalError;

        start = hs.out.items.len;
        try w.int(u8, @backingInt(m.HandshakeType.certificate_verify));
        const verify = try w.open(u24);
        try w.int(u16, @backingInt(c.key.scheme()));
        try w.vector(u16, sig);
        try w.close(u24, verify);
        hs.transcript.update(hs.out.items[start..]);
    }

    // ---- resumption ----

    const AcceptedPsk = struct { psk: Secret, index: u16 };

    /// How many offered identities to try to open: each costs one AEAD pass.
    const max_identities_tried = 4;

    fn acceptPsk(hs: *Handshake, ch: *const m.ClientHello) Error!?AcceptedPsk {
        const offer = ch.psk orelse return null;
        const ring = hs.config.ticket_keys orelse return null;
        const clock = hs.config.clock orelse return null;
        if (!ch.offersPskDhe()) return null;
        const now = clock.now();
        var ids = wire.Reader.init(offer.identities);
        var binders = wire.Reader.init(offer.binders);
        var index: u16 = 0;
        while (ids.remaining() != 0 and index < max_identities_tried) : (index += 1) {
            const ticket = try ids.vector(u16);
            _ = try ids.int(u32); // obfuscated age: only 0-RTT needs it, and that is refused
            const binder = try binders.vector(u8);
            var scratch: [tickets.max_ticket_len]u8 = undefined;
            defer crypto.secureZero(u8, &scratch);
            var state = tickets.open(ring, now, ticket, &scratch) orelse continue;
            defer state.psk.wipe();
            if (state.suite.hash() != hs.suite.hash()) continue;
            // RFC 6066 section 3: never resume a session under a different name.
            if (!std.ascii.eqlIgnoreCase(state.server_name, hs.serverName() orelse "")) continue;
            if (!hs.binderMatches(ch, offer.truncated_len, &state.psk, binder)) return error.DecryptError;
            return .{ .psk = state.psk, .index = index };
        }
        return null;
    }

    fn binderMatches(hs: *const Handshake, ch: *const m.ClientHello, truncated_len: usize, psk: *const Secret, binder: []const u8) bool {
        const h = hs.suite.hash();
        var early = ks.KeySchedule.init(h, psk.slice());
        defer early.wipe();
        const empty = h.digest("");
        var key = early.derive("res binder", empty.slice());
        defer key.wipe();
        var t = hs.transcript; // empty, or holding the first ClientHello's hash and the retry
        t.update(ch.raw[0..truncated_len]);
        const th = t.peek();
        const want = ks.finishedMac(h, key.slice(), th.slice());
        return want.eql(binder);
    }

    // ---- client Finished and after ----

    fn onFinished(hs: *Handshake, msg: []const u8) Error!void {
        const h = hs.suite.hash();
        if (msg.len != 4 + h.len()) return error.DecodeError;
        var th = hs.transcript.peek();
        const want = ks.finishedMac(h, hs.client_hs.slice(), th.slice());
        if (!want.eql(msg[4..])) return error.DecryptError;
        hs.transcript.update(msg);
        hs.state = .connected;
        hs.push(.{ .secret = .{ .level = .application, .side = .client, .secret = &hs.client_app } });
        hs.push(.complete);

        th = hs.transcript.peek();
        var resumption = ks.deriveSecret(h, hs.master.slice(), "res master", th.slice());
        defer resumption.wipe();
        try hs.sendTickets(&resumption);
        hs.master.wipe();
        hs.client_hs.wipe();
        hs.server_hs.wipe();
    }

    fn sendTickets(hs: *Handshake, resumption: *const Secret) Error!void {
        const ring = hs.config.ticket_keys orelse return;
        const clock = hs.config.clock orelse return;
        if (!hs.client_takes_tickets) return;
        const start = hs.out.items.len;
        const w = hs.writer();
        for (0..@min(hs.config.tickets_per_connection, 8)) |i| {
            const nonce = [1]u8{@intCast(i)};
            var psk = ks.resumptionPsk(hs.suite.hash(), resumption.slice(), &nonce);
            defer psk.wipe();
            var buf: [tickets.max_ticket_len]u8 = undefined;
            const ticket = tickets.seal(ring, hs.config.entropy, .{
                .suite = hs.suite,
                .psk = psk,
                .issued_ms = clock.now(),
                .server_name = hs.serverName() orelse "",
            }, &buf);
            var age_add: [4]u8 = undefined;
            hs.config.entropy.fill(&age_add);
            try w.int(u8, @backingInt(m.HandshakeType.new_session_ticket));
            const message = try w.open(u24);
            try w.int(u32, @min(ring.lifetime_s, tickets.max_lifetime_s));
            try w.raw(&age_add);
            try w.vector(u8, &nonce);
            try w.vector(u16, ticket);
            try w.int(u16, 0); // no early_data extension: 0-RTT is never invited
            try w.close(u24, message);
        }
        if (hs.out.items.len != start) hs.pushWrite(.application, start);
    }

    fn onKeyUpdate(hs: *Handshake, msg: []const u8) Error!void {
        if (msg.len != 5) return error.DecodeError;
        if (msg[4] > 1) return error.IllegalParameter;
        hs.client_app = ks.nextTrafficSecret(hs.suite.hash(), hs.client_app.slice());
        hs.push(.{ .secret = .{ .level = .application, .side = .client, .secret = &hs.client_app } });
        // One answer covers any number of requests that arrive before it is sent.
        if (msg[4] == 1 and !hs.key_update_unsent) try hs.queueKeyUpdate(false);
    }

    fn queueKeyUpdate(hs: *Handshake, ask_peer: bool) Error!void {
        const start = hs.out.items.len;
        try hs.writer().raw(&.{ @backingInt(m.HandshakeType.key_update), 0, 0, 1, @intFromBool(ask_peer) });
        hs.pushWrite(.application, start);
        hs.server_app = ks.nextTrafficSecret(hs.suite.hash(), hs.server_app.slice());
        hs.push(.{ .secret = .{ .level = .application, .side = .server, .secret = &hs.server_app } });
        hs.key_update_unsent = true;
    }

    /// Replace our sending keys, and with `ask_peer` have the client replace its own. TLS
    /// only: QUIC updates keys in its packet layer (RFC 9001 section 6).
    pub fn updateKeys(hs: *Handshake, ask_peer: bool) Error!void {
        if (hs.state != .connected or hs.options.transport != .tls or hs.queue_pos != hs.queue_len) return hs.fail(error.InternalError);
        hs.resetEvents();
        hs.queueKeyUpdate(ask_peer) catch |e| return hs.fail(e);
    }

    /// The transport has handed every KeyUpdate so far to the network.
    pub fn keyUpdateSent(hs: *Handshake) void {
        hs.key_update_unsent = false;
    }
};
