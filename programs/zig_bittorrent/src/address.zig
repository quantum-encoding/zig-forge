//! Addresses of peers in the compact forms of BEP 5, 7 and 23, and as text.

const std = @import("std");

pub const Address = std.Io.net.IpAddress;

pub const v4_length = 6;
pub const v6_length = 18;

pub fn eql(a: Address, b: Address) bool {
    return switch (a) {
        .ip4 => |x| b == .ip4 and std.mem.eql(u8, &x.bytes, &b.ip4.bytes) and x.port == b.ip4.port,
        .ip6 => |x| b == .ip6 and std.mem.eql(u8, &x.bytes, &b.ip6.bytes) and x.port == b.ip6.port,
    };
}

pub fn port(a: Address) u16 {
    return switch (a) {
        inline else => |x| x.port,
    };
}

pub fn withPort(a: Address, p: u16) Address {
    var out = a;
    switch (out) {
        inline else => |*x| x.port = p,
    }
    return out;
}

/// An IPv4 address that came through an IPv6 socket as itself.
pub fn unmap(a: Address) Address {
    if (a != .ip6) return a;
    const prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (!std.mem.eql(u8, a.ip6.bytes[0..12], &prefix)) return a;
    return .{ .ip4 = .{ .bytes = a.ip6.bytes[12..16].*, .port = a.ip6.port } };
}

pub fn fromV4(b: *const [v4_length]u8) Address {
    return .{ .ip4 = .{ .bytes = b[0..4].*, .port = std.mem.readInt(u16, b[4..6], .big) } };
}
pub fn fromV6(b: *const [v6_length]u8) Address {
    return unmap(.{ .ip6 = .{ .bytes = b[0..16].*, .port = std.mem.readInt(u16, b[16..18], .big) } });
}

/// The compact form: 6 or 18 bytes.
pub fn compact(a: Address, out: *[v6_length]u8) []const u8 {
    switch (a) {
        .ip4 => |x| {
            out[0..4].* = x.bytes;
            std.mem.writeInt(u16, out[4..6], x.port, .big);
            return out[0..6];
        },
        .ip6 => |x| {
            out[0..16].* = x.bytes;
            std.mem.writeInt(u16, out[16..18], x.port, .big);
            return out;
        },
    }
}

/// Whether a stranger's word is enough to connect there: a real port, and one host.
pub fn plausible(a: Address) bool {
    if (port(a) == 0) return false;
    switch (a) {
        .ip4 => |x| return x.bytes[0] != 0 and x.bytes[0] < 224,
        .ip6 => |x| return x.bytes[0] != 0xff and !std.mem.allEqual(u8, &x.bytes, 0),
    }
}

/// "1.2.3.4:5" or "[::1]:5"; no names.
pub fn parse(text: []const u8) ?Address {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    const p = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return null;
    if (p == 0) return null;
    const host = text[0..colon];
    if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') {
        const a = Address.parseIp6(host[1 .. host.len - 1], p) catch return null;
        return a;
    }
    return Address.parseIp4(host, p) catch null;
}
