//! HTTP/2 frames, RFC 9113 §4 and §6: the 9-octet header, and each payload to and from a
//! typed value. No state: the rules here are those one frame can break on its own (sizes,
//! padding, which frames belong on stream 0). What depends on the connection is in
//! connection.zig.

const std = @import("std");

pub const header_len = 9;
/// SETTINGS_MAX_FRAME_SIZE starts here and may not go below it (§6.5.2).
pub const min_max_frame_size = 16384;
pub const max_max_frame_size = (1 << 24) - 1;
pub const default_window = 65535;
pub const max_window = (1 << 31) - 1;

/// §3.4: the first octets a client sends.
pub const client_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub const Type = enum(u8) {
    data = 0,
    headers = 1,
    priority = 2,
    rst_stream = 3,
    settings = 4,
    push_promise = 5,
    ping = 6,
    goaway = 7,
    window_update = 8,
    continuation = 9,
    _,
};

pub const flag = struct {
    pub const end_stream: u8 = 0x1;
    pub const ack: u8 = 0x1;
    pub const end_headers: u8 = 0x4;
    pub const padded: u8 = 0x8;
    pub const priority: u8 = 0x20;
};

/// §7
pub const ErrorCode = enum(u32) {
    no_error = 0x0,
    protocol_error = 0x1,
    internal_error = 0x2,
    flow_control_error = 0x3,
    settings_timeout = 0x4,
    stream_closed = 0x5,
    frame_size_error = 0x6,
    refused_stream = 0x7,
    cancel = 0x8,
    compression_error = 0x9,
    connect_error = 0xa,
    enhance_your_calm = 0xb,
    inadequate_security = 0xc,
    http_1_1_required = 0xd,
    _,
};

/// §6.5.2
pub const Setting = enum(u16) {
    header_table_size = 0x1,
    enable_push = 0x2,
    max_concurrent_streams = 0x3,
    initial_window_size = 0x4,
    max_frame_size = 0x5,
    max_header_list_size = 0x6,
    _,
};

pub const Header = struct {
    length: u24,
    type: Type,
    flags: u8,
    /// The reserved bit is dropped on reading (§4.1).
    stream: u31,

    pub fn read(b: *const [header_len]u8) Header {
        return .{
            .length = std.mem.readInt(u24, b[0..3], .big),
            .type = @fromBackingInt(@intCast(b[3])),
            .flags = b[4],
            .stream = @truncate(std.mem.readInt(u32, b[5..9], .big)),
        };
    }

    pub fn write(h: Header) [header_len]u8 {
        var b: [header_len]u8 = undefined;
        std.mem.writeInt(u24, b[0..3], h.length, .big);
        b[3] = @backingInt(h.type);
        b[4] = h.flags;
        std.mem.writeInt(u32, b[5..9], h.stream, .big);
        return b;
    }

    pub fn has(h: Header, bits: u8) bool {
        return h.flags & bits != 0;
    }
};

/// §6.3, deprecated by RFC 9113 §5.3.2: read, checked for size, not acted on.
pub const Priority = struct {
    exclusive: bool,
    depends_on: u31,
    /// As on the wire: one less than the weight.
    weight: u8,

    fn read(b: *const [5]u8) Priority {
        const word = std.mem.readInt(u32, b[0..4], .big);
        return .{ .exclusive = word >> 31 != 0, .depends_on = @truncate(word), .weight = b[4] };
    }
};

pub const Payload = union(enum) {
    data: struct { data: []const u8 },
    headers: struct { block: []const u8, priority: ?Priority },
    priority: Priority,
    rst_stream: ErrorCode,
    /// Whole 6-octet records; walk them with `SettingIterator`.
    settings: []const u8,
    push_promise: struct { promised: u31, block: []const u8 },
    ping: *const [8]u8,
    goaway: struct { last_stream: u31, code: ErrorCode, debug: []const u8 },
    window_update: u31,
    continuation: []const u8,
    /// §5.5: a type this version does not know is ignored.
    unknown: []const u8,
};

