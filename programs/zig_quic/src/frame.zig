//! QUIC frames (RFC 9000 section 19). `Iterator` walks a decrypted payload and refuses anything
//! malformed or not allowed in the packet type (section 12.4); slices point into the payload.
const std = @import("std");
const wire = @import("wire.zig");
const packet = @import("packet.zig");

pub const Error = error{ FrameEncodingError, ProtocolViolation };

/// MAX_STREAMS and STREAMS_BLOCKED above this would allow stream IDs no varint can hold.
pub const max_streams_limit: u64 = 1 << 60;

pub const EcnCounts = struct { ect0: u64, ect1: u64, ce: u64 };

/// An inclusive run of packet numbers.
pub const Range = struct { smallest: u64, largest: u64 };

pub const Ack = struct {
    largest: u64,
    /// As sent: the sender's ack_delay_exponent is not applied.
    delay: u64,
    first_range: u64,
    range_count: u64,
    /// Validated Gap and ACK Range Length pairs.
    ranges: []const u8,
    ecn: ?EcnCounts,

    /// The acknowledged ranges, largest first.
    pub fn iterator(a: *const Ack) RangeIterator {
        return .{
            .r = .init(a.ranges),
            .left = a.range_count,
            .next_range = .{ .smallest = a.largest - a.first_range, .largest = a.largest },
        };
    }
};

pub const RangeIterator = struct {
    r: wire.Reader,
    left: u64,
    next_range: ?Range,

    pub fn next(it: *RangeIterator) ?Range {
        const cur = it.next_range orelse return null;
        it.next_range = null;
        if (it.left > 0) {
            it.left -= 1;
            it.next_range = following(&it.r, cur.smallest) catch null;
        }
        return cur;
    }
};

/// The range after one that ends (downwards) at `smallest` (section 19.3.1).
fn following(r: *wire.Reader, smallest: u64) (Error || wire.ReadError)!Range {
    const gap = try r.varint();
    const len = try r.varint();
    if (smallest < gap + 2) return error.FrameEncodingError;
    const largest = smallest - gap - 2;
    if (len > largest) return error.FrameEncodingError;
    return .{ .smallest = largest - len, .largest = largest };
}

pub const Stream = struct { id: u64, offset: u64, fin: bool, data: []const u8 };

pub const NewConnectionId = struct {
    seq: u64,
    retire_prior_to: u64,
    cid: packet.ConnId,
    reset_token: [16]u8,
};

pub const Close = struct {
    code: u64,
    /// Set for a transport close (0x1c); null for an application close (0x1d).
    frame_type: ?u64,
    reason: []const u8,
};

pub const Frame = union(enum) {
    /// A run of this many PADDING bytes.
    padding: usize,
    ping,
    ack: Ack,
    reset_stream: struct { id: u64, code: u64, final_size: u64 },
    stop_sending: struct { id: u64, code: u64 },
    crypto: struct { offset: u64, data: []const u8 },
    new_token: []const u8,
    stream: Stream,
    max_data: u64,
    max_stream_data: struct { id: u64, max: u64 },
    max_streams_bidi: u64,
    max_streams_uni: u64,
    data_blocked: u64,
    stream_data_blocked: struct { id: u64, limit: u64 },
    streams_blocked_bidi: u64,
    streams_blocked_uni: u64,
    new_connection_id: NewConnectionId,
    retire_connection_id: u64,
    path_challenge: [8]u8,
    path_response: [8]u8,
    connection_close: Close,
    handshake_done,

    /// Everything except ACK, PADDING and CONNECTION_CLOSE (section 13.2).
    pub fn isAckEliciting(f: Frame) bool {
        return switch (f) {
            .padding, .ack, .connection_close => false,
            else => true,
        };
    }

    /// Frames that do not by themselves mean the peer moved to a new path (section 9.1).
    pub fn isProbing(f: Frame) bool {
        return switch (f) {
            .padding, .path_challenge, .path_response, .new_connection_id => true,
            else => false,
        };
    }

    /// The frame type as it appears in CONNECTION_CLOSE's Frame Type field.
    pub fn typeId(f: Frame) u64 {
        return switch (f) {
            .padding => 0x00,
            .ping => 0x01,
            .ack => |a| if (a.ecn != null) 0x03 else 0x02,
            .reset_stream => 0x04,
            .stop_sending => 0x05,
            .crypto => 0x06,
            .new_token => 0x07,
            .stream => 0x08,
            .max_data => 0x10,
            .max_stream_data => 0x11,
            .max_streams_bidi => 0x12,
            .max_streams_uni => 0x13,
            .data_blocked => 0x14,
            .stream_data_blocked => 0x15,
            .streams_blocked_bidi => 0x16,
            .streams_blocked_uni => 0x17,
            .new_connection_id => 0x18,
            .retire_connection_id => 0x19,
            .path_challenge => 0x1a,
            .path_response => 0x1b,
            .connection_close => |c| if (c.frame_type != null) 0x1c else 0x1d,
            .handshake_done => 0x1e,
        };
    }

    /// Table 3: Initial and Handshake packets carry only a few frame types.
    pub fn allowedIn(f: Frame, space: packet.Space) bool {
        if (space == .application) return true;
        return switch (f) {
            .padding, .ping, .ack, .crypto => true,
            .connection_close => |c| c.frame_type != null,
            else => false,
        };
    }
};

