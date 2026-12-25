//! Message layouts, constants and addresses (WireGuard whitepaper, sections 5.4 and 6.1).

const std = @import("std");

pub const initiation_size = 148;
pub const response_size = 92;
pub const cookie_reply_size = 64;
pub const data_header_size = 16;
pub const tag_size = 16;
/// A keepalive: a data message around an empty packet.
pub const data_min_size = data_header_size + tag_size;
/// The most a data message adds to a packet: header, tag, and padding to 16 bytes.
pub const data_max_overhead = data_min_size + 15;
pub const mac_size = 16;
pub const max_datagram = 65535;

pub const second = std.time.ns_per_s;
pub const rekey_after_messages: u64 = 1 << 60;
pub const reject_after_messages: u64 = std.math.maxInt(u64) - (1 << 13);
pub const rekey_after_time: u64 = 120 * second;
pub const reject_after_time: u64 = 180 * second;
pub const rekey_attempt_time: u64 = 90 * second;
pub const rekey_timeout: u64 = 5 * second;
pub const keepalive_timeout: u64 = 10 * second;
pub const cookie_refresh_time: u64 = 120 * second;
/// An initiation from the same peer sooner than this after the last is dropped.
pub const initiation_interval: u64 = second / 50;

/// One instant as both clocks see it. `mono` drives every timeout and never goes back; the
/// wall clock only makes the TAI64N timestamp of an initiation.
pub const Now = struct {
    mono: u64,
    unix_seconds: u64,
    unix_nanos: u32 = 0,
};

pub const Endpoint = union(enum) {
    v4: struct { addr: [4]u8, port: u16 },
    v6: struct { addr: [16]u8, port: u16, scope: u32 = 0 },

    pub fn eql(a: Endpoint, b: Endpoint) bool {
        return std.meta.eql(a, b);
    }

    /// Address then little-endian port: what a cookie is bound to.
    pub fn cookieBytes(e: Endpoint, buf: *[18]u8) []const u8 {
        switch (e) {
            .v4 => |v| {
                buf[0..4].* = v.addr;
                std.mem.writeInt(u16, buf[4..6], v.port, .little);
                return buf[0..6];
            },
            .v6 => |v| {
                buf[0..16].* = v.addr;
                std.mem.writeInt(u16, buf[16..18], v.port, .little);
                return buf[0..18];
            },
        }
    }
};

pub const Message = union(enum) {
    initiation: *const [initiation_size]u8,
    response: *const [response_size]u8,
    cookie_reply: *const [cookie_reply_size]u8,
    data: Data,

    pub const Data = struct { receiver: u32, counter: u64, sealed: []const u8 };

    /// Null for anything that is not exactly one of the four messages. The type is read as a
    /// 32-bit integer, so non-zero reserved bytes are refused too.
    pub fn parse(datagram: []const u8) ?Message {
        if (datagram.len < 4 or datagram.len > max_datagram) return null;
        return switch (std.mem.readInt(u32, datagram[0..4], .little)) {
            1 => if (datagram.len == initiation_size) .{ .initiation = datagram[0..initiation_size] } else null,
            2 => if (datagram.len == response_size) .{ .response = datagram[0..response_size] } else null,
            3 => if (datagram.len == cookie_reply_size) .{ .cookie_reply = datagram[0..cookie_reply_size] } else null,
            4 => if (datagram.len >= data_min_size) .{ .data = .{
                .receiver = std.mem.readInt(u32, datagram[4..8], .little),
                .counter = std.mem.readInt(u64, datagram[8..16], .little),
                .sealed = datagram[data_header_size..],
            } } else null,
            else => null,
        };
    }
};

/// Section 5.4.6: zero-padded to a multiple of 16, but never past the interface's MTU.
pub fn paddedLength(len: usize, mtu: usize) usize {
    return @max(len, @min(std.mem.alignForward(usize, len, 16), mtu));
}

pub const Timestamp = [12]u8;

/// TAI64N, with the low 24 bits of the nanoseconds cleared as the reference implementations
/// do, so that the timestamp is not a precise clock for an observer who learns it.
pub fn timestamp(now: Now) Timestamp {
    var out: Timestamp = undefined;
    std.mem.writeInt(u64, out[0..8], 0x400000000000000a +% now.unix_seconds, .big);
    std.mem.writeInt(u32, out[8..12], now.unix_nanos & ~@as(u32, 0xffffff), .big);
    return out;
}

pub fn timestampAfter(a: Timestamp, b: Timestamp) bool {
    return std.mem.order(u8, &a, &b) == .gt;
}

/// An address inside a tunnelled packet.
pub const Ip = union(enum) { v4: [4]u8, v6: [16]u8 };

pub const InnerPacket = struct {
    source: Ip,
    destination: Ip,
    /// Length by the packet's own header: what is left once the padding is taken off.
    len: usize,

    /// Null unless `bytes` starts with a whole IPv4 or IPv6 packet.
    pub fn parse(bytes: []const u8) ?InnerPacket {
        if (bytes.len < 20) return null;
        switch (bytes[0] >> 4) {
            4 => {
                const len = std.mem.readInt(u16, bytes[2..4], .big);
                if (len < 20 or len > bytes.len) return null;
                return .{ .source = .{ .v4 = bytes[12..16].* }, .destination = .{ .v4 = bytes[16..20].* }, .len = len };
            },
            6 => {
                if (bytes.len < 40) return null;
                const len = @as(usize, std.mem.readInt(u16, bytes[4..6], .big)) + 40;
                if (len > bytes.len) return null;
                return .{ .source = .{ .v6 = bytes[8..24].* }, .destination = .{ .v6 = bytes[24..40].* }, .len = len };
            },
            else => return null,
        }
    }
};
