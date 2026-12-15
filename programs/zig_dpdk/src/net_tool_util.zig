/// Helpers shared by the standalone network test programs (xdp_echo_main,
/// xdp_blast_main): time, the interface's own addresses, ARP replies and
/// address parsing. Setup and slow-path code only; nothing here belongs on a
/// driver's hot path.
const std = @import("std");
const builtin = @import("builtin");
const pmd = @import("drivers/pmd.zig");
const arp = @import("net/arp.zig");

pub const ETH_HLEN: usize = 14;
pub const ETHERTYPE_IPV4: u16 = 0x0800;
pub const ETHERTYPE_ARP: u16 = 0x0806;
pub const IPPROTO_UDP: u8 = 17;
pub const ARP_FRAME_LEN: usize = ETH_HLEN + @sizeOf(arp.ArpHeader);

/// Monotonic time in nanoseconds.
pub fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Turn an ARP request for `our_ip` into its reply, in place. False for any
/// other frame. The reply is ARP_FRAME_LEN bytes long.
pub fn arpReplyInPlace(frame: []u8, our_mac: pmd.MacAddr, our_ip: [4]u8) bool {
    if (frame.len < ARP_FRAME_LEN) return false;
    if (std.mem.readInt(u16, frame[12..14], .big) != ETHERTYPE_ARP) return false;
    const header = arp.parse(frame[ETH_HLEN..]) orelse return false;
    if (header.op() != .request or !std.mem.eql(u8, &header.target_ip, &our_ip)) return false;
    // The reply is built from the request and written over it: work from a copy.
    const request = header.*;
    return arp.buildReply(frame, our_mac, &request) != null;
}

/// The interface's IPv4 address (ioctl SIOCGIFADDR). The kernel keeps it
/// while a queue's traffic goes to an AF_XDP socket.
pub fn interfaceIpv4(name: []const u8) ?[4]u8 {
    if (comptime builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    if (name.len >= 16) return null;
    const fd = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    if (@as(isize, @bitCast(fd)) < 0) return null;
    defer _ = linux.close(@intCast(fd));
    var ifr: [40]u8 = @splat(0); // struct ifreq
    @memcpy(ifr[0..name.len], name);
    const SIOCGIFADDR: u32 = 0x8915;
    const rc = linux.ioctl(@intCast(fd), SIOCGIFADDR, @intFromPtr(&ifr));
    if (@as(isize, @bitCast(rc)) < 0) return null;
    // ifr_addr is a sockaddr_in: family at 16, port at 18, address at 20.
    return ifr[20..24].*;
}

pub fn parseIpv4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 4) return null;
        out[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (i == 4) out else null;
}

/// "aa:bb:cc:dd:ee:ff"
pub fn parseMac(text: []const u8) ?pmd.MacAddr {
    var mac = pmd.MacAddr{};
    var it = std.mem.splitScalar(u8, text, ':');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 6 or part.len != 2) return null;
        mac.bytes[i] = std.fmt.parseInt(u8, part, 16) catch return null;
    }
    return if (i == 6) mac else null;
}

const testing = std.testing;

test "net_tool_util: an ARP request for our address becomes the reply" {
    const our_mac = pmd.MacAddr{ .bytes = .{ 0x42, 0x01, 0x0a, 0x3d, 0x00, 0x03 } };
    const asker = [6]u8{ 0x42, 0x01, 0x0a, 0x3d, 0x00, 0x01 };
    // who-has 10.61.0.3 tell 10.61.0.1, broadcast
    var frame = [_]u8{
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x42, 0x01, 0x0a, 0x3d, 0x00, 0x01, 0x08, 0x06,
        0,    1,    0x08, 0,    6,    4,    0,    1,
        0x42, 0x01, 0x0a, 0x3d, 0x00, 0x01, 10,   61,   0,    1,
        0,    0,    0,    0,    0,    0,    10,   61,   0,    3,
    };
    try testing.expect(arpReplyInPlace(&frame, our_mac, .{ 10, 61, 0, 3 }));
    try testing.expectEqualSlices(u8, &asker, frame[0..6]); // to the asker
    try testing.expectEqualSlices(u8, &our_mac.bytes, frame[6..12]); // from us
    try testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, frame[20..22], .big)); // reply
    try testing.expectEqualSlices(u8, &our_mac.bytes, frame[22..28]); // sender MAC: ours
    try testing.expectEqualSlices(u8, &.{ 10, 61, 0, 3 }, frame[28..32]); // sender IP: ours
    try testing.expectEqualSlices(u8, &asker, frame[32..38]); // target MAC: the asker's
    try testing.expectEqualSlices(u8, &.{ 10, 61, 0, 1 }, frame[38..42]); // target IP: the asker's

    // A request for someone else's address is not ours to answer.
    var other = frame;
    other[20] = 0;
    other[21] = 1;
    other[41] = 9;
    const before = other;
    try testing.expect(!arpReplyInPlace(&other, our_mac, .{ 10, 61, 0, 3 }));
    try testing.expectEqualSlices(u8, &before, &other);
}

test "net_tool_util: address parsing" {
    try testing.expectEqual([4]u8{ 10, 61, 0, 3 }, parseIpv4("10.61.0.3").?);
    try testing.expect(parseIpv4("10.61.0") == null);
    try testing.expect(parseIpv4("10.61.0.256") == null);
    try testing.expectEqual([6]u8{ 0x42, 0x01, 0x0a, 0x3d, 0x00, 0x01 }, parseMac("42:01:0a:3d:00:01").?.bytes);
    try testing.expect(parseMac("42:01:0a:3d:00") == null);
    try testing.expect(parseMac("42:01:0a:3d:00:0g") == null);
    try testing.expect(parseMac("4201:0a:3d:00:01:02") == null);
}