pub const Iterator = struct {
    r: wire.Reader,
    space: packet.Space,
    /// Type of the frame being read, for the Frame Type field of a CONNECTION_CLOSE.
    current_type: u64 = 0,

    pub fn init(payload: []const u8, space: packet.Space) Iterator {
        return .{ .r = .init(payload), .space = space };
    }

    pub fn next(it: *Iterator) Error!?Frame {
        if (it.r.atEnd()) return null;
        const f = it.parse() catch |e| switch (e) {
            error.Truncated => return error.FrameEncodingError,
            else => |other| return other,
        };
        if (!f.allowedIn(it.space)) return error.ProtocolViolation;
        return f;
    }

    fn parse(it: *Iterator) (Error || wire.ReadError)!Frame {
        const r = &it.r;
        const start = r.pos;
        const t = try r.varint();
        it.current_type = t;
        // Frame types must use the shortest encoding (section 12.4).
        if (r.pos - start != wire.varintLen(t)) return error.ProtocolViolation;
        switch (t) {
            0x00 => {
                while (r.pos < r.buf.len and r.buf[r.pos] == 0) r.pos += 1;
                return .{ .padding = r.pos - start };
            },
            0x01 => return .ping,
            0x02, 0x03 => return .{ .ack = try parseAck(r, t == 0x03) },
            0x04 => return .{ .reset_stream = .{
                .id = try r.varint(),
                .code = try r.varint(),
                .final_size = try r.varint(),
            } },
            0x05 => return .{ .stop_sending = .{ .id = try r.varint(), .code = try r.varint() } },
            0x06 => {
                const offset = try r.varint();
                const data = try r.varBytes();
                if (offset + data.len > wire.max_varint) return error.FrameEncodingError;
                return .{ .crypto = .{ .offset = offset, .data = data } };
            },
            0x07 => {
                const token = try r.varBytes();
                if (token.len == 0) return error.FrameEncodingError;
                return .{ .new_token = token };
            },
            0x08...0x0f => {
                const id = try r.varint();
                const offset = if (t & 0x04 != 0) try r.varint() else 0;
                const data = if (t & 0x02 != 0) try r.varBytes() else r.rest();
                if (offset + data.len > wire.max_varint) return error.FrameEncodingError;
                return .{ .stream = .{ .id = id, .offset = offset, .fin = t & 0x01 != 0, .data = data } };
            },
            0x10 => return .{ .max_data = try r.varint() },
            0x11 => return .{ .max_stream_data = .{ .id = try r.varint(), .max = try r.varint() } },
            0x12 => return .{ .max_streams_bidi = try streamCount(r) },
            0x13 => return .{ .max_streams_uni = try streamCount(r) },
            0x14 => return .{ .data_blocked = try r.varint() },
            0x15 => return .{ .stream_data_blocked = .{ .id = try r.varint(), .limit = try r.varint() } },
            0x16 => return .{ .streams_blocked_bidi = try streamCount(r) },
            0x17 => return .{ .streams_blocked_uni = try streamCount(r) },
            0x18 => {
                const seq = try r.varint();
                const prior = try r.varint();
                const len = try r.byte();
                if (len < 1 or len > packet.max_cid_len) return error.FrameEncodingError;
                const cid = packet.ConnId.from(try r.bytes(len)).?;
                if (prior > seq) return error.FrameEncodingError;
                return .{ .new_connection_id = .{
                    .seq = seq,
                    .retire_prior_to = prior,
                    .cid = cid,
                    .reset_token = try r.array(16),
                } };
            },
            0x19 => return .{ .retire_connection_id = try r.varint() },
            0x1a => return .{ .path_challenge = try r.array(8) },
            0x1b => return .{ .path_response = try r.array(8) },
            0x1c, 0x1d => return .{ .connection_close = .{
                .code = try r.varint(),
                .frame_type = if (t == 0x1c) try r.varint() else null,
                .reason = try r.varBytes(),
            } },
            0x1e => return .handshake_done,
            // An unknown type is FRAME_ENCODING_ERROR (section 12.4): its length is unknown.
            else => return error.FrameEncodingError,
        }
    }
};

fn streamCount(r: *wire.Reader) (Error || wire.ReadError)!u64 {
    const n = try r.varint();
    if (n > max_streams_limit) return error.FrameEncodingError;
    return n;
}

