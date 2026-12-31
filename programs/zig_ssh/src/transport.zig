//! The transport layer (RFC 4253) for either side, without I/O: the caller moves bytes between
//! `recvBuffer`/`received` and its socket, and between `pendingOutput`/`sent` and its socket,
//! and calls `next` for what came in.
//!
//! Only authenticating ciphers are offered, so there is no separate MAC and nothing decrypted
//! is looked at before it has been checked, but for a packet's length.
//!
//! Strict key exchange (draft-ietf-sshm-strict-kex) is always offered. Without it,
//! chacha20-poly1305 is refused: its nonce is the packet sequence number, which the unencrypted
//! start of a connection can shift.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wire = @import("wire.zig");
const cipher = @import("cipher.zig");
const kex = @import("kex.zig");
const keys = @import("keys.zig");
const Entropy = @import("entropy.zig").Entropy;
const secureZero = std.crypto.secureZero;

pub const Role = enum { client, server };

pub const Message = struct {
    pub const disconnect = 1;
    pub const ignore = 2;
    pub const unimplemented = 3;
    pub const debug = 4;
    pub const service_request = 5;
    pub const service_accept = 6;
    pub const ext_info = 7;
    pub const kexinit = 20;
    pub const newkeys = 21;
    pub const kex_init = 30;
    pub const kex_reply = 31;
    pub const ping = 192;
    pub const pong = 193;
};

/// RFC 4253 section 11.1.
pub const Reason = enum(u32) {
    protocol_error = 2,
    key_exchange_failed = 3,
    mac_error = 5,
    service_not_available = 7,
    protocol_version_not_supported = 8,
    host_key_not_verifiable = 9,
    connection_lost = 10,
    by_application = 11,
    too_many_connections = 12,
    no_more_auth_methods_available = 14,
    _,
};

pub const Error = error{
    OutOfMemory,
    /// A message that does not parse.
    Malformed,
    /// A message that has no place where it came.
    ProtocolError,
    /// The peer does not speak SSH 2, or not SSH at all.
    NotSsh,
    NoCommonAlgorithm,
    /// The peer would have chacha20-poly1305 without strict key exchange.
    StrictKexRequired,
    KeyExchangeFailed,
    /// The server does not hold the host key it shows.
    BadSignature,
    /// Another host key than at the start of this connection.
    HostKeyChanged,
    SigningFailed,
    /// A packet was damaged or forged.
    CorruptPacket,
    PacketTooLong,
    MessageTooLong,
    /// The peer makes us answer and does not read the answers.
    OutputFull,
    /// Too many packets under one key.
    KeysExhausted,
    /// The client did not manage to log in.
    TooManyAttempts,
    /// After an error or a disconnect.
    Closed,
};

pub const Config = struct {
    entropy: Entropy,
    /// Sent after `SSH-2.0-`: printable US-ASCII without spaces or '-'.
    software: []const u8 = "zig_ssh_0.1",
    methods: []const kex.Method = kex.Method.default_order,
    ciphers: []const cipher.Cipher = cipher.Cipher.default_order,
    /// The server's host key. A client has none.
    host_key: ?keys.Signer = null,
    /// New keys after so much in either direction. RFC 4253 section 9 recommends each gigabyte;
    /// for the hour it also recommends, call `rekey`.
    rekey_bytes: u64 = 1 << 30,
    rekey_packets: u32 = 1 << 31,
    /// Output waiting beyond this fails the connection. Before the user is known it is at most
    /// `max_output_before_login`.
    max_output: usize = 4 << 20,
};

/// RFC 4253 section 6.1: what everybody must accept, and all that is accepted here.
pub const max_packet = 35000;
pub const max_payload = 32768 + 1024;
/// Anybody may connect, and make us answer without reading the answers.
pub const max_output_before_login = 128 << 10;
const min_padding = 4;
const recv_buffer_length = 2 * (max_packet + 64);
const max_version_line = 255;
/// What a server may say before its version.
const max_preamble = 64 << 10;
const max_choices = 8;

