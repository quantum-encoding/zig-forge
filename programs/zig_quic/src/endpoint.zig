//! The server's side of a socket (RFC 9000 sections 5.2, 6, 8.1 and 10.3): routes datagrams to
//! connections, accepts new ones, and answers what belongs to none of them (Version
//! Negotiation, Retry, stateless reset). No I/O, like `Connection`.
const std = @import("std");
const tls = @import("zig_tls");
const wire = @import("wire.zig");
const packet = @import("packet.zig");
const frame = @import("frame.zig");
const errors = @import("errors.zig");
const protection = @import("protection.zig");
const connection = @import("connection.zig");

const Allocator = std.mem.Allocator;
const Connection = connection.Connection;
const Address = connection.Address;
const ConnId = packet.ConnId;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;

pub const Options = struct {
    config: *const connection.Config,
    tls: *const tls.Config,
    /// Encrypts Retry tokens. Only this endpoint needs to know it.
    token_key: [32]u8,
    /// Make every new client prove its address with a Retry, which costs it a round trip,
    /// once this many connections are still in their handshake. 0: always.
    retry_above: usize = 256,
    /// New connections beyond this are refused.
    max_connections: usize = 10_000,
    retry_lifetime_ms: u64 = 15_000,
};

/// Answers waiting for `poll`; more than this at once are dropped, as the network might.
const max_pending = 64;
/// Longest answer: Version Negotiation with two connection IDs of another version, each of up to
/// 255 bytes (RFC 8999).
const max_answer = 1 + 4 + 2 * (1 + 255) + 2 * 4;
/// Stateless resets per second, against using us as a reflector or in a loop (section 10.3.3).
const resets_per_second = 200;

const token_plain_len = 8 + 1 + packet.max_cid_len;
const token_len = Aead.nonce_length + token_plain_len + Aead.tag_length;

/// Keyed, because a client chooses the first connection ID it is known by.
const CidContext = struct {
    seed: u64,

    pub fn hash(ctx: CidContext, c: ConnId) u64 {
        return std.hash.Wyhash.hash(ctx.seed, c.slice());
    }

    pub fn eql(_: CidContext, a: ConnId, b: ConnId) bool {
        return a.eql(&b);
    }
};

