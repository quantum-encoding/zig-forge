//! QUIC transport parameters (RFC 9000 section 18): the body of TLS extension 0x39.
const std = @import("std");
const wire = @import("wire.zig");
const packet = @import("packet.zig");
const frame = @import("frame.zig");

pub const Error = error{TransportParameterError};

pub const Role = enum { client, server };

/// Distinct parameters read from a peer, unknown ones included; more is refused. Real peers
/// send under twenty, and duplicates must be detected (section 7.4), so the set is kept.
const max_params = 64;

pub const PreferredAddress = struct {
    ipv4: [4]u8,
    ipv4_port: u16,
    ipv6: [16]u8,
    ipv6_port: u16,
    cid: packet.ConnId,
    reset_token: [16]u8,
};

/// Times are in milliseconds, as on the wire. Defaults are the RFC's for an absent parameter.
pub const Params = struct {
    original_dcid: ?packet.ConnId = null,
    max_idle_timeout: u64 = 0,
    stateless_reset_token: ?[16]u8 = null,
    max_udp_payload_size: u64 = 65527,
    initial_max_data: u64 = 0,
    initial_max_stream_data_bidi_local: u64 = 0,
    initial_max_stream_data_bidi_remote: u64 = 0,
    initial_max_stream_data_uni: u64 = 0,
    initial_max_streams_bidi: u64 = 0,
    initial_max_streams_uni: u64 = 0,
    ack_delay_exponent: u64 = 3,
    max_ack_delay: u64 = 25,
    disable_active_migration: bool = false,
    preferred_address: ?PreferredAddress = null,
    active_connection_id_limit: u64 = 2,
    initial_scid: ?packet.ConnId = null,
    retry_scid: ?packet.ConnId = null,

    /// Parse what a peer of role `sender` sent, applying every range rule of section 18.2.
    pub fn parse(blob: []const u8, sender: Role) Error!Params {
        return parseInner(blob, sender) catch return error.TransportParameterError;
    }

    fn parseInner(blob: []const u8, sender: Role) (Error || wire.ReadError)!Params {
        var p: Params = .{};
        var seen: [max_params]u64 = undefined;
        var seen_len: usize = 0;
        var r: wire.Reader = .init(blob);
        while (!r.atEnd()) {
            const id = try r.varint();
            const body = try r.varBytes();
            if (std.mem.findScalar(u64, seen[0..seen_len], id) != null) return error.TransportParameterError;
            if (seen_len == max_params) return error.TransportParameterError;
            seen[seen_len] = id;
            seen_len += 1;

            switch (id) {
                0x00, 0x02, 0x0d, 0x10 => if (sender == .client) return error.TransportParameterError,
                else => {},
            }
            switch (id) {
                0x00 => p.original_dcid = try cidValue(body),
                0x01 => p.max_idle_timeout = try intValue(body),
                0x02 => p.stateless_reset_token = try tokenValue(body),
                0x03 => {
                    p.max_udp_payload_size = try intValue(body);
                    if (p.max_udp_payload_size < 1200) return error.TransportParameterError;
                },
                0x04 => p.initial_max_data = try intValue(body),
                0x05 => p.initial_max_stream_data_bidi_local = try intValue(body),
                0x06 => p.initial_max_stream_data_bidi_remote = try intValue(body),
                0x07 => p.initial_max_stream_data_uni = try intValue(body),
                0x08 => p.initial_max_streams_bidi = try streamsValue(body),
                0x09 => p.initial_max_streams_uni = try streamsValue(body),
                0x0a => {
                    p.ack_delay_exponent = try intValue(body);
                    if (p.ack_delay_exponent > 20) return error.TransportParameterError;
                },
                0x0b => {
                    p.max_ack_delay = try intValue(body);
                    if (p.max_ack_delay >= 1 << 14) return error.TransportParameterError;
                },
                0x0c => {
                    if (body.len != 0) return error.TransportParameterError;
                    p.disable_active_migration = true;
                },
                0x0d => p.preferred_address = try preferredValue(body),
                0x0e => {
                    p.active_connection_id_limit = try intValue(body);
                    if (p.active_connection_id_limit < 2) return error.TransportParameterError;
                },
                0x0f => p.initial_scid = try cidValue(body),
                0x10 => p.retry_scid = try cidValue(body),
                // Unknown parameters are ignored (section 7.4.2).
                else => {},
            }
        }
        return p;
    }

    pub fn write(p: *const Params, w: *wire.Writer) wire.WriteError!void {
        if (p.original_dcid) |c| try writeBytes(w, 0x00, c.slice());
        if (p.max_idle_timeout != 0) try writeInt(w, 0x01, p.max_idle_timeout);
        if (p.stateless_reset_token) |t| try writeBytes(w, 0x02, &t);
        if (p.max_udp_payload_size != 65527) try writeInt(w, 0x03, p.max_udp_payload_size);
        try writeInt(w, 0x04, p.initial_max_data);
        try writeInt(w, 0x05, p.initial_max_stream_data_bidi_local);
        try writeInt(w, 0x06, p.initial_max_stream_data_bidi_remote);
        try writeInt(w, 0x07, p.initial_max_stream_data_uni);
        try writeInt(w, 0x08, p.initial_max_streams_bidi);
        try writeInt(w, 0x09, p.initial_max_streams_uni);
        if (p.ack_delay_exponent != 3) try writeInt(w, 0x0a, p.ack_delay_exponent);
        if (p.max_ack_delay != 25) try writeInt(w, 0x0b, p.max_ack_delay);
        if (p.disable_active_migration) try writeBytes(w, 0x0c, "");
        if (p.preferred_address) |a| {
            try w.varint(0x0d);
            try w.varint(4 + 2 + 16 + 2 + 1 + @as(u64, a.cid.len) + 16);
            try w.bytes(&a.ipv4);
            try w.int(u16, a.ipv4_port);
            try w.bytes(&a.ipv6);
            try w.int(u16, a.ipv6_port);
            try w.byte(a.cid.len);
            try w.bytes(a.cid.slice());
            try w.bytes(&a.reset_token);
        }
        if (p.active_connection_id_limit != 2) try writeInt(w, 0x0e, p.active_connection_id_limit);
        if (p.initial_scid) |c| try writeBytes(w, 0x0f, c.slice());
        if (p.retry_scid) |c| try writeBytes(w, 0x10, c.slice());
    }
};