pub const Event = union(enum) {
    /// The server has proved that it holds this key. Whether it is the right one is for the
    /// caller to say: nothing more is sent or read until `acceptHostKey`.
    host_key: keys.PublicKey,
    /// The first key exchange is complete.
    ready,
    /// A message for the layers above, valid until the next call.
    message: []const u8,
    /// The peer ends the connection. The text is the peer's: not to be shown unfiltered.
    disconnect: struct { reason: u32, text: []const u8 },
};

const Direction = struct {
    state: cipher.State = .clear,
    sequence: u32 = 0,
    packets: u32 = 0,
    bytes: u64 = 0,

    fn count(d: *Direction, length: usize) error{KeysExhausted}!void {
        // The next packet would take a nonce that has been used, or, before there are keys, let
        // the sequence number wrap.
        if (d.packets == std.math.maxInt(u32)) return error.KeysExhausted;
        d.packets += 1;
        d.bytes +|= length;
        d.sequence +%= 1;
    }
};

const Keys = struct {
    send: cipher.State,
    receive: cipher.State,

    fn wipe(k: *Keys) void {
        k.send.wipe();
        k.receive.wipe();
    }
};

const Choice = struct {
    method: kex.Method,
    client_to_server: cipher.Cipher,
    server_to_client: cipher.Cipher,
};

/// What is being waited for.
const Stage = enum {
    version,
    /// The peer's KEXINIT, or, once open, anything.
    idle,
    /// Server: the client's public value.
    init,
    /// Client: the server's public value and signature.
    reply,
    /// Client: the caller's word on the host key.
    decision,
    newkeys,
    closed,
};

