//! A WireGuard interface without I/O. The caller owns the socket, the tunnel, the clocks and
//! the random source, and drives the device with:
//!
//!   receive(now, from, datagram, out)   a UDP datagram arrived
//!   send(now, packet, out)              an IP packet should go into the tunnel
//!   tick(now)                           `nextDeadline()` has passed
//!   pollTransmit(now, out)              after each of these, until it returns null
//!
//! Section numbers refer to the whitepaper, https://www.wireguard.com/papers/wireguard.pdf.
//! Where it leaves behaviour open, this follows wireguard-go and the Linux kernel.

const std = @import("std");
const crypto = std.crypto;
const noise = @import("zig_noise");
const wire = @import("wire.zig");
const cookie = @import("cookie.zig");
const replay = @import("replay.zig");
const ratelimit = @import("ratelimit.zig");
const allowed = @import("allowed_ips.zig");

const Aead = crypto.aead.chacha_poly.ChaCha20Poly1305;
const Now = wire.Now;
const Endpoint = wire.Endpoint;
const Handshake = noise.Protocol(.IKpsk2, .blake2s).Handshake;
const prologue = "WireGuard v1 zx2c4 Jason@zx2c4.com";

pub const PeerId = allowed.PeerId;
pub const Key = [32]u8;

/// The caller's cryptographic random source.
pub const Random = struct {
    context: *anyopaque,
    fillFn: *const fn (context: *anyopaque, buf: []u8) error{EntropyUnavailable}!void,

    pub fn fill(r: Random, buf: []u8) error{EntropyUnavailable}!void {
        return r.fillFn(r.context, buf);
    }

    fn int(r: Random, comptime T: type) error{EntropyUnavailable}!T {
        var b: [@sizeOf(T)]u8 = undefined;
        try r.fill(&b);
        return std.mem.readInt(T, &b, .little);
    }
};

pub const Error = error{ OutOfMemory, EntropyUnavailable, BufferTooSmall };

pub const Options = struct {
    private_key: Key,
    random: Random,
    mtu: u16 = 1420,
    max_peers: u32 = 1024,
    max_allowed_ips: u32 = 65536,
    /// Packets kept per peer while a handshake is under way; the oldest goes first.
    max_staged: usize = 128,
    /// More handshake messages than this in a second, with a valid mac1, mean "under load":
    /// for the next second a sender must prove its address with a cookie (section 5.3).
    load_threshold: u32 = 128,
    rate_limit_slots: usize = 4096,
};

pub const DropReason = enum {
    malformed,
    bad_mac1,
    /// Under load without a valid mac2. A cookie reply is on its way out.
    cookie_required,
    rate_limited,
    bad_handshake,
    unknown_peer,
    replayed_handshake,
    handshake_too_soon,
    bad_cookie_reply,
    unknown_index,
    expired_key,
    bad_data,
    replayed_data,
    not_ip,
    /// The packet's source address is not in the sending peer's allowed IPs.
    source_not_allowed,
    outbox_full,
    // From `send`:
    no_route,
    no_endpoint,
    too_big,
};

pub const Received = union(enum) {
    /// Consumed: a handshake message, a cookie or a keepalive.
    none,
    /// A packet for the tunnel, in the caller's buffer.
    packet: struct { peer: PeerId, bytes: []u8 },
    dropped: DropReason,
};

pub const Transmit = struct { to: Endpoint, bytes: []u8 };

pub const Sent = union(enum) {
    transmit: Transmit,
    /// Waiting for a handshake; `pollTransmit` will return it.
    queued,
    dropped: DropReason,
};

pub const PeerOptions = struct {
    public_key: Key,
    /// All zeros is WireGuard's "no preshared key".
    preshared_key: Key = @splat(0),
    endpoint: ?Endpoint = null,
    /// Seconds; 0 is off.
    persistent_keepalive: u16 = 0,
};

pub const PeerStatus = struct {
    public_key: Key,
    endpoint: ?Endpoint,
    /// Wall-clock second of the last completed handshake.
    last_handshake: ?u64,
    received_bytes: u64,
    sent_bytes: u64,
    has_session: bool,
};

/// Section 5.4.5: the keys of one direction pair, with both indices.
const Session = struct {
    send_key: Key,
    receive_key: Key,
    local_index: u32,
    remote_index: u32,
    created: u64,
    initiator: bool,
    send_counter: u64 = 0,
    window: replay.Window = .{},

    fn age(s: *const Session, now: u64) u64 {
        return now -| s.created;
    }

    fn canSend(s: *const Session, now: u64) bool {
        return s.age(now) < wire.reject_after_time and s.send_counter < wire.reject_after_messages;
    }
};

