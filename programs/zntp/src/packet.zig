//! The 48-byte NTPv4 header (RFC 5905 §7.3) and the extension fields after it (RFC 7822).

const std = @import("std");
const time = @import("time.zig");
const Timestamp = time.Timestamp;

pub const header_len = 48;
/// Largest datagram zntp reads or writes: the IPv6 minimum MTU.
pub const max_datagram = 1280;

pub const Mode = enum(u3) { reserved, active, passive, client, server, broadcast, control, private };

pub const Header = struct {
    leap: u2,
    version: u3,
    mode: Mode,
    stratum: u8,
    poll: i8,
    precision: i8,
    root_delay: u32,
    root_dispersion: u32,
    reference_id: [4]u8,
    reference: Timestamp,
    origin: Timestamp,
    receive: Timestamp,
    transmit: Timestamp,

    pub const leap_unsynchronized: u2 = 3;

    pub fn decode(bytes: *const [header_len]u8) Header {
        return .{
            .leap = @truncate(bytes[0] >> 6),
            .version = @truncate(bytes[0] >> 3),
            .mode = @enumFromInt(@as(u3, @truncate(bytes[0]))),
            .stratum = bytes[1],
            .poll = @bitCast(bytes[2]),
            .precision = @bitCast(bytes[3]),
            .root_delay = std.mem.readInt(u32, bytes[4..8], .big),
            .root_dispersion = std.mem.readInt(u32, bytes[8..12], .big),
            .reference_id = bytes[12..16].*,
            .reference = .{ .raw = std.mem.readInt(u64, bytes[16..24], .big) },
            .origin = .{ .raw = std.mem.readInt(u64, bytes[24..32], .big) },
            .receive = .{ .raw = std.mem.readInt(u64, bytes[32..40], .big) },
            .transmit = .{ .raw = std.mem.readInt(u64, bytes[40..48], .big) },
        };
    }

    pub fn encode(h: Header, out: *[header_len]u8) void {
        out[0] = (@as(u8, h.leap) << 6) | (@as(u8, h.version) << 3) | @intFromEnum(h.mode);
        out[1] = h.stratum;
        out[2] = @bitCast(h.poll);
        out[3] = @bitCast(h.precision);
        std.mem.writeInt(u32, out[4..8], h.root_delay, .big);
        std.mem.writeInt(u32, out[8..12], h.root_dispersion, .big);
        out[12..16].* = h.reference_id;
        std.mem.writeInt(u64, out[16..24], h.reference.raw, .big);
        std.mem.writeInt(u64, out[24..32], h.origin.raw, .big);
        std.mem.writeInt(u64, out[32..40], h.receive.raw, .big);
        std.mem.writeInt(u64, out[40..48], h.transmit.raw, .big);
    }

    /// A client request that says nothing about this machine (draft-ietf-ntp-data-minimization):
    /// every field is zero but version, mode, and a random transmit timestamp.
    pub fn request(nonce: u64) Header {
        return .{
            .leap = 0,
            .version = 4,
            .mode = .client,
            .stratum = 0,
            .poll = 0,
            .precision = 0,
            .root_delay = 0,
            .root_dispersion = 0,
            .reference_id = @splat(0),
            .reference = .{ .raw = 0 },
            .origin = .{ .raw = 0 },
            .receive = .{ .raw = 0 },
            .transmit = .{ .raw = nonce },
        };
    }
};

pub const Kiss = enum { deny, restrict, rate, nts_nak, other };

/// The kiss code of a stratum 0 packet.
pub fn kiss(h: Header) ?Kiss {
    if (h.stratum != 0) return null;
    const codes = .{ .{ "DENY", Kiss.deny }, .{ "RSTR", Kiss.restrict }, .{ "RATE", Kiss.rate }, .{ "NTSN", Kiss.nts_nak } };
    inline for (codes) |c| if (std.mem.eql(u8, &h.reference_id, c[0])) return c[1];
    return .other;
}

pub const Field = struct {
    type: u16,
    body: []const u8,
    /// Where the field (its type and length included) starts in the datagram.
    start: usize,
    end: usize,
};

/// Walks extension fields. Every field must be a multiple of four bytes, at least `min_len`
/// long, and lie inside the buffer.
pub const Fields = struct {
    bytes: []const u8,
    pos: usize,
    min_len: usize = 16,

    pub const Error = error{BadExtension};

    pub fn next(it: *Fields) Error!?Field {
        const left = it.bytes[it.pos..];
        if (left.len == 0) return null;
        if (left.len < 4) return error.BadExtension;
        const len = std.mem.readInt(u16, left[2..4], .big);
        if (len < @max(it.min_len, 4) or len % 4 != 0 or len > left.len) return error.BadExtension;
        const start = it.pos;
        it.pos += len;
        return .{ .type = std.mem.readInt(u16, left[0..2], .big), .body = left[4..len], .start = start, .end = it.pos };
    }
};
