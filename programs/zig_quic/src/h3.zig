//! HTTP/3 (RFC 9114) over one `quic.Connection`, client or server, without I/O.
//!
//!     h.onQuic(ev);                      // every event of the QUIC connection
//!     while (h.nextEvent()) |ev| ...     // headers, body, finished...
//!     // then poll the QUIC connection for datagrams, as always
//!
//! Not supported: server push (never allowed, so a peer that pushes is in error), extended
//! CONNECT, datagrams, priorities.
const std = @import("std");
const quic = @import("connection.zig");
const streams = @import("stream.zig");
const wire = @import("wire.zig");
const qpack = @import("qpack.zig");
const message = @import("h3_message.zig");

const Allocator = std.mem.Allocator;
pub const Field = qpack.Field;

pub const alpn = "h3";

/// Section 8.1, and QPACK's own (RFC 9204 section 6).
pub const Code = enum(u64) {
    no_error = 0x100,
    general_protocol_error = 0x101,
    internal_error = 0x102,
    stream_creation_error = 0x103,
    closed_critical_stream = 0x104,
    frame_unexpected = 0x105,
    frame_error = 0x106,
    excessive_load = 0x107,
    id_error = 0x108,
    settings_error = 0x109,
    missing_settings = 0x10a,
    request_rejected = 0x10b,
    request_cancelled = 0x10c,
    request_incomplete = 0x10d,
    message_error = 0x10e,
    connect_error = 0x10f,
    version_fallback = 0x110,
    qpack_decompression_failed = 0x200,
    qpack_encoder_stream_error = 0x201,
    qpack_decoder_stream_error = 0x202,
    _,
};

const frame_type = struct {
    const data = 0x00;
    const headers = 0x01;
    const cancel_push = 0x03;
    const settings = 0x04;
    const push_promise = 0x05;
    const goaway = 0x07;
    const max_push_id = 0x0d;
};

const stream_type = struct {
    const control = 0x00;
    const push = 0x01;
    const qpack_encoder = 0x02;
    const qpack_decoder = 0x03;
};

const setting = struct {
    const qpack_max_table_capacity = 0x01;
    const max_field_section_size = 0x06;
    const qpack_blocked_streams = 0x07;
};

pub const Config = struct {
    /// Dynamic table we let the peer use, and most we use ourselves. 0 turns it off.
    qpack_table_capacity: usize = 4096,
    /// Requests that may wait for the peer's encoder stream at once.
    qpack_blocked_streams: usize = 16,
    /// Decoded size limit of one header or trailer section (section 4.2.2).
    max_field_section: usize = 64 * 1024,
};

/// Longest control frame other than unknown ones, which are skipped unread.
const max_control_frame = 1024;
/// A DATA frame's type and length at their longest.
const max_data_header = 1 + 8;
/// Bytes waiting for the peer to grant flow control on one of our own streams.
const max_unsent = 256 * 1024;
/// Unidirectional streams whose type has not arrived yet are few and short-lived.
const max_settings = 64;

pub const Event = union(enum) {
    /// Requests can be sent (client) or will come (server).
    connected,
    /// A request, or a response including interim ones (1xx). Fields are valid until the next
    /// call that takes `*Connection`.
    headers: Message,
    /// `readBody` has bytes.
    body: u64,
    trailers: Message,
    /// The peer's message is complete and well-formed.
    finished: u64,
    /// `sendBody` was refused earlier and now has room.
    writable: u64,
    /// The peer's message will never be complete: it was abandoned, or malformed.
    aborted: Cut,
    /// The peer does not want the rest of ours.
    stopped: Cut,
    /// The peer will handle no request at or above this ID; retry those elsewhere.
    goaway: u64,
    /// More requests may be opened.
    requests_available,
    /// Last event.
    closed: quic.Closed,

    pub const Message = struct { id: u64, fields: []const Field };
    pub const Cut = struct { id: u64, code: u64 };
};

/// Reads the varint type and length in front of every frame, across any cut.
const FrameHeader = struct {
    buf: [16]u8 = undefined,
    len: usize = 0,

    fn parse(h: *const FrameHeader) ?struct { type: u64, len: u64 } {
        var r: wire.Reader = .init(h.buf[0..h.len]);
        const t = r.varint() catch return null;
        const n = r.varint() catch return null;
        return .{ .type = t, .len = n };
    }

    /// How many more bytes are certainly part of the header.
    fn missing(h: *const FrameHeader) usize {
        if (h.len == 0) return 2; // at least a byte each
        const t = varintSize(h.buf[0]);
        if (h.len <= t) return t + 1 - h.len;
        return t + varintSize(h.buf[t]) - h.len;
    }

    fn varintSize(first: u8) usize {
        return @as(usize, 1) << @intCast(first >> 6);
    }
};