const Pending = struct { hs: Handshake, local_index: u32 };

const Wanted = enum { nothing, fresh, retry };

const Peer = struct {
    id: PeerId,
    public_key: Key,
    psk: Key,
    endpoint: ?Endpoint,
    keepalive_interval: u64,
    stamper: cookie.Stamper,

    /// Our own initiation awaiting its response. Kept apart from the responder's side, so
    /// simultaneous initiations both complete.
    pending: ?Pending = null,
    last_timestamp: wire.Timestamp = @splat(0),
    last_sent_timestamp: wire.Timestamp = @splat(0),
    last_initiation_received: ?u64 = null,
    last_handshake_sent: ?u64 = null,

    // Section 6.2's three sessions, as slots so that rotating never copies a key.
    slots: [3]Session = undefined,
    current: ?u2 = null,
    previous: ?u2 = null,
    /// The responder's new session, unused for sending until the initiator has used it.
    next: ?u2 = null,

    staged: std.ArrayList([]u8) = .empty,
    wanted: Wanted = .nothing,

    // Deadlines (section 6). Null is not pending.
    retransmit_at: ?u64 = null,
    send_keepalive_at: ?u64 = null,
    new_handshake_at: ?u64 = null,
    zero_keys_at: ?u64 = null,
    forget_pending_at: ?u64 = null,
    persistent_at: ?u64 = null,
    attempts: u32 = 0,
    last_minute_handshake: bool = false,

    last_handshake: ?u64 = null,
    received_bytes: u64 = 0,
    sent_bytes: u64 = 0,

    fn session(p: *Peer, slot: ?u2) ?*Session {
        return if (slot) |i| &p.slots[i] else null;
    }

    fn sendable(p: *Peer, now: u64) ?*Session {
        const s = p.session(p.current) orelse return null;
        return if (s.canSend(now)) s else null;
    }

    fn deadlines(p: *Peer) [6]*?u64 {
        return .{ &p.retransmit_at, &p.send_keepalive_at, &p.new_handshake_at, &p.zero_keys_at, &p.forget_pending_at, &p.persistent_at };
    }
};

const IndexEntry = struct { peer: PeerId, kind: enum { handshake, session } };

const Outgoing = struct { to: Endpoint, len: u8, bytes: [wire.initiation_size]u8 };

