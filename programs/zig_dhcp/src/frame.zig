//! Ethernet, ARP, and IPv4 with UDP, as far as DHCP needs them before a host has an address.

const std = @import("std");
const ip4 = @import("ip4.zig");
const Address = ip4.Address;
const Mac = ip4.Mac;

pub const headers = 14 + 20 + 8;
pub const max_frame = 1514;

pub const Checksum = enum {
    verify,
    /// The UDP checksum is not filled in yet: a packet from this machine or a virtual one, whose
    /// checksum was left to hardware (Linux: TP_STATUS_CSUMNOTREADY).
    trusted,
};

pub const Udp = struct {
    src_mac: Mac,
    dst_mac: Mac,
    src: Address,
    dst: Address,
    src_port: u16,
    dst_port: u16,
    payload: []const u8,
};

pub const Arp = struct {
    pub const Op = enum { request, reply };
    op: Op,
    sender_mac: Mac,
    sender: Address,
    target_mac: Mac = @splat(0),
    target: Address,
};

pub const Frame = union(enum) { udp: Udp, arp: Arp };

/// Null for everything that is not a whole, valid UDP datagram or ARP packet. Fragments are not
/// put together: DHCP messages are sent whole.
pub fn parse(frame: []const u8, checksum: Checksum) ?Frame {
    if (frame.len < 14) return null;
    const body = frame[14..];
    return switch (std.mem.readInt(u16, frame[12..14], .big)) {
        0x0800 => .{ .udp = parseUdp(frame, body, checksum) orelse return null },
        0x0806 => .{ .arp = parseArp(body) orelse return null },
        else => null,
    };
}

fn parseUdp(frame: []const u8, body: []const u8, checksum: Checksum) ?Udp {
    if (body.len < 20 or body[0] >> 4 != 4) return null;
    const ihl = @as(usize, body[0] & 15) * 4;
    const total = std.mem.readInt(u16, body[2..4], .big);
    if (ihl < 20 or total > body.len or total < ihl + 8) return null;
    if (body[9] != 17 or sum(0, body[0..ihl]) != 0xffff) return null;
    // More fragments, or an offset.
    if (std.mem.readInt(u16, body[6..8], .big) & 0x3fff != 0) return null;
    const udp = body[ihl..total];
    const len = std.mem.readInt(u16, udp[4..6], .big);
    if (len < 8 or len > udp.len) return null;
    if (checksum == .verify and std.mem.readInt(u16, udp[6..8], .big) != 0 and
        sum(pseudo(body[12..20], len), udp[0..len]) != 0xffff) return null;
    return .{
        .dst_mac = frame[0..6].*,
        .src_mac = frame[6..12].*,
        .src = .{ .bytes = body[12..16].* },
        .dst = .{ .bytes = body[16..20].* },
        .src_port = std.mem.readInt(u16, udp[0..2], .big),
        .dst_port = std.mem.readInt(u16, udp[2..4], .big),
        .payload = udp[8..len],
    };
}

fn parseArp(b: []const u8) ?Arp {
    if (b.len < 28 or !std.mem.eql(u8, b[0..6], &.{ 0, 1, 8, 0, 6, 4 })) return null;
    return .{
        .op = switch (std.mem.readInt(u16, b[6..8], .big)) {
            1 => .request,
            2 => .reply,
            else => return null,
        },
        .sender_mac = b[8..14].*,
        .sender = .{ .bytes = b[14..18].* },
        .target_mac = b[18..24].*,
        .target = .{ .bytes = b[24..28].* },
    };
}

/// Put the headers in front of a payload that is already at `buf[headers..]`.
pub fn wrapUdp(buf: []u8, u: Udp) []u8 {
    const n = u.payload.len;
    std.debug.assert(u.payload.ptr == buf[headers..].ptr and headers + n <= buf.len and n <= 1472);
    ethernet(buf[0..14], u.dst_mac, u.src_mac, 0x0800);
    const ip = buf[14..34];
    ip.* = .{ 0x45, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0 } ++ u.src.bytes ++ u.dst.bytes;
    std.mem.writeInt(u16, ip[2..4], @intCast(28 + n), .big);
    std.mem.writeInt(u16, ip[10..12], ~sum(0, ip), .big);
    const udp = buf[34 .. 42 + n];
    const len: u16 = @intCast(8 + n);
    std.mem.writeInt(u16, udp[0..2], u.src_port, .big);
    std.mem.writeInt(u16, udp[2..4], u.dst_port, .big);
    std.mem.writeInt(u16, udp[4..6], len, .big);
    udp[6..8].* = .{ 0, 0 };
    const c = ~sum(pseudo(ip[12..20], len), udp);
    std.mem.writeInt(u16, udp[6..8], if (c == 0) 0xffff else c, .big);
    return buf[0 .. headers + n];
}

pub fn writeArp(buf: *[42]u8, a: Arp) []u8 {
    ethernet(buf[0..14], if (a.op == .reply) a.target_mac else ip4.broadcast_mac, a.sender_mac, 0x0806);
    buf[14..22].* = .{ 0, 1, 8, 0, 6, 4, 0, if (a.op == .request) 1 else 2 };
    buf[22..28].* = a.sender_mac;
    buf[28..32].* = a.sender.bytes;
    buf[32..38].* = a.target_mac;
    buf[38..42].* = a.target.bytes;
    return buf;
}

fn ethernet(b: *[14]u8, dst: Mac, src: Mac, kind: u16) void {
    b[0..6].* = dst;
    b[6..12].* = src;
    std.mem.writeInt(u16, b[12..14], kind, .big);
}

fn pseudo(addresses: *const [8]u8, udp_len: u16) u32 {
    return @as(u32, sum(17 + @as(u32, udp_len), addresses));
}

/// The one's complement sum of RFC 1071, not inverted.
fn sum(start: u32, data: []const u8) u16 {
    var s: u32 = start;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) s += std.mem.readInt(u16, data[i..][0..2], .big);
    if (i < data.len) s += @as(u32, data[i]) << 8;
    while (s >> 16 != 0) s = (s & 0xffff) + (s >> 16);
    return @intCast(s);
}