const Request = struct {
    id: u64,
    stage: enum { headers, body, trailers_done, over } = .headers,
    header: FrameHeader = .{},
    /// Inside a frame: its type and how much of it is still to come.
    current: ?u64 = null,
    left: u64 = 0,
    section: std.ArrayList(u8) = .empty,
    /// `section` is complete but needs dynamic table entries that have not arrived.
    blocked: bool = false,
    fields: qpack.Section = .{},
    checker: message.Checker,

    ev_headers: bool = false,
    ev_trailers: bool = false,
    ev_body: bool = false,
    ev_finished: bool = false,
    ev_writable: bool = false,
    ev_aborted: ?u64 = null,
    ev_stopped: ?u64 = null,
    queued: bool = false,

    /// Our side: frames that did not fit the QUIC send buffer, then the end of the stream.
    unsent: std.ArrayList(u8) = .empty,
    fin: bool = false,
    sent_headers: bool = false,
    send_over: bool = false,
    recv_over: bool = false,

    fn deinit(r: *Request, gpa: Allocator) void {
        r.section.deinit(gpa);
        r.fields.deinit(gpa);
        r.unsent.deinit(gpa);
    }

    fn hasEvent(r: *const Request) bool {
        return r.ev_headers or r.ev_trailers or r.ev_body or r.ev_finished or r.ev_writable or
            r.ev_aborted != null or r.ev_stopped != null;
    }
};

/// One of our three unidirectional streams.
const OwnStream = struct {
    id: ?u64 = null,
    unsent: std.ArrayList(u8) = .empty,
};

const PeerKind = enum { unknown, control, encoder, decoder, ignored };

const PeerStream = struct {
    kind: PeerKind = .unknown,
    type_buf: [8]u8 = undefined,
    type_len: usize = 0,
};

/// A connection error: the code to close with.
const Fail = error{
    StreamCreation,
    ClosedCriticalStream,
    FrameUnexpected,
    FrameError,
    ExcessiveLoad,
    IdError,
    SettingsError,
    MissingSettings,
    QpackDecompressionFailed,
    QpackEncoderStreamError,
    QpackDecoderStreamError,
    OutOfMemory,
};

fn codeOf(e: Fail) Code {
    return switch (e) {
        error.StreamCreation => .stream_creation_error,
        error.ClosedCriticalStream => .closed_critical_stream,
        error.FrameUnexpected => .frame_unexpected,
        error.FrameError => .frame_error,
        error.ExcessiveLoad => .excessive_load,
        error.IdError => .id_error,
        error.SettingsError => .settings_error,
        error.MissingSettings => .missing_settings,
        error.QpackDecompressionFailed => .qpack_decompression_failed,
        error.QpackEncoderStreamError => .qpack_encoder_stream_error,
        error.QpackDecoderStreamError => .qpack_decoder_stream_error,
        error.OutOfMemory => .internal_error,
    };
}

