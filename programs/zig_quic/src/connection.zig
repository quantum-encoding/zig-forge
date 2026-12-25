//! One QUIC version 1 connection, either side (RFC 9000, 9001, 9002), with no I/O: datagrams
//! and the time go in, datagrams, a deadline and events come out.
//!
//!     conn.receive(now, from, datagram);         // a datagram arrived; it is decrypted in place
//!     while (conn.nextEvent()) |ev| ...          // connected, readable, writable, closed...
//!     while (conn.poll(now, &buf)) |d| send(d)   // datagrams to send
//!     sleep until conn.deadline(now), then conn.onTimeout(now)
//!
//! Times are microseconds on a clock that never steps back.
const std = @import("std");
const tls = @import("zig_tls");
const wire = @import("wire.zig");
const packet = @import("packet.zig");
const frame = @import("frame.zig");
const errors = @import("errors.zig");
const protection = @import("protection.zig");
const recovery = @import("recovery.zig");
const ranges = @import("ranges.zig");
const streams = @import("stream.zig");
const cids = @import("cids.zig");
const Params = @import("transport_params.zig").Params;
const buffers = @import("stream_buffer.zig");

const Allocator = std.mem.Allocator;
const ConnId = packet.ConnId;
const Space = packet.Space;
const Stream = streams.Stream;
pub const Role = streams.Role;
pub const Dir = streams.Dir;

/// Length of every connection ID this library issues.
pub const cid_len = 8;
/// CRYPTO data accepted ahead of what TLS has consumed, per level (at least 4096, section 7.5).
const max_crypto_ahead = 64 * 1024;
/// Pieces of received packet number space remembered; older ones count as received.
const max_ack_ranges = 64;
/// ACK ranges sent in one frame.
const sent_ack_ranges = 32;
/// Frames of one packet that must be tracked for retransmission.
const max_items = 8;
const max_ack_delay_ms = 25;
const ack_eliciting_threshold = 2;
/// Sent packets remembered before those that nothing depends on (acknowledgments alone, answers
/// to path probes) are no longer recorded: a peer that never acknowledges causes any number.
const max_idle_records = 1024;
/// Received bytes a stream's buffer may keep allocated once all of them were read.
const max_idle_buffer = 16 * 1024;

/// A peer's network address; IPv4 as ::ffff:a.b.c.d. Only compared and handed back.
pub const Address = struct {
    ip: [16]u8,
    port: u16,

    pub fn eql(a: Address, b: Address) bool {
        return a.port == b.port and std.mem.eql(u8, &a.ip, &b.ip);
    }
};

/// Receives TLS secrets in the NSS key log format, for debugging with a packet analyser. Only
/// ever set it on purpose: whoever reads the log reads the traffic.
pub const KeyLog = struct {
    ctx: ?*anyopaque = null,
    writeFn: *const fn (ctx: ?*anyopaque, label: []const u8, client_random: *const [32]u8, secret: []const u8) void,
};

pub const Config = struct {
    entropy: tls.Entropy,
    /// 0 turns the idle timeout off on our side.
    max_idle_timeout_ms: u64 = 30_000,
    /// A connection whose handshake takes longer is dropped.
    handshake_timeout_ms: u64 = 10_000,
    /// Largest UDP payload sent. There is no path MTU discovery: raise it above 1200 only for
    /// paths known to carry it. At most `max_datagram_limit`.
    max_datagram: u16 = packet.min_initial_datagram,
    /// Connection flow control window: the most received bytes held for the application.
    receive_window: u64 = 4 << 20,
    stream_receive_window: u64 = 1 << 20,
    /// Streams of each kind the peer may have open at once.
    max_streams_bidi: u32 = 100,
    max_streams_uni: u32 = 100,
    /// Bytes `write` holds per stream until they are acknowledged.
    stream_send_buffer: usize = 1 << 20,
    /// Key for stateless reset tokens. Must be secret, and stay the same across restarts for
    /// resets to work after one.
    reset_key: [32]u8,
    /// Update packet protection keys after this many packets; the AEAD's limit applies anyway.
    key_update_after: u64 = std.math.maxInt(u64),
    key_log: ?KeyLog = null,

    pub const max_datagram_limit = 9000;

    fn check(c: *const Config) void {
        std.debug.assert(c.max_datagram >= packet.min_initial_datagram and c.max_datagram <= max_datagram_limit);
        std.debug.assert(c.receive_window <= wire.max_varint / 4 and c.stream_receive_window <= c.receive_window);
    }
};

/// The stateless reset token for one of our connection IDs (section 10.3.2).
pub fn resetToken(key: *const [32]u8, cid: []const u8) cids.Token {
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, cid, key);
    return mac[0..16].*;
}

pub const Closed = struct {
    reason: Reason,
    /// Transport or application error code, for `.local` and `.peer`.
    code: u64 = 0,
    application: bool = false,
    /// The peer's explanation, cut to fit. Untrusted bytes.
    text_buf: [96]u8 = undefined,
    text_len: u8 = 0,

    pub const Reason = enum {
        /// We closed it: `close` was called, or the peer broke the protocol.
        local,
        /// The peer sent CONNECTION_CLOSE.
        peer,
        idle_timeout,
        handshake_timeout,
        stateless_reset,
        /// The server speaks no version we do.
        version_negotiation,
        no_viable_path,
    };

    pub fn text(c: *const Closed) []const u8 {
        return c.text_buf[0..c.text_len];
    }
};

pub const Event = union(enum) {
    /// The handshake is complete and the peer authenticated (a server: address and keys).
    connected,
    /// `read` has bytes, the end, or a reset to report. Also how a peer's new stream shows up.
    readable: u64,
    /// `write` was refused earlier and now has room.
    writable: u64,
    /// The peer sent STOP_SENDING; the stream was reset with the same code.
    stopped: struct { id: u64, code: u64 },
    /// The peer raised the number of streams we may open.
    streams_available: Dir,
    /// Last event. Drop the connection once `isDone`.
    closed: Closed,
};

pub const Datagram = struct { bytes: []u8, to: Address };

/// What a sent packet carried, so a loss can queue it again.
const Item = union(enum) {
    ack: u64,
    crypto: struct { offset: u64, len: u32 },
    stream: struct { id: u64, offset: u64, len: u32, fin: bool },
    max_data,
    max_stream_data: u64,
    max_streams: Dir,
    reset_stream: u64,
    stop_sending: u64,
    new_cid: u64,
    retire_cid: u64,
    handshake_done,
};

const SentPacket = struct {
    pn: u64,
    at: u64,
    size: u32,
    state: enum { outstanding, acked, lost },
    eliciting: bool,
    in_flight: bool,
    under_used: bool,
    items: [max_items]Item,
    items_len: u8,
};

const PnSpace = struct {
    send_keys: ?protection.Keys = null,
    recv_keys: ?protection.Keys = null,
    discarded: bool = false,

    next_pn: u64 = 0,
    /// Left out on purpose, to catch acknowledgments of packets never sent (section 21.4).
    skipped_pn: ?u64 = null,
    largest_acked: ?u64 = null,
    sent: std.ArrayList(SentPacket) = .empty,
    sent_head: usize = 0,
    eliciting_in_flight: usize = 0,
    last_eliciting_at: u64 = 0,
    loss_time: ?u64 = null,
    probes: u8 = 0,

    received: ranges.RangeSet = .empty,
    /// Packet numbers below are treated as received.
    recv_floor: u64 = 0,
    /// The peer knows we have what is below; not reported any more.
    ack_floor: u64 = 0,
    largest_recv_at: u64 = 0,
    unacked: u32 = 0,
    ack_now: bool = false,
    ack_at: ?u64 = null,

    crypto_send: buffers.SendBuffer = .{},
    crypto_recv: buffers.RecvBuffer = .{},

    fn deinit(s: *PnSpace, gpa: Allocator) void {
        s.wipeKeys();
        s.sent.deinit(gpa);
        s.received.deinit(gpa);
        s.crypto_send.deinit(gpa);
        s.crypto_recv.deinit(gpa);
    }

    fn wipeKeys(s: *PnSpace) void {
        if (s.send_keys) |*k| k.wipe();
        if (s.recv_keys) |*k| k.wipe();
        s.send_keys = null;
        s.recv_keys = null;
    }

    fn inFlight(s: *PnSpace) []SentPacket {
        return s.sent.items[s.sent_head..];
    }

    fn compactSent(s: *PnSpace) void {
        while (s.sent_head < s.sent.items.len and s.sent.items[s.sent_head].state != .outstanding) s.sent_head += 1;
        if (s.sent_head == s.sent.items.len) {
            s.sent.clearRetainingCapacity();
            s.sent_head = 0;
        } else if (s.sent_head > 256 and s.sent_head * 2 > s.sent.items.len) {
            const live = s.sent.items.len - s.sent_head;
            std.mem.copyForwards(SentPacket, s.sent.items[0..live], s.sent.items[s.sent_head..]);
            s.sent.shrinkRetainingCapacity(live);
            s.sent_head = 0;
        }
    }
};

/// 1-RTT keys through key updates (RFC 9001 section 6). `PnSpace` holds the current ones.
const KeyPhase = struct {
    suite: protection.Suite = .aes_128_gcm_sha256,
    phase: u1 = 0,
    send_secret: protection.Secret = undefined,
    /// Secret of the next read phase; its key is ready so an update takes no extra time.
    next_recv_secret: protection.Secret = undefined,
    next_recv: ?protection.PacketKey = null,
    prev_recv: ?protection.PacketKey = null,
    /// When to forget `prev_recv`. Null until the peer has used the new keys: before that, it may
    /// not know of them (RFC 9001 section 6.1).
    prev_until: ?u64 = null,
    /// Lowest packet number received in the current phase.
    recv_from: ?u64 = null,
    /// First packet number sent in the current phase.
    send_from: u64 = 0,
    /// A packet of the current phase was acknowledged: another update is allowed.
    confirmed: bool = false,
    updates: u64 = 0,
    /// Packets protected with the current send key.
    sealed: u64 = 0,

    fn wipe(k: *KeyPhase) void {
        k.send_secret.wipe();
        k.next_recv_secret.wipe();
        if (k.next_recv) |*x| x.wipe();
        if (k.prev_recv) |*x| x.wipe();
    }
};

const Path = struct {
    addr: Address,
    validated: bool,
    received: u64 = 0,
    sent: u64 = 0,
    challenge: [8]u8 = undefined,
    challenge_pending: bool = false,
    validate_by: ?u64 = null,
    /// When to ask again: the answer to a PATH_CHALLENGE is sent once and may be lost.
    challenge_again: u64 = 0,

    /// Bytes the 3x anti-amplification limit still allows (section 8.1).
    fn allowance(p: *const Path) u64 {
        if (p.validated) return std.math.maxInt(u64);
        return 3 * p.received -| p.sent;
    }
};

const Tls = union(enum) {
    client: tls.ClientHandshake,
    server: tls.Handshake,
};

