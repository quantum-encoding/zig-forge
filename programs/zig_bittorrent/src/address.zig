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

/// Whether they are likely one and the same party: in IPv6 whoever has one address in the world
/// has all with the same first 64 bits.
pub fn sameParty(a: Address, b: Address) bool {
    if (a == .ip6 and b == .ip6 and a.ip6.bytes[0] & 0xe0 == 0x20) return std.mem.eql(u8, a.ip6.bytes[0..8], b.ip6.bytes[0..8]);
    return eql(withPort(a, 0), withPort(b, 0));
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

const Block = struct { bytes: []const u8, bits: u8 };

/// What IANA's registries of special addresses call not globally reachable, and what is no host.
const not_public4 = [_]Block{
    .{ .bytes = &.{0}, .bits = 8 },              .{ .bytes = &.{10}, .bits = 8 },
    .{ .bytes = &.{ 100, 64 }, .bits = 10 },     .{ .bytes = &.{127}, .bits = 8 },
    .{ .bytes = &.{ 169, 254 }, .bits = 16 },    .{ .bytes = &.{ 172, 16 }, .bits = 12 },
    .{ .bytes = &.{ 192, 0, 0 }, .bits = 24 },   .{ .bytes = &.{ 192, 0, 2 }, .bits = 24 },
    .{ .bytes = &.{ 192, 88, 99 }, .bits = 24 }, .{ .bytes = &.{ 192, 168 }, .bits = 16 },
    .{ .bytes = &.{ 198, 18 }, .bits = 15 },     .{ .bytes = &.{ 198, 51, 100 }, .bits = 24 },
    .{ .bytes = &.{ 203, 0, 113 }, .bits = 24 }, .{ .bytes = &.{224}, .bits = 3 },
};
const not_public6 = [_]Block{
    .{ .bytes = &.{ 0x20, 0x01, 0 }, .bits = 23 }, .{ .bytes = &.{ 0x20, 0x01, 0x0d, 0xb8 }, .bits = 32 },
    .{ .bytes = &.{ 0x20, 0x02 }, .bits = 16 },    .{ .bytes = &.{ 0x3f, 0xff, 0 }, .bits = 20 },
};

fn within(bytes: []const u8, blocks: []const Block) bool {
    for (blocks) |b| {
        const whole = b.bits / 8;
        if (!std.mem.eql(u8, bytes[0..whole], b.bytes[0..whole])) continue;
        const rest: u3 = @intCast(b.bits % 8);
        if (rest == 0 or (bytes[whole] ^ b.bytes[whole]) >> @intCast(8 - @as(u4, rest)) == 0) return true;
    }
    return false;
}

/// Whether it is one host in the world, and not one of this machine or its network.
pub fn isPublic(a: Address) bool {
    switch (unmap(a)) {
        .ip4 => |x| return !within(&x.bytes, &not_public4),
        .ip6 => |x| {
            // An IPv4 address behind a translator (RFC 6052).
            if (std.mem.eql(u8, x.bytes[0..12], &[_]u8{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 })) return !within(x.bytes[12..16], &not_public4);
            return x.bytes[0] & 0xe0 == 0x20 and !within(&x.bytes, &not_public6);
        },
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