fn intValue(body: []const u8) (Error || wire.ReadError)!u64 {
    var r: wire.Reader = .init(body);
    const v = try r.varint();
    if (!r.atEnd()) return error.TransportParameterError;
    return v;
}

fn streamsValue(body: []const u8) (Error || wire.ReadError)!u64 {
    const v = try intValue(body);
    if (v > frame.max_streams_limit) return error.TransportParameterError;
    return v;
}

fn cidValue(body: []const u8) Error!packet.ConnId {
    return packet.ConnId.from(body) orelse error.TransportParameterError;
}

fn tokenValue(body: []const u8) Error![16]u8 {
    if (body.len != 16) return error.TransportParameterError;
    return body[0..16].*;
}

fn preferredValue(body: []const u8) (Error || wire.ReadError)!PreferredAddress {
    var r: wire.Reader = .init(body);
    var a: PreferredAddress = undefined;
    a.ipv4 = try r.array(4);
    a.ipv4_port = try r.int(u16);
    a.ipv6 = try r.array(16);
    a.ipv6_port = try r.int(u16);
    const len = try r.byte();
    if (len == 0) return error.TransportParameterError;
    a.cid = try cidValue(try r.bytes(len));
    a.reset_token = try r.array(16);
    if (!r.atEnd()) return error.TransportParameterError;
    return a;
}

fn writeInt(w: *wire.Writer, id: u64, v: u64) wire.WriteError!void {
    try w.varint(id);
    try w.varint(wire.varintLen(v));
    try w.varint(v);
}

fn writeBytes(w: *wire.Writer, id: u64, b: []const u8) wire.WriteError!void {
    try w.varint(id);
    try w.varBytes(b);
}