pub const Connection = struct {
    gpa: Allocator,
    config: Config,
    q: *quic.Connection,
    /// The time given to `onQuic`, for closing.
    now: u64 = 0,

    control: OwnStream = .{},
    encoder_stream: OwnStream = .{},
    decoder_stream: OwnStream = .{},
    encoder: qpack.Encoder,
    decoder: qpack.Decoder,

    peer_streams: std.AutoHashMapUnmanaged(u64, PeerStream) = .empty,
    have_peer: std.EnumSet(PeerKind) = .empty,
    control_header: FrameHeader = .{},
    control_frame: std.ArrayList(u8) = .empty,
    control_current: ?u64 = null,
    control_left: u64 = 0,
    got_settings: bool = false,
    peer_max_section: u64 = std.math.maxInt(u64),
    max_push_id: ?u64 = null,

    requests: std.AutoHashMapUnmanaged(u64, *Request) = .empty,
    ready: std.ArrayList(u64) = .empty,
    blocked: usize = 0,
    /// Fields handed out by the last event, alive until the next call.
    lent: qpack.Section = .{},

    ev_connected: bool = false,
    ev_available: bool = false,
    ev_goaway: ?u64 = null,
    ev_closed: ?quic.Closed = null,
    failed: bool = false,
    /// The lowest ID the peer refuses, and the one we do.
    peer_goaway: ?u64 = null,
    our_goaway: ?u64 = null,
    next_request: u64 = 0,

    pub fn init(gpa: Allocator, q: *quic.Connection, config: Config) Connection {
        return .{
            .gpa = gpa,
            .config = config,
            .q = q,
            .encoder = .init(gpa),
            .decoder = .init(gpa, config.qpack_table_capacity, config.max_field_section),
        };
    }

    pub fn deinit(h: *Connection) void {
        const gpa = h.gpa;
        for ([_]*OwnStream{ &h.control, &h.encoder_stream, &h.decoder_stream }) |s| s.unsent.deinit(gpa);
        h.encoder.deinit();
        h.decoder.deinit();
        h.peer_streams.deinit(gpa);
        h.control_frame.deinit(gpa);
        var it = h.requests.valueIterator();
        while (it.next()) |r| {
            r.*.deinit(gpa);
            gpa.destroy(r.*);
        }
        h.requests.deinit(gpa);
        h.ready.deinit(gpa);
        h.lent.deinit(gpa);
    }

    fn isClient(h: *const Connection) bool {
        return h.q.role == .client;
    }

    // ---- input ----

    /// Pass on one event of the QUIC connection.
    pub fn onQuic(h: *Connection, now: u64, ev: quic.Event) void {
        h.now = now;
        h.releaseLent();
        if (ev == .closed) {
            h.ev_closed = ev.closed;
            return;
        }
        if (h.failed) return;
        h.onQuicInner(ev) catch |e| h.fail(e);
    }

    fn fail(h: *Connection, e: Fail) void {
        if (h.failed) return;
        h.failed = true;
        h.q.close(h.now, @backingInt(codeOf(e)), @errorName(e));
    }

    fn onQuicInner(h: *Connection, ev: quic.Event) Fail!void {
        switch (ev) {
            .connected => {
                try h.start();
                h.ev_connected = true;
            },
            .streams_available => |dir| {
                if (dir == .uni) try h.start();
                if (dir == .bidi) h.ev_available = true;
            },
            .readable => |id| switch (streams.direction(id)) {
                .uni => try h.onUni(id),
                .bidi => {
                    if (streams.initiator(id) == .server) {
                        // Section 6.1: servers do not open these without an extension.
                        if (h.isClient()) return error.StreamCreation;
                    }
                    const r = try h.request(id) orelse return;
                    try h.advance(r);
                },
            },
            .writable => |id| {
                for ([_]*OwnStream{ &h.control, &h.encoder_stream, &h.decoder_stream }) |s| {
                    if (s.id == id) return h.flushOwn(s);
                }
                const r = h.requests.get(id) orelse return;
                // With the end sent, `r` may be gone.
                const more = !r.fin;
                try h.flushRequest(r);
                if (more and r.unsent.items.len == 0) {
                    r.ev_writable = true;
                    try h.queue(r);
                }
            },
            .stopped => |x| {
                for ([_]*OwnStream{ &h.control, &h.encoder_stream, &h.decoder_stream }) |s| {
                    if (s.id == x.id) return error.ClosedCriticalStream;
                }
                const r = h.requests.get(x.id) orelse return;
                r.unsent.clearRetainingCapacity();
                r.send_over = true;
                r.ev_stopped = x.code;
                try h.queue(r);
            },
            .closed => {},
        }
    }

    // ---- our own streams ----

    /// Open the control and QPACK streams, as many as the peer allows yet.
    fn start(h: *Connection) Fail!void {
        if (h.control.id == null) {
            const id = try h.openUni() orelse return;
            h.control.id = id;
            var buf: [64]u8 = undefined;
            var body: wire.Writer = .init(&buf);
            const c = &h.config;
            const settings = [_][2]u64{
                .{ setting.qpack_max_table_capacity, c.qpack_table_capacity },
                .{ setting.qpack_blocked_streams, c.qpack_blocked_streams },
                .{ setting.max_field_section_size, c.max_field_section },
                // A reserved setting, so that peers keep ignoring unknown ones (7.2.4.1).
                .{ 0x1f * 7 + 0x21, 1 },
            };
            for (settings) |s| {
                body.varint(s[0]) catch return error.SettingsError;
                body.varint(s[1]) catch return error.SettingsError;
            }
            const out = &h.control.unsent;
            try out.append(h.gpa, stream_type.control);
            try appendFrameHeader(h.gpa, out, frame_type.settings, body.pos);
            try out.appendSlice(h.gpa, body.written());
            try h.flushOwn(&h.control);
        }
        inline for (.{ .{ &h.encoder_stream, stream_type.qpack_encoder }, .{ &h.decoder_stream, stream_type.qpack_decoder } }) |x| {
            if (x[0].id == null) {
                x[0].id = try h.openUni() orelse return;
                // Before anything already waiting for this stream.
                try x[0].unsent.insert(h.gpa, 0, x[1]);
                try h.flushOwn(x[0]);
            }
        }
    }

    fn openUni(h: *Connection) Fail!?u64 {
        return h.q.open(.uni) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamLimit, error.NotConnected => null,
        };
    }

    fn flushOwn(h: *Connection, s: *OwnStream) Fail!void {
        const id = s.id orelse return;
        try h.flush(id, &s.unsent);
        if (s.unsent.items.len > max_unsent) return error.ExcessiveLoad;
    }

    fn flush(h: *Connection, id: u64, unsent: *std.ArrayList(u8)) Fail!void {
        if (unsent.items.len == 0) return;
        const n = h.q.write(id, unsent.items) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Reset or gone: `stopped` tells the rest.
            else => unsent.items.len,
        };
        const left = unsent.items.len - n;
        std.mem.copyForwards(u8, unsent.items[0..left], unsent.items[n..]);
        unsent.shrinkRetainingCapacity(left);
    }

    /// Send what QPACK produced.
    fn flushQpack(h: *Connection) Fail!void {
        inline for (.{ .{ &h.encoder.out, &h.encoder_stream }, .{ &h.decoder.out, &h.decoder_stream } }) |x| {
            if (x[0].items.len > 0) {
                try x[1].unsent.appendSlice(h.gpa, x[0].items);
                x[0].clearRetainingCapacity();
                try h.flushOwn(x[1]);
            }
        }
    }

    // ---- the peer's unidirectional streams (section 6.2) ----

    fn onUni(h: *Connection, id: u64) Fail!void {
        const gop = try h.peer_streams.getOrPut(h.gpa, id);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const p = gop.value_ptr;
        var buf: [4096]u8 = undefined;
        while (true) {
            const want = if (p.kind == .unknown)
                (if (p.type_len == 0) 1 else FrameHeader.varintSize(p.type_buf[0]) - p.type_len)
            else
                buf.len;
            const n = switch (h.q.read(id, buf[0..want]) catch return) {
                .data => |n| n,
                .end, .reset => {
                    defer _ = h.peer_streams.remove(id);
                    return switch (p.kind) {
                        .unknown, .ignored => {},
                        .control, .encoder, .decoder => error.ClosedCriticalStream,
                    };
                },
            };
            if (n == 0) return;
            const bytes = buf[0..n];
            switch (p.kind) {
                .unknown => {
                    @memcpy(p.type_buf[p.type_len..][0..n], bytes);
                    p.type_len += n;
                    var r: wire.Reader = .init(p.type_buf[0..p.type_len]);
                    const t = r.varint() catch continue;
                    p.kind = switch (t) {
                        stream_type.control => .control,
                        stream_type.qpack_encoder => .encoder,
                        stream_type.qpack_decoder => .decoder,
                        // Clients never push; to a client, any push ID is over the limit, as
                        // it never raised it (sections 4.6 and 6.2.2).
                        stream_type.push => return if (h.isClient()) error.IdError else error.StreamCreation,
                        else => .ignored,
                    };
                    if (p.kind == .ignored) {
                        h.q.stopSending(id, @backingInt(Code.stream_creation_error)) catch {};
                        _ = h.peer_streams.remove(id);
                        return;
                    }
                    if (h.have_peer.contains(p.kind)) return error.StreamCreation;
                    h.have_peer.insert(p.kind);
                },
                .control => try h.onControl(bytes),
                .encoder => {
                    h.decoder.onEncoderStream(bytes) catch |e| return e;
                    try h.unblock();
                    try h.flushQpack();
                },
                .decoder => try h.encoder.onDecoderStream(bytes),
                .ignored => {},
            }
        }
    }

    fn onControl(h: *Connection, bytes: []const u8) Fail!void {
        var rest = bytes;
        while (rest.len > 0) {
            if (h.control_current == null) {
                const n = @min(h.control_header.missing(), rest.len);
                @memcpy(h.control_header.buf[h.control_header.len..][0..n], rest[0..n]);
                h.control_header.len += n;
                rest = rest[n..];
                const f = h.control_header.parse() orelse continue;
                h.control_header.len = 0;
                try h.checkControlFrame(f.type, f.len);
                h.control_current = f.type;
                h.control_left = f.len;
                h.control_frame.clearRetainingCapacity();
            } else {
                const n: usize = @intCast(@min(h.control_left, rest.len));
                if (isControlFrame(h.control_current.?)) try h.control_frame.appendSlice(h.gpa, rest[0..n]);
                h.control_left -= n;
                rest = rest[n..];
            }
            if (h.control_left == 0) {
                const t = h.control_current.?;
                h.control_current = null;
                if (isControlFrame(t)) try h.onControlFrame(t, h.control_frame.items);
            }
        }
    }

    fn isControlFrame(t: u64) bool {
        return switch (t) {
            frame_type.settings, frame_type.goaway, frame_type.max_push_id, frame_type.cancel_push => true,
            else => false,
        };
    }

    fn checkControlFrame(h: *Connection, t: u64, len: u64) Fail!void {
        if (!h.got_settings) {
            if (t != frame_type.settings) return error.MissingSettings;
            h.got_settings = true;
        } else if (t == frame_type.settings) return error.FrameUnexpected;
        switch (t) {
            frame_type.data, frame_type.headers, frame_type.push_promise => return error.FrameUnexpected,
            // HTTP/2's PRIORITY, PING, WINDOW_UPDATE and CONTINUATION (section 7.2.8).
            0x02, 0x06, 0x08, 0x09 => return error.FrameUnexpected,
            frame_type.max_push_id => if (h.isClient()) return error.FrameUnexpected,
            else => {},
        }
        if (isControlFrame(t) and len > max_control_frame) return error.ExcessiveLoad;
    }

    fn onControlFrame(h: *Connection, t: u64, body: []const u8) Fail!void {
        if (t == frame_type.settings) return h.onSettings(body);
        var r: wire.Reader = .init(body);
        const id = r.varint() catch return error.FrameError;
        if (!r.atEnd()) return error.FrameError;
        switch (t) {
            frame_type.goaway => {
                // To a client it names a request; it may only go down (section 5.2).
                if (h.isClient() and id % 4 != 0) return error.IdError;
                if (h.peer_goaway) |old| if (id > old) return error.IdError;
                h.peer_goaway = id;
                h.ev_goaway = id;
            },
            frame_type.max_push_id => {
                if (h.max_push_id) |old| if (id < old) return error.IdError;
                h.max_push_id = id;
            },
            // Nobody has promised anything, so there is nothing to cancel (section 7.2.3).
            frame_type.cancel_push => return error.IdError,
            else => {},
        }
    }

    fn onSettings(h: *Connection, body: []const u8) Fail!void {
        var r: wire.Reader = .init(body);
        var seen: [max_settings]u64 = undefined;
        var n: usize = 0;
        var table: usize = 0;
        while (!r.atEnd()) {
            const id = r.varint() catch return error.FrameError;
            const value = r.varint() catch return error.FrameError;
            if (std.mem.findScalar(u64, seen[0..n], id) != null) return error.SettingsError;
            if (n == max_settings) return error.ExcessiveLoad;
            seen[n] = id;
            n += 1;
            switch (id) {
                // Reserved because HTTP/2 used them (section 7.2.4.1).
                0x02, 0x03, 0x04, 0x05 => return error.SettingsError,
                setting.qpack_max_table_capacity => table = std.math.lossyCast(usize, value),
                setting.max_field_section_size => h.peer_max_section = value,
                else => {},
            }
        }
        const capacity = @min(table, h.config.qpack_table_capacity);
        if (capacity >= 32) {
            // The peer's own value is what counts are taken modulo of, so it is kept as sent.
            try h.encoder.setCapacity(capacity, table);
            try h.flushQpack();
        }
    }

    // ---- requests: receiving ----

    fn request(h: *Connection, id: u64) Fail!?*Request {
        if (h.requests.get(id)) |r| return r;
        // Ours are made in `sendRequest`; one that is gone needs nothing more.
        if (h.isClient()) return null;
        if (h.our_goaway) |limit| if (id >= limit) {
            const code = @backingInt(Code.request_rejected);
            h.q.stopSending(id, code) catch {};
            h.q.resetStream(id, code) catch {};
            try h.cancelSections(id);
            return null;
        };
        // Finished requests are not remembered; the QUIC layer reports nothing for them.
        return try h.newRequest(id, .init(.request));
    }

    fn newRequest(h: *Connection, id: u64, checker: message.Checker) Fail!*Request {
        const r = try h.gpa.create(Request);
        errdefer h.gpa.destroy(r);
        r.* = .{ .id = id, .checker = checker };
        try h.requests.put(h.gpa, id, r);
        return r;
    }

    fn queue(h: *Connection, r: *Request) Fail!void {
        if (r.queued) return;
        try h.ready.append(h.gpa, r.id);
        r.queued = true;
    }

    /// Read frames until there is something the application must see first.
    fn advance(h: *Connection, r: *Request) Fail!void {
        while (!r.recv_over) {
            // One field section at a time, and events in order.
            if (r.blocked or r.ev_headers or r.ev_trailers or r.ev_finished) return;
            if (r.current) |t| {
                if (t == frame_type.data) {
                    if (r.left > 0) {
                        const a = h.q.available(r.id) catch return;
                        if (a.bytes > 0) {
                            r.ev_body = true;
                            return h.queue(r);
                        }
                        // The end or a reset in the middle of the frame.
                        if (a.over) _ = try h.readSome(r, &.{});
                        return;
                    }
                    r.current = null;
                    continue;
                }
                if (r.left > 0) {
                    var buf: [4096]u8 = undefined;
                    const n = try h.readSome(r, buf[0..@intCast(@min(buf.len, r.left))]) orelse return;
                    if (n == 0) return;
                    r.left -= n;
                    if (t == frame_type.headers) try r.section.appendSlice(h.gpa, buf[0..n]);
                }
                if (r.left > 0) continue;
                r.current = null;
                if (t == frame_type.headers) try h.onSection(r);
                continue;
            }
            const n = try h.readSome(r, r.header.buf[r.header.len..][0..r.header.missing()]) orelse return;
            if (n == 0) return;
            r.header.len += n;
            const f = r.header.parse() orelse continue;
            r.header.len = 0;
            try h.onRequestFrame(r, f.type, f.len);
        }
    }

    /// Bytes of the request stream, 0 when none are there yet, null when it is over.
    fn readSome(h: *Connection, r: *Request, buf: []u8) Fail!?usize {
        switch (h.q.read(r.id, buf) catch return null) {
            .data => |n| return n,
            .reset => |code| {
                try h.abort(r, code);
                return null;
            },
            .end => {
                // Section 7.1: a frame cut short by the end is a connection error.
                if (r.current != null and r.left > 0 or r.header.len > 0) return error.FrameError;
                if (r.stage == .headers) {
                    try h.reject(r, if (h.isClient()) .message_error else .request_incomplete);
                } else if (r.checker.finish()) {
                    r.recv_over = true;
                    r.ev_finished = true;
                    try h.queue(r);
                } else |_| try h.reject(r, .message_error);
                return null;
            },
        }
    }

    fn onRequestFrame(h: *Connection, r: *Request, t: u64, len: u64) Fail!void {
        switch (t) {
            frame_type.data => {
                if (r.stage != .body) return error.FrameUnexpected;
                r.checker.onData(len) catch return h.reject(r, .message_error);
            },
            frame_type.headers => {
                if (r.stage == .trailers_done or r.checker.tunnel) return error.FrameUnexpected;
                // Encoded much longer than any allowed decoded form can need.
                if (len > 4 * h.config.max_field_section) return h.reject(r, .excessive_load);
                r.section.clearRetainingCapacity();
            },
            frame_type.push_promise => return if (h.isClient()) error.IdError else error.FrameUnexpected,
            frame_type.settings, frame_type.goaway, frame_type.max_push_id, frame_type.cancel_push => return error.FrameUnexpected,
            0x02, 0x06, 0x08, 0x09 => return error.FrameUnexpected,
            else => {},
        }
        r.current = t;
        r.left = len;
        if (len == 0) {
            r.current = null;
            if (t == frame_type.headers) try h.onSection(r);
        }
    }

    fn onSection(h: *Connection, r: *Request) Fail!void {
        std.debug.assert(r.fields.fields.items.len == 0);
        const result = h.decoder.decode(r.id, r.section.items, &r.fields) catch |e| switch (e) {
            error.SectionTooLarge => return h.reject(r, .excessive_load),
            else => |other| return other,
        };
        if (result == .blocked) {
            if (!r.blocked) {
                // Section 2.1.2 of RFC 9204: more than we allowed.
                if (h.blocked >= h.config.qpack_blocked_streams) return error.QpackDecompressionFailed;
                h.blocked += 1;
                r.blocked = true;
            }
            return;
        }
        if (r.blocked) {
            r.blocked = false;
            h.blocked -= 1;
        }
        r.section.clearRetainingCapacity();
        try h.flushQpack();
        const fields = r.fields.fields.items;
        if (r.stage == .headers) {
            const final = r.checker.onHeaders(fields) catch return h.reject(r, .message_error);
            if (final) r.stage = .body;
            r.ev_headers = true;
        } else {
            message.checkTrailers(fields) catch return h.reject(r, .message_error);
            r.stage = .trailers_done;
            r.ev_trailers = true;
        }
        try h.queue(r);
    }

    /// The encoder stream moved on: try the sections that waited for it.
    fn unblock(h: *Connection) Fail!void {
        if (h.blocked == 0) return;
        var again: [64]u64 = undefined;
        while (true) {
            var n: usize = 0;
            var it = h.requests.valueIterator();
            while (it.next()) |r| if (r.*.blocked and n < again.len) {
                again[n] = r.*.id;
                n += 1;
            };
            var progress = false;
            for (again[0..n]) |id| {
                const r = h.requests.get(id) orelse continue;
                try h.onSection(r);
                if (r.blocked) continue;
                progress = true;
                try h.advance(r);
            }
            if (!progress) return;
        }
    }

    /// The peer gave up on its message.
    fn abort(h: *Connection, r: *Request, code: u64) Fail!void {
        try h.dropReceiving(r);
        r.ev_aborted = code;
        try h.queue(r);
    }

    /// A stream error: refuse this message, keep the connection (section 8).
    fn reject(h: *Connection, r: *Request, code: Code) Fail!void {
        h.q.stopSending(r.id, @backingInt(code)) catch {};
        h.q.resetStream(r.id, @backingInt(code)) catch {};
        r.unsent.clearRetainingCapacity();
        r.send_over = true;
        try h.dropReceiving(r);
        r.ev_aborted = @backingInt(code);
        try h.queue(r);
    }

    fn dropReceiving(h: *Connection, r: *Request) Fail!void {
        if (r.blocked) {
            r.blocked = false;
            h.blocked -= 1;
        }
        if (!r.recv_over) try h.cancelSections(r.id);
        r.recv_over = true;
        r.stage = .over;
        r.ev_headers = false;
        r.ev_trailers = false;
        r.ev_body = false;
        r.ev_finished = false;
        r.fields.deinit(h.gpa);
        r.section.clearRetainingCapacity();
    }

    /// RFC 9204 section 2.2.2.2: field sections of this stream may never be decoded, so the
    /// peer's encoder must not wait for word of them.
    fn cancelSections(h: *Connection, id: u64) Fail!void {
        try h.decoder.cancelStream(id);
        try h.flushQpack();
    }

    // ---- output ----

    fn releaseLent(h: *Connection) void {
        h.lent.deinit(h.gpa);
    }

    pub fn nextEvent(h: *Connection) ?Event {
        h.releaseLent();
        if (h.ev_connected) {
            h.ev_connected = false;
            return .connected;
        }
        if (h.ev_goaway) |id| {
            h.ev_goaway = null;
            return .{ .goaway = id };
        }
        while (h.ready.items.len > 0 and !h.failed) {
            const id = h.ready.items[0];
            const r = h.requests.get(id) orelse {
                _ = h.ready.orderedRemove(0);
                continue;
            };
            if (h.requestEvent(r)) |ev| return ev;
            // Whatever waited behind the events just taken.
            h.advance(r) catch |e| {
                h.fail(e);
                break;
            };
            if (r.hasEvent()) continue;
            r.queued = false;
            _ = h.ready.orderedRemove(0);
            h.maybeForget(r);
        }
        if (h.ev_available) {
            h.ev_available = false;
            return .requests_available;
        }
        if (h.ev_closed) |c| {
            h.ev_closed = null;
            return .{ .closed = c };
        }
        return null;
    }

    fn requestEvent(h: *Connection, r: *Request) ?Event {
        if (r.ev_headers or r.ev_trailers) {
            const was_headers = r.ev_headers;
            r.ev_headers = false;
            r.ev_trailers = false;
            h.lent = r.fields;
            r.fields = .{};
            const m: Event.Message = .{ .id = r.id, .fields = h.lent.fields.items };
            return if (was_headers) .{ .headers = m } else .{ .trailers = m };
        }
        if (r.ev_body) {
            r.ev_body = false;
            return .{ .body = r.id };
        }
        if (r.ev_finished) {
            r.ev_finished = false;
            return .{ .finished = r.id };
        }
        if (r.ev_aborted) |code| {
            r.ev_aborted = null;
            return .{ .aborted = .{ .id = r.id, .code = code } };
        }
        if (r.ev_stopped) |code| {
            r.ev_stopped = null;
            return .{ .stopped = .{ .id = r.id, .code = code } };
        }
        if (r.ev_writable) {
            r.ev_writable = false;
            return .{ .writable = r.id };
        }
        return null;
    }

    fn maybeForget(h: *Connection, r: *Request) void {
        if (!r.recv_over or !r.send_over or r.queued) return;
        _ = h.requests.remove(r.id);
        r.deinit(h.gpa);
        h.gpa.destroy(r);
    }

    /// Copy body bytes that have arrived; 0 when there are none now. What follows the body
    /// (`trailers`, `finished`) is reported once it has all been read.
    pub fn readBody(h: *Connection, id: u64, out: []u8) error{UnknownRequest}!usize {
        h.releaseLent();
        const r = h.requests.get(id) orelse return error.UnknownRequest;
        // What failed may have left this request's state half changed.
        if (h.failed) return 0;
        return h.readBodyInner(r, out) catch |e| {
            h.fail(e);
            return 0;
        };
    }

    fn readBodyInner(h: *Connection, r: *Request, out: []u8) Fail!usize {
        var total: usize = 0;
        while (total < out.len and !r.recv_over) {
            if (r.current != frame_type.data or r.left == 0) {
                try h.advance(r);
                // Not in a DATA frame after all.
                if (!r.ev_body) break;
                r.ev_body = false;
            }
            const n = try h.readSome(r, out[total..][0..@intCast(@min(out.len - total, r.left))]) orelse break;
            if (n == 0) break;
            r.left -= n;
            total += n;
        }
        // Anything left is announced again.
        if (r.current == frame_type.data and r.left == 0) try h.advance(r);
        return total;
    }

    pub const SendError = error{ UnknownRequest, InvalidMessage, FieldsTooLarge, OutOfMemory, Closed };

    /// Client: send a request. `end` when it has no body. `error.StreamLimit` until
    /// `requests_available`; `error.GoingAway` once the server has said so.
    pub fn sendRequest(h: *Connection, fields: []const Field, end: bool) (SendError || error{ StreamLimit, GoingAway })!u64 {
        std.debug.assert(h.isClient());
        h.releaseLent();
        if (h.failed) return error.Closed;
        if (h.peer_goaway != null) return error.GoingAway;
        const head = message.checkRequest(fields) catch return error.InvalidMessage;
        try h.checkSize(fields);
        const id = h.q.open(.bidi) catch |e| switch (e) {
            error.StreamLimit => return error.StreamLimit,
            error.OutOfMemory => return error.OutOfMemory,
            error.NotConnected => return error.Closed,
        };
        const r = h.newRequest(id, .initResponse(head)) catch return h.sendFailed(error.OutOfMemory);
        r.sent_headers = true;
        try h.sendSection(r, fields, end);
        return id;
    }

    /// Server: send response headers, interim (1xx) or final. `end` when it has no body.
    pub fn sendResponse(h: *Connection, id: u64, fields: []const Field, end: bool) SendError!void {
        std.debug.assert(!h.isClient());
        h.releaseLent();
        const r = h.requests.get(id) orelse return error.UnknownRequest;
        if (r.send_over or r.sent_headers) return error.Closed;
        const status = message.checkResponse(fields) catch return error.InvalidMessage;
        if (status < 200 and end) return error.InvalidMessage;
        try h.checkSize(fields);
        try h.sendSection(r, fields, end);
        // With the end sent, `r` may be gone; then nothing more can be sent either.
        if (!end) r.sent_headers = status >= 200;
    }

    /// Send trailers, which end the message.
    pub fn sendTrailers(h: *Connection, id: u64, fields: []const Field) SendError!void {
        h.releaseLent();
        const r = h.requests.get(id) orelse return error.UnknownRequest;
        if (r.send_over or r.fin) return error.Closed;
        if (!r.sent_headers) return error.InvalidMessage;
        message.checkTrailers(fields) catch return error.InvalidMessage;
        try h.checkSize(fields);
        try h.sendSection(r, fields, true);
    }

    fn checkSize(h: *const Connection, fields: []const Field) error{FieldsTooLarge}!void {
        var total: u64 = 0;
        for (fields) |f| total += f.size();
        if (total > h.peer_max_section) return error.FieldsTooLarge;
    }

    /// Running out of memory part of the way closes the connection: the peer would read what
    /// was left out as something else.
    fn sendSection(h: *Connection, r: *Request, fields: []const Field, end: bool) SendError!void {
        return h.sendSectionInner(r, fields, end) catch |e| h.sendFailed(e);
    }

    fn sendFailed(h: *Connection, e: SendError) SendError {
        if (e == error.OutOfMemory) h.fail(error.OutOfMemory);
        return e;
    }

    fn sendSectionInner(h: *Connection, r: *Request, fields: []const Field, end: bool) SendError!void {
        var section: std.ArrayList(u8) = .empty;
        defer section.deinit(h.gpa);
        try h.encoder.encode(r.id, fields, &section);
        try appendFrameHeader(h.gpa, &r.unsent, frame_type.headers, section.items.len);
        try r.unsent.appendSlice(h.gpa, section.items);
        if (end) r.fin = true;
        h.flushQpack() catch |e| {
            h.fail(e);
            return error.Closed;
        };
        try h.flushToQuic(r);
    }

    fn flushToQuic(h: *Connection, r: *Request) error{ OutOfMemory, Closed }!void {
        h.flushRequest(r) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Closed,
        };
    }

    fn flushRequest(h: *Connection, r: *Request) Fail!void {
        try h.flush(r.id, &r.unsent);
        if (r.fin and r.unsent.items.len == 0 and !r.send_over) {
            h.q.finishStream(r.id) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
            r.send_over = true;
            if (!r.queued) h.maybeForget(r);
        }
    }

    /// Send body bytes after the headers. Returns how many were taken: fewer than given (maybe
    /// 0) when the send buffer is full, and then `writable` follows.
    pub fn sendBody(h: *Connection, id: u64, bytes: []const u8) SendError!usize {
        h.releaseLent();
        const r = h.requests.get(id) orelse return error.UnknownRequest;
        if (r.send_over or r.fin) return error.Closed;
        if (!r.sent_headers) return error.InvalidMessage;
        if (bytes.len == 0) return 0;
        const room = h.bodyRoom(id);
        if (room == 0) return 0;
        const n = @min(bytes.len, room);
        if (n < bytes.len) h.q.wantRoom(id);
        h.sendData(r, bytes[0..n]) catch |e| return h.sendFailed(e);
        return n;
    }

    /// One DATA frame, for which there is room.
    fn sendData(h: *Connection, r: *Request, bytes: []const u8) SendError!void {
        try appendFrameHeader(h.gpa, &r.unsent, frame_type.data, bytes.len);
        try h.flushToQuic(r);
        const took = h.q.write(r.id, bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Closed,
        };
        std.debug.assert(took == bytes.len);
    }

    /// How many bytes `sendBody` would take now. When 0, `writable` follows.
    pub fn bodyRoom(h: *Connection, id: u64) usize {
        const r = h.requests.get(id) orelse return 0;
        if (r.send_over or r.fin) return 0;
        const room = h.q.writeRoom(id) catch return 0;
        if (r.unsent.items.len > 0 or room <= max_data_header) {
            // `writeRoom` arranges for an event only when it is 0; ask for more than there is.
            if (room > 0) h.q.wantRoom(id);
            return 0;
        }
        return room - max_data_header;
    }

    /// End our message.
    pub fn finish(h: *Connection, id: u64) SendError!void {
        h.releaseLent();
        const r = h.requests.get(id) orelse return error.UnknownRequest;
        if (r.send_over or r.fin) return;
        if (!r.sent_headers) return error.InvalidMessage;
        r.fin = true;
        h.flushToQuic(r) catch |e| return h.sendFailed(e);
    }

    /// Give a request up, both directions.
    pub fn cancel(h: *Connection, id: u64, code: Code) void {
        h.releaseLent();
        const r = h.requests.get(id) orelse return;
        h.q.stopSending(id, @backingInt(code)) catch {};
        h.q.resetStream(id, @backingInt(code)) catch {};
        r.unsent.clearRetainingCapacity();
        r.send_over = true;
        h.dropReceiving(r) catch |e| return h.fail(e);
        r.ev_aborted = null;
        r.ev_stopped = null;
        r.ev_writable = false;
        if (!r.queued) h.maybeForget(r);
    }

    /// Stop taking new requests (server); those already here go on. Close the QUIC connection
    /// once they are done.
    pub fn goaway(h: *Connection) error{ OutOfMemory, Closed }!void {
        h.releaseLent();
        if (h.failed or h.our_goaway != null) return;
        return h.sendGoaway() catch |e| {
            h.fail(e);
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Closed;
        };
    }

    fn sendGoaway(h: *Connection) Fail!void {
        var limit: u64 = 0;
        if (!h.isClient()) {
            limit = h.q.peer_opened[0] * 4;
            h.our_goaway = limit;
        } else h.our_goaway = 0;
        try appendFrameHeader(h.gpa, &h.control.unsent, frame_type.goaway, wire.varintLen(limit));
        var buf: [8]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        w.varint(limit) catch return error.OutOfMemory;
        try h.control.unsent.appendSlice(h.gpa, w.written());
        try h.flushOwn(&h.control);
    }

    /// Requests not finished yet.
    pub fn active(h: *const Connection) usize {
        return h.requests.count();
    }

    pub fn close(h: *Connection, now: u64) void {
        h.failed = true;
        h.q.close(now, @backingInt(Code.no_error), "");
    }
};

fn appendFrameHeader(gpa: Allocator, out: *std.ArrayList(u8), t: u64, len: u64) Allocator.Error!void {
    var buf: [16]u8 = undefined;
    var w: wire.Writer = .init(&buf);
    // Two varints of at most eight bytes.
    w.varint(t) catch return error.OutOfMemory;
    w.varint(len) catch return error.OutOfMemory;
    try out.appendSlice(gpa, w.written());
}
