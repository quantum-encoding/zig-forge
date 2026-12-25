//! One HTTP/2 connection, RFC 9113, client or server, without any I/O: octets from the peer go
//! into `receive`, events come out of it, and octets for the peer collect in `pendingOutput`.
//!
//! Limits. Everything a peer can make this end store or do is bounded by `Config`: streams,
//! header blocks (compressed, uncompressed, and in how many frames), queued replies, and the
//! rate of frames that cost work and carry nothing. A peer that goes past one of them gets
//! GOAWAY with ENHANCE_YOUR_CALM.
//!
//! Server push is not supported: a client says so in its SETTINGS and treats PUSH_PROMISE as
//! the protocol error §8.4 makes it. Priorities (RFC 7540 §5.3) are read and ignored.

const std = @import("std");
const frame = @import("frame.zig");
const hpack = @import("hpack.zig");
const fields_mod = @import("fields.zig");

const Allocator = std.mem.Allocator;
const Field = hpack.Field;
const ErrorCode = frame.ErrorCode;
const flag = frame.flag;

pub const Role = enum { client, server };

/// Milliseconds that never go back. Only used to refill the rate limits.
pub const Clock = struct {
    context: ?*anyopaque = null,
    nowFn: *const fn (?*anyopaque) u64,

    pub fn nowMs(c: Clock) u64 {
        return c.nowFn(c.context);
    }
};

/// `burst` at once, then `per_second`.
pub const Rate = struct { burst: u32, per_second: u32 };

pub const Config = struct {
    // Told to the peer in SETTINGS.

    /// Streams the peer may have open. A client's peer may open none whatever this says.
    max_concurrent_streams: u32 = 100,
    /// Octets of DATA the peer may send on a stream before we release some.
    stream_window: u31 = 65535,
    /// The same for the whole connection; below 65535 it counts as 65535 (§6.9.2).
    connection_window: u31 = 1 << 20,
    /// The largest frame payload accepted: 16384 to 16777215. One buffer of this size is kept.
    max_frame_size: u24 = frame.min_max_frame_size,
    /// The peer's compression table, held here.
    header_table_size: u32 = hpack.default_table_size,
    /// Largest header list, counted as §6.5.2 does. A larger request is answered 431 by the
    /// server driver; anything else larger resets its stream.
    max_header_list_size: u32 = 32768,

    // Ours alone.

    /// Largest compressed header block, all its frames together (CONTINUATION flood).
    max_header_block: u32 = 32768,
    /// CONTINUATION frames in one header block, whatever their size.
    max_continuations: u32 = 8,
    /// The most memory our own compression table uses, however much the peer offers.
    encoder_table_size: u32 = hpack.default_table_size,
    /// `sendData` takes nothing more while this many octets wait to be sent.
    max_output: usize = 65536,
    /// Replies (SETTINGS and PING acknowledgements, RST_STREAM, …) the peer may leave unread.
    max_queued_replies: u32 = 1000,
    /// Streams ended by RST_STREAM, whoever sends it: rapid reset (CVE-2023-44487) and its
    /// variant that makes the server do the resetting (CVE-2025-8671). Server only.
    resets: Rate = .{ .burst = 200, .per_second = 33 },
    /// Frames that carry nothing: PING, SETTINGS, PRIORITY, empty DATA, unknown types, 1xx
    /// responses, header lists over `max_header_list_size`, and WINDOW_UPDATE beyond two for each DATA frame we sent.
    overhead: Rate = .{ .burst = 1000, .per_second = 200 },
};

pub const Event = union(enum) {
    /// Server: a valid request head. Field slices live until the next `receive`.
    request: struct { stream: u31, head: fields_mod.Request, fields: []const Field, end_stream: bool },
    /// Server: a request whose header list is over the limit. Its fields are not given: a cut
    /// list must not be acted on. Answer 431 or reset.
    request_too_large: struct { stream: u31, end_stream: bool },
    /// Client: a final response.
    response: struct { stream: u31, head: fields_mod.Response, fields: []const Field, end_stream: bool },
    /// Client: a 1xx response; the final one is still to come.
    informational: struct { stream: u31, head: fields_mod.Response, fields: []const Field },
    /// The peer's last word on the stream.
    trailers: struct { stream: u31, fields: []const Field },
    /// Every octet must be given back with `release` for more to arrive.
    data: struct { stream: u31, bytes: []const u8, end_stream: bool },
    /// The stream is over, with no answer to come. `by_peer` false: the peer broke a rule on it
    /// and we reset it.
    reset: struct { stream: u31, code: ErrorCode, by_peer: bool },
    /// There may be more room to send, on this stream or (0) on all.
    window: u31,
    settings,
    pong: [8]u8,
    /// No new streams. Ours above `last_stream` were not processed, are gone, and can be
    /// retried elsewhere (§6.8).
    goaway: struct { last_stream: u31, code: ErrorCode, debug: []const u8 },
    /// The peer broke the connection's rules. GOAWAY is in the output: send that, then close.
    failed: struct { code: ErrorCode, reason: []const u8 },
};

pub const Received = struct {
    /// Octets of the input used. Call again with the rest, also when `event` is null and any
    /// are left.
    consumed: usize,
    event: ?Event,
};