const Fail = errors.Violation || Allocator.Error || error{TlsAlert};

pub const CidChange = union(enum) { added: ConnId, removed: ConnId };

pub const StreamError = error{ UnknownStream, OutOfMemory };

pub const Connection = struct {
    gpa: Allocator,
    config: *const Config,
    role: Role,
    state: State = .active,

    hs: Tls,
    tp_buf: [512]u8 = undefined,
    client_random: ?[32]u8 = null,
    complete: bool = false,
    confirmed: bool = false,
    connected_event: bool = false,
    handshake_done_pending: bool = false,
    started_at: u64,

    spaces: [3]PnSpace = .{ .{}, .{}, .{} },
    keys: KeyPhase = .{},
    failed_opens: u64 = 0,

    rtt: recovery.Rtt = .{},
    cc: recovery.Congestion,
    pto_count: u32 = 0,
    /// Client: the server has shown it has our address validated (section 6.2.2.1 of 9002).
    peer_validated: bool,

    local_cids: cids.Local = .{},
    remote_cids: cids.Remote,
    cid_changes: std.ArrayList(CidChange) = .empty,
    /// The client's first Destination Connection ID, and the one Initial keys come from.
    original_dcid: ConnId,
    retry_scid: ?ConnId = null,
    token: []u8 = "",
    got_packet: bool = false,

    peer: Params = .{},
    have_peer_params: bool = false,

    /// For the application; never touched here.
    user: ?*anyopaque = null,

    path: Path,
    old_path: ?Path = null,
    /// A PATH_CHALLENGE to answer, on the path it came from.
    path_response: ?struct { data: [8]u8, to: Address, budget: u64 } = null,

    map: std.AutoHashMapUnmanaged(u64, *Stream) = .empty,
    send_queue: std.ArrayList(u64) = .empty,
    event_queue: std.ArrayList(u64) = .empty,
    /// Per direction, streams we opened and may open.
    opened: [2]u64 = .{ 0, 0 },
    may_open: [2]u64 = .{ 0, 0 },
    streams_event: [2]bool = .{ false, false },
    /// Per direction, streams the peer opened, may open, and that are finished.
    peer_opened: [2]u64 = .{ 0, 0 },
    peer_may_open: [2]u64,
    peer_finished: [2]u64 = .{ 0, 0 },
    max_streams_pending: [2]bool = .{ false, false },

    data_sent: u64 = 0,
    data_max: u64 = 0,
    data_blocked_at: ?u64 = null,
    data_received: u64 = 0,
    data_consumed: u64 = 0,
    data_advertised: u64,
    max_data_pending: bool = false,

    ping_pending: bool = false,
    last_activity: u64,
    /// An ack-eliciting packet was sent since the last one received (section 10.1).
    idle_reset_by_send: bool = false,

    closed: ?Closed = null,
    closed_event: bool = false,
    close_frame: frame.Close = .{ .code = 0, .frame_type = null, .reason = "" },
    close_pending: bool = false,
    close_until: u64 = 0,
    /// Packets received while closing; answered at 1, 2, 4, 8...
    closing_packets: u64 = 0,
    frame_type: u64 = 0,

    const State = enum { active, closing, draining, done };

    // ---- creation ----

    pub const ClientOptions = struct {
        config: *const Config,
        /// Must outlive the connection.
        tls: *const tls.ClientConfig,
        server: Address,
        now: u64,
    };

    pub fn initClient(gpa: Allocator, o: ClientOptions) Allocator.Error!*Connection {
        var dcid: ConnId = .{ .len = cid_len };
        o.config.entropy.fill(dcid.buf[0..cid_len]);
        const c = try create(gpa, o.config, .client, dcid, dcid, o.server, o.now);
        errdefer c.destroy();
        c.path.validated = true;
        const tp = c.writeParams(null);
        c.hs = .{ .client = .init(gpa, o.tls, .{ .transport = .{ .quic = tp } }) };
        c.installInitialKeys(dcid);
        c.hs.client.start() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Bad configuration, such as a server name too long to encode, or no ALPN.
            else => {
                c.fail(o.now, error.TlsAlert);
                return c;
            },
        };
        c.client_random = c.hs.client.client_random;
        c.drainTls() catch |e| c.fail(o.now, e);
        return c;
    }

    pub const ServerOptions = struct {
        config: *const Config,
        /// Must outlive the connection.
        tls: *const tls.Config,
        client: Address,
        /// From the client's Initial packet.
        dcid: ConnId,
        scid: ConnId,
        /// Set when a Retry token proved the address: the first Destination Connection ID the
        /// client chose, before our Retry.
        retry_original_dcid: ?ConnId = null,
        now: u64,
    };

    /// The caller passes the datagram that made it create this to `receive` next.
    pub fn initServer(gpa: Allocator, o: ServerOptions) Allocator.Error!*Connection {
        const c = try create(gpa, o.config, .server, o.scid, o.retry_original_dcid orelse o.dcid, o.client, o.now);
        errdefer c.destroy();
        if (o.retry_original_dcid != null) {
            c.path.validated = true;
            c.retry_scid = o.dcid;
        }
        const tp = c.writeParams(c.local_cids.list[0].token);
        c.hs = .{ .server = .init(gpa, o.tls, .{ .transport = .{ .quic = .{ .transport_parameters = tp } } }) };
        c.installInitialKeys(o.dcid);
        return c;
    }

    fn create(gpa: Allocator, config: *const Config, role: Role, remote: ConnId, original: ConnId, addr: Address, now: u64) Allocator.Error!*Connection {
        config.check();
        const c = try gpa.create(Connection);
        c.* = .{
            .gpa = gpa,
            .config = config,
            .role = role,
            .hs = undefined,
            .started_at = now,
            .last_activity = now,
            .cc = .init(config.max_datagram),
            .peer_validated = role == .server,
            .remote_cids = .init(remote),
            .original_dcid = original,
            .path = .{ .addr = addr, .validated = false },
            .peer_may_open = .{ config.max_streams_bidi, config.max_streams_uni },
            .data_advertised = config.receive_window,
        };
        // A valid (empty) handshake either way, so `destroy` works from here on.
        c.hs = switch (role) {
            .client => .{ .client = .init(gpa, undefined, .{}) },
            .server => .{ .server = .init(gpa, undefined, .{}) },
        };
        errdefer c.destroy();
        try c.issueCid(false);
        return c;
    }

    pub fn destroy(c: *Connection) void {
        const gpa = c.gpa;
        switch (c.hs) {
            inline else => |*h| h.deinit(),
        }
        for (&c.spaces) |*s| s.deinit(gpa);
        c.keys.wipe();
        var it = c.map.valueIterator();
        while (it.next()) |s| {
            s.*.deinit(gpa);
            gpa.destroy(s.*);
        }
        c.map.deinit(gpa);
        c.send_queue.deinit(gpa);
        c.event_queue.deinit(gpa);
        c.cid_changes.deinit(gpa);
        gpa.free(c.token);
        gpa.destroy(c);
    }

    fn writeParams(c: *Connection, reset_token: ?cids.Token) []const u8 {
        const cfg = c.config;
        const p: Params = .{
            .original_dcid = if (c.role == .server) c.original_dcid else null,
            .retry_scid = c.retry_scid,
            .initial_scid = c.local_cids.list[0].cid,
            .stateless_reset_token = reset_token,
            .max_idle_timeout = cfg.max_idle_timeout_ms,
            .max_udp_payload_size = Config.max_datagram_limit,
            .initial_max_data = cfg.receive_window,
            .initial_max_stream_data_bidi_local = cfg.stream_receive_window,
            .initial_max_stream_data_bidi_remote = cfg.stream_receive_window,
            .initial_max_stream_data_uni = cfg.stream_receive_window,
            .initial_max_streams_bidi = cfg.max_streams_bidi,
            .initial_max_streams_uni = cfg.max_streams_uni,
            .max_ack_delay = max_ack_delay_ms,
            // Moving to a new address on purpose is not supported by the client side here.
            .disable_active_migration = c.role == .server,
            .active_connection_id_limit = cids.limit,
        };
        var w: wire.Writer = .init(&c.tp_buf);
        // At most 17 parameters of 22 bytes.
        p.write(&w) catch @panic("transport parameters outgrew their buffer");
        return w.written();
    }

    // ---- keys ----

    fn space(c: *Connection, s: Space) *PnSpace {
        return &c.spaces[@backingInt(s)];
    }

    fn installInitialKeys(c: *Connection, dcid: ConnId) void {
        const s = protection.initialSecrets(dcid.slice());
        const ours, const theirs = if (c.role == .client) .{ s.client, s.server } else .{ s.server, s.client };
        const sp = c.space(.initial);
        sp.send_keys = .derive(.aes_128_gcm_sha256, &ours);
        sp.recv_keys = .derive(.aes_128_gcm_sha256, &theirs);
    }

    fn installSecret(c: *Connection, level: tls.Level, side: tls.Side, suite_in: tls.CipherSuite, secret_in: *const tls.Secret) void {
        const suite: protection.Suite = switch (suite_in) {
            .aes_128_gcm_sha256 => .aes_128_gcm_sha256,
            .aes_256_gcm_sha384 => .aes_256_gcm_sha384,
            .chacha20_poly1305_sha256 => .chacha20_poly1305_sha256,
        };
        var secret: protection.Secret = .from(secret_in.slice());
        defer secret.wipe();
        if (c.config.key_log) |log| if (c.client_random) |*random| {
            const label = switch (level) {
                .initial => unreachable,
                .handshake => if (side == .client) "CLIENT_HANDSHAKE_TRAFFIC_SECRET" else "SERVER_HANDSHAKE_TRAFFIC_SECRET",
                .application => if (side == .client) "CLIENT_TRAFFIC_SECRET_0" else "SERVER_TRAFFIC_SECRET_0",
            };
            log.writeFn(log.ctx, label, random, secret.slice());
        };
        const sp = c.space(spaceOf(level));
        const ours = (side == .client) == (c.role == .client);
        const k: protection.Keys = .derive(suite, &secret);
        if (ours) sp.send_keys = k else sp.recv_keys = k;
        if (level != .application) return;
        c.keys.suite = suite;
        if (ours) {
            c.keys.send_secret = secret;
        } else {
            c.keys.next_recv_secret = protection.nextSecret(suite, &secret);
            c.keys.next_recv = .derive(suite, &c.keys.next_recv_secret);
        }
    }

    fn spaceOf(level: tls.Level) Space {
        return switch (level) {
            .initial => .initial,
            .handshake => .handshake,
            .application => .application,
        };
    }

    /// Start a key update now (RFC 9001 section 6.1). False when it is not allowed yet.
    pub fn updateKeys(c: *Connection) bool {
        if (!c.confirmed or !c.keys.confirmed or c.keys.prev_recv != null) return false;
        c.rotateKeys();
        return true;
    }

    /// `updateKeys` without its rules, so tests can play a peer that breaks them.
    pub fn rotateKeysForTest(c: *Connection) void {
        if (!@import("builtin").is_test) @compileError("for tests only");
        c.rotateKeys();
    }

    fn rotateKeys(c: *Connection) void {
        const k = &c.keys;
        const sp = c.space(.application);
        k.phase +%= 1;
        k.send_secret = protection.nextSecret(k.suite, &k.send_secret);
        sp.send_keys.?.packet = .derive(k.suite, &k.send_secret);
        if (k.prev_recv) |*p| p.wipe();
        k.prev_recv = sp.recv_keys.?.packet;
        k.prev_until = null;
        sp.recv_keys.?.packet = k.next_recv.?;
        k.next_recv_secret = protection.nextSecret(k.suite, &k.next_recv_secret);
        k.next_recv = .derive(k.suite, &k.next_recv_secret);
        k.recv_from = null;
        k.send_from = sp.next_pn;
        k.confirmed = false;
        k.updates += 1;
        k.sealed = 0;
    }

    fn discardSpace(c: *Connection, which: Space) void {
        const s = c.space(which);
        if (s.discarded) return;
        for (s.inFlight()) |*p| {
            if (p.state == .outstanding and p.in_flight) c.cc.leaveFlight(p.size);
        }
        s.deinit(c.gpa);
        s.* = .{ .discarded = true };
        c.pto_count = 0;
    }

    // ---- receiving ----

    /// Process a datagram from `from`. Decrypts in place. Anything unreadable is dropped.
    pub fn receive(c: *Connection, now: u64, from: Address, datagram: []u8) void {
        switch (c.state) {
            .active => {},
            .closing => {
                c.closing_packets += 1;
                if (std.math.isPowerOfTwo(c.closing_packets)) c.close_pending = true;
                return;
            },
            .draining, .done => return,
        }
        const same_path = from.eql(c.path.addr);
        // Only a server follows its peer, and only once the handshake is over (section 9).
        if (!same_path and (c.role == .client or !c.confirmed)) return;
        if (same_path) c.path.received += datagram.len;

        // Too short to be a packet, but a stateless reset may be (section 10.3).
        if (c.complete and datagram.len < 1 + cid_len + packet.min_protected_len and datagram.len >= 5 + 16 and datagram[0] & 0xc0 == 0x40) {
            if (c.remote_cids.isReset(datagram[datagram.len - 16 ..][0..16].*)) c.finish(.{ .reason = .stateless_reset });
            return;
        }

        var rest = datagram;
        var first_dcid: ?ConnId = null;
        while (rest.len > 0 and c.state == .active) {
            const p = packet.parse(rest, cid_len) catch break;
            const pkt = rest[0..p.len];
            rest = rest[p.len..];
            const dcid = switch (p.header) {
                .long => |l| l.dcid,
                .short => |s| s.dcid,
                .retry => |r| {
                    if (first_dcid == null) c.onRetry(now, r, pkt);
                    return;
                },
                .version_negotiation => |vn| {
                    if (first_dcid == null) c.onVersionNegotiation(vn);
                    return;
                },
                .unsupported => return,
            };
            // Coalesced packets for another connection ID are ignored (section 12.2).
            if (first_dcid) |*d| {
                if (!d.eql(&dcid)) continue;
            } else first_dcid = dcid;
            c.receivePacket(now, from, p.header, pkt, datagram.len) catch |e| {
                c.fail(now, e);
                return;
            };
        }
    }

    fn receivePacket(c: *Connection, now: u64, from: Address, header: packet.Header, pkt: []u8, datagram_len: usize) Fail!void {
        const which: Space, const pn_offset: usize = switch (header) {
            .long => |l| switch (l.type) {
                .initial => .{ .initial, l.pn_offset },
                .handshake => .{ .handshake, l.pn_offset },
                .zero_rtt, .retry => return,
            },
            .short => |s| .{ .application, s.pn_offset },
            else => return,
        };
        const sp = c.space(which);
        switch (header) {
            .long => |l| {
                // Section 14.1: too small to have come from a real client.
                if (which == .initial and c.role == .server and datagram_len < packet.min_initial_datagram) return;
                // Section 7.2: once set, the peer's Source Connection ID does not change.
                const settled = c.role == .server or c.got_packet;
                // Section 17.2.2: only a client's Initial packets carry a token.
                if (c.role == .client and l.token.len > 0) return;
                if (settled and !c.remote_cids.list[0].cid.eql(&l.scid) and c.remote_cids.list[0].seq == 0) return;
            },
            else => {},
        }
        const recv_keys = if (sp.recv_keys) |*k| k else return;
        // RFC 9001 section 5.7: no 1-RTT packet is processed before the handshake is complete.
        if (which == .application and !c.complete) return;

        const tail = pkt[pkt.len - 16 ..][0..16].*;
        const u = protection.unmask(&recv_keys.header, pkt, pn_offset);
        const expected = if (sp.received.last()) |r| r.end else sp.recv_floor;
        const pn = packet.decodePn(expected, u.truncated_pn, u.pn_len);
        const header_len = pn_offset + u.pn_len;

        var updated = false;
        var key = &recv_keys.packet;
        if (which == .application) {
            const phase: u1 = @truncate(u.first >> 2);
            if (phase != c.keys.phase) {
                // The old phase for packets sent before the update, else the next one.
                const before_update = c.keys.recv_from == null or pn < c.keys.recv_from.?;
                if (c.keys.prev_recv != null and before_update) {
                    key = &c.keys.prev_recv.?;
                } else {
                    key = &c.keys.next_recv.?;
                    updated = true;
                }
            }
        }
        const payload = key.open(pn, pkt, header_len) catch {
            c.failed_opens += 1;
            if (c.failed_opens >= c.keys.suite.integrityLimit()) return error.AeadLimitReached;
            if (which == .application and c.remote_cids.isReset(tail)) c.finish(.{ .reason = .stateless_reset });
            return;
        };
        if (updated) {
            // Two updates in a row without waiting for a packet of ours (section 6.2).
            if (c.keys.updates > 0 and c.keys.sealed == 0) return error.KeyUpdateError;
            c.rotateKeys();
        }
        if (which == .application and u.first >> 2 & 1 == c.keys.phase) {
            if (c.keys.prev_recv != null and c.keys.prev_until == null) c.keys.prev_until = now + 3 * c.ptoBase(.application);
            c.keys.recv_from = @min(c.keys.recv_from orelse pn, pn);
        }

        // Only now is anything in the header trustworthy.
        const reserved: u8 = if (which == .application) 0x18 else 0x0c;
        if (u.first & reserved != 0) return error.ProtocolViolation;
        if (pn < sp.recv_floor or sp.received.contains(pn)) return;
        if (payload.len == 0) return error.ProtocolViolation;

        if (c.role == .client and !c.got_packet) {
            c.remote_cids.list[0].cid = header.long.scid;
        }
        c.got_packet = true;
        c.last_activity = now;
        c.idle_reset_by_send = false;
        if (which == .handshake and c.role == .server) {
            // Only someone who read our Initial can send this (section 8.1).
            c.path.validated = true;
            c.discardSpace(.initial);
        }

        const newest = pn >= expected;
        var eliciting = false;
        var probing = true;
        var it: frame.Iterator = .init(payload, which);
        while (true) {
            const f = it.next() catch |e| {
                c.frame_type = it.current_type;
                return e;
            } orelse break;
            c.frame_type = it.current_type;
            if (f.isAckEliciting()) eliciting = true;
            if (!f.isProbing()) probing = false;
            try c.onFrame(now, from, which, f, header, datagram_len);
            if (c.state != .active) return;
            // The handshake may have moved on and taken this space with it.
            if (sp.discarded) return;
        }
        c.frame_type = 0;

        if (!from.eql(c.path.addr) and newest and !probing) try c.migrate(now, from, datagram_len);
        try c.recordReceived(now, sp, which, pn, eliciting);
    }

    fn recordReceived(c: *Connection, now: u64, sp: *PnSpace, which: Space, pn: u64, eliciting: bool) Fail!void {
        const before = sp.received.last();
        if (before == null or pn >= before.?.end) sp.largest_recv_at = now;
        sp.received.insert(c.gpa, pn, pn + 1, max_ack_ranges + 1) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyRanges => unreachable, // trimmed below after every insert
        };
        if (sp.received.items.items.len > max_ack_ranges) {
            sp.recv_floor = sp.received.first().?.end;
            sp.received.removeFirst();
        }
        if (!eliciting) return;
        sp.unacked += 1;
        // Out of order: tell the peer at once (section 13.2.1).
        const in_order = if (before) |b| pn == b.end else true;
        if (which != .application or !in_order or sp.unacked >= ack_eliciting_threshold) {
            sp.ack_now = true;
        } else if (sp.ack_at == null and !sp.ack_now) {
            sp.ack_at = now + max_ack_delay_ms * 1000;
        }
    }

    fn onRetry(c: *Connection, now: u64, r: packet.Retry, pkt: []const u8) void {
        // Section 17.2.5.2: once, before anything else, and only from someone on path.
        if (c.role != .client or c.got_packet or c.retry_scid != null) return;
        if (r.scid.eql(&c.original_dcid) or !r.dcid.eql(&c.local_cids.list[0].cid)) return;
        if (!protection.retryValid(c.original_dcid.slice(), pkt)) return;
        const token = c.gpa.dupe(u8, r.token) catch return c.fail(now, error.OutOfMemory);
        c.token = token;
        c.retry_scid = r.scid;
        c.remote_cids = .init(r.scid);
        c.installInitialKeys(r.scid);
        const sp = c.space(.initial);
        for (sp.inFlight()) |*p| if (p.state == .outstanding and p.in_flight) c.cc.leaveFlight(p.size);
        sp.sent.clearRetainingCapacity();
        sp.sent_head = 0;
        sp.eliciting_in_flight = 0;
        sp.loss_time = null;
        sp.crypto_send.rewind();
        c.pto_count = 0;
        c.last_activity = now;
    }

    fn onVersionNegotiation(c: *Connection, vn: packet.VersionNegotiation) void {
        // Section 6.2. Not authenticated, so it only counts if it echoes our IDs.
        if (c.role != .client or c.got_packet or c.retry_scid != null) return;
        if (vn.contains(packet.version_1)) return;
        if (!std.mem.eql(u8, vn.scid, c.original_dcid.slice())) return;
        if (!std.mem.eql(u8, vn.dcid, c.local_cids.list[0].cid.slice())) return;
        c.finish(.{ .reason = .version_negotiation });
    }

    fn onFrame(c: *Connection, now: u64, from: Address, which: Space, f: frame.Frame, header: packet.Header, datagram_len: usize) Fail!void {
        switch (f) {
            .padding, .ping => {},
            .ack => |*a| try c.onAck(now, which, a),
            .crypto => |x| try c.onCrypto(which, x.offset, x.data),
            .new_token => if (c.role == .server) return error.ProtocolViolation,
            .stream => |s| try c.onStream(s),
            .reset_stream => |x| try c.onResetStream(x.id, x.code, x.final_size),
            .stop_sending => |x| try c.onStopSending(x.id, x.code),
            .max_data => |v| if (v > c.data_max) {
                c.data_max = v;
                try c.requeueBlocked();
            },
            .max_stream_data => |x| {
                const s = try c.sendStream(x.id) orelse return;
                const h = &s.send.?;
                if (x.max > h.max) {
                    h.max = x.max;
                    if (h.hasWork()) try c.enqueue(s);
                }
            },
            .max_streams_bidi, .max_streams_uni => |v| {
                const d: usize = if (f == .max_streams_bidi) 0 else 1;
                if (v > c.may_open[d]) {
                    c.may_open[d] = v;
                    c.streams_event[d] = true;
                }
            },
            .data_blocked, .streams_blocked_bidi, .streams_blocked_uni => {},
            .stream_data_blocked => |x| _ = try c.recvStream(x.id),
            .new_connection_id => |x| try c.remote_cids.add(x),
            .retire_connection_id => |seq| {
                // Section 19.16: not the one this very packet was sent to.
                if (c.local_cids.find(seq)) |e| {
                    if (e.cid.eql(&header.short.dcid)) return error.ProtocolViolation;
                }
                if (try c.local_cids.retire(seq)) |cid| {
                    try c.cidRemoved(cid);
                    try c.issueCids();
                }
            },
            .path_challenge => |data| c.path_response = .{
                .data = data,
                .to = from,
                .budget = if (from.eql(c.path.addr)) std.math.maxInt(u64) else 3 * datagram_len,
            },
            .path_response => |data| {
                if (c.path.validate_by != null and std.crypto.timing_safe.eql([8]u8, data, c.path.challenge)) {
                    c.path.validated = true;
                    c.path.validate_by = null;
                    c.path.challenge_pending = false;
                    c.old_path = null;
                }
            },
            .connection_close => |x| {
                var info: Closed = .{ .reason = .peer, .code = x.code, .application = x.frame_type == null };
                const n = @min(x.reason.len, info.text_buf.len);
                @memcpy(info.text_buf[0..n], x.reason[0..n]);
                info.text_len = @intCast(n);
                c.closed = info;
                c.closed_event = true;
                c.enterClosing(now, .draining);
            },
            .handshake_done => {
                if (c.role == .server) return error.ProtocolViolation;
                c.confirm();
            },
        }
    }

    // ---- handshake ----

    fn onCrypto(c: *Connection, which: Space, offset: u64, data: []const u8) Fail!void {
        const sp = c.space(which);
        if (offset + data.len > sp.crypto_recv.base + max_crypto_ahead) return error.CryptoBufferExceeded;
        sp.crypto_recv.write(c.gpa, offset, data) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyRanges => return error.CryptoBufferExceeded,
        };
        while (!sp.discarded) {
            const ready = sp.crypto_recv.readable();
            if (ready.len == 0) return;
            const level: tls.Level = switch (which) {
                .initial => .initial,
                .handshake => .handshake,
                .application => .application,
            };
            switch (c.hs) {
                inline else => |*h| h.feed(level, ready) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.TlsAlert,
            }
            sp.crypto_recv.consume(ready.len);
            if (c.role == .server and c.client_random == null) c.client_random = c.hs.server.client_random;
            try c.drainTls();
        }
    }

    fn drainTls(c: *Connection) Fail!void {
        while (switch (c.hs) {
            inline else => |*h| h.nextEvent(),
        }) |ev| switch (ev) {
            .peer_transport_parameters => |blob| try c.onPeerParams(blob),
            .need_transport_parameters => return error.InternalError, // always given up front
            .write => |w| try c.space(spaceOf(w.level)).crypto_send.append(c.gpa, w.bytes),
            .secret => |s| c.installSecret(s.level, s.side, s.suite, s.secret),
            .complete => {
                c.complete = true;
                c.connected_event = true;
                try c.issueCids();
                if (c.role == .server) {
                    c.handshake_done_pending = true;
                    c.confirm();
                }
            },
        };
    }

    /// The handshake is confirmed (RFC 9001 section 4.1.2).
    fn confirm(c: *Connection) void {
        if (c.confirmed) return;
        c.confirmed = true;
        c.peer_validated = true;
        c.discardSpace(.initial);
        c.discardSpace(.handshake);
    }

    fn onPeerParams(c: *Connection, blob: []const u8) Fail!void {
        const p = try Params.parse(blob, if (c.role == .client) .server else .client);
        // Section 7.3: authenticate the connection IDs of the handshake.
        const scid = p.initial_scid orelse return error.TransportParameterError;
        if (!scid.eql(&c.remote_cids.list[0].cid)) return error.TransportParameterError;
        if (c.role == .client) {
            const odcid = p.original_dcid orelse return error.TransportParameterError;
            if (!odcid.eql(&c.original_dcid)) return error.TransportParameterError;
            if ((p.retry_scid == null) != (c.retry_scid == null)) return error.TransportParameterError;
            if (p.retry_scid) |*r| if (!r.eql(&c.retry_scid.?)) return error.TransportParameterError;
            c.remote_cids.list[0].token = p.stateless_reset_token;
        }
        c.peer = p;
        c.have_peer_params = true;
        c.data_max = p.initial_max_data;
        c.may_open = .{ p.initial_max_streams_bidi, p.initial_max_streams_uni };
    }

    // ---- connection IDs and paths ----

    fn issueCid(c: *Connection, announce: bool) Allocator.Error!void {
        var cid: ConnId = .{ .len = cid_len };
        c.config.entropy.fill(cid.buf[0..cid_len]);
        try c.cid_changes.append(c.gpa, .{ .added = cid });
        c.local_cids.add(cid, resetToken(&c.config.reset_key, cid.slice()), announce);
    }

    fn issueCids(c: *Connection) Allocator.Error!void {
        const want = @min(c.peer.active_connection_id_limit, cids.limit);
        while (c.local_cids.len < want) try c.issueCid(true);
    }

    /// An ID whose arrival nobody has asked about yet needs no notice of its end either, which
    /// also bounds the list when nobody ever asks.
    fn cidRemoved(c: *Connection, cid: ConnId) Allocator.Error!void {
        for (c.cid_changes.items, 0..) |x, i| if (x == .added and x.added.eql(&cid)) {
            _ = c.cid_changes.orderedRemove(i);
            return;
        };
        try c.cid_changes.append(c.gpa, .{ .removed = cid });
    }

    /// Connection IDs that started or stopped being ours; the endpoint routes by them.
    pub fn nextCidChange(c: *Connection) ?CidChange {
        return c.cid_changes.pop();
    }

    /// The client's address changed (section 9.3): send there from now on, but little until it
    /// proves it is reachable there.
    /// An answer still owed to the current address gets only what that address has left of its
    /// three times (section 8).
    fn leavePath(c: *Connection) void {
        if (c.path_response) |*r| if (r.to.eql(c.path.addr)) {
            r.budget = @min(r.budget, c.path.allowance());
        };
    }

    fn migrate(c: *Connection, now: u64, to: Address, datagram_len: usize) Fail!void {
        const old = c.path;
        c.leavePath();
        if (c.old_path) |o| if (o.addr.eql(to)) {
            c.path = o;
            c.old_path = null;
            return;
        };
        if (old.validated) c.old_path = old;
        c.path = .{ .addr = to, .validated = false, .received = datagram_len };
        c.config.entropy.fill(&c.path.challenge);
        c.path.challenge_pending = true;
        c.path.validate_by = now + 3 * @max(c.ptoBase(.application), 2 * recovery.initial_rtt);
        c.path.challenge_again = now + c.ptoBase(.application);
        try c.remote_cids.rotate();
        // Nothing is known about the new path (section 9.4).
        const in_flight = c.cc.in_flight;
        c.cc = .init(c.config.max_datagram);
        c.cc.in_flight = in_flight;
        c.rtt = .{};
        c.pto_count = 0;
    }

    // ---- acknowledgments and loss ----

    fn onAck(c: *Connection, now: u64, which: Space, a: *const frame.Ack) Fail!void {
        const sp = c.space(which);
        if (a.largest >= sp.next_pn) return error.ProtocolViolation;

        var newly = false;
        var eliciting = false;
        var largest_at: ?u64 = null;
        const list = sp.inFlight();
        var it = a.iterator();
        while (it.next()) |r| {
            if (sp.skipped_pn) |s| if (r.smallest <= s and s <= r.largest) return error.ProtocolViolation;
            var i = lowerBound(list, r.smallest);
            while (i < list.len and list[i].pn <= r.largest) : (i += 1) {
                const p = &list[i];
                if (p.state != .outstanding) continue;
                p.state = .acked;
                newly = true;
                if (p.pn == a.largest) largest_at = p.at;
                if (p.eliciting) {
                    eliciting = true;
                    sp.eliciting_in_flight -= 1;
                }
                if (p.in_flight) c.cc.onAcked(p.size, p.at, p.under_used);
                for (p.items[0..p.items_len]) |item| try c.onItemAcked(sp, item);
            }
        }
        sp.largest_acked = @max(sp.largest_acked orelse 0, a.largest);
        if (!newly) return;

        if (eliciting) if (largest_at) |at| {
            var delay: u64 = 0;
            if (which == .application) {
                const max = c.peer.max_ack_delay * 1000;
                delay = std.math.shl(u64, @min(a.delay, 1 << 40), c.peer.ack_delay_exponent);
                if (c.confirmed) delay = @min(delay, max);
            }
            c.rtt.update(now, now -| at, delay);
        };
        if (which == .application and a.largest >= c.keys.send_from) c.keys.confirmed = true;
        if (which == .handshake) c.peer_validated = true;
        if (c.peer_validated) c.pto_count = 0;
        try c.detectLost(now, sp);
        sp.compactSent();
    }

    fn lowerBound(list: []const SentPacket, pn: u64) usize {
        var lo: usize = 0;
        var hi: usize = list.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (list[mid].pn < pn) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// RFC 9002 section 6.1 and A.10.
    fn detectLost(c: *Connection, now: u64, sp: *PnSpace) Fail!void {
        sp.loss_time = null;
        const largest = sp.largest_acked orelse return;
        const delay = c.rtt.lossDelay();
        var last_lost_at: ?u64 = null;
        // A run of ack-eliciting losses with nothing acknowledged between (section 7.6.2).
        var run_from: ?u64 = null;
        var persistent = false;
        for (sp.inFlight()) |*p| {
            if (p.pn > largest) break;
            switch (p.state) {
                .acked => run_from = null,
                .lost => {},
                .outstanding => {
                    if (p.at + delay <= now or largest >= p.pn + recovery.packet_threshold) {
                        p.state = .lost;
                        if (p.in_flight) {
                            c.cc.leaveFlight(p.size);
                            last_lost_at = p.at;
                        }
                        if (p.eliciting) {
                            sp.eliciting_in_flight -= 1;
                            const from = run_from orelse p.at;
                            run_from = from;
                            const mad = c.peer.max_ack_delay * 1000;
                            if (recovery.isPersistent(&c.rtt, mad, from, p.at)) persistent = true;
                        }
                        for (p.items[0..p.items_len]) |item| try c.onItemLost(sp, item);
                    } else {
                        sp.loss_time = @min(sp.loss_time orelse std.math.maxInt(u64), p.at + delay);
                    }
                },
            }
        }
        if (last_lost_at) |at| {
            c.cc.onCongestion(now, at);
            if (persistent) c.cc.onPersistentCongestion();
        }
    }

    fn onItemAcked(c: *Connection, sp: *PnSpace, item: Item) Fail!void {
        switch (item) {
            .ack => |largest| sp.ack_floor = @max(sp.ack_floor, largest + 1),
            .crypto => |x| try sp.crypto_send.onAcked(c.gpa, x.offset, x.len),
            .stream => |x| {
                const s = c.map.get(x.id) orelse return;
                const h = &s.send.?;
                if (h.reset != null) return;
                try h.buf.onAcked(c.gpa, x.offset, x.len);
                if (x.fin) {
                    h.fin_acked = true;
                    h.fin_pending = false;
                }
                if (h.wants_room and h.buf.buffered() < c.config.stream_send_buffer) {
                    h.wants_room = false;
                    s.ev_writable = true;
                    try c.queueEvent(s);
                }
                c.maybeRemove(s);
            },
            .reset_stream => |id| {
                const s = c.map.get(id) orelse return;
                s.send.?.reset_acked = true;
                c.maybeRemove(s);
            },
            .new_cid => |seq| if (c.local_cids.find(seq)) |e| {
                e.announce = false;
            },
            else => {},
        }
    }

    /// Queue what a lost packet carried, if it still matters (section 13.3).
    fn onItemLost(c: *Connection, sp: *PnSpace, item: Item) Fail!void {
        switch (item) {
            .ack => {},
            .crypto => |x| try sp.crypto_send.onLost(c.gpa, x.offset, x.len),
            .stream => |x| {
                const s = c.map.get(x.id) orelse return;
                const h = &s.send.?;
                if (h.reset != null) return;
                try h.buf.onLost(c.gpa, x.offset, x.len);
                if (x.fin and !h.fin_acked) h.fin_pending = true;
                if (h.hasWork()) try c.enqueue(s);
            },
            .max_data => c.max_data_pending = true,
            .max_stream_data => |id| if (c.map.get(id)) |s| {
                if (s.recv.?.final == null) {
                    s.recv.?.max_pending = true;
                    try c.enqueue(s);
                }
            },
            .max_streams => |d| c.max_streams_pending[@backingInt(d)] = true,
            .reset_stream => |id| if (c.map.get(id)) |s| {
                if (!s.send.?.reset_acked) {
                    s.send.?.reset_pending = true;
                    try c.enqueue(s);
                }
            },
            .stop_sending => |id| if (c.map.get(id)) |s| {
                if (s.recv.?.final == null) {
                    s.recv.?.stop_pending = true;
                    try c.enqueue(s);
                }
            },
            .new_cid => |seq| if (c.local_cids.find(seq)) |e| {
                e.announce = true;
            },
            .retire_cid => |seq| try c.remote_cids.queueRetire(seq),
            .handshake_done => c.handshake_done_pending = true,
        }
    }

    fn ptoBase(c: *const Connection, which: Space) u64 {
        const mad = if (which == .application) c.peer.max_ack_delay * 1000 else 0;
        return c.rtt.pto(mad);
    }

    const Pto = struct { at: u64, which: Space };

    /// RFC 9002 A.8, GetPtoTimeAndSpace.
    fn ptoDeadline(c: *Connection) ?Pto {
        // At the amplification limit nothing could be sent anyway (section 6.2.2.1).
        if (c.amplificationBlocked()) return null;
        var any = false;
        for (&c.spaces) |*s| any = any or s.eliciting_in_flight > 0;
        if (!any) {
            // The server may be stuck at its limit until we send something.
            if (c.peer_validated) return null;
            const which: Space = if (c.space(.handshake).send_keys != null) .handshake else .initial;
            return .{ .at = c.last_activity + recovery.backoff(c.ptoBase(which), c.pto_count), .which = which };
        }
        var best: ?Pto = null;
        for (&c.spaces, 0..) |*s, i| {
            if (s.eliciting_in_flight == 0) continue;
            const which: Space = @fromBackingInt(@as(u2, @intCast(i)));
            if (which == .application and !c.confirmed) continue;
            const at = s.last_eliciting_at + recovery.backoff(c.ptoBase(which), c.pto_count);
            if (best == null or at < best.?.at) best = .{ .at = at, .which = which };
        }
        return best;
    }

    fn lossDeadline(c: *Connection) ?Pto {
        var best: ?Pto = null;
        for (&c.spaces, 0..) |*s, i| {
            const t = s.loss_time orelse continue;
            if (best == null or t < best.?.at) best = .{ .at = t, .which = @fromBackingInt(@as(u2, @intCast(i))) };
        }
        return best;
    }

    // ---- timers ----

    fn idleDeadline(c: *const Connection) ?u64 {
        var ms = c.config.max_idle_timeout_ms;
        if (c.have_peer_params and c.peer.max_idle_timeout != 0) {
            ms = if (ms == 0) c.peer.max_idle_timeout else @min(ms, c.peer.max_idle_timeout);
        }
        if (ms == 0) return null;
        return c.last_activity +| @max(ms *| 1000, 3 * c.ptoBase(.application));
    }

    /// When to call `onTimeout` (or `poll`, which pacing may have held back), if nothing
    /// arrives first. Null: never.
    pub fn deadline(c: *Connection, now: u64) ?u64 {
        switch (c.state) {
            .done => return null,
            .closing, .draining => return c.close_until,
            .active => {},
        }
        var t: u64 = c.idleDeadline() orelse std.math.maxInt(u64);
        if (!c.complete) t = @min(t, c.started_at + c.config.handshake_timeout_ms * 1000);
        if (c.lossDeadline()) |l| t = @min(t, l.at) else if (c.ptoDeadline()) |p| t = @min(t, p.at);
        for (&c.spaces) |*s| if (s.ack_at) |a| {
            t = @min(t, a);
        };
        if (c.keys.prev_until) |p| t = @min(t, p);
        if (c.path.validate_by) |v| t = @min(t, v, c.path.challenge_again);
        if (c.cc.hasRoom() and !c.amplificationBlocked() and c.hasAppData()) t = @min(t, c.cc.paceAt(now, c.rtt.smoothed));
        return if (t == std.math.maxInt(u64)) null else t;
    }

    fn hasAppData(c: *const Connection) bool {
        return c.spaces[2].send_keys != null and c.send_queue.items.len > 0;
    }

    /// Run whatever timers are due. Harmless when none is.
    pub fn onTimeout(c: *Connection, now: u64) void {
        switch (c.state) {
            .done => return,
            .closing, .draining => {
                if (now >= c.close_until) c.state = .done;
                return;
            },
            .active => {},
        }
        if (c.idleDeadline()) |t| if (now >= t) return c.finish(.{ .reason = .idle_timeout });
        if (!c.complete and now >= c.started_at + c.config.handshake_timeout_ms * 1000) {
            return c.finish(.{ .reason = .handshake_timeout });
        }
        if (c.keys.prev_until) |t| if (now >= t) {
            c.keys.prev_recv.?.wipe();
            c.keys.prev_recv = null;
            c.keys.prev_until = null;
        };
        if (c.path.validate_by) |t| if (now >= t) {
            // The new address never answered: back to the old one (section 9.3.2).
            c.leavePath();
            c.path = c.old_path orelse return c.finish(.{ .reason = .no_viable_path });
            c.old_path = null;
        };
        if (c.path.validate_by != null and now >= c.path.challenge_again) {
            c.path.challenge_pending = true;
            c.path.challenge_again = now + c.ptoBase(.application);
        }
        for (&c.spaces) |*s| if (s.ack_at) |t| {
            if (now >= t) {
                s.ack_now = true;
                // It may have to wait for room on an unproven path; the timer has done its part.
                s.ack_at = null;
            }
        };
        if (c.lossDeadline()) |l| {
            if (now >= l.at) {
                const sp = c.space(l.which);
                c.detectLost(now, sp) catch |e| return c.fail(now, e);
                sp.compactSent();
            }
        } else if (c.ptoDeadline()) |p| if (now >= p.at) {
            c.onPto(p.which) catch |e| return c.fail(now, e);
        };
    }

    /// RFC 9002 section 6.2.4: send up to two packets that must be acknowledged, preferably
    /// with data that may have been lost.
    fn onPto(c: *Connection, which: Space) Fail!void {
        c.pto_count +|= 1;
        const sp = c.space(which);
        sp.probes = if (sp.eliciting_in_flight > 0) 2 else 1;
        var n: u8 = 0;
        for (sp.inFlight()) |*p| {
            if (p.state != .outstanding or !p.eliciting) continue;
            for (p.items[0..p.items_len]) |item| try c.onItemLost(sp, item);
            n += 1;
            if (n == 2) break;
        }
    }

    // ---- sending ----

    /// Up to one packet being put together in the datagram.
    const Draft = struct {
        which: Space,
        start: usize,
        long: ?packet.LongWritten,
        pn_offset: usize,
        pn: u64,
        pn_len: u3,
        payload_start: usize,
        payload_len: usize = 0,
        eliciting: bool = false,
        padded: bool = false,
        /// Must be in a datagram of 1200 bytes: path validation (section 8.2.1).
        expand: bool = false,
        /// Never sent again when lost, so it can do without a record.
        unrecorded: bool = false,
        items: [max_items]Item = undefined,
        items_len: u8 = 0,

        fn add(d: *Draft, item: Item) void {
            d.items[d.items_len] = item;
            d.items_len += 1;
        }

        fn full(d: *const Draft) bool {
            return d.items_len == max_items;
        }
    };

    /// The next datagram to send, written into `buf` (at least `Config.max_datagram` bytes), or
    /// null when there is nothing to send now. Call until null after every other call.
    pub fn poll(c: *Connection, now: u64, buf: []u8) ?Datagram {
        switch (c.state) {
            .active => {},
            .closing => return c.pollClose(buf),
            .draining, .done => return null,
        }
        return c.pollActive(now, buf) catch |e| {
            c.fail(now, e);
            return if (c.state == .closing) c.pollClose(buf) else null;
        };
    }

    fn maxDatagram(c: *const Connection) usize {
        return @intCast(@min(c.config.max_datagram, c.peer.max_udp_payload_size));
    }

    /// The 3x limit leaves no room for the smallest datagram worth sending.
    fn amplificationBlocked(c: *Connection) bool {
        // A server's Initial must be expanded; it waits until the limit allows (section 14.1).
        const min: u64 = if (c.space(.initial).send_keys != null) packet.min_initial_datagram else 64;
        return c.path.allowance() < min;
    }

    fn pollActive(c: *Connection, now: u64, buf: []u8) Fail!?Datagram {
        if (try c.pollPathResponse(now, buf)) |d| return d;
        const limit: usize = @intCast(@min(c.maxDatagram(), buf.len, c.path.allowance()));
        if (c.amplificationBlocked()) return null;

        try c.maybeUpdateKeys();
        const paced = c.cc.hasRoom() and c.cc.paceAt(now, c.rtt.smoothed) <= now;
        var w: wire.Writer = .init(buf[0..limit]);
        var drafts: [3]Draft = undefined;
        var n: usize = 0;
        for ([_]Space{ .initial, .handshake, .application }) |which| {
            const sp = c.space(which);
            if (sp.send_keys == null) continue;
            if (which == .application and c.role == .client and !c.complete) continue;
            if (try c.draftPacket(now, &w, which, paced or sp.probes > 0)) |d| {
                drafts[n] = d;
                n += 1;
            }
        }
        if (n == 0) return null;
        const len = try c.sealDrafts(now, buf[0..limit], drafts[0..n]);
        // RFC 9001 section 4.9.1: a client drops Initial keys once it sends a Handshake packet.
        if (c.role == .client) {
            for (drafts[0..n]) |*d| if (d.which == .handshake) c.discardSpace(.initial);
        }
        c.path.sent += len;
        return .{ .bytes = buf[0..len], .to = c.path.addr };
    }

    /// Answer a PATH_CHALLENGE that came from an address other than the current one, there.
    fn pollPathResponse(c: *Connection, now: u64, buf: []u8) Fail!?Datagram {
        const r = c.path_response orelse return null;
        if (r.to.eql(c.path.addr) or c.space(.application).send_keys == null) return null;
        c.path_response = null;
        const limit: usize = @intCast(@min(c.maxDatagram(), buf.len, r.budget));
        if (limit < 64) return null;
        var w: wire.Writer = .init(buf[0..limit]);
        var d = c.startPacket(&w, .application) orelse return null;
        frame.write(&w, .{ .path_response = r.data }) catch return null;
        d.eliciting = true;
        d.expand = true;
        d.unrecorded = true;
        d.payload_len = w.pos - d.payload_start;
        w.splat(0, protection.tag_len) catch return null;
        var one = [_]Draft{d};
        const len = try c.sealDrafts(now, buf[0..limit], &one);
        return .{ .bytes = buf[0..len], .to = r.to };
    }

    fn maybeUpdateKeys(c: *Connection) Fail!void {
        if (c.space(.application).send_keys == null) return;
        const limit = c.keys.suite.confidentialityLimit();
        if (c.keys.sealed >= limit) return error.AeadLimitReached;
        if (c.keys.sealed >= @min(limit / 2, c.config.key_update_after)) _ = c.updateKeys();
    }

    fn startPacket(c: *Connection, w: *wire.Writer, which: Space) ?Draft {
        const sp = c.space(which);
        const pn = sp.next_pn;
        const start = w.pos;
        const pn_len = packet.pnLen(pn, sp.largest_acked);
        const dcid = c.remote_cids.current();
        var d: Draft = .{ .which = which, .start = start, .long = null, .pn_offset = 0, .pn = pn, .pn_len = pn_len, .payload_start = 0 };
        const ok = if (which == .application) short: {
            d.pn_offset = packet.writeShort(w, dcid, c.keys.phase, pn, pn_len) catch break :short false;
            break :short true;
        } else long: {
            const kind: packet.LongType = if (which == .initial) .initial else .handshake;
            d.long = packet.writeLong(w, kind, dcid, c.local_cids.list[0].cid, c.token, pn, pn_len) catch break :long false;
            d.pn_offset = d.long.?.pn_offset;
            break :long true;
        };
        // Room for the tag and something worth sending.
        if (!ok or w.remaining() < protection.tag_len + 8) {
            w.pos = start;
            return null;
        }
        d.payload_start = w.pos;
        return d;
    }

    /// Fill one packet; null, with `w` unchanged, when there is nothing to put in it.
    fn draftPacket(c: *Connection, now: u64, w: *wire.Writer, which: Space, may_send: bool) Fail!?Draft {
        const sp = c.space(which);
        const start = w.pos;
        var d = c.startPacket(w, which) orelse return null;
        // Frames see a writer that ends before the tag.
        var fw: wire.Writer = .{ .buf = w.buf[0 .. w.buf.len - protection.tag_len], .pos = w.pos };

        const ack_due = sp.ack_now;
        if (sp.ack_now or sp.unacked > 0) c.writeAckFrame(now, sp, &fw, &d);
        const after_ack = fw.pos;
        if (may_send) {
            try c.writeCrypto(sp, &fw, &d);
            if (which == .application) {
                try c.writeControl(&fw, &d);
                try c.writeStreams(&fw, &d);
            }
            if (!d.eliciting and (sp.probes > 0 or (c.ping_pending and which == .application))) {
                frame.write(&fw, .ping) catch {};
                d.eliciting = fw.pos > after_ack;
            }
        }
        if (fw.pos == after_ack and !ack_due) {
            // Nothing but an acknowledgment that can still wait for company.
            w.pos = start;
            return null;
        }
        if (fw.pos == d.payload_start) {
            w.pos = start;
            return null;
        }
        if (d.eliciting) {
            sp.probes -|= 1;
            if (which == .application) c.ping_pending = false;
        }
        if (d.items_len > 0 and d.items[0] == .ack) {
            sp.ack_now = false;
            sp.ack_at = null;
            sp.unacked = 0;
        }
        d.payload_len = fw.pos - d.payload_start;
        // Enough bytes to sample for header protection (RFC 9001 section 5.4.2).
        if (d.payload_len + d.pn_len < 4) {
            const more = 4 - d.pn_len - d.payload_len;
            fw.splat(0, more) catch return error.InternalError;
            d.payload_len += more;
            d.padded = true;
        }
        w.pos = fw.pos + protection.tag_len;
        return d;
    }

    fn writeAckFrame(c: *Connection, now: u64, sp: *PnSpace, w: *wire.Writer, d: *Draft) void {
        _ = c;
        const have = sp.received.items.items;
        var list: [sent_ack_ranges]frame.Range = undefined;
        var n: usize = 0;
        var i = have.len;
        while (i > 0 and n < list.len) : (n += 1) {
            i -= 1;
            // The newest range always goes, so there is something to acknowledge with.
            if (n > 0 and have[i].end <= sp.ack_floor) break;
            list[n] = .{ .smallest = have[i].start, .largest = have[i].end - 1 };
        }
        if (n == 0) return;
        const delay = (now -| sp.largest_recv_at) >> 3;
        frame.writeAck(w, list[0..n], delay, null) catch return;
        d.add(.{ .ack = list[0].largest });
    }

    fn writeCrypto(c: *Connection, sp: *PnSpace, w: *wire.Writer, d: *Draft) Fail!void {
        while (!d.full()) {
            // Type, offset and length at their longest for what a handshake sends.
            const overhead = 1 + 4 + 2;
            if (w.remaining() <= overhead) return;
            const chunk = sp.crypto_send.peek(std.math.maxInt(u64), w.remaining() - overhead) orelse return;
            frame.write(w, .{ .crypto = .{ .offset = chunk.offset, .data = chunk.data } }) catch return;
            d.add(.{ .crypto = .{ .offset = chunk.offset, .len = @intCast(chunk.data.len) } });
            d.eliciting = true;
            try sp.crypto_send.sent(c.gpa, chunk.offset, chunk.data.len);
        }
    }

    /// Write `f`, tracked as `item`. False when it did not fit.
    fn put(w: *wire.Writer, d: *Draft, f: frame.Frame, item: ?Item) bool {
        if (item != null and d.full()) return false;
        frame.write(w, f) catch return false;
        d.eliciting = true;
        if (item) |i| d.add(i);
        return true;
    }

    fn writeControl(c: *Connection, w: *wire.Writer, d: *Draft) Fail!void {
        if (c.path_response) |r| if (put(w, d, .{ .path_response = r.data }, null)) {
            c.path_response = null;
            d.expand = true;
        };
        if (c.path.challenge_pending and put(w, d, .{ .path_challenge = c.path.challenge }, null)) {
            c.path.challenge_pending = false;
            d.expand = true;
        }
        if (c.handshake_done_pending and put(w, d, .handshake_done, .handshake_done)) c.handshake_done_pending = false;
        while (c.remote_cids.retiring_len > 0) {
            const seq = c.remote_cids.retiring[0];
            if (!put(w, d, .{ .retire_connection_id = seq }, .{ .retire_cid = seq })) break;
            c.remote_cids.popRetire();
        }
        for (c.local_cids.entries()) |*e| {
            if (!e.announce) continue;
            const f: frame.Frame = .{ .new_connection_id = .{ .seq = e.seq, .retire_prior_to = 0, .cid = e.cid, .reset_token = e.token } };
            if (!put(w, d, f, .{ .new_cid = e.seq })) break;
            e.announce = false;
            e.sent = true;
        }
        if (c.max_data_pending) {
            const v = c.data_consumed + c.config.receive_window;
            if (put(w, d, .{ .max_data = v }, .max_data)) {
                c.data_advertised = v;
                c.max_data_pending = false;
            }
        }
        for ([_]Dir{ .bidi, .uni }) |dir| {
            const i = @backingInt(dir);
            if (!c.max_streams_pending[i]) continue;
            const v = c.peerStreamLimit(dir);
            const f: frame.Frame = if (dir == .bidi) .{ .max_streams_bidi = v } else .{ .max_streams_uni = v };
            if (put(w, d, f, .{ .max_streams = dir })) {
                c.peer_may_open[i] = v;
                c.max_streams_pending[i] = false;
            }
        }
    }

    fn writeStreams(c: *Connection, w: *wire.Writer, d: *Draft) Fail!void {
        // Each queued stream gets one turn per packet, then goes to the back.
        var turns = c.send_queue.items.len;
        while (turns > 0 and !d.full() and w.remaining() > 24) : (turns -= 1) {
            const id = c.send_queue.orderedRemove(0);
            const s = c.map.get(id) orelse continue;
            s.queued = false;
            const more = try c.writeStream(w, d, s);
            if (more) try c.enqueue(s);
        }
    }

    /// Returns whether the stream has more that could go in another packet now.
    fn writeStream(c: *Connection, w: *wire.Writer, d: *Draft, s: *Stream) Fail!bool {
        if (s.recv) |*r| {
            if (r.stop_pending) {
                if (!put(w, d, .{ .stop_sending = .{ .id = s.id, .code = r.stop.? } }, .{ .stop_sending = s.id })) return true;
                r.stop_pending = false;
            }
            if (r.max_pending) {
                const v = r.buf.base + r.window;
                if (!put(w, d, .{ .max_stream_data = .{ .id = s.id, .max = v } }, .{ .max_stream_data = s.id })) return true;
                r.max = v;
                r.max_pending = false;
            }
        }
        const h = if (s.send) |*x| x else return false;
        if (h.reset) |code| {
            if (!h.reset_pending) return false;
            const f: frame.Frame = .{ .reset_stream = .{ .id = s.id, .code = code, .final_size = h.buf.next } };
            if (!put(w, d, f, .{ .reset_stream = s.id })) return true;
            h.reset_pending = false;
            return false;
        }
        while (!d.full()) {
            const credit = c.data_max -| c.data_sent;
            const limit = @min(h.max, h.buf.next + credit);
            const overhead = frame.streamOverhead(s.id, @max(h.buf.end(), 1), w.remaining());
            if (w.remaining() <= overhead) return h.hasWork();
            const chunk = h.buf.peek(limit, w.remaining() - overhead) orelse {
                if (h.fin_pending and h.buf.next == h.buf.end() and h.buf.lost.isEmpty()) {
                    // Only the end of the stream is left to say.
                    const at = h.buf.end();
                    frame.writeStream(w, .{ .id = s.id, .offset = at, .fin = true, .data = "" }) catch return true;
                    d.add(.{ .stream = .{ .id = s.id, .offset = at, .len = 0, .fin = true } });
                    d.eliciting = true;
                    h.fin_pending = false;
                    return false;
                }
                try c.writeBlocked(w, d, s, credit);
                return false;
            };
            const to = chunk.offset + chunk.data.len;
            const fin = h.fin and to == h.buf.end();
            const fresh = chunk.offset >= h.buf.next;
            frame.writeStream(w, .{ .id = s.id, .offset = chunk.offset, .fin = fin, .data = chunk.data }) catch return true;
            d.add(.{ .stream = .{ .id = s.id, .offset = chunk.offset, .len = @intCast(chunk.data.len), .fin = fin } });
            d.eliciting = true;
            if (fin) h.fin_pending = false;
            if (fresh) c.data_sent += chunk.data.len;
            try h.buf.sent(c.gpa, chunk.offset, chunk.data.len);
        }
        return h.hasWork();
    }

    /// Say once per limit that flow control is what holds us back (section 4.1).
    fn writeBlocked(c: *Connection, w: *wire.Writer, d: *Draft, s: *Stream, credit: u64) Fail!void {
        const h = &s.send.?;
        if (h.buf.next >= h.buf.end()) return;
        if (h.buf.next >= h.max) {
            if (h.blocked_at == h.max) return;
            if (put(w, d, .{ .stream_data_blocked = .{ .id = s.id, .limit = h.max } }, null)) h.blocked_at = h.max;
        } else if (credit == 0) {
            if (c.data_blocked_at == c.data_max) return;
            if (put(w, d, .{ .data_blocked = c.data_max }, null)) c.data_blocked_at = c.data_max;
        }
    }

    /// Pad, encrypt and record the drafted packets, which lie back to back in `buf`.
    fn sealDrafts(c: *Connection, now: u64, buf: []u8, drafts: []Draft) Fail!usize {
        const last = &drafts[drafts.len - 1];
        var len = last.payload_start + last.payload_len + protection.tag_len;
        var expand = false;
        for (drafts) |*d| {
            if (d.expand or d.which == .initial and (d.eliciting or c.role == .client)) expand = true;
        }
        const want = @min(buf.len, packet.min_initial_datagram);
        if (expand and len < want) {
            const more = want - len;
            @memset(buf[last.payload_start + last.payload_len ..][0..more], 0);
            last.payload_len += more;
            last.padded = true;
            len = want;
        }
        for (drafts) |*d| {
            const sp = c.space(d.which);
            const pkt = buf[d.start..];
            if (d.long) |l| {
                packet.patchLength(buf, l, d.pn_len + d.payload_len + protection.tag_len);
            }
            const size = protection.protect(&sp.send_keys.?, d.pn, pkt, d.pn_offset - d.start, d.pn_len, d.payload_len);
            sp.next_pn = d.pn + 1;
            if (d.which == .application) {
                c.keys.sealed += 1;
                // Now and then leave out a packet number (section 21.4).
                var r: [2]u8 = undefined;
                c.config.entropy.fill(&r);
                if (std.mem.readInt(u16, &r, .little) % 512 == 0) {
                    sp.skipped_pn = sp.next_pn;
                    sp.next_pn += 1;
                }
            }
            const in_flight = d.eliciting or d.padded;
            if ((!in_flight or d.unrecorded) and sp.inFlight().len >= max_idle_records) continue;
            if (in_flight) c.cc.onSent(size);
            if (d.eliciting) {
                sp.eliciting_in_flight += 1;
                sp.last_eliciting_at = now;
                if (!c.idle_reset_by_send) {
                    c.idle_reset_by_send = true;
                    c.last_activity = now;
                }
            }
            try sp.sent.append(c.gpa, .{
                .pn = d.pn,
                .at = now,
                .size = @intCast(size),
                .state = .outstanding,
                .eliciting = d.eliciting,
                .in_flight = in_flight,
                .under_used = c.cc.underUsed(),
                .items = d.items,
                .items_len = d.items_len,
            });
        }
        return len;
    }

    // ---- closing ----

    /// Close with an application error code. The peer is told; `isDone` turns true later.
    pub fn close(c: *Connection, now: u64, code: u64, reason: []const u8) void {
        if (c.state != .active) return;
        c.startClose(now, .{ .code = code, .frame_type = null, .reason = "" }, reason);
    }

    fn startClose(c: *Connection, now: u64, f: frame.Close, reason: []const u8) void {
        var info: Closed = .{ .reason = .local, .code = f.code, .application = f.frame_type == null };
        const n = @min(reason.len, info.text_buf.len);
        @memcpy(info.text_buf[0..n], reason[0..n]);
        info.text_len = @intCast(n);
        c.closed = info;
        c.closed_event = true;
        c.close_frame = f;
        c.close_pending = true;
        c.enterClosing(now, .closing);
    }

    fn enterClosing(c: *Connection, now: u64, state: State) void {
        c.state = state;
        c.close_until = now + 3 * c.ptoBase(.application);
    }

    fn fail(c: *Connection, now: u64, e: Fail) void {
        if (c.state != .active) return;
        const code: u64 = switch (e) {
            error.OutOfMemory => @backingInt(errors.Code.internal_error),
            error.TlsAlert => errors.cryptoError(switch (c.hs) {
                inline else => |*h| if (h.alert()) |a| @backingInt(a) else 80,
            }),
            else => |v| @backingInt(errors.codeOf(v)),
        };
        c.startClose(now, .{ .code = code, .frame_type = c.frame_type, .reason = "" }, @errorName(e));
    }

    /// End at once, telling nobody.
    fn finish(c: *Connection, info: Closed) void {
        c.closed = info;
        c.closed_event = true;
        c.state = .done;
    }

    /// CONNECTION_CLOSE at every level the peer might be able to read (section 10.2.3).
    fn pollClose(c: *Connection, buf: []u8) ?Datagram {
        if (!c.close_pending) return null;
        c.close_pending = false;
        const limit: usize = @intCast(@min(c.maxDatagram(), buf.len, c.path.allowance()));
        if (limit < 64) return null;
        var w: wire.Writer = .init(buf[0..limit]);
        var drafts: [3]Draft = undefined;
        var n: usize = 0;
        for ([_]Space{ .initial, .handshake, .application }) |which| {
            const sp = c.space(which);
            if (sp.send_keys == null) continue;
            if (which == .application and !c.complete and c.role == .client) continue;
            var d = c.startPacket(&w, which) orelse continue;
            var f = c.close_frame;
            if (which == .application) {
                f.reason = c.closed.?.text();
            } else if (f.frame_type == null) {
                // Do not show application state to whoever can read these (section 10.2.3).
                f = .{ .code = @backingInt(errors.Code.application_error), .frame_type = 0, .reason = "" };
            }
            frame.write(&w, .{ .connection_close = f }) catch {
                w.pos = d.start;
                continue;
            };
            d.payload_len = w.pos - d.payload_start;
            w.splat(0, protection.tag_len) catch {
                w.pos = d.start;
                continue;
            };
            drafts[n] = d;
            n += 1;
        }
        if (n == 0) return null;
        const len = c.sealDrafts(0, buf[0..limit], drafts[0..n]) catch return null;
        c.path.sent += len;
        return .{ .bytes = buf[0..len], .to = c.path.addr };
    }

    /// The closing or draining period is over and the connection can be destroyed.
    pub fn isDone(c: *const Connection) bool {
        return c.state == .done;
    }

    pub fn isConfirmed(c: *const Connection) bool {
        return c.confirmed;
    }

    /// The application protocol TLS agreed on, once connected.
    pub fn alpn(c: *const Connection) ?[]const u8 {
        return switch (c.hs) {
            inline else => |*h| h.alpn(),
        };
    }

    // ---- events ----

    pub fn nextEvent(c: *Connection) ?Event {
        if (c.connected_event) {
            c.connected_event = false;
            return .connected;
        }
        for (&c.streams_event, 0..) |*e, i| if (e.*) {
            e.* = false;
            return .{ .streams_available = @fromBackingInt(@as(u1, @intCast(i))) };
        };
        while (c.event_queue.items.len > 0) {
            const id = c.event_queue.items[0];
            const s = c.map.get(id) orelse {
                _ = c.event_queue.orderedRemove(0);
                continue;
            };
            if (s.ev_stopped) |code| {
                s.ev_stopped = null;
                c.maybeRemove(s);
                return .{ .stopped = .{ .id = id, .code = code } };
            }
            if (s.ev_readable) {
                s.ev_readable = false;
                // Given up by the application since it was queued.
                if (s.recv.?.finished) continue;
                return .{ .readable = id };
            }
            if (s.ev_writable) {
                s.ev_writable = false;
                return .{ .writable = id };
            }
            s.in_events = false;
            _ = c.event_queue.orderedRemove(0);
        }
        if (c.closed_event) {
            c.closed_event = false;
            return .{ .closed = c.closed.? };
        }
        return null;
    }

    fn queueEvent(c: *Connection, s: *Stream) Allocator.Error!void {
        if (s.in_events) return;
        try c.event_queue.append(c.gpa, s.id);
        s.in_events = true;
    }

    fn enqueue(c: *Connection, s: *Stream) Allocator.Error!void {
        if (s.queued) return;
        try c.send_queue.append(c.gpa, s.id);
        s.queued = true;
    }

    fn requeueBlocked(c: *Connection) Allocator.Error!void {
        var it = c.map.valueIterator();
        while (it.next()) |s| if (s.*.send) |*h| {
            if (h.hasWork()) try c.enqueue(s.*);
        };
    }

    // ---- streams: the peer's side ----

    fn newStream(c: *Connection, id: u64) Allocator.Error!*Stream {
        const ours = streams.initiator(id) == c.role;
        const uni = streams.direction(id) == .uni;
        const s = try c.gpa.create(Stream);
        errdefer c.gpa.destroy(s);
        s.* = .{
            .id = id,
            .send = if (uni and !ours) null else .{
                .max = if (uni) c.peer.initial_max_stream_data_uni else if (ours) c.peer.initial_max_stream_data_bidi_remote else c.peer.initial_max_stream_data_bidi_local,
            },
            .recv = if (uni and ours) null else .{
                .max = c.config.stream_receive_window,
                .window = c.config.stream_receive_window,
            },
        };
        try c.map.put(c.gpa, id, s);
        return s;
    }

    /// The stream `id`, opening it and those below it if it is a new one of the peer's
    /// (section 2.1). Null when it is finished and forgotten.
    fn lookup(c: *Connection, id: u64) Fail!?*Stream {
        if (c.map.get(id)) |s| return s;
        const d = @backingInt(streams.direction(id));
        const index = streams.indexOf(id);
        if (streams.initiator(id) == c.role) {
            if (index >= c.opened[d]) return error.StreamStateError;
            return null;
        }
        if (index < c.peer_opened[d]) return null;
        if (index >= c.peer_may_open[d]) return error.StreamLimitError;
        while (c.peer_opened[d] <= index) {
            _ = try c.newStream(streams.makeId(streams.initiator(id), streams.direction(id), c.peer_opened[d]));
            c.peer_opened[d] += 1;
        }
        return c.map.get(id).?;
    }

    fn recvStream(c: *Connection, id: u64) Fail!?*Stream {
        if (streams.direction(id) == .uni and streams.initiator(id) == c.role) return error.StreamStateError;
        return c.lookup(id);
    }

    fn sendStream(c: *Connection, id: u64) Fail!?*Stream {
        if (streams.direction(id) == .uni and streams.initiator(id) != c.role) return error.StreamStateError;
        return c.lookup(id);
    }

    /// Account for data up to `end`, and check it against the final size and both limits.
    fn accept(c: *Connection, r: *streams.Recv, end: u64, is_final: bool) Fail!void {
        if (r.final) |f| {
            if (end > f or (is_final and end != f)) return error.FinalSizeError;
        } else if (is_final and end < r.highest) return error.FinalSizeError;
        if (end > r.highest) {
            if (end > r.max) return error.FlowControlError;
            const more = end - r.highest;
            if (c.data_received + more > c.data_advertised) return error.FlowControlError;
            c.data_received += more;
            r.highest = end;
        }
        if (is_final) r.final = end;
    }

    fn onStream(c: *Connection, f: frame.Stream) Fail!void {
        const s = try c.recvStream(f.id) orelse return;
        const r = &s.recv.?;
        const before = r.highest;
        try c.accept(r, f.offset + f.data.len, f.fin);
        if (r.reset != null) return;
        if (r.finished) {
            // Not wanted any more: give the credit back without keeping the bytes.
            c.giveCredit(r.highest - before);
            return c.maybeRemove(s);
        }
        const had = r.buf.readable().len;
        r.buf.write(c.gpa, f.offset, f.data) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyRanges => return error.InternalError,
        };
        if (r.buf.readable().len > had or r.atEnd()) {
            s.ev_readable = true;
            try c.queueEvent(s);
        }
    }

    fn onResetStream(c: *Connection, id: u64, code: u64, final_size: u64) Fail!void {
        const s = try c.recvStream(id) orelse return;
        const r = &s.recv.?;
        const before = r.highest;
        try c.accept(r, final_size, true);
        if (r.reset != null) return;
        if (r.finished) {
            c.giveCredit(r.highest - before);
            return c.maybeRemove(s);
        }
        // Everything was read already: the reset changes nothing.
        r.reset = code;
        c.giveCredit(final_size - r.buf.base);
        r.buf.deinit(c.gpa);
        r.buf.base = final_size;
        s.ev_readable = true;
        try c.queueEvent(s);
    }

    fn onStopSending(c: *Connection, id: u64, code: u64) Fail!void {
        const s = try c.sendStream(id) orelse return;
        const h = &s.send.?;
        if (h.reset != null or h.done()) return;
        try c.resetSend(s, code);
        s.ev_stopped = code;
        try c.queueEvent(s);
    }

    fn resetSend(c: *Connection, s: *Stream, code: u64) Allocator.Error!void {
        try c.enqueue(s);
        const h = &s.send.?;
        h.reset = code;
        h.reset_pending = true;
        // `next` survives as the final size.
        const next = h.buf.next;
        h.buf.deinit(c.gpa);
        h.buf.next = next;
        h.fin_pending = false;
    }

    /// The application is finished with `n` more received bytes.
    fn giveCredit(c: *Connection, n: u64) void {
        c.data_consumed += n;
        const window = c.config.receive_window;
        if (c.data_consumed + window - c.data_advertised >= window / 2) c.max_data_pending = true;
    }

    fn peerStreamLimit(c: *const Connection, dir: Dir) u64 {
        const base = if (dir == .bidi) c.config.max_streams_bidi else c.config.max_streams_uni;
        return @min(c.peer_finished[@backingInt(dir)] + base, frame.max_streams_limit);
    }

    fn maybeRemove(c: *Connection, s: *Stream) void {
        if (!s.done()) return;
        // Undelivered news keeps it until `nextEvent` and `read` have passed it on.
        if (s.ev_stopped != null) return;
        const id = s.id;
        if (streams.initiator(id) != c.role) {
            const dir = streams.direction(id);
            const i = @backingInt(dir);
            c.peer_finished[i] += 1;
            const base = if (dir == .bidi) c.config.max_streams_bidi else c.config.max_streams_uni;
            if (c.peerStreamLimit(dir) - c.peer_may_open[i] >= @max(base / 4, 1)) c.max_streams_pending[i] = true;
        }
        _ = c.map.remove(id);
        s.deinit(c.gpa);
        c.gpa.destroy(s);
    }

    // ---- streams: the application's side ----

    /// Open a stream. `error.StreamLimit` until the peer allows more (`streams_available`).
    pub fn open(c: *Connection, dir: Dir) error{ StreamLimit, OutOfMemory, NotConnected }!u64 {
        if (c.state != .active or !c.have_peer_params) return error.NotConnected;
        const d = @backingInt(dir);
        if (c.opened[d] >= c.may_open[d]) return error.StreamLimit;
        const id = streams.makeId(c.role, dir, c.opened[d]);
        _ = try c.newStream(id);
        c.opened[d] += 1;
        return id;
    }

    pub const WriteError = error{ UnknownStream, StreamReset, StreamFinished, OutOfMemory };

    /// Queue bytes on a stream. Returns how many were taken: fewer than given (maybe 0) when
    /// the send buffer is full, and then `writable` follows.
    pub fn write(c: *Connection, id: u64, bytes: []const u8) WriteError!usize {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const h = if (s.send) |*x| x else return error.UnknownStream;
        if (h.reset != null) return error.StreamReset;
        if (h.fin) return error.StreamFinished;
        const room = c.config.stream_send_buffer -| h.buf.buffered();
        const n = @min(room, bytes.len);
        if (n < bytes.len) h.wants_room = true;
        if (n == 0) return 0;
        // Queued first: after a failure, nothing was taken.
        try c.enqueue(s);
        try h.buf.append(c.gpa, bytes[0..n]);
        return n;
    }

    /// How many bytes `write` would take now. When 0, `writable` follows.
    pub fn writeRoom(c: *Connection, id: u64) error{UnknownStream}!usize {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const h = if (s.send) |*x| x else return error.UnknownStream;
        if (h.reset != null or h.fin) return 0;
        const room = c.config.stream_send_buffer -| h.buf.buffered();
        if (room == 0) h.wants_room = true;
        return room;
    }

    /// Ask for a `writable` event although there is some room, because it is not enough.
    pub fn wantRoom(c: *Connection, id: u64) void {
        const s = c.map.get(id) orelse return;
        if (s.send) |*h| h.wants_room = h.buf.buffered() > 0;
    }

    /// No more bytes will be written.
    pub fn finishStream(c: *Connection, id: u64) WriteError!void {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const h = if (s.send) |*x| x else return error.UnknownStream;
        if (h.reset != null) return error.StreamReset;
        if (h.fin) return;
        try c.enqueue(s);
        h.fin = true;
        h.fin_pending = true;
    }

    /// Abandon sending; the peer sees `code`.
    pub fn resetStream(c: *Connection, id: u64, code: u64) StreamError!void {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const h = if (s.send) |*x| x else return error.UnknownStream;
        if (h.reset != null or h.done()) return;
        try c.resetSend(s, code);
    }

    pub const ReadResult = union(enum) {
        /// Bytes copied; 0 means nothing is there yet.
        data: usize,
        /// The end: every byte was read before.
        end,
        /// The peer abandoned the stream with this code; unread bytes are gone.
        reset: u64,
    };

    /// Read received bytes. After `end` or `reset` the stream's receiving side is over.
    pub fn read(c: *Connection, id: u64, out: []u8) StreamError!ReadResult {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const r = if (s.recv) |*x| x else return error.UnknownStream;
        if (r.reset) |code| {
            r.finished = true;
            c.maybeRemove(s);
            return .{ .reset = code };
        }
        const ready = r.buf.readable();
        const n = @min(ready.len, out.len);
        if (n == 0) {
            if (!r.atEnd()) return .{ .data = 0 };
            r.finished = true;
            c.maybeRemove(s);
            return .end;
        }
        @memcpy(out[0..n], ready[0..n]);
        r.buf.consume(n);
        r.buf.releaseIdle(c.gpa, max_idle_buffer);
        c.giveCredit(n);
        if (r.final == null and r.buf.base + r.window - r.max >= r.window / 2) {
            r.max_pending = true;
            try c.enqueue(s);
        }
        return .{ .data = n };
    }

    pub const Available = struct { bytes: usize, over: bool };

    /// What `read` has: bytes, and whether the end or a reset is due once they are read.
    pub fn available(c: *Connection, id: u64) error{UnknownStream}!Available {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const r = if (s.recv) |*x| x else return error.UnknownStream;
        if (r.reset != null) return .{ .bytes = 0, .over = true };
        const n = r.buf.readable().len;
        return .{ .bytes = n, .over = r.final != null and r.buf.base + n == r.final.? };
    }

    /// Ask the peer to stop sending; whatever still arrives is thrown away.
    pub fn stopSending(c: *Connection, id: u64, code: u64) StreamError!void {
        const s = c.map.get(id) orelse return error.UnknownStream;
        const r = if (s.recv) |*x| x else return error.UnknownStream;
        if (r.finished) return;
        r.finished = true;
        if (r.reset == null) {
            c.giveCredit(r.highest - r.buf.base);
            const highest = r.highest;
            r.buf.deinit(c.gpa);
            r.buf.base = highest;
            if (r.final == null) {
                r.stop = code;
                r.stop_pending = true;
                try c.enqueue(s);
            }
        }
        c.maybeRemove(s);
    }

    /// Send a PING, to keep the connection (and its NAT mapping) alive.
    pub fn ping(c: *Connection) void {
        c.ping_pending = true;
    }
};