pub const Transport = struct {
    gpa: Allocator,
    role: Role,
    config: Config,

    in: []u8,
    in_start: usize = 0,
    in_end: usize = 0,
    /// The length of the packet at `in_start`, once its first bytes are in.
    in_length: ?u32 = null,
    preamble: usize = 0,

    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    /// Messages, each after its length, that wait for new keys.
    held: std.ArrayList(u8) = .empty,
    scratch: []u8,

    stage: Stage = .version,
    /// The first key exchange is done.
    open: bool = false,
    authenticated: bool = false,
    strict: bool = false,
    peer_ext_info: bool = false,
    /// The next message is the first under the peer's first keys.
    ext_info_place: bool = false,
    ext_infos: u8 = 0,
    /// `server-sig-algs` as far as it matters here; null when the server did not say.
    server_takes_ed25519: ?bool = null,

    /// We have sent KEXINIT and not yet NEWKEYS.
    sending_held: bool = false,
    skip_guess: bool = false,
    choice: Choice = undefined,
    exchange: ?*kex.Client = null,
    pending: ?Keys = null,
    session_id: ?[32]u8 = null,
    host_key: ?keys.PublicKey = null,

    tx: Direction = .{},
    rx: Direction = .{},

    our_version_buf: [max_version_line]u8 = undefined,
    our_version_len: usize = 0,
    peer_version_buf: [max_version_line]u8 = undefined,
    peer_version_len: usize = 0,
    our_kexinit: std.ArrayList(u8) = .empty,
    peer_kexinit: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, role: Role, config: Config) Error!Transport {
        std.debug.assert((role == .server) == (config.host_key != null));
        std.debug.assert(config.methods.len != 0 and config.methods.len <= max_choices);
        std.debug.assert(config.ciphers.len != 0 and config.ciphers.len <= max_choices);
        for (config.software) |c| std.debug.assert(c > ' ' and c <= '~' and c != '-');
        var t: Transport = .{ .gpa = gpa, .role = role, .config = config, .in = &.{}, .scratch = &.{} };
        errdefer t.deinit();
        t.in = try gpa.alloc(u8, recv_buffer_length);
        t.scratch = try gpa.alloc(u8, max_payload);
        const prefix = "SSH-2.0-";
        if (config.software.len > max_version_line - prefix.len - 2) return error.MessageTooLong;
        @memcpy(t.our_version_buf[0..prefix.len], prefix);
        @memcpy(t.our_version_buf[prefix.len..][0..config.software.len], config.software);
        const our_length = prefix.len + config.software.len;
        try t.out.appendSlice(gpa, t.our_version_buf[0..our_length]);
        try t.out.appendSlice(gpa, "\r\n");
        t.our_version_len = our_length;
        return t;
    }

    pub fn deinit(t: *Transport) void {
        t.forgetExchange();
        t.tx.state.wipe();
        t.rx.state.wipe();
        secureZero(u8, t.in);
        secureZero(u8, t.scratch);
        secureZero(u8, t.held.allocatedSlice());
        t.gpa.free(t.in);
        t.gpa.free(t.scratch);
        t.out.deinit(t.gpa);
        t.held.deinit(t.gpa);
        t.our_kexinit.deinit(t.gpa);
        t.peer_kexinit.deinit(t.gpa);
        t.* = undefined;
    }

    fn forgetExchange(t: *Transport) void {
        if (t.exchange) |x| {
            x.wipe();
            t.gpa.destroy(x);
            t.exchange = null;
        }
        if (t.pending) |*k| k.wipe();
        t.pending = null;
    }

    // ---- bytes in and out ----

    /// Where to put bytes from the peer. Never empty as long as `next` is called until it
    /// returns null. Makes what `next` returned invalid.
    pub fn recvBuffer(t: *Transport) []u8 {
        if (t.in_start != 0) {
            std.mem.copyForwards(u8, t.in, t.in[t.in_start..t.in_end]);
            t.in_end -= t.in_start;
            t.in_start = 0;
        }
        return t.in[t.in_end..];
    }

    pub fn received(t: *Transport, n: usize) void {
        std.debug.assert(n <= t.in.len - t.in_end);
        t.in_end += n;
    }

    pub fn pendingOutput(t: *const Transport) []const u8 {
        return t.out.items[t.out_start..];
    }

    pub fn sent(t: *Transport, n: usize) void {
        std.debug.assert(n <= t.out.items.len - t.out_start);
        t.out_start += n;
        if (t.out_start == t.out.items.len) {
            t.out.clearRetainingCapacity();
            t.out_start = 0;
        }
    }

    // ---- sending ----

    /// Whether a message sent now goes out at once, rather than after a key exchange.
    pub fn canSend(t: *const Transport) bool {
        return t.open and !t.sending_held and t.stage != .closed;
    }

    /// A buffer for `send`. Only one message can be written at a time.
    pub fn writer(t: *Transport) wire.Writer {
        return .init(t.scratch);
    }

    /// Sends a message of the layers above. During a key exchange it waits for the new keys.
    pub fn send(t: *Transport, payload: []const u8) Error!void {
        if (t.stage == .closed) return error.Closed;
        if (!t.open) return error.ProtocolError;
        if (payload.len > max_payload) return error.MessageTooLong;
        if (t.sending_held) {
            if (t.held.items.len + payload.len > t.config.max_output) return error.OutputFull;
            try t.reserveHeld(4 + payload.len);
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, @intCast(payload.len), .big);
            try t.held.appendSlice(t.gpa, &len);
            try t.held.appendSlice(t.gpa, payload);
            return;
        }
        try t.sendPacket(payload);
        try t.rekeyWhenDue();
    }

    fn rekeyWhenDue(t: *Transport) Error!void {
        if (t.authenticated and t.wantsRekey()) try t.rekey();
    }

    fn reserveHeld(t: *Transport, n: usize) Error!void {
        if (t.held.capacity - t.held.items.len >= n) return;
        var bigger: std.ArrayList(u8) = try .initCapacity(t.gpa, (t.held.items.len + n) * 2);
        try bigger.appendSlice(t.gpa, t.held.items);
        secureZero(u8, t.held.items);
        t.held.deinit(t.gpa);
        t.held = bigger;
    }

    fn wantsRekey(t: *const Transport) bool {
        return t.tx.bytes >= t.config.rekey_bytes or t.rx.bytes >= t.config.rekey_bytes or
            t.tx.packets >= t.config.rekey_packets or t.rx.packets >= t.config.rekey_packets;
    }

    /// Asks for new keys now, unless an exchange is under way.
    pub fn rekey(t: *Transport) Error!void {
        if (t.stage == .closed) return error.Closed;
        if (!t.authenticated) return error.ProtocolError;
        if (!t.sending_held and t.stage == .idle) try t.sendKexInit();
    }

    /// Ends the connection. What is pending, this included, can still be sent.
    pub fn disconnect(t: *Transport, reason: Reason, text: []const u8) void {
        if (t.stage == .closed) return;
        defer t.stage = .closed;
        if (t.stage == .version) return;
        var buf: [256]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        w.byte(Message.disconnect) catch return;
        w.int(@backingInt(reason)) catch return;
        w.string(text[0..@min(text.len, 200)]) catch return;
        w.string("") catch return;
        t.sendPacket(w.written()) catch {};
    }

    fn sendPacket(t: *Transport, payload: []const u8) Error!void {
        const most = if (t.authenticated) t.config.max_output else @min(t.config.max_output, max_output_before_login);
        if (t.out.items.len - t.out_start > most) return error.OutputFull;
        const block = t.tx.state.blockLength();
        const tag = t.tx.state.tagLength();
        // The length field counts towards the blocks only where it is encrypted with them, or
        // nothing is.
        const counted = 1 + payload.len + @as(usize, if (tag == 0) 4 else 0);
        // Hides how long a password or an answer is.
        const unit = if (payload[0] == 50 or payload[0] == 61) 128 else block;
        var padding = unit - counted % unit;
        if (padding < min_padding) padding += unit;
        const length = 1 + payload.len + padding;

        if (t.out_start > 64 << 10) {
            std.mem.copyForwards(u8, t.out.items, t.out.items[t.out_start..]);
            t.out.items.len -= t.out_start;
            t.out_start = 0;
        }
        try t.out.ensureUnusedCapacity(t.gpa, 4 + length + tag);
        try t.tx.count(4 + length + tag);
        const sequence = t.tx.sequence -% 1;
        const p = t.out.addManyAsSliceAssumeCapacity(4 + length + tag);
        std.mem.writeInt(u32, p[0..4], @intCast(length), .big);
        p[4] = @intCast(padding);
        @memcpy(p[5..][0..payload.len], payload);
        t.config.entropy.fill(p[5 + payload.len ..][0..padding]);
        if (tag != 0) t.tx.state.seal(sequence, p[0 .. 4 + length], p[4 + length ..][0..cipher.tag_length]);
    }

    // ---- receiving ----

    /// The next thing the peer sent, or null when more bytes are needed or a decision is.
    /// After an error the connection is over; `pendingOutput` then holds the goodbye.
    pub fn next(t: *Transport) Error!?Event {
        while (true) {
            return switch (t.stage) {
                .closed => error.Closed,
                .decision => null,
                .version => {
                    const done = t.readVersion() catch |e| return t.fail(e);
                    if (!done) return null;
                    t.stage = .idle;
                    t.sendKexInit() catch |e| return t.fail(e);
                    continue;
                },
                else => {
                    const payload = (t.readPacket() catch |e| return t.fail(e)) orelse return null;
                    const event = t.dispatch(payload) catch |e| return t.fail(e);
                    return event orelse continue;
                },
            };
        }
    }

    /// Ends the connection because of an error, telling the peer which.
    pub fn fail(t: *Transport, e: Error) Error {
        const reason: Reason = switch (e) {
            error.CorruptPacket => .mac_error,
            error.NoCommonAlgorithm, error.KeyExchangeFailed, error.StrictKexRequired, error.BadSignature => .key_exchange_failed,
            error.HostKeyChanged => .host_key_not_verifiable,
            error.NotSsh => .protocol_version_not_supported,
            error.TooManyAttempts => .no_more_auth_methods_available,
            error.OutOfMemory, error.SigningFailed, error.OutputFull => .by_application,
            else => .protocol_error,
        };
        t.disconnect(reason, @errorName(e));
        return e;
    }

    fn readVersion(t: *Transport) Error!bool {
        while (true) {
            const have = t.in[t.in_start..t.in_end];
            const newline = std.mem.indexOfScalar(u8, have, '\n') orelse {
                if (have.len > 8192) return error.NotSsh;
                return false;
            };
            var line = have[0..newline];
            t.in_start += newline + 1;
            if (line.len != 0 and line[line.len - 1] == '\r') line.len -= 1;
            if (!std.mem.startsWith(u8, line, "SSH-")) {
                // "The server MAY send other lines of data before sending the version string."
                t.preamble += newline + 1;
                if (t.role == .server or t.preamble > max_preamble) return error.NotSsh;
                continue;
            }
            if (line.len > max_version_line - 2) return error.NotSsh;
            for (line) |c| if (c < ' ' or c > '~') return error.NotSsh;
            // 1.99 is a server that also speaks SSH 1.
            if (!std.mem.startsWith(u8, line, "SSH-2.0-") and
                !(t.role == .client and std.mem.startsWith(u8, line, "SSH-1.99-"))) return error.NotSsh;
            @memcpy(t.peer_version_buf[0..line.len], line);
            t.peer_version_len = line.len;
            return true;
        }
    }

    /// The peer's version line, without its end. Printable US-ASCII.
    pub fn peerVersion(t: *const Transport) []const u8 {
        return t.peer_version_buf[0..t.peer_version_len];
    }

    fn ourVersion(t: *const Transport) []const u8 {
        return t.our_version_buf[0..t.our_version_len];
    }

    fn readPacket(t: *Transport) Error!?[]const u8 {
        const have = t.in[t.in_start..t.in_end];
        if (have.len < 4) return null;
        const tag = t.rx.state.tagLength();
        const length = t.in_length orelse length: {
            const l = t.rx.state.length(t.rx.sequence, have[0..4].*);
            if (l > max_packet) return error.PacketTooLong;
            // At least a padding length, one byte of payload and the least padding.
            if (l < 2 + min_padding) return error.Malformed;
            const counted = if (tag == 0) l + 4 else l;
            if (counted % t.rx.state.blockLength() != 0) return error.Malformed;
            t.in_length = l;
            break :length l;
        };
        if (have.len < 4 + length + tag) return null;
        const packet = have[0 .. 4 + length];
        if (tag != 0) try t.rx.state.open(t.rx.sequence, packet, have[4 + length ..][0..cipher.tag_length].*);
        t.in_start += 4 + length + tag;
        t.in_length = null;
        try t.rx.count(4 + length + tag);
        const padding = packet[4];
        if (padding < min_padding or padding > length - 2) return error.Malformed;
        return packet[5 .. packet.len - padding];
    }

    fn dispatch(t: *Transport, payload: []const u8) Error!?Event {
        const kind = payload[0];
        const ext_info_place = t.ext_info_place;
        t.ext_info_place = false;
        // Until the first exchange is done, a strict peer sends only what belongs to it.
        const only_kex = !t.open and t.strict;
        // Between its KEXINIT and its NEWKEYS a peer sends nothing for the layers above.
        const exchanging = t.stage != .idle or !t.open;
        var r: wire.Reader = .init(payload[1..]);
        switch (kind) {
            Message.disconnect => {
                const reason = try r.int();
                const text = try r.string();
                t.stage = .closed;
                return .{ .disconnect = .{ .reason = reason, .text = text } };
            },
            Message.ignore, Message.debug, Message.unimplemented => {
                if (only_kex) return error.ProtocolError;
                if (!exchanging) try t.rekeyWhenDue();
                return null;
            },
            Message.ext_info => {
                if (exchanging) return error.ProtocolError;
                try t.readExtInfo(&r, ext_info_place);
                return null;
            },
            Message.kexinit => {
                if (t.stage != .idle) return error.ProtocolError;
                // Keys are not changed before there is a user: nobody needs it, and it is work.
                if (t.open and !t.authenticated) return error.ProtocolError;
                try t.readKexInit(payload);
                return null;
            },
            30...49 => {
                if (t.skip_guess and (t.stage == .init or t.stage == .reply)) {
                    t.skip_guess = false;
                    return null;
                }
                if (t.stage == .init and kind == Message.kex_init) {
                    try t.serverExchange(&r);
                    return null;
                }
                if (t.stage == .reply and kind == Message.kex_reply) return try t.clientExchange(&r);
                return error.ProtocolError;
            },
            Message.newkeys => {
                if (t.stage != .newkeys) return error.ProtocolError;
                try r.end();
                return try t.receiveNewKeys();
            },
            Message.ping => {
                if (exchanging) return error.ProtocolError;
                const data = try r.string();
                try r.end();
                var w = t.writer();
                try w.byte(Message.pong);
                try w.string(data);
                try t.send(w.written());
                return null;
            },
            Message.service_request, Message.service_accept, 50...127 => {
                if (exchanging) return error.ProtocolError;
                try t.rekeyWhenDue();
                return .{ .message = payload };
            },
            else => {
                if (exchanging) return error.ProtocolError;
                try t.unimplemented();
                return null;
            },
        }
    }

    /// Tells the peer that its last message means nothing here.
    pub fn unimplemented(t: *Transport) Error!void {
        var buf: [5]u8 = undefined;
        buf[0] = Message.unimplemented;
        std.mem.writeInt(u32, buf[1..5], t.rx.sequence -% 1, .big);
        try t.send(&buf);
    }

    fn readExtInfo(t: *Transport, r: *wire.Reader, in_place: bool) Error!void {
        // RFC 8308 section 2.4: right after the first NEWKEYS, and from a server once more
        // before it lets the user in.
        const again = t.role == .client and !t.authenticated;
        if (!in_place and !again) return error.ProtocolError;
        if (t.ext_infos == 2) return error.ProtocolError;
        t.ext_infos += 1;
        const n = try r.int();
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const name = try r.string();
            const value = try r.string();
            if (t.role == .client and std.mem.eql(u8, name, "server-sig-algs"))
                t.server_takes_ed25519 = (wire.NameList{ .text = value }).contains(keys.algorithm);
        }
        try r.end();
    }

    // ---- key exchange ----

    const strict_names = [_][2][]const u8{
        .{ "kex-strict-c", "kex-strict-s" },
        .{ "kex-strict-c-v00@openssh.com", "kex-strict-s-v00@openssh.com" },
    };
    const ext_info_names = [2][]const u8{ "ext-info-c", "ext-info-s" };
    /// Never used: the ciphers authenticate. Some peers insist on having one in common.
    const macs = [_][]const u8{ "hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com", "hmac-sha2-256" };

    fn sendKexInit(t: *Transport) Error!void {
        const ours = @backingInt(t.role);
        t.our_kexinit.clearRetainingCapacity();
        try t.our_kexinit.resize(t.gpa, 2048);
        var w: wire.Writer = .init(t.our_kexinit.items);
        try w.byte(Message.kexinit);
        t.config.entropy.fill(try w.space(16));

        var names: [16][]const u8 = undefined;
        var n: usize = 0;
        for (t.config.methods) |m| {
            names[n] = m.name();
            n += 1;
        }
        if (!t.open) {
            names[n] = ext_info_names[ours];
            n += 1;
            for (strict_names) |pair| {
                names[n] = pair[ours];
                n += 1;
            }
        }
        try w.nameList(names[0..n]);
        try w.nameList(&.{keys.algorithm});
        n = 0;
        for (t.config.ciphers) |c| {
            names[n] = c.name();
            n += 1;
        }
        try w.nameList(names[0..n]);
        try w.nameList(names[0..n]);
        try w.nameList(&macs);
        try w.nameList(&macs);
        try w.nameList(&.{"none"});
        try w.nameList(&.{"none"});
        try w.nameList(&.{});
        try w.nameList(&.{});
        try w.boolean(false);
        try w.int(0);
        t.our_kexinit.shrinkRetainingCapacity(w.pos);
        try t.sendPacket(t.our_kexinit.items);
        t.sending_held = true;
    }

    fn readKexInit(t: *Transport, payload: []const u8) Error!void {
        const first_packet = t.rx.packets == 1 and !t.open;
        t.peer_kexinit.clearRetainingCapacity();
        try t.peer_kexinit.appendSlice(t.gpa, payload);
        if (!t.sending_held) try t.sendKexInit();

        var r: wire.Reader = .init(payload[1..]);
        _ = try r.bytes(16); // cookie
        const methods = try r.nameList();
        const host_keys = try r.nameList();
        const enc_cs = try r.nameList();
        const enc_sc = try r.nameList();
        _ = try r.nameList(); // MACs
        _ = try r.nameList();
        const comp_cs = try r.nameList();
        const comp_sc = try r.nameList();
        _ = try r.string(); // languages
        _ = try r.string();
        const guessed = try r.boolean();
        _ = try r.int();
        try r.end();

        const theirs = 1 - @backingInt(t.role);
        if (!t.open) {
            for (strict_names) |pair| {
                if (methods.contains(pair[theirs])) t.strict = true;
            }
            t.peer_ext_info = methods.contains(ext_info_names[theirs]);
            if (t.strict and !first_packet) return error.ProtocolError;
        }

        if (!host_keys.contains(keys.algorithm)) return error.NoCommonAlgorithm;
        if (!comp_cs.contains("none") or !comp_sc.contains("none")) return error.NoCommonAlgorithm;
        t.choice = .{
            .method = choose(kex.Method, t.role, t.config.methods, methods) orelse return error.NoCommonAlgorithm,
            .client_to_server = choose(cipher.Cipher, t.role, t.config.ciphers, enc_cs) orelse return error.NoCommonAlgorithm,
            .server_to_client = choose(cipher.Cipher, t.role, t.config.ciphers, enc_sc) orelse return error.NoCommonAlgorithm,
        };
        if (!t.strict and (t.choice.client_to_server == .chacha20_poly1305 or t.choice.server_to_client == .chacha20_poly1305))
            return error.StrictKexRequired;

        // RFC 4253 section 7: a guess is wrong if the first choices differ, even if what was
        // guessed is what is chosen.
        t.skip_guess = guessed and !(std.mem.eql(u8, methods.first(), t.config.methods[0].name()) and
            std.mem.eql(u8, host_keys.first(), keys.algorithm));

        switch (t.role) {
            .server => t.stage = .init,
            .client => {
                const x = try t.gpa.create(kex.Client);
                t.exchange = x;
                try x.start(t.choice.method, t.config.entropy);
                var buf: [1 + 4 + kex.max_init_length]u8 = undefined;
                var w: wire.Writer = .init(&buf);
                try w.byte(Message.kex_init);
                try w.string(x.initMessage());
                try t.sendPacket(w.written());
                t.stage = .reply;
            },
        }
    }

    /// The first of the client's that the server has too.
    fn choose(comptime T: type, role: Role, ours: []const T, theirs: wire.NameList) ?T {
        switch (role) {
            .client => for (ours) |a| if (theirs.contains(a.name())) return a,
            .server => {
                var it = theirs.iterator();
                while (it.next()) |name| {
                    const a = T.fromName(name) orelse continue;
                    if (std.mem.indexOfScalar(T, ours, a) != null) return a;
                }
            },
        }
        return null;
    }

    fn serverExchange(t: *Transport, r: *wire.Reader) Error!void {
        const client_init = try r.string();
        try r.end();
        const signer = t.config.host_key.?;
        var reply: kex.Reply = .{};
        var shared = try kex.respond(t.choice.method, t.config.entropy, client_init, &reply);
        defer shared.wipe();
        const host_blob = signer.public.blob();
        const transcript: kex.Transcript = .{
            .client_version = t.peerVersion(),
            .server_version = t.ourVersion(),
            .client_kexinit = t.peer_kexinit.items,
            .server_kexinit = t.our_kexinit.items,
            .host_key = &host_blob,
            .init = client_init,
            .reply = reply.message(),
        };
        const h = transcript.hash(&shared);
        const signature = keys.signatureBlob(try if (signer.exchangeFn) |f| f(signer.context, &transcript, &shared) else signer.sign(&h));

        var buf: [1 + 4 + keys.blob_length + 4 + kex.max_reply_length + 4 + keys.signature_blob_length]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        try w.byte(Message.kex_reply);
        try w.string(&host_blob);
        try w.string(reply.message());
        try w.string(&signature);
        try t.sendPacket(w.written());
        t.makeKeys(&shared, &h);
        try t.sendNewKeys();
    }

    fn clientExchange(t: *Transport, r: *wire.Reader) Error!?Event {
        const host_blob = try r.string();
        const reply = try r.string();
        const signature = try r.string();
        try r.end();
        const host_key = try keys.PublicKey.fromBlob(host_blob);
        const x = t.exchange.?;
        var shared = try x.finish(reply);
        defer shared.wipe();
        const h = (kex.Transcript{
            .client_version = t.ourVersion(),
            .server_version = t.peerVersion(),
            .client_kexinit = t.our_kexinit.items,
            .server_kexinit = t.peer_kexinit.items,
            .host_key = host_blob,
            .init = x.initMessage(),
            .reply = reply,
        }).hash(&shared);
        try host_key.verify(&h, signature);
        t.makeKeys(&shared, &h);
        if (t.host_key) |known| {
            if (!known.eql(host_key)) return error.HostKeyChanged;
            try t.sendNewKeys();
            return null;
        }
        t.host_key = host_key;
        t.stage = .decision;
        return .{ .host_key = host_key };
    }

    /// The key of the `host_key` event belongs to the server that was asked for.
    pub fn acceptHostKey(t: *Transport) Error!void {
        if (t.stage == .closed) return error.Closed;
        if (t.stage != .decision) return error.ProtocolError;
        t.sendNewKeys() catch |e| return t.fail(e);
    }

    fn makeKeys(t: *Transport, shared: *const kex.Shared, h: *const [32]u8) void {
        if (t.session_id == null) t.session_id = h.*;
        const id = &t.session_id.?;
        const c2s = direction(t.choice.client_to_server, shared, h, 'A', 'C', id);
        const s2c = direction(t.choice.server_to_client, shared, h, 'B', 'D', id);
        t.pending = switch (t.role) {
            .client => .{ .send = c2s, .receive = s2c },
            .server => .{ .send = s2c, .receive = c2s },
        };
    }

    fn direction(c: cipher.Cipher, shared: *const kex.Shared, h: *const [32]u8, iv_letter: u8, key_letter: u8, id: *const [32]u8) cipher.State {
        var key: [cipher.max_key_length]u8 = @splat(0);
        var iv: [cipher.max_iv_length]u8 = undefined;
        defer secureZero(u8, &key);
        defer secureZero(u8, &iv);
        kex.deriveKey(key[0..c.keyLength()], shared, h, key_letter, id);
        kex.deriveKey(&iv, shared, h, iv_letter, id);
        return .init(c, &key, &iv);
    }

    fn sendNewKeys(t: *Transport) Error!void {
        try t.sendPacket(&.{Message.newkeys});
        t.tx.state.wipe();
        t.tx.state = t.pending.?.send;
        t.tx.packets = 0;
        t.tx.bytes = 0;
        if (t.strict) t.tx.sequence = 0;
        t.stage = .newkeys;
        t.sending_held = false;
        if (!t.open) {
            if (t.role == .server and t.peer_ext_info) try t.sendExtInfo();
            return;
        }
        // What waited for these keys.
        var r: wire.Reader = .init(t.held.items);
        while (r.rest().len != 0) try t.sendPacket(try r.string());
        secureZero(u8, t.held.items);
        t.held.clearRetainingCapacity();
    }

    fn sendExtInfo(t: *Transport) Error!void {
        var buf: [128]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        try w.byte(Message.ext_info);
        try w.int(2);
        try w.string("server-sig-algs");
        try w.string(keys.algorithm);
        try w.string("ping@openssh.com");
        try w.string("0");
        try t.sendPacket(w.written());
    }

    fn receiveNewKeys(t: *Transport) Error!?Event {
        t.rx.state.wipe();
        t.rx.state = t.pending.?.receive;
        t.rx.packets = 0;
        t.rx.bytes = 0;
        if (t.strict) t.rx.sequence = 0;
        t.forgetExchange();
        t.stage = .idle;
        if (t.open) return null;
        t.open = true;
        t.ext_info_place = true;
        return .ready;
    }

    /// The user is known: from here on keys may be renewed.
    pub fn setAuthenticated(t: *Transport) void {
        t.authenticated = true;
    }
};
