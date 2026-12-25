//! A TLS 1.3 connection over a byte stream, without the stream: ciphertext in, plaintext out,
//! and back. `Connection` is the server's end, `ClientConnection` the client's. It fits an event loop (`recvBuffer`/`received`,
//! `pendingOutput`/`outputSent`) as well as blocking code (`Stream`).

const std = @import("std");
const crypto = std.crypto;
const hsk = @import("handshake.zig");
const m = @import("messages.zig");
const rec = @import("record.zig");
const client = @import("client.zig");
const Protector = rec.Protector;

pub const Error = hsk.Error || error{
    /// The peer sent a fatal alert; `peerAlert` has it.
    PeerAlert,
    /// The connection already failed or `close` was called.
    ConnectionClosed,
};

pub const Options = OptionsFor(hsk.Options);
pub const ClientOptions = OptionsFor(client.ClientOptions);

fn OptionsFor(comptime HandshakeOptions: type) type {
    return struct {
        handshake: HandshakeOptions = .{},
        /// `write` stops taking data once this much output waits to be sent.
        max_pending_output: usize = 64 * 1024,
        /// Replace our sending key after this many records. AES-GCM allows 2^24.5 full records per
        /// key (RFC 8446 section 5.5).
        rekey_after_records: u64 = 1 << 23,
    };
}

/// Early data this server never accepts but must step over (RFC 8446 section 4.2.10).
const max_skipped_early_data = 16 * 1024;
/// Records that cost work and carry nothing: empty data, KeyUpdates, ChangeCipherSpecs,
/// user_canceled alerts. This many in a row is an attack, not a peer.
const max_idle_records = 32;

pub const Connection = ConnectionFor(.server);
pub const ClientConnection = ConnectionFor(.client);