pub const Endpoint = struct {
    gpa: Allocator,
    o: Options,
    routes: std.HashMap(ConnId, *Connection, CidContext, 80),
    list: std.ArrayList(*Connection) = .empty,
    poll_cursor: usize = 0,
    event_cursor: usize = 0,
    answers: [max_pending]Answer = undefined,
    answers_len: usize = 0,
    resets_left: u32 = resets_per_second,
    resets_since: u64 = 0,

    const Answer = struct { buf: [max_answer]u8, len: usize, to: Address };

    pub fn init(gpa: Allocator, o: Options) Endpoint {
        var seed: [8]u8 = undefined;
        o.config.entropy.fill(&seed);
        return .{
            .gpa = gpa,
            .o = o,
            .routes = .initContext(gpa, .{ .seed = @bitCast(seed) }),
        };
    }

    pub fn deinit(e: *Endpoint) void {
        for (e.list.items) |c| c.destroy();
        e.list.deinit(e.gpa);
        e.routes.deinit();
        std.crypto.secureZero(u8, &e.o.token_key);
    }

    pub fn connections(e: *const Endpoint) []const *Connection {
        return e.list.items;
    }

    /// Hand in a datagram; it is decrypted in place.
    pub fn receive(e: *Endpoint, now: u64, from: Address, datagram: []u8) void {
        const p = packet.parse(datagram, connection.cid_len) catch return;
        const dcid = switch (p.header) {
            .long => |l| l.dcid,
            .short => |s| s.dcid,
            .unsupported => |u| {
                // Never answer more than was sent (section 6.1).
                if (datagram.len >= packet.min_initial_datagram) e.sendVersionNegotiation(from, u.dcid, u.scid);
                return;
            },
            // Only servers send these.
            .retry, .version_negotiation => return,
        };
        if (e.routes.get(dcid)) |c| {
            c.receive(now, from, datagram);
            e.syncRoutes(c);
            return;
        }
        switch (p.header) {
            .short => e.sendReset(now, from, dcid, datagram.len),
            .long => |l| if (l.type == .initial) e.accept(now, from, l, datagram),
            else => {},
        }
    }

    fn accept(e: *Endpoint, now: u64, from: Address, l: packet.Long, datagram: []u8) void {
        if (datagram.len < packet.min_initial_datagram or l.dcid.len < 8) return;
        // Do nothing for bytes that are no Initial packet of a client that chose this ID.
        if (!authentic(&l, datagram)) return;

        var original: ?ConnId = null;
        if (l.token.len > 0) {
            original = e.openToken(now, from, l.dcid, l.token) orelse
                return e.refuse(from, l, .invalid_token);
        } else if (e.handshakes() >= e.o.retry_above) {
            return e.sendRetry(now, from, l);
        }
        if (e.list.items.len >= e.o.max_connections) return e.refuse(from, l, .connection_refused);

        e.addConnection(now, from, l, original, datagram) catch {}; // out of memory: as if lost
    }

    fn addConnection(e: *Endpoint, now: u64, from: Address, l: packet.Long, original: ?ConnId, datagram: []u8) Allocator.Error!void {
        const c = try Connection.initServer(e.gpa, .{
            .config = e.o.config,
            .tls = e.o.tls,
            .client = from,
            .dcid = l.dcid,
            .scid = l.scid,
            .retry_original_dcid = original,
            .now = now,
        });
        {
            errdefer c.destroy();
            // The client keeps using its own choice until it has seen ours.
            try e.routes.put(l.dcid, c);
            errdefer _ = e.routes.remove(l.dcid);
            try e.list.append(e.gpa, c);
        }
        c.receive(now, from, datagram);
        e.syncRoutes(c);
    }

    fn handshakes(e: *const Endpoint) usize {
        var n: usize = 0;
        for (e.list.items) |c| n += @intFromBool(!c.isConfirmed());
        return n;
    }

    fn syncRoutes(e: *Endpoint, c: *Connection) void {
        while (c.nextCidChange()) |change| switch (change) {
            // Out of memory: the client's packets to that ID look lost to it.
            .added => |cid| e.routes.put(cid, c) catch {},
            .removed => |cid| _ = e.routes.remove(cid),
        };
    }

    pub const ConnectionEvent = struct { connection: *Connection, event: connection.Event };

    /// The next event of any connection. After a `closed` event, once its closing period is
    /// over, a connection is destroyed by a later call; do not keep the pointer past `closed`.
    pub fn nextEvent(e: *Endpoint) ?ConnectionEvent {
        var tried: usize = 0;
        while (tried < e.list.items.len) {
            if (e.event_cursor >= e.list.items.len) e.event_cursor = 0;
            const c = e.list.items[e.event_cursor];
            if (c.nextEvent()) |ev| return .{ .connection = c, .event = ev };
            if (c.isDone()) {
                e.drop(e.event_cursor);
                continue;
            }
            e.event_cursor += 1;
            tried += 1;
        }
        return null;
    }

    fn drop(e: *Endpoint, index: usize) void {
        const c = e.list.swapRemove(index);
        var gone: [16]ConnId = undefined;
        while (true) {
            var n: usize = 0;
            var it = e.routes.iterator();
            while (it.next()) |r| {
                if (r.value_ptr.* != c) continue;
                gone[n] = r.key_ptr.*;
                n += 1;
                if (n == gone.len) break;
            }
            for (gone[0..n]) |cid| _ = e.routes.remove(cid);
            if (n < gone.len) break;
        }
        c.destroy();
    }

    /// The next datagram to send, into `buf` (at least `Config.max_datagram` bytes).
    pub fn poll(e: *Endpoint, now: u64, buf: []u8) ?connection.Datagram {
        if (e.answers_len > 0) {
            e.answers_len -= 1;
            const a = &e.answers[e.answers_len];
            @memcpy(buf[0..a.len], a.buf[0..a.len]);
            return .{ .bytes = buf[0..a.len], .to = a.to };
        }
        // Round robin, so that one busy connection does not starve the rest.
        var tried: usize = 0;
        while (tried < e.list.items.len) : (tried += 1) {
            if (e.poll_cursor >= e.list.items.len) e.poll_cursor = 0;
            const c = e.list.items[e.poll_cursor];
            e.poll_cursor += 1;
            const d = c.poll(now, buf);
            e.syncRoutes(c);
            if (d) |x| return x;
        }
        return null;
    }

    pub fn deadline(e: *Endpoint, now: u64) ?u64 {
        var best: ?u64 = null;
        for (e.list.items) |c| if (c.deadline(now)) |t| {
            best = @min(best orelse t, t);
        };
        return best;
    }

    pub fn onTimeout(e: *Endpoint, now: u64) void {
        for (e.list.items) |c| c.onTimeout(now);
    }

    // ---- answers without a connection ----

    fn answer(e: *Endpoint, to: Address) ?*Answer {
        if (e.answers_len == max_pending) return null;
        const a = &e.answers[e.answers_len];
        a.to = to;
        return a;
    }

    fn commit(e: *Endpoint, a: *Answer, len: usize) void {
        a.len = len;
        e.answers_len += 1;
    }

    fn sendVersionNegotiation(e: *Endpoint, to: Address, dcid: []const u8, scid: []const u8) void {
        const a = e.answer(to) orelse return;
        var random: [5]u8 = undefined;
        e.o.config.entropy.fill(&random);
        var w: wire.Writer = .init(&a.buf);
        packet.writeVersionNegotiation(&w, dcid, scid, random[0], std.mem.readInt(u32, random[1..5], .big)) catch return;
        e.commit(a, w.pos);
    }

    fn sendRetry(e: *Endpoint, now: u64, to: Address, l: packet.Long) void {
        const a = e.answer(to) orelse return;
        var scid: ConnId = .{ .len = connection.cid_len };
        e.o.config.entropy.fill(scid.buf[0..connection.cid_len]);
        const token = e.sealToken(now, to, scid, l.dcid);
        var w: wire.Writer = .init(&a.buf);
        protection.writeRetry(&w, l.dcid.slice(), l.scid, scid, &token) catch return;
        e.commit(a, w.pos);
    }

    /// Bound to the client's address and to the connection ID our Retry gave it.
    fn tokenContext(from: Address, retry_scid: ConnId) [16 + 2 + 1 + packet.max_cid_len]u8 {
        var ad: [16 + 2 + 1 + packet.max_cid_len]u8 = undefined;
        ad[0..16].* = from.ip;
        std.mem.writeInt(u16, ad[16..18], from.port, .big);
        ad[18] = retry_scid.len;
        ad[19..].* = retry_scid.buf;
        return ad;
    }

    fn sealToken(e: *Endpoint, now: u64, to: Address, retry_scid: ConnId, original: ConnId) [token_len]u8 {
        var plain: [token_plain_len]u8 = undefined;
        std.mem.writeInt(u64, plain[0..8], now, .big);
        plain[8] = original.len;
        plain[9..].* = original.buf;
        var out: [token_len]u8 = undefined;
        e.o.config.entropy.fill(out[0..Aead.nonce_length]);
        const ad = tokenContext(to, retry_scid);
        Aead.encrypt(out[Aead.nonce_length..][0..token_plain_len], out[token_len - Aead.tag_length ..][0..Aead.tag_length], &plain, &ad, out[0..Aead.nonce_length].*, e.o.token_key);
        return out;
    }

    /// The client's original Destination Connection ID, if we made `token` for it lately.
    fn openToken(e: *const Endpoint, now: u64, from: Address, retry_scid: ConnId, token: []const u8) ?ConnId {
        if (token.len != token_len) return null;
        var plain: [token_plain_len]u8 = undefined;
        const ad = tokenContext(from, retry_scid);
        Aead.decrypt(&plain, token[Aead.nonce_length..][0..token_plain_len], token[token_len - Aead.tag_length ..][0..Aead.tag_length].*, &ad, token[0..Aead.nonce_length].*, e.o.token_key) catch return null;
        const issued = std.mem.readInt(u64, plain[0..8], .big);
        if (now -| issued > e.o.retry_lifetime_ms * 1000) return null;
        return ConnId.from(plain[9..][0..plain[8]]);
    }

    /// Whether the datagram's first packet opens with the keys its connection ID gives. Leaves
    /// the datagram as it was.
    fn authentic(l: *const packet.Long, datagram: []const u8) bool {
        var copy: [connection.Config.max_datagram_limit]u8 = undefined;
        const p = packet.parse(datagram, 0) catch return false;
        if (p.len > copy.len) return false;
        const pkt = copy[0..p.len];
        @memcpy(pkt, datagram[0..p.len]);
        const s = protection.initialSecrets(l.dcid.slice());
        const keys: protection.Keys = .derive(.aes_128_gcm_sha256, &s.client);
        const u = protection.unmask(&keys.header, pkt, l.pn_offset);
        const pn = packet.decodePn(0, u.truncated_pn, u.pn_len);
        _ = keys.packet.open(pn, pkt, l.pn_offset + u.pn_len) catch return false;
        return true;
    }

    /// CONNECTION_CLOSE in an Initial packet, without keeping any state (section 5.2.2).
    fn refuse(e: *Endpoint, to: Address, l: packet.Long, code: errors.Code) void {
        const a = e.answer(to) orelse return;
        const s = protection.initialSecrets(l.dcid.slice());
        const keys: protection.Keys = .derive(.aes_128_gcm_sha256, &s.server);
        var w: wire.Writer = .init(a.buf[0 .. max_answer - protection.tag_len]);
        const at = packet.writeLong(&w, .initial, l.scid, l.dcid, "", 0, 1) catch return;
        const start = w.pos;
        frame.write(&w, .{ .connection_close = .{ .code = @backingInt(code), .frame_type = 0, .reason = "" } }) catch return;
        const payload_len = w.pos - start;
        packet.patchLength(&a.buf, at, 1 + payload_len + protection.tag_len);
        e.commit(a, protection.protect(&keys, 0, &a.buf, at.pn_offset, 1, payload_len));
    }

    fn sendReset(e: *Endpoint, now: u64, to: Address, dcid: ConnId, received: usize) void {
        if (now -| e.resets_since >= 1_000_000) {
            e.resets_since = now;
            e.resets_left = resets_per_second;
        }
        if (e.resets_left == 0) return;
        // Shorter than what it answers, so two endpoints cannot reset each other for ever.
        const len = @min(received - 1, 43);
        if (len < 5 + 16) return;
        const a = e.answer(to) orelse return;
        e.resets_left -= 1;
        e.o.config.entropy.fill(a.buf[0 .. len - 16]);
        a.buf[0] = 0x40 | (a.buf[0] & 0x3f);
        a.buf[len - 16 ..][0..16].* = connection.resetToken(&e.o.config.reset_key, dcid.slice());
        e.commit(a, len);
    }
};