pub const SendError = error{
    OutOfMemory,
    /// The connection failed, or never started.
    ConnectionClosed,
    /// No such stream: never opened, finished, or reset.
    StreamClosed,
    /// Head already sent, or data before a head, or the like.
    WrongState,
    /// The list would be malformed (fields.zig), or its framing contradicts the call.
    InvalidFields,
    /// Over the peer's SETTINGS_MAX_HEADER_LIST_SIZE.
    HeaderListTooLarge,
};

pub const OpenError = SendError || error{
    /// The peer's SETTINGS_MAX_CONCURRENT_STREAMS, or our own room, is used up. Try later.
    TooManyStreams,
    /// GOAWAY was sent or received, or stream numbers ran out: use a new connection.
    GoingAway,
};

const Stream = struct {
    id: u31,
    /// The peer may still send.
    recv_open: bool = true,
    /// We may still send.
    send_open: bool = true,
    /// Final head sent / received.
    head_sent: bool = false,
    head_received: bool = false,
    /// Can go below 0 when the peer lowers its initial window (§6.9.2).
    send_window: i64,
    recv_window: i64,
    /// Released by the application, not yet announced.
    unannounced: u32 = 0,
    expected: ?u64 = null,
    received: u64 = 0,
    /// HEAD was asked, so Content-Length describes a body that does not come.
    head_method: bool = false,
    /// No content may come at all.
    no_content: bool = false,
};

/// Why a stream is closed decides what a late frame on it means (§5.1).
const Closed = struct {
    id: u31 = 0,
    how: enum { ended, reset_by_us, reset_by_peer } = .ended,
};

const Bucket = struct {
    /// Thousandths of a frame.
    level: u64,
    rate: Rate,
    last_ms: u64,

    fn init(rate: Rate, now: u64) Bucket {
        return .{ .level = @as(u64, rate.burst) * 1000, .rate = rate, .last_ms = now };
    }

    fn take(b: *Bucket, now: u64) bool {
        const passed = now -| b.last_ms;
        b.last_ms = @max(now, b.last_ms);
        b.level = @min(b.level +| passed *| b.rate.per_second, @as(u64, b.rate.burst) * 1000);
        if (b.level < 1000) return false;
        b.level -= 1000;
        return true;
    }
};

const closed_memory = 256;