fn ConnectionFor(comptime role: hsk.Side) type {
    const is_client = role == .client;
    const Handshake = if (is_client) client.ClientHandshake else hsk.Handshake;
    const Config = if (is_client) client.ClientConfig else hsk.Config;
    const Opts = if (is_client) ClientOptions else Options;

    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        hs: Handshake,
        options: Opts,

        /// Raw records. `in_start..in_end` holds what is not processed yet; `plain` is the part of
        /// the current record the caller has not read, decrypted in place.
        in: []u8,
        in_start: usize = 0,
        in_end: usize = 0,
        plain: []const u8 = &.{},

        out: std.ArrayListUnmanaged(u8) = .empty,
        out_sent: usize = 0,
        /// Output up to and including the last KeyUpdate that has not gone out yet.
        key_update_left: usize = 0,

        reader: ?Protector = null,
        writer: ?Protector = null,
        /// Bytes of undecryptable records still tolerated; zero once a record decrypts.
        skip_budget: usize = 0,
        idle_records: u8 = 0,
        sent_ccs: bool = false,
        peer_closed: bool = false,
        closed: bool = false,
        failure: ?Error = null,
        peer_alert: ?m.AlertDescription = null,

        /// Allocates one record buffer. `config` must outlive the connection. A client's first
        /// message is in `pendingOutput` at once, unless its configuration is unusable: then the
        /// next call that can fail says InternalError.
        pub fn init(gpa: std.mem.Allocator, config: *const Config, options: Opts) error{OutOfMemory}!Self {
            std.debug.assert(options.handshake.transport == .tls);
            var c: Self = .{
                .gpa = gpa,
                .hs = .init(gpa, config, options.handshake),
                .options = options,
                .in = try gpa.alloc(u8, rec.max_record),
            };
            if (is_client) {
                errdefer c.deinit();
                c.hs.start() catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else {
                    c.failure = e;
                };
                c.pump() catch return error.OutOfMemory;
            }
            return c;
        }

        pub fn deinit(c: *Self) void {
            if (c.reader) |*p| p.wipe();
            if (c.writer) |*p| p.wipe();
            c.hs.deinit();
            crypto.secureZero(u8, c.in);
            c.gpa.free(c.in);
            c.out.deinit(c.gpa);
            c.* = undefined;
        }

        // ---- network side ----

        /// Free space to receive into; follow with `received`. Empty while unread plaintext holds
        /// the buffer, or after the peer closed: `read` first.
        pub fn recvBuffer(c: *Self) []u8 {
            if (c.failure != null or c.peer_closed or c.plain.len != 0) return c.in[0..0];
            if (c.in_start != 0) {
                std.mem.copyForwards(u8, c.in, c.in[c.in_start..c.in_end]);
                c.in_end -= c.in_start;
                c.in_start = 0;
            }
            return c.in[c.in_end..];
        }

        /// `n` bytes were stored at the start of `recvBuffer()`. An error is final; send what
        /// `pendingOutput` holds (the alert) and close.
        pub fn received(c: *Self, n: usize) Error!void {
            std.debug.assert(n <= c.in.len - c.in_end);
            c.in_end += n;
            try c.process();
        }

        /// Copying form of the two above: returns how much of `bytes` was taken.
        pub fn recv(c: *Self, bytes: []const u8) Error!usize {
            if (c.failure) |e| return e;
            const buf = c.recvBuffer();
            const n = @min(buf.len, bytes.len);
            @memcpy(buf[0..n], bytes[0..n]);
            try c.received(n);
            return n;
        }

        /// The transport reached end of stream. Without a close_notify that is a truncation.
        pub fn transportClosed(c: *const Self) error{Truncated}!void {
            if (!c.peer_closed) return error.Truncated;
        }

        /// Ciphertext to put on the wire, also after an error. Valid until the next call.
        pub fn pendingOutput(c: *const Self) []const u8 {
            return c.out.items[c.out_sent..];
        }

        pub fn outputSent(c: *Self, n: usize) void {
            c.out_sent += n;
            std.debug.assert(c.out_sent <= c.out.items.len);
            if (c.key_update_left != 0) {
                c.key_update_left -|= n;
                if (c.key_update_left == 0) c.hs.keyUpdateSent();
            }
            if (c.out_sent == c.out.items.len) {
                c.out.clearRetainingCapacity();
                c.out_sent = 0;
            }
        }

        // ---- application side ----

        pub fn isHandshakeComplete(c: *const Self) bool {
            return c.hs.isComplete();
        }

        /// True once the peer's close_notify arrived; no more plaintext will follow.
        pub fn peerClosed(c: *const Self) bool {
            return c.peer_closed and c.plain.len == 0;
        }

        pub fn peerAlert(c: *const Self) ?m.AlertDescription {
            return c.peer_alert;
        }

        /// Copy out decrypted data. Zero means none yet, or none ever if `peerClosed`.
        pub fn read(c: *Self, out: []u8) Error!usize {
            if (c.plain.len == 0) {
                if (c.failure) |e| return e;
                return 0;
            }
            const n = @min(out.len, c.plain.len);
            @memcpy(out[0..n], c.plain[0..n]);
            c.plain = c.plain[n..];
            // Records received behind this one may be waiting. Data already copied out is good
            // even if they are not, so their error is kept for the next call.
            if (c.plain.len == 0 and c.failure == null) c.process() catch {};
            return n;
        }

        /// Encrypt application data into the output. Returns how much was taken: zero before the
        /// handshake is complete or while too much output is pending.
        pub fn write(c: *Self, data: []const u8) Error!usize {
            if (c.failure) |e| return e;
            if (c.closed) return error.ConnectionClosed;
            if (!c.hs.isComplete()) return 0;
            var taken: usize = 0;
            while (taken < data.len and c.pendingOutput().len < c.options.max_pending_output) {
                if (c.writer.?.seq >= c.options.rekey_after_records) try c.updateKeys(false);
                const n = @min(data.len - taken, rec.max_plaintext);
                c.sealInto(.application_data, data[taken..][0..n]) catch |e| {
                    if (taken != 0) return taken;
                    return e;
                };
                taken += n;
            }
            return taken;
        }

        /// Start using a fresh sending key, and with `ask_peer` have the peer do the same.
        pub fn updateKeys(c: *Self, ask_peer: bool) Error!void {
            if (c.failure) |e| return e;
            if (c.closed) return error.ConnectionClosed;
            if (!c.hs.isComplete()) return;
            c.hs.updateKeys(ask_peer) catch |e| return c.fail(e);
            c.pump() catch |e| return c.fail(e);
        }

        /// Queue a close_notify. Nothing can be written after it; reading may go on.
        pub fn close(c: *Self) void {
            if (c.closed or c.failure != null) return;
            c.closed = true;
            c.sendAlert(.close_notify);
        }

        // ---- records ----

        fn process(c: *Self) Error!void {
            if (c.failure) |e| return e;
            while (c.plain.len == 0 and !c.peer_closed) {
                const avail = c.in[c.in_start..c.in_end];
                if (avail.len < rec.header_len) return;
                const header = avail[0..rec.header_len];
                const len = std.mem.readInt(u16, header[3..5], .big);
                checkHeader(header, len) catch |e| return c.fail(e);
                if (avail.len < rec.header_len + @as(usize, len)) return;
                c.in_start += rec.header_len + @as(usize, len);
                c.onRecord(header, avail[rec.header_len..][0..len]) catch |e| return c.fail(e);
            }
        }

        /// Judged before the body is buffered, so garbage is refused at its fifth byte.
        fn checkHeader(header: *const [rec.header_len]u8, len: u16) Error!void {
            const kind: rec.ContentType = @fromBackingInt(@intCast(header[0]));
            switch (kind) {
                .change_cipher_spec, .alert, .handshake, .application_data => {},
                _ => return error.UnexpectedMessage,
            }
            if (header[1] != 3) return error.ProtocolVersion;
            const max: usize = if (kind == .application_data) rec.max_ciphertext else rec.max_plaintext;
            if (len > max) return error.RecordOverflow;
        }

        fn onRecord(c: *Self, header: *const [rec.header_len]u8, body: []u8) Error!void {
            const kind: rec.ContentType = @fromBackingInt(@intCast(header[0]));
            if (kind == .change_cipher_spec) {
                // Middlebox compatibility (RFC 8446 section 5): dropped between the first
                // ClientHello and the client's Finished, an error at any other time.
                if (c.hs.isComplete() or !c.sawHello() or body.len != 1 or body[0] != 1) return error.UnexpectedMessage;
                if (c.hs.midMessage()) return error.UnexpectedMessage;
                return c.countIdle();
            }
            const p = if (c.reader) |*p| p else {
                if (kind == .application_data) {
                    // Early data sent behind a ClientHello that was answered with a retry.
                    if (!is_client and c.hs.state == .retry_hello and c.hs.early_data_offered) return c.skipEarlyData(body.len);
                    return error.UnexpectedMessage;
                }
                return c.onContent(kind, body);
            };
            if (kind != .application_data) {
                // A peer that could not use our hello has no keys to send its alert under.
                if (kind == .alert and !c.hs.isComplete() and p.seq == 0) return c.onAlert(body);
                return error.UnexpectedMessage;
            }
            const inner = p.open(header, body) catch |e| {
                if (e == error.BadRecordMac and c.skip_budget != 0) return c.skipEarlyData(body.len);
                return e;
            };
            c.skip_budget = 0; // the first record under the new keys ends the early data
            return c.onContent(inner.kind, inner.data);
        }

        fn sawHello(c: *const Self) bool {
            return is_client or c.hs.state != .client_hello;
        }

        fn skipEarlyData(c: *Self, n: usize) Error!void {
            // Counting at least one byte bounds a stream of empty records too.
            const cost = @max(n, 1);
            if (cost > c.skip_budget) return error.BadRecordMac;
            c.skip_budget -= cost;
        }

        fn countIdle(c: *Self) Error!void {
            c.idle_records += 1;
            if (c.idle_records > max_idle_records) return error.UnexpectedMessage;
        }

        fn onContent(c: *Self, kind: rec.ContentType, data: []u8) Error!void {
            // RFC 8446 section 5.1: nothing may come between the pieces of a handshake message.
            if (kind != .handshake and c.hs.midMessage()) return error.UnexpectedMessage;
            switch (kind) {
                .handshake => {
                    if (data.len == 0) return error.UnexpectedMessage;
                    const was_complete = c.hs.isComplete();
                    try c.hs.feed(c.hs.readLevel(), data);
                    if (was_complete) try c.countIdle() else if (c.hs.isComplete()) c.idle_records = 0;
                    try c.pump();
                },
                .alert => return c.onAlert(data),
                .application_data => {
                    if (!c.hs.isComplete()) return error.UnexpectedMessage;
                    if (data.len == 0) return c.countIdle();
                    c.idle_records = 0;
                    c.plain = data;
                },
                else => return error.UnexpectedMessage,
            }
        }

        fn onAlert(c: *Self, data: []const u8) Error!void {
            if (data.len == 0) return error.UnexpectedMessage;
            if (data.len != 2) return error.DecodeError;
            const description: m.AlertDescription = @fromBackingInt(@intCast(data[1]));
            // RFC 8446 section 6: the level is ignored; everything but these two is fatal.
            switch (description) {
                .close_notify => c.peer_closed = true,
                .user_canceled => return c.countIdle(),
                else => {
                    c.peer_alert = description;
                    return error.PeerAlert;
                },
            }
            if (!c.hs.isComplete()) {
                c.peer_alert = description;
                return error.PeerAlert;
            }
        }

        /// Carry out what the handshake asked for, in its order.
        fn pump(c: *Self) Error!void {
            while (c.hs.nextEvent()) |ev| switch (ev) {
                .write => |w| {
                    // RFC 8446 section 6.1: nothing follows our close_notify, not even the answer
                    // to a KeyUpdate.
                    if (c.closed) continue;
                    // RFC 8446 appendix D.4: a client's just before its second flight, which is
                    // either the second ClientHello or its Finished.
                    if (is_client and (w.level == .handshake or c.hs.retried)) try c.sendCompatCcs();
                    if (w.level == .initial) try c.appendPlain(.handshake, w.bytes) else {
                        var rest = w.bytes;
                        while (rest.len != 0) {
                            const n = @min(rest.len, rec.max_plaintext);
                            try c.sealInto(.handshake, rest[0..n]);
                            rest = rest[n..];
                        }
                    }
                    if (c.hs.key_update_unsent) c.key_update_left = c.pendingOutput().len;
                    // The same appendix: a server's right after its first ServerHello or retry.
                    if (!is_client and w.level == .initial) try c.sendCompatCcs();
                    if (!is_client and c.hs.state == .retry_hello and c.hs.early_data_offered) c.skip_budget = max_skipped_early_data;
                },
                .secret => |s| {
                    const slot = if (s.side == role) &c.writer else &c.reader;
                    if (slot.*) |*old| old.wipe();
                    slot.* = Protector.init(s.suite, s.secret.slice());
                    // Early data may follow the first ClientHello only, so a retry ends the grace.
                    if (!is_client and s.side == .client) c.skip_budget = if (s.level == .handshake and c.hs.early_data_offered and !c.hs.retried)
                        max_skipped_early_data
                    else
                        0;
                },
                .complete => {},
                .peer_transport_parameters, .need_transport_parameters => unreachable, // `init` refuses QUIC
            };
        }

        fn sendCompatCcs(c: *Self) error{OutOfMemory}!void {
            if (c.sent_ccs or c.hs.session_id_len == 0) return;
            try c.appendPlain(.change_cipher_spec, &.{1});
            c.sent_ccs = true;
        }

        fn appendPlain(c: *Self, kind: rec.ContentType, data: []const u8) error{OutOfMemory}!void {
            var rest = data;
            while (rest.len != 0) {
                const n = @min(rest.len, rec.max_plaintext);
                const out = try c.reserve(rec.header_len + n);
                out[0..3].* = .{ @backingInt(kind), 0x03, 0x03 };
                std.mem.writeInt(u16, out[3..5], @intCast(n), .big);
                @memcpy(out[rec.header_len..][0..n], rest[0..n]);
                rest = rest[n..];
            }
        }

        fn sealInto(c: *Self, kind: rec.ContentType, data: []const u8) error{OutOfMemory}!void {
            const out = try c.reserve(Protector.sealedLen(data.len));
            _ = c.writer.?.seal(kind, data, out);
        }

        /// Room for `n` more output bytes, first reclaiming what was already sent.
        fn reserve(c: *Self, n: usize) error{OutOfMemory}![]u8 {
            if (c.out_sent != 0 and c.out.items.len + n > c.out.capacity) {
                const left = c.out.items.len - c.out_sent;
                std.mem.copyForwards(u8, c.out.items[0..left], c.out.items[c.out_sent..]);
                c.out.shrinkRetainingCapacity(left);
                c.out_sent = 0;
            }
            return c.out.addManyAsSlice(c.gpa, n);
        }

        fn sendAlert(c: *Self, description: m.AlertDescription) void {
            const level: u8 = if (description == .close_notify) 1 else 2;
            const body = [2]u8{ level, @backingInt(description) };
            // Out of memory here costs the peer its explanation, nothing else.
            if (is_client and c.writer != null) c.sendCompatCcs() catch {};
            if (c.writer != null) c.sealInto(.alert, &body) catch {} else c.appendPlain(.alert, &body) catch {};
        }

        fn fail(c: *Self, e: Error) Error {
            c.failure = e;
            switch (e) {
                error.PeerAlert, error.ConnectionClosed => {},
                else => |own| if (!c.closed) c.sendAlert(m.alertFor(@errorCast(own))),
            }
            if (c.reader) |*p| p.wipe();
            c.reader = null;
            return e;
        }
    };
}