pub const Device = struct {
    gpa: std.mem.Allocator,
    options: Options,
    identity: noise.KeyPair,
    checker: cookie.Checker,
    limiter: ratelimit.RateLimiter,
    peers: std.ArrayList(?*Peer) = .empty,
    // Array hash maps: they leave no tombstones, however long the device runs.
    by_key: std.AutoArrayHashMapUnmanaged(Key, PeerId) = .empty,
    indices: std.AutoArrayHashMapUnmanaged(u32, IndexEntry) = .empty,
    /// Peers with something for `pollTransmit`.
    ready: std.AutoArrayHashMapUnmanaged(PeerId, void) = .empty,
    routes: allowed.AllowedIps = .{},
    /// Handshake responses and cookie replies, which exist before any peer state does.
    outbox: [64]Outgoing = undefined,
    outbox_len: usize = 0,
    load_window: u64 = 0,
    load_count: u32 = 0,
    load_until: ?u64 = null,
    drops: std.EnumArray(DropReason, u64) = .initFill(0),

    pub fn init(gpa: std.mem.Allocator, options: Options) Error!Device {
        var limiter_key: [16]u8 = undefined;
        try options.random.fill(&limiter_key);
        const identity: noise.KeyPair = .fromSecret(options.private_key);
        return .{
            .gpa = gpa,
            .options = options,
            .identity = identity,
            .checker = .init(&identity.public),
            .limiter = try .init(gpa, options.rate_limit_slots, limiter_key),
        };
    }

    pub fn deinit(d: *Device) void {
        for (d.peers.items) |slot| if (slot) |p| d.destroy(p);
        d.peers.deinit(d.gpa);
        d.by_key.deinit(d.gpa);
        d.indices.deinit(d.gpa);
        d.ready.deinit(d.gpa);
        d.routes.deinit(d.gpa);
        d.limiter.deinit(d.gpa);
        crypto.secureZero(u8, &d.options.private_key);
        d.identity.wipe();
        crypto.secureZero(u8, &d.checker.secret);
        d.* = undefined;
    }

    fn destroy(d: *Device, p: *Peer) void {
        d.dropStaged(p);
        p.staged.deinit(d.gpa);
        crypto.secureZero(u8, std.mem.asBytes(p));
        d.gpa.destroy(p);
    }

    // ---- configuration ----

    pub fn publicKey(d: *const Device) Key {
        return d.identity.public;
    }

    pub fn addPeer(d: *Device, now: Now, o: PeerOptions) (Error || error{ TooManyPeers, DuplicatePeer, OwnPublicKey, InvalidPublicKey })!PeerId {
        if (std.meta.eql(o.public_key, d.identity.public)) return error.OwnPublicKey;
        if (d.by_key.contains(o.public_key)) return error.DuplicatePeer;
        if (d.by_key.count() >= d.options.max_peers) return error.TooManyPeers;
        // A key of small order could never complete a handshake; say so now.
        var shared = try noise.dh(&d.identity.secret, &o.public_key);
        crypto.secureZero(u8, &shared);

        const slot = for (d.peers.items, 0..) |p, i| {
            if (p == null) break i;
        } else slot: {
            try d.peers.append(d.gpa, null);
            break :slot d.peers.items.len - 1;
        };
        const id: PeerId = @fromBackingInt(@intCast(slot));
        // Room for everything this peer will ever put in the maps: three sessions, one more
        // while rotating, and a handshake.
        try d.indices.ensureUnusedCapacity(d.gpa, 5 * (d.by_key.count() + 1));
        try d.ready.ensureTotalCapacity(d.gpa, d.by_key.count() + 1);
        const p = try d.gpa.create(Peer);
        errdefer d.gpa.destroy(p);
        p.* = .{
            .id = id,
            .public_key = o.public_key,
            .psk = o.preshared_key,
            .endpoint = o.endpoint,
            .keepalive_interval = 0,
            .stamper = .init(&o.public_key),
        };
        try d.by_key.put(d.gpa, o.public_key, id);
        errdefer _ = d.by_key.swapRemove(o.public_key);
        // Room for a keepalive, so that no timer ever needs memory.
        errdefer p.staged.deinit(d.gpa);
        try p.staged.ensureTotalCapacity(d.gpa, 1);
        try d.startKeepalive(p, now, o.persistent_keepalive);
        d.peers.items[slot] = p;
        return id;
    }

    pub fn removePeer(d: *Device, id: PeerId) void {
        const p = d.peer(id) orelse return;
        d.forgetPending(p);
        d.forgetSessions(p);
        d.routes.removePeer(d.gpa, id);
        _ = d.by_key.swapRemove(p.public_key);
        _ = d.ready.swapRemove(id);
        d.peers.items[@backingInt(id)] = null;
        d.destroy(p);
    }

    pub fn addAllowedIp(d: *Device, id: PeerId, prefix: allowed.Prefix) error{ OutOfMemory, InvalidPrefix, UnknownPeer, TooManyAllowedIps }!void {
        if (d.peer(id) == null) return error.UnknownPeer;
        if (d.routes.count >= d.options.max_allowed_ips) return error.TooManyAllowedIps;
        try d.routes.insert(d.gpa, prefix, id);
    }

    pub fn removeAllowedIp(d: *Device, id: PeerId, prefix: allowed.Prefix) bool {
        return d.routes.remove(d.gpa, prefix, id);
    }

    /// Call `pollTransmit` afterwards: a keepalive may have been waiting for an address.
    pub fn setEndpoint(d: *Device, id: PeerId, endpoint: ?Endpoint) void {
        const p = d.peer(id) orelse return;
        p.endpoint = endpoint;
        d.markReady(p);
    }

    pub fn setPersistentKeepalive(d: *Device, now: Now, id: PeerId, seconds: u16) Error!void {
        if (d.peer(id)) |p| try d.startKeepalive(p, now, seconds);
    }

    fn startKeepalive(d: *Device, p: *Peer, now: Now, seconds: u16) Error!void {
        const was = p.keepalive_interval;
        p.keepalive_interval = @as(u64, seconds) * wire.second;
        if (seconds == 0) {
            p.persistent_at = null;
        } else if (was == 0) {
            p.persistent_at = now.mono +| p.keepalive_interval;
            try d.stageKeepalive(p, now);
        }
    }

    pub fn status(d: *const Device, id: PeerId, now: Now) ?PeerStatus {
        const p = d.peer(id) orelse return null;
        return .{
            .public_key = p.public_key,
            .endpoint = p.endpoint,
            .last_handshake = p.last_handshake,
            .received_bytes = p.received_bytes,
            .sent_bytes = p.sent_bytes,
            .has_session = p.sendable(now.mono) != null,
        };
    }

    fn peer(d: *const Device, id: PeerId) ?*Peer {
        const i = @backingInt(id);
        return if (i < d.peers.items.len) d.peers.items[i] else null;
    }

    // ---- receiving ----

    /// `out` must hold the datagram less its 32 bytes of overhead, and not overlap it.
    pub fn receive(d: *Device, now: Now, from: Endpoint, datagram: []const u8, out: []u8) Error!Received {
        const result = if (wire.Message.parse(datagram)) |message| switch (message) {
            .initiation => |m| try d.receiveInitiation(now, from, m),
            .response => |m| try d.receiveResponse(now, from, m),
            .cookie_reply => |m| d.receiveCookie(now, m),
            .data => |m| try d.receiveData(now, from, m, out),
        } else Received{ .dropped = .malformed };
        if (result == .dropped) d.drops.getPtr(result.dropped).* += 1;
        return result;
    }

    /// Null when a handshake message may be processed. Costs an attacker who does not know our
    /// public key one hash, and one who hides its address no Diffie-Hellman (section 5.3).
    fn gate(d: *Device, now: Now, from: Endpoint, message: []const u8) Error!?DropReason {
        if (!d.checker.checkMac1(message)) return .bad_mac1;
        if (!d.underLoad(now.mono)) return null;
        if (!d.checker.checkMac2(now.mono, message, from)) {
            const slot = d.outboxSlot() orelse return .outbox_full;
            const sender = std.mem.readInt(u32, message[4..8], .little);
            try d.checker.reply(now.mono, d.options.random, message, sender, from, slot.bytes[0..wire.cookie_reply_size]);
            d.outboxCommit(slot, from, wire.cookie_reply_size);
            return .cookie_required;
        }
        if (!d.limiter.allow(now.mono, from)) return .rate_limited;
        return null;
    }

    fn underLoad(d: *Device, now: u64) bool {
        if (now -| d.load_window >= wire.second) {
            d.load_window = now;
            d.load_count = 0;
        }
        d.load_count +|= 1;
        if (d.load_count > d.options.load_threshold) d.load_until = now +| wire.second;
        return if (d.load_until) |until| now < until else false;
    }

    fn receiveInitiation(d: *Device, now: Now, from: Endpoint, m: *const [wire.initiation_size]u8) Error!Received {
        if (try d.gate(now, from, m)) |reason| return .{ .dropped = reason };

        var ephemeral: Key = undefined;
        try d.options.random.fill(&ephemeral);
        defer crypto.secureZero(u8, &ephemeral);
        var hs = Handshake.init(.{
            .role = .responder,
            .prologue = prologue,
            .ephemeral_secret = ephemeral,
            .static = d.identity,
        }) catch return .{ .dropped = .bad_handshake };
        defer hs.wipe();
        var stamp: wire.Timestamp = undefined;
        _ = hs.readMessage(m[8..116], &stamp) catch return .{ .dropped = .bad_handshake };

        const remote = hs.remoteStatic() orelse return .{ .dropped = .bad_handshake };
        const p = d.peer(d.by_key.get(remote) orelse return .{ .dropped = .unknown_peer }) orelse
            return .{ .dropped = .unknown_peer };
        // Section 5.1: a recorded initiation must not be able to disturb a session.
        if (!wire.timestampAfter(stamp, p.last_timestamp)) return .{ .dropped = .replayed_handshake };
        if (p.last_initiation_received) |t| if (now.mono -| t < wire.initiation_interval) return .{ .dropped = .handshake_too_soon };

        const slot = d.outboxSlot() orelse return .{ .dropped = .outbox_full };
        const index = try d.newIndex(.{ .peer = p.id, .kind = .session });
        errdefer d.dropIndex(index);
        const sender = std.mem.readInt(u32, m[4..8], .little);
        const bytes = slot.bytes[0..wire.response_size];
        std.mem.writeInt(u32, bytes[0..4], 2, .little);
        std.mem.writeInt(u32, bytes[4..8], index, .little);
        std.mem.writeInt(u32, bytes[8..12], sender, .little);
        var keys = responseKeys(&hs, p.psk, bytes[12..60]) catch {
            d.dropIndex(index);
            return .{ .dropped = .bad_handshake };
        };

        p.last_timestamp = stamp;
        p.last_initiation_received = now.mono;
        p.endpoint = from;
        p.received_bytes +|= m.len;
        p.stamper.stamp(now.mono, bytes);

        // Section 6.2: the new session waits as `next`, and an unconfirmed older one goes.
        d.dropSession(p, &p.next);
        d.dropSession(p, &p.previous);
        addSession(p, &p.next, &keys, index, sender, now, false);

        onAuthenticatedTraversal(p, now);
        p.new_handshake_at = null;
        d.outboxCommit(slot, from, wire.response_size);
        p.sent_bytes +|= wire.response_size;
        p.last_handshake_sent = now.mono;
        p.send_keepalive_at = null;
        return .none;
    }

    fn responseKeys(hs: *Handshake, psk: Key, out: *[48]u8) !noise.Transport {
        try hs.setPsk(psk);
        _ = try hs.writeMessage("", out);
        return hs.split();
    }

    fn receiveResponse(d: *Device, now: Now, from: Endpoint, m: *const [wire.response_size]u8) Error!Received {
        if (try d.gate(now, from, m)) |reason| return .{ .dropped = reason };
        const p = d.peerByIndex(std.mem.readInt(u32, m[8..12], .little), .handshake) orelse
            return .{ .dropped = .unknown_index };
        const pending = if (p.pending) |*x| x else return .{ .dropped = .unknown_index };

        // A forged response leaves `pending` as it was, so the real one can still arrive.
        var nothing: [0]u8 = undefined;
        _ = pending.hs.readMessage(m[12..60], &nothing) catch return .{ .dropped = .bad_handshake };
        var keys = pending.hs.split() catch return .{ .dropped = .bad_handshake };
        const index = pending.local_index;
        pending.hs.wipe();
        p.pending = null;
        if (d.indices.getPtr(index)) |entry| entry.kind = .session;

        p.endpoint = from;
        p.received_bytes +|= m.len;
        if (p.next != null) {
            // The peer's own handshake had just finished too: keep its session for packets
            // already under way.
            d.dropSession(p, &p.previous);
            d.dropSession(p, &p.current);
            p.previous = p.next;
            p.next = null;
        } else {
            d.dropSession(p, &p.previous);
            p.previous = p.current;
            p.current = null;
        }
        addSession(p, &p.current, &keys, index, std.mem.readInt(u32, m[4..8], .little), now, true);

        onAuthenticatedTraversal(p, now);
        p.new_handshake_at = null;
        onHandshakeComplete(p, now);
        // The responder may not send until it hears from us, so there is always a packet.
        try d.stageKeepalive(p, now);
        return .none;
    }

    fn receiveCookie(d: *Device, now: Now, m: *const [wire.cookie_reply_size]u8) Received {
        const index = std.mem.readInt(u32, m[4..8], .little);
        const p = d.peerByIndex(index, .handshake) orelse d.peerByIndex(index, .session) orelse
            return .{ .dropped = .unknown_index };
        if (!p.stamper.consume(now.mono, m)) return .{ .dropped = .bad_cookie_reply };
        return .none;
    }

    fn receiveData(d: *Device, now: Now, from: Endpoint, m: wire.Message.Data, out: []u8) Error!Received {
        const p = d.peerByIndex(m.receiver, .session) orelse return .{ .dropped = .unknown_index };
        const slot = for ([_]?u2{ p.current, p.next, p.previous }) |candidate| {
            const i = candidate orelse continue;
            if (p.slots[i].local_index == m.receiver) break i;
        } else return .{ .dropped = .unknown_index };
        const s = &p.slots[slot];
        if (s.age(now.mono) >= wire.reject_after_time) return .{ .dropped = .expired_key };
        if (m.counter >= wire.reject_after_messages) return .{ .dropped = .replayed_data };

        const n = m.sealed.len - wire.tag_size;
        if (out.len < n) return error.BufferTooSmall;
        const plain = out[0..n];
        Aead.decrypt(plain, m.sealed[0..n], m.sealed[n..][0..wire.tag_size].*, "", nonceOf(m.counter), s.receive_key) catch
            return .{ .dropped = .bad_data };
        if (!s.window.accept(m.counter, wire.reject_after_messages)) return .{ .dropped = .replayed_data };

        // Section 2.1: whoever proves the key is where the peer now is.
        p.endpoint = from;
        p.received_bytes +|= m.sealed.len + wire.data_header_size;
        if (p.next == slot) {
            d.dropSession(p, &p.previous);
            p.previous = p.current;
            p.current = p.next;
            p.next = null;
            onHandshakeComplete(p, now);
            d.markReady(p);
        }
        d.refreshBeforeRejection(p, now);
        onAuthenticatedTraversal(p, now);
        p.new_handshake_at = null;
        if (n == 0) return .none;

        if (p.send_keepalive_at == null) p.send_keepalive_at = now.mono +| wire.keepalive_timeout;
        const inner = wire.InnerPacket.parse(plain) orelse return .{ .dropped = .not_ip };
        if (d.routes.lookup(inner.source) != p.id) return .{ .dropped = .source_not_allowed };
        return .{ .packet = .{ .peer = p.id, .bytes = plain[0..inner.len] } };
    }

    // ---- sending ----

    /// `out` must hold `packet.len + wire.data_max_overhead` bytes and not overlap `packet`.
    pub fn send(d: *Device, now: Now, packet: []const u8, out: []u8) Error!Sent {
        const result = try d.sendInner(now, packet, out);
        if (result == .dropped) d.drops.getPtr(result.dropped).* += 1;
        return result;
    }

    fn sendInner(d: *Device, now: Now, packet: []const u8, out: []u8) Error!Sent {
        const inner = wire.InnerPacket.parse(packet) orelse return .{ .dropped = .not_ip };
        if (packet.len > d.options.mtu) return .{ .dropped = .too_big };
        const p = d.peer(d.routes.lookup(inner.destination) orelse return .{ .dropped = .no_route }) orelse
            return .{ .dropped = .no_route };
        const to = p.endpoint orelse return .{ .dropped = .no_endpoint };
        if (p.staged.items.len == 0) if (p.sendable(now.mono)) |s| {
            return .{ .transmit = .{ .to = to, .bytes = try d.seal(p, s, now, packet, out) } };
        };
        try d.stage(p, now, packet);
        return .queued;
    }

    fn seal(d: *Device, p: *Peer, s: *Session, now: Now, packet: []const u8, out: []u8) Error![]u8 {
        const padded = wire.paddedLength(packet.len, d.options.mtu);
        const total = padded + wire.data_min_size;
        if (out.len < total) return error.BufferTooSmall;
        const counter = s.send_counter;
        s.send_counter += 1;
        std.mem.writeInt(u32, out[0..4], 4, .little);
        std.mem.writeInt(u32, out[4..8], s.remote_index, .little);
        std.mem.writeInt(u64, out[8..16], counter, .little);
        const body = out[wire.data_header_size..][0..padded];
        @memcpy(body[0..packet.len], packet);
        @memset(body[packet.len..], 0);
        // In place: std's ChaCha20Poly1305 works block by block over equal slices.
        Aead.encrypt(body, out[wire.data_header_size + padded ..][0..wire.tag_size], body, "", nonceOf(counter), s.send_key);

        p.sent_bytes +|= total;
        onAuthenticatedTraversal(p, now);
        p.send_keepalive_at = null;
        if (packet.len > 0 and p.new_handshake_at == null)
            p.new_handshake_at = now.mono +| wire.keepalive_timeout +| wire.rekey_timeout +| try d.jitter();
        // Section 6.2: the initiator renews an ageing session, whoever renews an overused one.
        if (s.send_counter >= wire.rekey_after_messages or (s.initiator and s.age(now.mono) >= wire.rekey_after_time))
            d.want(p, .fresh);
        return out[0..total];
    }

    fn stage(d: *Device, p: *Peer, now: Now, packet: []const u8) Error!void {
        while (p.staged.items.len >= @max(d.options.max_staged, 1)) d.gpa.free(p.staged.orderedRemove(0));
        const copy = try d.gpa.dupe(u8, packet);
        errdefer d.gpa.free(copy);
        try p.staged.append(d.gpa, copy);
        if (p.sendable(now.mono) == null) d.want(p, .fresh);
        d.markReady(p);
    }

    /// A keepalive is an empty packet, and only worth sending when nothing else is.
    fn stageKeepalive(d: *Device, p: *Peer, now: Now) Error!void {
        if (p.staged.items.len == 0) return d.stage(p, now, "");
        if (p.sendable(now.mono) == null) d.want(p, .fresh);
        d.markReady(p);
    }

    fn dropStaged(d: *Device, p: *Peer) void {
        for (p.staged.items) |x| d.gpa.free(x);
        p.staged.clearRetainingCapacity();
    }

    fn want(d: *Device, p: *Peer, w: Wanted) void {
        if (p.wanted != .retry) p.wanted = w;
        d.markReady(p);
    }

    fn markReady(d: *Device, p: *Peer) void {
        // `addPeer` reserved room for every peer.
        d.ready.putAssumeCapacity(p.id, {});
    }

    /// The next datagram to put on the wire, or null. `out` must hold
    /// `mtu + wire.data_max_overhead` bytes, and at least `wire.initiation_size`.
    pub fn pollTransmit(d: *Device, now: Now, out: []u8) Error!?Transmit {
        if (out.len < wire.initiation_size) return error.BufferTooSmall;
        if (d.outbox_len > 0) {
            const first = d.outbox[0];
            d.outbox_len -= 1;
            std.mem.copyForwards(Outgoing, d.outbox[0..d.outbox_len], d.outbox[1 .. d.outbox_len + 1]);
            @memcpy(out[0..first.len], first.bytes[0..first.len]);
            return .{ .to = first.to, .bytes = out[0..first.len] };
        }
        while (d.ready.count() > 0) {
            const id = d.ready.keys()[0];
            if (d.peer(id)) |p| if (try d.pollPeer(p, now, out)) |t| return t;
            _ = d.ready.swapRemove(id);
        }
        return null;
    }

    fn pollPeer(d: *Device, p: *Peer, now: Now, out: []u8) Error!?Transmit {
        // What is wanted stays wanted until there is an address to send to.
        const to = p.endpoint orelse return null;
        if (p.wanted != .nothing) {
            const w = p.wanted;
            if (try d.initiate(p, to, now, w, out)) |t| {
                p.wanted = .nothing;
                return t;
            }
            p.wanted = .nothing;
        }
        if (p.staged.items.len == 0) return null;
        const s = p.sendable(now.mono) orelse return null;
        const packet = p.staged.items[0];
        const bytes = try d.seal(p, s, now, packet, out);
        _ = p.staged.orderedRemove(0);
        d.gpa.free(packet);
        return .{ .to = to, .bytes = bytes };
    }

    fn initiate(d: *Device, p: *Peer, to: Endpoint, now: Now, w: Wanted, out: []u8) Error!?Transmit {
        if (w == .fresh) p.attempts = 0;
        if (p.last_handshake_sent) |t| if (now.mono -| t < wire.rekey_timeout) {
            // Section 5.1: at most one initiation per rekey-timeout. Come back when it is over.
            if (p.retransmit_at == null) p.retransmit_at = t +| wire.rekey_timeout +| try d.jitter();
            return null;
        };

        var ephemeral: Key = undefined;
        try d.options.random.fill(&ephemeral);
        defer crypto.secureZero(u8, &ephemeral);
        var hs = Handshake.init(.{
            .role = .initiator,
            .prologue = prologue,
            .ephemeral_secret = ephemeral,
            .static = d.identity,
            .remote_static = p.public_key,
            .psk = p.psk,
        }) catch return null;
        defer hs.wipe();

        // Timestamps must rise even when the wall clock does not, or the peer would take us
        // for a replay until the clock had caught up.
        var stamp = wire.timestamp(now);
        if (!wire.timestampAfter(stamp, p.last_sent_timestamp)) {
            stamp = p.last_sent_timestamp;
            const v = std.mem.readInt(u96, &stamp, .big);
            std.mem.writeInt(u96, &stamp, v +| 1, .big);
        }

        const index = try d.newIndex(.{ .peer = p.id, .kind = .handshake });
        const bytes = out[0..wire.initiation_size];
        std.mem.writeInt(u32, bytes[0..4], 1, .little);
        std.mem.writeInt(u32, bytes[4..8], index, .little);
        // Cannot fail: `addPeer` refused keys of small order, and the sizes are fixed.
        _ = hs.writeMessage(&stamp, bytes[8..116]) catch {
            d.dropIndex(index);
            return null;
        };
        p.stamper.stamp(now.mono, bytes);

        d.forgetPending(p);
        p.pending = .{ .hs = hs, .local_index = index };
        p.forget_pending_at = now.mono +| wire.rekey_attempt_time;
        p.last_sent_timestamp = stamp;
        p.last_handshake_sent = now.mono;
        p.sent_bytes +|= wire.initiation_size;
        onAuthenticatedTraversal(p, now);
        p.send_keepalive_at = null;
        p.retransmit_at = now.mono +| wire.rekey_timeout +| try d.jitter();
        return .{ .to = to, .bytes = bytes };
    }

    // ---- timers (section 6) ----

    /// The earliest moment at which `tick` has work.
    pub fn nextDeadline(d: *const Device) ?u64 {
        var best: ?u64 = null;
        for (d.peers.items) |slot| {
            const p = slot orelse continue;
            for (p.deadlines()) |t| if (t.*) |v| {
                best = @min(best orelse v, v);
            };
        }
        return best;
    }

    pub fn tick(d: *Device, now: Now) Error!void {
        for (d.peers.items) |slot| if (slot) |p| try d.tickPeer(p, now);
    }

    fn due(at: *?u64, now: Now) bool {
        const t = at.* orelse return false;
        if (now.mono < t) return false;
        at.* = null;
        return true;
    }

    fn tickPeer(d: *Device, p: *Peer, now: Now) Error!void {
        if (due(&p.retransmit_at, now)) {
            if (p.attempts > wire.rekey_attempt_time / wire.rekey_timeout) {
                // Give up until there is new traffic.
                p.send_keepalive_at = null;
                d.dropStaged(p);
            } else {
                p.attempts += 1;
                d.want(p, .retry);
            }
        }
        if (due(&p.send_keepalive_at, now)) try d.stageKeepalive(p, now);
        // We sent data and heard nothing for keepalive + rekey timeout: the session is dead.
        if (due(&p.new_handshake_at, now)) d.want(p, .fresh);
        if (due(&p.zero_keys_at, now)) d.forgetSessions(p);
        // Its own deadline: sessions that the peer starts keep moving `zero_keys_at`, and an
        // unanswered ephemeral key must not live on because of them.
        if (due(&p.forget_pending_at, now)) d.forgetPending(p);
        if (due(&p.persistent_at, now)) try d.stageKeepalive(p, now);
    }

    fn jitter(d: *Device) Error!u64 {
        return @as(u64, try d.options.random.int(u32) % 334) * std.time.ns_per_ms;
    }

    fn onAuthenticatedTraversal(p: *Peer, now: Now) void {
        if (p.keepalive_interval > 0) p.persistent_at = now.mono +| p.keepalive_interval;
    }

    fn onHandshakeComplete(p: *Peer, now: Now) void {
        p.retransmit_at = null;
        p.wanted = .nothing;
        p.attempts = 0;
        p.last_minute_handshake = false;
        p.last_handshake = now.unix_seconds;
    }

    /// Section 6.2: an initiator that only receives renews the session shortly before it dies.
    fn refreshBeforeRejection(d: *Device, p: *Peer, now: Now) void {
        if (p.last_minute_handshake) return;
        const s = p.session(p.current) orelse return;
        if (!s.initiator) return;
        if (s.age(now.mono) >= wire.reject_after_time - wire.keepalive_timeout - wire.rekey_timeout) {
            p.last_minute_handshake = true;
            d.want(p, .fresh);
        }
    }

    // ---- sessions and indices ----

    /// Takes the keys: the caller's copy is wiped.
    fn addSession(p: *Peer, role: *?u2, keys: *noise.Transport, local: u32, remote: u32, now: Now, initiator: bool) void {
        defer keys.wipe();
        const slot: u2 = for (0..3) |i| {
            const c: u2 = @intCast(i);
            if (p.current != c and p.previous != c and p.next != c) break c;
        } else unreachable; // Both callers have just emptied at least one.
        p.slots[slot] = .{
            .send_key = keys.send.key,
            .receive_key = keys.recv.key,
            .local_index = local,
            .remote_index = remote,
            .created = now.mono,
            .initiator = initiator,
        };
        role.* = slot;
        p.zero_keys_at = now.mono +| wire.reject_after_time * 3;
    }

    fn dropSession(d: *Device, p: *Peer, role: *?u2) void {
        const slot = role.* orelse return;
        d.dropIndex(p.slots[slot].local_index);
        crypto.secureZero(u8, std.mem.asBytes(&p.slots[slot]));
        role.* = null;
    }

    fn forgetSessions(d: *Device, p: *Peer) void {
        d.dropSession(p, &p.current);
        d.dropSession(p, &p.previous);
        d.dropSession(p, &p.next);
    }

    fn forgetPending(d: *Device, p: *Peer) void {
        if (p.pending) |*x| {
            d.dropIndex(x.local_index);
            x.hs.wipe();
            p.pending = null;
        }
    }

    fn peerByIndex(d: *const Device, index: u32, kind: @FieldType(IndexEntry, "kind")) ?*Peer {
        const entry = d.indices.get(index) orelse return null;
        return if (entry.kind == kind) d.peer(entry.peer) else null;
    }

    fn newIndex(d: *Device, entry: IndexEntry) Error!u32 {
        // Random, so an observer learns nothing from it. At most five per peer are in use, so
        // sixteen collisions in a row mean the random source is broken.
        for (0..16) |_| {
            const i = try d.options.random.int(u32);
            if (d.indices.contains(i)) continue;
            try d.indices.put(d.gpa, i, entry);
            return i;
        }
        return error.EntropyUnavailable;
    }

    fn dropIndex(d: *Device, index: u32) void {
        _ = d.indices.swapRemove(index);
    }

    // ---- outbox ----

    fn outboxSlot(d: *Device) ?*Outgoing {
        return if (d.outbox_len < d.outbox.len) &d.outbox[d.outbox_len] else null;
    }

    fn outboxCommit(d: *Device, slot: *Outgoing, to: Endpoint, len: u8) void {
        slot.to = to;
        slot.len = len;
        d.outbox_len += 1;
    }
};

fn nonceOf(counter: u64) [12]u8 {
    var out: [12]u8 = @splat(0);
    std.mem.writeInt(u64, out[4..12], counter, .little);
    return out;
}