pub const Connection = struct {
    gpa: Allocator,
    role: Role,
    config: Config,
    clock: Clock,

    // Input.
    preface_left: []const u8,
    first_frame_seen: bool = false,
    head: [frame.header_len]u8 = undefined,
    head_len: usize = 0,
    current: ?frame.Header = null,
    payload: []u8,
    payload_len: usize = 0,
    block: []u8,
    block_len: usize = 0,
    /// A header block without END_HEADERS so far.
    pending_block: ?struct { stream: u31, end_stream: bool, continuations: u32, self_dependent: bool } = null,
    decoder: hpack.Decoder,
    list: hpack.FieldList,

    // Streams: `ids[0..count]` beside `streams[0..count]`.
    ids: []u31,
    streams: []Stream,
    count: usize = 0,
    closed: [closed_memory]Closed = @splat(.{}),
    closed_next: usize = 0,
    /// Highest number the peer / we have opened.
    last_peer: u31 = 0,
    last_ours: u31 = 0,

    // Flow control for the connection.
    send_window: i64 = frame.default_window,
    recv_window: i64 = frame.default_window,
    unannounced: u32 = 0,
    /// Given to the application and not released.
    held: u64 = 0,

    // Settings.
    settings_acked: bool = false,
    peer_initial_window: u32 = frame.default_window,
    peer_max_frame: u32 = frame.min_max_frame_size,
    /// Until the peer says otherwise there is no limit (§6.5.2); 100 is what it recommends as
    /// the least and what others assume.
    peer_max_streams: u32 = 100,
    peer_max_list: u32 = std.math.maxInt(u32),
    encoder: hpack.Encoder,

    // Output.
    out: std.ArrayList(u8) = .empty,
    out_start: usize = 0,
    /// Octets ever queued / ever sent, to know when counted replies have left.
    queued_total: u64 = 0,
    sent_total: u64 = 0,
    replies: u32 = 0,
    replies_mark: u64 = 0,

    // Rates.
    resets: Bucket,
    overhead: Bucket,
    window_credit: u32 = 0,

    goaway_sent: ?u31 = null,
    goaway_received: bool = false,
    dead: bool = false,

    /// Queues the preface and SETTINGS. All of a connection's memory but its output buffer is
    /// allocated here.
    pub fn init(gpa: Allocator, role: Role, config: Config, clock: Clock) Allocator.Error!Connection {
        var cfg = config;
        cfg.max_frame_size = @max(cfg.max_frame_size, frame.min_max_frame_size);
        cfg.connection_window = @max(cfg.connection_window, frame.default_window);

        const payload = try gpa.alloc(u8, cfg.max_frame_size);
        errdefer gpa.free(payload);
        const block = try gpa.alloc(u8, cfg.max_header_block);
        errdefer gpa.free(block);
        // The peer's encoder starts at 4096 whatever we say, until it reads our SETTINGS.
        var decoder = try hpack.Decoder.init(gpa, @max(cfg.header_table_size, hpack.default_table_size));
        errdefer decoder.deinit(gpa);
        var list = try hpack.FieldList.init(gpa, cfg.max_header_list_size);
        errdefer list.deinit(gpa);
        var encoder = try hpack.Encoder.init(gpa, cfg.encoder_table_size);
        errdefer encoder.deinit(gpa);
        const ids = try gpa.alloc(u31, cfg.max_concurrent_streams);
        errdefer gpa.free(ids);
        const streams = try gpa.alloc(Stream, cfg.max_concurrent_streams);
        errdefer gpa.free(streams);

        const now = clock.nowMs();
        var c: Connection = .{
            .gpa = gpa,
            .role = role,
            .config = cfg,
            .clock = clock,
            .preface_left = if (role == .server) frame.client_preface else "",
            .payload = payload,
            .block = block,
            .decoder = decoder,
            .list = list,
            .ids = ids,
            .streams = streams,
            .encoder = encoder,
            .resets = .init(cfg.resets, now),
            .overhead = .init(cfg.overhead, now),
        };
        errdefer c.out.deinit(gpa);
        if (role == .client) try c.queue(frame.client_preface);
        try c.queueSettings();
        if (cfg.connection_window > frame.default_window) {
            const more = cfg.connection_window - frame.default_window;
            try c.queueWord(.window_update, 0, more);
            c.recv_window += more;
        }
        return c;
    }

    pub fn deinit(c: *Connection) void {
        c.out.deinit(c.gpa);
        c.gpa.free(c.streams);
        c.gpa.free(c.ids);
        c.encoder.deinit(c.gpa);
        c.list.deinit(c.gpa);
        c.decoder.deinit(c.gpa);
        c.gpa.free(c.block);
        c.gpa.free(c.payload);
        c.* = undefined;
    }

    // ---- output ----

    /// Octets for the peer. Valid until the next call that queues something.
    pub fn pendingOutput(c: *const Connection) []const u8 {
        return c.out.items[c.out_start..];
    }

    /// The first `n` octets of `pendingOutput` were sent.
    pub fn outputSent(c: *Connection, n: usize) void {
        std.debug.assert(n <= c.out.items.len - c.out_start);
        c.out_start += n;
        c.sent_total += n;
        if (c.out_start == c.out.items.len) {
            c.out.clearRetainingCapacity();
            c.out_start = 0;
        }
    }

    fn reserve(c: *Connection, n: usize) Allocator.Error!void {
        if (c.out.capacity - c.out.items.len < n and c.out_start > 0) {
            const live = c.out.items[c.out_start..];
            @memmove(c.out.items[0..live.len], live);
            c.out.shrinkRetainingCapacity(live.len);
            c.out_start = 0;
        }
        try c.out.ensureUnusedCapacity(c.gpa, n);
    }

    fn queue(c: *Connection, bytes: []const u8) Allocator.Error!void {
        try c.reserve(bytes.len);
        try c.out.appendSlice(c.gpa, bytes);
        c.queued_total += bytes.len;
    }

    fn queueFrame(c: *Connection, kind: frame.Type, flags: u8, stream: u31, payload: []const u8) Allocator.Error!void {
        const length = std.math.cast(u24, payload.len) orelse return error.OutOfMemory;
        try c.reserve(frame.header_len + payload.len);
        try c.queue(&(frame.Header{ .length = length, .type = kind, .flags = flags, .stream = stream }).write());
        try c.queue(payload);
    }

    /// RST_STREAM and WINDOW_UPDATE: one 32-bit word.
    fn queueWord(c: *Connection, kind: frame.Type, stream: u31, word: u32) Allocator.Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, word, .big);
        try c.queueFrame(kind, 0, stream, &b);
    }

    fn queueSettings(c: *Connection) Allocator.Error!void {
        var buf: [6 * 6]u8 = undefined;
        var n: usize = 0;
        const all = [_]struct { frame.Setting, u32 }{
            .{ .header_table_size, c.config.header_table_size },
            .{ .enable_push, 0 },
            .{ .max_concurrent_streams, if (c.role == .server) c.config.max_concurrent_streams else 0 },
            .{ .initial_window_size, c.config.stream_window },
            .{ .max_frame_size, c.config.max_frame_size },
            .{ .max_header_list_size, c.config.max_header_list_size },
        };
        for (all) |s| {
            if (s[0] == .enable_push and c.role == .server) continue;
            std.mem.writeInt(u16, buf[n..][0..2], @backingInt(s[0]), .big);
            std.mem.writeInt(u32, buf[n + 2 ..][0..4], s[1], .big);
            n += 6;
        }
        try c.queueFrame(.settings, 0, 0, buf[0..n]);
    }

    fn queueGoaway(c: *Connection, last: u31, code: ErrorCode, debug: []const u8) Allocator.Error!void {
        var buf: [8 + 128]u8 = undefined;
        const d = debug[0..@min(debug.len, 128)];
        std.mem.writeInt(u32, buf[0..4], last, .big);
        std.mem.writeInt(u32, buf[4..8], @backingInt(code), .big);
        @memcpy(buf[8..][0..d.len], d);
        try c.queueFrame(.goaway, 0, 0, buf[0 .. 8 + d.len]);
    }

    /// Count a frame the peer made us queue. False: it has left too many of them unread.
    fn replyAllowed(c: *Connection) bool {
        if (c.sent_total >= c.replies_mark) {
            c.replies = 0;
            c.replies_mark = c.queued_total;
        }
        c.replies += 1;
        return c.replies <= c.config.max_queued_replies;
    }

    // ---- input ----

    /// Take octets from the peer, up to and including one event. Out of memory leaves the
    /// connection unusable: drop it.
    pub fn receive(c: *Connection, input: []const u8) Allocator.Error!Received {
        var pos: usize = 0;
        while (pos < input.len) {
            if (c.dead) return .{ .consumed = input.len, .event = null };
            const rest = input[pos..];
            if (c.preface_left.len > 0) {
                const n = @min(rest.len, c.preface_left.len);
                if (!std.mem.eql(u8, rest[0..n], c.preface_left[0..n])) {
                    return .{ .consumed = input.len, .event = try c.fail(.protocol_error, "not an HTTP/2 client preface") };
                }
                c.preface_left = c.preface_left[n..];
                pos += n;
                continue;
            }
            const h = c.current orelse {
                const n = @min(rest.len, frame.header_len - c.head_len);
                @memcpy(c.head[c.head_len..][0..n], rest[0..n]);
                c.head_len += n;
                pos += n;
                if (c.head_len < frame.header_len) break;
                c.head_len = 0;
                const h: frame.Header = .read(&c.head);
                if (try c.checkHeader(h)) |e| return .{ .consumed = pos, .event = e };
                c.current = h;
                c.payload_len = 0;
                if (h.length == 0) {
                    c.current = null;
                    if (try c.frameIn(h, "")) |e| return .{ .consumed = pos, .event = e };
                }
                continue;
            };
            // A frame that is all there is used where it lies.
            if (c.payload_len == 0 and rest.len >= h.length) {
                c.current = null;
                pos += h.length;
                if (try c.frameIn(h, rest[0..h.length])) |e| return .{ .consumed = pos, .event = e };
                continue;
            }
            const n = @min(rest.len, h.length - c.payload_len);
            @memcpy(c.payload[c.payload_len..][0..n], rest[0..n]);
            c.payload_len += n;
            pos += n;
            if (c.payload_len < h.length) break;
            c.current = null;
            if (try c.frameIn(h, c.payload[0..h.length])) |e| return .{ .consumed = pos, .event = e };
        }
        return .{ .consumed = pos, .event = null };
    }

    /// What can be refused before the payload is stored.
    fn checkHeader(c: *Connection, h: frame.Header) Allocator.Error!?Event {
        if (!c.first_frame_seen) {
            // §3.4: SETTINGS, not an acknowledgement, comes first.
            if (h.type != .settings or h.has(flag.ack)) return try c.fail(.protocol_error, "first frame is not SETTINGS");
            c.first_frame_seen = true;
        }
        if (h.length > c.config.max_frame_size) return try c.fail(.frame_size_error, "frame over SETTINGS_MAX_FRAME_SIZE");
        if (c.pending_block) |*p| {
            // §6.10: nothing may come between the frames of a header block.
            if (h.type != .continuation or h.stream != p.stream) return try c.fail(.protocol_error, "header block interrupted");
            p.continuations += 1;
            if (p.continuations > c.config.max_continuations) return try c.fail(.enhance_your_calm, "too many CONTINUATION frames");
        } else if (h.type == .continuation) return try c.fail(.protocol_error, "CONTINUATION without HEADERS");
        return null;
    }

    /// A connection error (§5.4.1).
    fn fail(c: *Connection, code: ErrorCode, reason: []const u8) Allocator.Error!Event {
        c.dead = true;
        c.count = 0;
        try c.queueGoaway(c.goaway_sent orelse c.last_peer, code, reason);
        return .{ .failed = .{ .code = code, .reason = reason } };
    }

    fn overheadFrame(c: *Connection) Allocator.Error!?Event {
        if (c.overhead.take(c.clock.nowMs())) return null;
        return try c.fail(.enhance_your_calm, "too many frames that carry nothing");
    }

    fn frameIn(c: *Connection, h: frame.Header, payload: []const u8) Allocator.Error!?Event {
        const parsed = frame.parse(h, payload) catch |e| {
            const code: ErrorCode = switch (e) {
                error.FrameSize => .frame_size_error,
                error.Protocol, error.ZeroIncrement => .protocol_error,
            };
            // §6.3, §6.9: these two are about the stream alone.
            const stream_only = (e == error.FrameSize and h.type == .priority) or
                (e == error.ZeroIncrement and h.stream != 0);
            if (!stream_only) return try c.fail(code, "malformed frame");
            // RST_STREAM may not be sent for an idle or closed stream (§5.1), and any stream
            // error may be made a connection error (§5.4.1).
            if (c.find(h.stream) == null) return try c.fail(code, "malformed frame on a stream that is not open");
            return try c.streamError(h.stream, code, true);
        };
        switch (parsed) {
            .data => |d| return c.dataIn(h, d.data),
            .headers => |x| {
                const self_dependent = if (x.priority) |p| p.depends_on == h.stream else false;
                if (h.has(flag.end_headers)) return c.blockIn(h.stream, h.has(flag.end_stream), self_dependent, x.block);
                c.block_len = 0;
                c.pending_block = .{ .stream = h.stream, .end_stream = h.has(flag.end_stream), .continuations = 0, .self_dependent = self_dependent };
                return c.fragmentIn(x.block);
            },
            .continuation => |fragment| {
                if (try c.fragmentIn(fragment)) |e| return e;
                if (!h.has(flag.end_headers)) return null;
                const p = c.pending_block orelse return null;
                c.pending_block = null;
                return c.blockIn(p.stream, p.end_stream, p.self_dependent, c.block[0..c.block_len]);
            },
            .priority => |p| {
                if (try c.overheadFrame()) |e| return e;
                if (p.depends_on != h.stream) return null;
                if (c.isIdle(h.stream)) return try c.fail(.protocol_error, "stream depends on itself");
                if (c.find(h.stream) == null) return null;
                return try c.streamError(h.stream, .protocol_error, true);
            },
            .rst_stream => |code| {
                if (c.isIdle(h.stream)) return try c.fail(.protocol_error, "RST_STREAM on an idle stream");
                if (c.find(h.stream) == null) return c.overheadFrame();
                c.remove(h.stream, .reset_by_peer);
                if (try c.resetTaken()) |e| return e;
                return .{ .reset = .{ .stream = h.stream, .code = code, .by_peer = true } };
            },
            .settings => |records| return c.settingsIn(h.has(flag.ack), records),
            .push_promise => return try c.fail(.protocol_error, "PUSH_PROMISE, and push is off"),
            .ping => |octets| {
                if (try c.overheadFrame()) |e| return e;
                if (h.has(flag.ack)) return .{ .pong = octets.* };
                if (!c.replyAllowed()) return try c.fail(.enhance_your_calm, "replies left unread");
                try c.queueFrame(.ping, flag.ack, 0, octets);
                return null;
            },
            .goaway => |g| {
                if (try c.overheadFrame()) |e| return e;
                c.goaway_received = true;
                if (c.role == .client) {
                    var i: usize = 0;
                    while (i < c.count) {
                        if (c.ids[i] > g.last_stream) c.remove(c.ids[i], .reset_by_us) else i += 1;
                    }
                }
                return .{ .goaway = .{ .last_stream = g.last_stream, .code = g.code, .debug = g.debug } };
            },
            .window_update => |n| return c.windowIn(h.stream, n),
            .unknown => return c.overheadFrame(),
        }
    }

    fn fragmentIn(c: *Connection, fragment: []const u8) Allocator.Error!?Event {
        if (fragment.len > c.block.len - c.block_len) return try c.fail(.enhance_your_calm, "header block too large");
        @memcpy(c.block[c.block_len..][0..fragment.len], fragment);
        c.block_len += fragment.len;
        return null;
    }

    // ---- streams ----

    fn find(c: *Connection, id: u31) ?*Stream {
        const i = std.mem.indexOfScalar(u31, c.ids[0..c.count], id) orelse return null;
        return &c.streams[i];
    }

    fn add(c: *Connection, id: u31) *Stream {
        c.ids[c.count] = id;
        c.streams[c.count] = .{ .id = id, .send_window = c.peer_initial_window, .recv_window = c.streamWindow() };
        c.count += 1;
        return &c.streams[c.count - 1];
    }

    fn remove(c: *Connection, id: u31, how: @FieldType(Closed, "how")) void {
        const i = std.mem.indexOfScalar(u31, c.ids[0..c.count], id) orelse return;
        c.count -= 1;
        c.ids[i] = c.ids[c.count];
        c.streams[i] = c.streams[c.count];
        c.remember(id, how);
    }

    fn remember(c: *Connection, id: u31, how: @FieldType(Closed, "how")) void {
        c.closed[c.closed_next] = .{ .id = id, .how = how };
        c.closed_next = (c.closed_next + 1) % closed_memory;
    }

    fn howClosed(c: *const Connection, id: u31) ?@FieldType(Closed, "how") {
        for (c.closed) |x| if (x.id == id) return x.how;
        return null;
    }

    fn isPeers(c: *const Connection, id: u31) bool {
        return (id % 2 == 1) == (c.role == .server);
    }

    fn isIdle(c: *const Connection, id: u31) bool {
        return id > if (c.isPeers(id)) c.last_peer else c.last_ours;
    }

    /// Streams the peer opened after our GOAWAY are not looked at (§6.8).
    fn isIgnored(c: *const Connection, id: u31) bool {
        return c.isPeers(id) and id > (c.goaway_sent orelse return false);
    }

    /// The peer uses 65535 until it has read our SETTINGS; its acknowledgement says when.
    fn streamWindow(c: *const Connection) u31 {
        return if (c.settings_acked) c.config.stream_window else frame.default_window;
    }

    fn resetTaken(c: *Connection) Allocator.Error!?Event {
        if (c.role == .client or c.resets.take(c.clock.nowMs())) return null;
        return try c.fail(.enhance_your_calm, "too many streams reset");
    }

    /// A stream error (§5.4.2): RST_STREAM and the stream is gone. `known`: the application
    /// has heard of it and must hear this.
    fn streamError(c: *Connection, id: u31, code: ErrorCode, known: bool) Allocator.Error!?Event {
        if (!c.replyAllowed()) return try c.fail(.enhance_your_calm, "replies left unread");
        try c.queueWord(.rst_stream, id, @backingInt(code));
        if (c.find(id) != null) c.remove(id, .reset_by_us) else if (c.howClosed(id) == null) c.remember(id, .reset_by_us);
        if (try c.resetTaken()) |e| return e;
        return if (known) .{ .reset = .{ .stream = id, .code = code, .by_peer = false } } else null;
    }

    fn endReceive(c: *Connection, s: *Stream) void {
        s.recv_open = false;
        if (!s.send_open) c.remove(s.id, .ended);
    }

    fn endSend(c: *Connection, s: *Stream) void {
        s.send_open = false;
        if (!s.recv_open) c.remove(s.id, .ended);
    }

    // ---- HEADERS ----

    /// A whole header block. It is always decoded, whatever becomes of the stream: the
    /// compression state belongs to the connection (§4.3).
    fn blockIn(c: *Connection, id: u31, end: bool, self_dependent: bool, block: []const u8) Allocator.Error!?Event {
        if (block.len > c.config.max_header_block) return try c.fail(.enhance_your_calm, "header block too large");
        c.decoder.decode(block, &c.list) catch |e| return switch (e) {
            error.TooManyInsertions => try c.fail(.enhance_your_calm, "header block costs too much to decode"),
            else => try c.fail(.compression_error, "header block does not decode"),
        };
        if (c.list.too_large) if (try c.overheadFrame()) |e| return e;
        if (c.isIgnored(id)) {
            c.last_peer = @max(c.last_peer, id); // no longer idle
            return null;
        }
        if (c.find(id)) |s| {
            if (!s.recv_open) return try c.streamError(id, .stream_closed, true);
            if (self_dependent) return try c.streamError(id, .protocol_error, true);
            if (c.role == .client and !s.head_received) return c.responseIn(s, end);
            return c.trailersIn(s, end);
        }
        if (!c.isIdle(id)) return switch (c.howClosed(id) orelse
            // §5.1.1: numbers only go up; one that was passed over is closed.
            return try c.fail(.protocol_error, "stream number not increasing")) {
            .reset_by_us => null,
            .reset_by_peer => try c.streamError(id, .stream_closed, false),
            .ended => try c.fail(.stream_closed, "HEADERS on a finished stream"),
        };
        if (c.role == .client) return try c.fail(.protocol_error, "HEADERS on a stream we did not open");
        if (!c.isPeers(id)) return try c.fail(.protocol_error, "client opened an even stream");
        c.last_peer = id;
        if (c.count >= c.config.max_concurrent_streams) return try c.streamError(id, .refused_stream, false);
        if (self_dependent) return try c.streamError(id, .protocol_error, false);
        if (c.list.too_large) {
            const s = c.add(id);
            s.head_received = true;
            // Its Content-Length was not checked, so its content is not either.
            if (end) c.endReceive(s);
            return .{ .request_too_large = .{ .stream = id, .end_stream = end } };
        }
        const head = fields_mod.request(c.list.fields()) catch return try c.streamError(id, .protocol_error, false);
        if (end and (head.content_length orelse 0) != 0) return try c.streamError(id, .protocol_error, false);
        const s = c.add(id);
        s.head_received = true;
        s.expected = head.content_length;
        if (end) c.endReceive(s);
        return .{ .request = .{ .stream = id, .head = head, .fields = c.list.fields(), .end_stream = end } };
    }

    fn responseIn(c: *Connection, s: *Stream, end: bool) Allocator.Error!?Event {
        const id = s.id;
        if (c.list.too_large) return try c.streamError(id, .enhance_your_calm, true);
        const head = fields_mod.response(c.list.fields()) catch return try c.streamError(id, .protocol_error, true);
        if (head.isInformational()) {
            // §8.1: a 1xx is never the end.
            if (end) return try c.streamError(id, .protocol_error, true);
            if (try c.overheadFrame()) |e| return e;
            return .{ .informational = .{ .stream = id, .head = head, .fields = c.list.fields() } };
        }
        s.head_received = true;
        s.no_content = s.head_method or head.status == 204 or head.status == 304;
        if (!s.no_content) s.expected = head.content_length;
        if (end) {
            if ((s.expected orelse 0) != 0) return try c.streamError(id, .protocol_error, true);
            c.endReceive(s);
        }
        return .{ .response = .{ .stream = id, .head = head, .fields = c.list.fields(), .end_stream = end } };
    }

    fn trailersIn(c: *Connection, s: *Stream, end: bool) Allocator.Error!?Event {
        const id = s.id;
        // §8.1: a second header block ends the message.
        if (!end) return try c.streamError(id, .protocol_error, true);
        if (c.list.too_large) return try c.streamError(id, .enhance_your_calm, true);
        fields_mod.trailers(c.list.fields()) catch return try c.streamError(id, .protocol_error, true);
        if (s.expected) |n| if (n != s.received) return try c.streamError(id, .protocol_error, true);
        c.endReceive(s);
        return .{ .trailers = .{ .stream = id, .fields = c.list.fields() } };
    }

    // ---- DATA and windows ----

    fn dataIn(c: *Connection, h: frame.Header, data: []const u8) Allocator.Error!?Event {
        const id = h.stream;
        // Padding counts (§6.1), and so do frames on streams that are gone (§6.9).
        if (h.length > c.recv_window) return try c.fail(.flow_control_error, "DATA past the connection window");
        if (c.isIdle(id)) return try c.fail(.protocol_error, "DATA on an idle stream");
        c.recv_window -= h.length;
        const end = h.has(flag.end_stream);
        if (data.len == 0 and !end) if (try c.overheadFrame()) |e| return e;
        const s = c.find(id) orelse {
            try c.giveBack(h.length);
            if (c.isIgnored(id)) return null;
            return switch (c.howClosed(id) orelse .ended) {
                .reset_by_us => null,
                .reset_by_peer => try c.streamError(id, .stream_closed, false),
                .ended => try c.fail(.stream_closed, "DATA on a finished stream"),
            };
        };
        const problem: ?ErrorCode = if (!s.recv_open)
            .stream_closed
        else if (!s.head_received)
            .protocol_error
        else if (h.length > s.recv_window)
            .flow_control_error
        else if (s.no_content and data.len > 0)
            .protocol_error
        else if (s.expected) |n| blk: { // §8.1.1
            const total = s.received + data.len;
            break :blk if (total > n or (end and total != n)) .protocol_error else null;
        } else null;
        if (problem) |code| {
            try c.giveBack(h.length);
            return try c.streamError(id, code, true);
        }
        s.recv_window -= h.length;
        s.received += data.len;
        c.held += data.len;
        const padding: u32 = @intCast(h.length - data.len);
        try c.giveBack(padding);
        if (end) c.endReceive(s) else try c.giveBackStream(s, padding);
        if (data.len == 0 and !end) return null;
        return .{ .data = .{ .stream = id, .bytes = data, .end_stream = end } };
    }

    /// The application is done with `n` octets of a stream's DATA: let the peer send as many
    /// again. Also right for a stream that is over.
    pub fn release(c: *Connection, id: u31, n: usize) Allocator.Error!void {
        if (c.dead) return;
        const amount: u32 = @intCast(@min(n, c.held, std.math.maxInt(u31)));
        c.held -= amount;
        try c.giveBack(amount);
        if (c.find(id)) |s| if (s.recv_open) try c.giveBackStream(s, amount);
    }

    /// Announced in lots of half a window, so small reads do not make a frame each.
    fn giveBack(c: *Connection, n: u32) Allocator.Error!void {
        c.unannounced += n;
        if (c.unannounced == 0 or c.unannounced < c.config.connection_window / 2) return;
        try c.queueWord(.window_update, 0, c.unannounced);
        c.recv_window += c.unannounced;
        c.unannounced = 0;
    }

    fn giveBackStream(c: *Connection, s: *Stream, n: u32) Allocator.Error!void {
        s.unannounced += n;
        if (s.unannounced == 0 or s.unannounced < c.streamWindow() / 2) return;
        try c.queueWord(.window_update, s.id, s.unannounced);
        s.recv_window += s.unannounced;
        s.unannounced = 0;
    }

    fn windowIn(c: *Connection, id: u31, n: u31) Allocator.Error!?Event {
        if (c.window_credit > 0) c.window_credit -= 1 else if (try c.overheadFrame()) |e| return e;
        if (id == 0) {
            c.send_window += n;
            if (c.send_window > frame.max_window) return try c.fail(.flow_control_error, "connection window over 2^31-1");
            return .{ .window = 0 };
        }
        if (c.isIdle(id)) return try c.fail(.protocol_error, "WINDOW_UPDATE on an idle stream");
        const s = c.find(id) orelse return null;
        s.send_window += n;
        if (s.send_window > frame.max_window) return try c.streamError(id, .flow_control_error, true);
        return .{ .window = id };
    }

    fn settingsIn(c: *Connection, ack: bool, records: []const u8) Allocator.Error!?Event {
        if (try c.overheadFrame()) |e| return e;
        if (ack) {
            if (c.settings_acked) return null;
            c.settings_acked = true;
            c.decoder.setLimit(c.config.header_table_size);
            const change = @as(i64, c.config.stream_window) - frame.default_window;
            for (c.streams[0..c.count]) |*s| {
                s.recv_window += change;
                // With a smaller window, what was too little to announce may be all of it.
                if (s.recv_open) try c.giveBackStream(s, 0);
            }
            return null;
        }
        var it: frame.SettingIterator = .{ .rest = records };
        var window = c.peer_initial_window;
        while (it.next()) |s| switch (s.id) {
            .header_table_size => c.encoder.setLimit(s.value),
            .enable_push => if (s.value > 1 or (s.value == 1 and c.role == .client))
                return try c.fail(.protocol_error, "bad SETTINGS_ENABLE_PUSH"),
            .max_concurrent_streams => c.peer_max_streams = s.value,
            .initial_window_size => {
                if (s.value > frame.max_window) return try c.fail(.flow_control_error, "SETTINGS_INITIAL_WINDOW_SIZE over 2^31-1");
                window = s.value;
            },
            .max_frame_size => {
                if (s.value < frame.min_max_frame_size or s.value > frame.max_max_frame_size)
                    return try c.fail(.protocol_error, "bad SETTINGS_MAX_FRAME_SIZE");
                c.peer_max_frame = s.value;
            },
            .max_header_list_size => c.peer_max_list = s.value,
            _ => {},
        };
        // §6.9.2: open streams change by the difference.
        const change = @as(i64, window) - c.peer_initial_window;
        c.peer_initial_window = window;
        for (c.streams[0..c.count]) |*s| {
            s.send_window += change;
            if (s.send_window > frame.max_window) return try c.fail(.flow_control_error, "stream window over 2^31-1");
        }
        if (!c.replyAllowed()) return try c.fail(.enhance_your_calm, "replies left unread");
        try c.queueFrame(.settings, flag.ack, 0, "");
        return .settings;
    }

    // ---- sending ----

    /// Client: open a stream with a request head.
    pub fn open(c: *Connection, list: []const Field, end_stream: bool) OpenError!u31 {
        std.debug.assert(c.role == .client);
        if (c.dead) return error.ConnectionClosed;
        if (c.goaway_received or c.goaway_sent != null) return error.GoingAway;
        const head = fields_mod.request(list) catch return error.InvalidFields;
        if (end_stream and (head.content_length orelse 0) != 0) return error.InvalidFields;
        if (c.count >= @min(c.peer_max_streams, c.config.max_concurrent_streams)) return error.TooManyStreams;
        const id = if (c.last_ours == 0) 1 else std.math.add(u31, c.last_ours, 2) catch return error.GoingAway;
        try c.queueBlock(id, list, end_stream);
        c.last_ours = id;
        const s = c.add(id);
        s.head_sent = true;
        s.head_method = head.isHead();
        if (end_stream) c.endSend(s);
        return id;
    }

    /// Server: send a response head; any number of 1xx, then one final.
    pub fn respond(c: *Connection, id: u31, list: []const Field, end_stream: bool) SendError!void {
        std.debug.assert(c.role == .server);
        const s = try c.sendable(id);
        if (s.head_sent) return error.WrongState;
        const head = fields_mod.response(list) catch return error.InvalidFields;
        if (head.isInformational() and end_stream) return error.InvalidFields;
        try c.queueBlock(id, list, end_stream);
        if (head.isInformational()) return;
        s.head_sent = true;
        if (end_stream) c.endSend(s);
    }

    /// Fields after the content; ends our side of the stream.
    pub fn sendTrailers(c: *Connection, id: u31, list: []const Field) SendError!void {
        const s = try c.sendable(id);
        if (!s.head_sent) return error.WrongState;
        fields_mod.trailers(list) catch return error.InvalidFields;
        try c.queueBlock(id, list, true);
        c.endSend(s);
    }

    /// Queue as much of `bytes` as the windows and `max_output` allow and say how much that
    /// was. The stream ends only if `end_stream` and all of it went. When less went, try the
    /// rest after a `window` or `settings` event or when output has been sent.
    pub fn sendData(c: *Connection, id: u31, bytes: []const u8, end_stream: bool) SendError!usize {
        const s = try c.sendable(id);
        if (!s.head_sent) return error.WrongState;
        var pos: usize = 0;
        while (true) {
            const n = @min(bytes.len - pos, c.roomFor(s), c.peer_max_frame);
            const last = end_stream and pos + n == bytes.len;
            if (n == 0 and !last) return pos;
            try c.queueFrame(.data, if (last) flag.end_stream else 0, id, bytes[pos..][0..n]);
            s.send_window -= @intCast(n);
            c.send_window -= @intCast(n);
            c.window_credit = @min(c.window_credit + 2, 1 << 16);
            pos += n;
            if (last) {
                c.endSend(s);
                return pos;
            }
        }
    }

    /// Octets `sendData` would take now; 0 also for a stream that is not open to send.
    pub fn sendRoom(c: *Connection, id: u31) usize {
        if (c.dead) return 0;
        const s = c.find(id) orelse return 0;
        return if (s.send_open and s.head_sent) c.roomFor(s) else 0;
    }

    fn roomFor(c: *const Connection, s: *const Stream) usize {
        const window: usize = @intCast(@max(0, @min(s.send_window, c.send_window)));
        return @min(window, c.config.max_output -| (c.out.items.len - c.out_start));
    }

    fn sendable(c: *Connection, id: u31) error{ ConnectionClosed, StreamClosed }!*Stream {
        if (c.dead) return error.ConnectionClosed;
        const s = c.find(id) orelse return error.StreamClosed;
        return if (s.send_open) s else error.StreamClosed;
    }

    /// End a stream now. Nothing happens if it is over already.
    pub fn reset(c: *Connection, id: u31, code: ErrorCode) Allocator.Error!void {
        if (c.dead or c.find(id) == null) return;
        try c.queueWord(.rst_stream, id, @backingInt(code));
        c.remove(id, .reset_by_us);
    }

    pub fn ping(c: *Connection, octets: [8]u8) SendError!void {
        if (c.dead) return error.ConnectionClosed;
        try c.queueFrame(.ping, 0, 0, &octets);
    }

    /// Take no more streams; the ones open go on. When `streamCount` is 0 and the output is
    /// sent the connection can close. The peer may have sent requests that cross with this:
    /// they are ignored and it can retry them (§6.8).
    pub fn shutdown(c: *Connection) Allocator.Error!void {
        if (c.dead or c.goaway_sent != null) return;
        c.goaway_sent = c.last_peer;
        try c.queueGoaway(c.last_peer, .no_error, "");
    }

    pub fn streamCount(c: *const Connection) usize {
        return c.count;
    }

    /// HEADERS, then CONTINUATION as the peer's frame size needs.
    fn queueBlock(c: *Connection, id: u31, list: []const Field, end_stream: bool) SendError!void {
        var size: usize = 0;
        for (list) |f| size += f.name.len + f.value.len + hpack.entry_overhead;
        if (size > c.peer_max_list) return error.HeaderListTooLarge;
        // All the memory first: the encoder's table must not move for a block never sent.
        const bound = hpack.Encoder.maxEncodedLen(list);
        const buf = try c.gpa.alloc(u8, bound);
        defer c.gpa.free(buf);
        try c.reserve(bound + (bound / c.peer_max_frame + 1) * frame.header_len);
        const block = c.encoder.encode(list, buf) catch return error.OutOfMemory;
        var pos: usize = 0;
        var kind: frame.Type = .headers;
        while (true) {
            const n = @min(block.len - pos, c.peer_max_frame);
            const last = pos + n == block.len;
            var flags: u8 = if (last) flag.end_headers else 0;
            if (kind == .headers and end_stream) flags |= flag.end_stream;
            try c.queueFrame(kind, flags, id, block[pos..][0..n]);
            pos += n;
            if (last) return;
            kind = .continuation;
        }
    }
};