fn parseAck(r: *wire.Reader, with_ecn: bool) (Error || wire.ReadError)!Ack {
    const largest = try r.varint();
    const delay = try r.varint();
    const count = try r.varint();
    const first = try r.varint();
    if (first > largest) return error.FrameEncodingError;
    const start = r.pos;
    var smallest = largest - first;
    var left = count;
    // Bounded by the payload: every range takes at least two bytes.
    while (left > 0) : (left -= 1) smallest = (try following(r, smallest)).smallest;
    const ranges = r.buf[start..r.pos];
    return .{
        .largest = largest,
        .delay = delay,
        .first_range = first,
        .range_count = count,
        .ranges = ranges,
        .ecn = if (with_ecn) .{
            .ect0 = try r.varint(),
            .ect1 = try r.varint(),
            .ce = try r.varint(),
        } else null,
    };
}

// ---- writing -------------------------------------------------------------------------------

/// Write any frame except ACK (`writeAck`) and STREAM (`writeStream`). Leaves `w` unchanged
/// when it does not fit.
pub fn write(w: *wire.Writer, f: Frame) wire.WriteError!void {
    const start = w.pos;
    errdefer w.pos = start;
    switch (f) {
        .ack, .stream => unreachable,
        .padding => |n| return w.splat(0, n),
        else => {},
    }
    try w.varint(f.typeId());
    switch (f) {
        .padding, .ack, .stream => unreachable,
        .ping, .handshake_done => {},
        .reset_stream => |x| {
            try w.varint(x.id);
            try w.varint(x.code);
            try w.varint(x.final_size);
        },
        .stop_sending => |x| {
            try w.varint(x.id);
            try w.varint(x.code);
        },
        .crypto => |x| {
            try w.varint(x.offset);
            try w.varBytes(x.data);
        },
        .new_token => |t| try w.varBytes(t),
        .max_data,
        .max_streams_bidi,
        .max_streams_uni,
        .data_blocked,
        .streams_blocked_bidi,
        .streams_blocked_uni,
        .retire_connection_id,
        => |v| try w.varint(v),
        .max_stream_data => |x| {
            try w.varint(x.id);
            try w.varint(x.max);
        },
        .stream_data_blocked => |x| {
            try w.varint(x.id);
            try w.varint(x.limit);
        },
        .new_connection_id => |x| {
            try w.varint(x.seq);
            try w.varint(x.retire_prior_to);
            try w.byte(x.cid.len);
            try w.bytes(x.cid.slice());
            try w.bytes(&x.reset_token);
        },
        .path_challenge, .path_response => |d| try w.bytes(&d),
        .connection_close => |c| {
            try w.varint(c.code);
            if (c.frame_type) |t| try w.varint(t);
            try w.varBytes(c.reason);
        },
    }
}

/// Bytes of a STREAM frame before its data, with explicit offset and length.
pub fn streamOverhead(id: u64, offset: u64, len: usize) usize {
    return 1 + wire.varintLen(id) + (if (offset > 0) wire.varintLen(offset) else 0) + wire.varintLen(len);
}

/// Write a STREAM frame, always with a Length field so other frames can follow.
pub fn writeStream(w: *wire.Writer, s: Stream) wire.WriteError!void {
    const start = w.pos;
    errdefer w.pos = start;
    try w.byte(0x08 | 0x02 | @as(u8, if (s.offset > 0) 0x04 else 0) | @intFromBool(s.fin));
    try w.varint(s.id);
    if (s.offset > 0) try w.varint(s.offset);
    try w.varBytes(s.data);
}

/// Write an ACK frame for `ranges`: largest first, disjoint, not adjacent. Ranges that do not
/// fit are left out, oldest first; `error.NoSpace` only when not even the first fits.
pub fn writeAck(w: *wire.Writer, ranges: []const Range, delay: u64, ecn: ?EcnCounts) wire.WriteError!void {
    std.debug.assert(ranges.len > 0);
    const start = w.pos;
    errdefer w.pos = start;
    const ecn_len = if (ecn) |e| wire.varintLen(e.ect0) + wire.varintLen(e.ect1) + wire.varintLen(e.ce) else 0;
    const first = ranges[0];
    const fixed = 1 + wire.varintLen(first.largest) + wire.varintLen(delay) +
        wire.varintLen(first.largest - first.smallest) + ecn_len;
    // Room for the largest count this call could write.
    var need = fixed + wire.varintLen(ranges.len - 1);
    if (need > w.remaining()) return error.NoSpace;
    var n: usize = 1;
    while (n < ranges.len) : (n += 1) {
        const more = wire.varintLen(ranges[n - 1].smallest - ranges[n].largest - 2) +
            wire.varintLen(ranges[n].largest - ranges[n].smallest);
        if (need + more > w.remaining()) break;
        need += more;
    }
    try w.byte(if (ecn != null) 0x03 else 0x02);
    try w.varint(first.largest);
    try w.varint(delay);
    try w.varint(n - 1);
    try w.varint(first.largest - first.smallest);
    for (ranges[1..n], ranges[0 .. n - 1]) |r, prev| {
        try w.varint(prev.smallest - r.largest - 2);
        try w.varint(r.largest - r.smallest);
    }
    if (ecn) |e| {
        try w.varint(e.ect0);
        try w.varint(e.ect1);
        try w.varint(e.ce);
    }
}