pub const Error = error{
    /// PROTOCOL_ERROR: wrong stream for the type, or padding as long as the payload.
    Protocol,
    /// FRAME_SIZE_ERROR.
    FrameSize,
    /// PROTOCOL_ERROR: a WINDOW_UPDATE of 0 (§6.9).
    ZeroIncrement,
};

/// Read one frame's payload. `payload.len` is the header's length.
pub fn parse(h: Header, payload: []const u8) Error!Payload {
    std.debug.assert(payload.len == h.length);
    switch (h.type) {
        .data => {
            if (h.stream == 0) return error.Protocol;
            return .{ .data = .{ .data = try unpad(h, payload) } };
        },
        .headers => {
            if (h.stream == 0) return error.Protocol;
            const body = try unpad(h, payload);
            if (!h.has(flag.priority)) return .{ .headers = .{ .block = body, .priority = null } };
            if (body.len < 5) return error.FrameSize;
            return .{ .headers = .{ .block = body[5..], .priority = .read(body[0..5]) } };
        },
        .priority => {
            if (h.stream == 0) return error.Protocol;
            if (payload.len != 5) return error.FrameSize;
            return .{ .priority = .read(payload[0..5]) };
        },
        .rst_stream => {
            if (h.stream == 0) return error.Protocol;
            if (payload.len != 4) return error.FrameSize;
            return .{ .rst_stream = @fromBackingInt(@intCast(std.mem.readInt(u32, payload[0..4], .big))) };
        },
        .settings => {
            if (h.stream != 0) return error.Protocol;
            if (h.has(flag.ack) and payload.len != 0) return error.FrameSize;
            if (payload.len % 6 != 0) return error.FrameSize;
            return .{ .settings = payload };
        },
        .push_promise => {
            if (h.stream == 0) return error.Protocol;
            const body = try unpad(h, payload);
            if (body.len < 4) return error.FrameSize;
            const promised: u31 = @truncate(std.mem.readInt(u32, body[0..4], .big));
            // §5.1.1: a server's streams are even, and 0 is not a stream.
            if (promised == 0 or promised % 2 != 0) return error.Protocol;
            return .{ .push_promise = .{ .promised = promised, .block = body[4..] } };
        },
        .ping => {
            if (h.stream != 0) return error.Protocol;
            if (payload.len != 8) return error.FrameSize;
            return .{ .ping = payload[0..8] };
        },
        .goaway => {
            if (h.stream != 0) return error.Protocol;
            if (payload.len < 8) return error.FrameSize;
            return .{ .goaway = .{
                .last_stream = @truncate(std.mem.readInt(u32, payload[0..4], .big)),
                .code = @fromBackingInt(@intCast(std.mem.readInt(u32, payload[4..8], .big))),
                .debug = payload[8..],
            } };
        },
        .window_update => {
            if (payload.len != 4) return error.FrameSize;
            const n: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
            if (n == 0) return error.ZeroIncrement;
            return .{ .window_update = n };
        },
        .continuation => {
            if (h.stream == 0) return error.Protocol;
            return .{ .continuation = payload };
        },
        _ => return .{ .unknown = payload },
    }
}

/// §6.1: a length octet first, that much padding last. Padding that would fill the whole
/// payload or more is an error.
fn unpad(h: Header, payload: []const u8) Error![]const u8 {
    if (!h.has(flag.padded)) return payload;
    if (payload.len == 0) return error.FrameSize;
    const pad = payload[0];
    if (pad >= payload.len) return error.Protocol;
    return payload[1 .. payload.len - pad];
}

pub const SettingIterator = struct {
    rest: []const u8,

    pub fn next(it: *SettingIterator) ?struct { id: Setting, value: u32 } {
        if (it.rest.len < 6) return null;
        defer it.rest = it.rest[6..];
        return .{
            .id = @fromBackingInt(@intCast(std.mem.readInt(u16, it.rest[0..2], .big))),
            .value = std.mem.readInt(u32, it.rest[2..6], .big),
        };
    }
};
