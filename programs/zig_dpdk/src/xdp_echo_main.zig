/// AF_XDP echo test for zig_dpdk.
///
/// Standalone executable, not part of `zig build test`. Built with
/// `zig build xdp-echo` for a Linux target; run as root:
///
///   sudo zig-dpdk-xdp-echo <iface> [seconds]
///
/// Binds the af_xdp driver to queue 0 of <iface>. Every IPv4/UDP frame that
/// arrives has its Ethernet, IP and UDP endpoints swapped in place and the
/// same buffer is transmitted back, so a sender sees its datagram return from
/// the address it sent to. Swapping source and destination leaves the IP and
/// UDP checksums valid. ARP requests for the interface's address are answered,
/// since the kernel no longer sees them. Every other frame is counted and
/// dropped.
///
/// The interface must deliver all traffic to queue 0 (`ethtool -L <iface> rx 1
/// tx 1`): the XDP program passes other queues' packets on to the kernel.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("core/config.zig");
const mbuf_mod = @import("core/mbuf.zig");
const pmd = @import("drivers/pmd.zig");
const af_xdp = @import("drivers/af_xdp.zig");
const arp = @import("net/arp.zig");

const MBuf = mbuf_mod.MBuf;
const print = std.debug.print;

const ETH_HLEN: usize = 14;
const ETHERTYPE_IPV4: u16 = 0x0800;
const ETHERTYPE_ARP: u16 = 0x0806;
const IPPROTO_UDP: u8 = 17;

const Counters = struct {
    rx: u64 = 0,
    echoed: u64 = 0,
    tx: u64 = 0,
    tx_dropped: u64 = 0,
    arp: u64 = 0,
    arp_replies: u64 = 0,
    ipv4_other: u64 = 0,
    other: u64 = 0,
    malformed: u64 = 0,
};

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn swapBytes(a: []u8, b: []u8) void {
    for (a, b) |*x, *y| {
        const t = x.*;
        x.* = y.*;
        y.* = t;
    }
}

const Kind = enum { udp, arp, ipv4_other, other, malformed };

/// Classify a frame and, if it is IPv4/UDP, turn it into its own reply.
fn echoInPlace(frame: []u8) Kind {
    if (frame.len < ETH_HLEN) return .malformed;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    if (ethertype == ETHERTYPE_ARP) return .arp;
    if (ethertype != ETHERTYPE_IPV4) return .other;

    if (frame.len < ETH_HLEN + 20) return .malformed;
    const ip = frame[ETH_HLEN..];
    if (ip[0] >> 4 != 4) return .malformed;
    const ihl: usize = @as(usize, ip[0] & 0x0F) * 4;
    if (ihl < 20 or ip.len < ihl + 8) return .malformed;
    if (ip[9] != IPPROTO_UDP) return .ipv4_other;
    // A fragment other than the first carries no UDP header.
    if (std.mem.readInt(u16, ip[6..8], .big) & 0x1FFF != 0) return .ipv4_other;

    swapBytes(frame[0..6], frame[6..12]);
    swapBytes(ip[12..16], ip[16..20]);
    const udp = ip[ihl..];
    swapBytes(udp[0..2], udp[2..4]);
    return .udp;
}

/// Turn an ARP request for `our_ip` into its reply, in place. False for any
/// other ARP frame.
fn arpReplyInPlace(frame: []u8, our_mac: pmd.MacAddr, our_ip: [4]u8) bool {
    const header = arp.parse(frame[ETH_HLEN..]) orelse return false;
    if (header.op() != .request or !std.mem.eql(u8, &header.target_ip, &our_ip)) return false;
    // The reply is built from the request and written over it: work from a copy.
    const request = header.*;
    return arp.buildReply(frame, our_mac, &request) != null;
}

/// The interface's IPv4 address (ioctl SIOCGIFADDR), which the kernel keeps
/// while the queue's traffic goes to this program.
fn interfaceIpv4(name: []const u8) ?[4]u8 {
    const linux = std.os.linux;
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

// Exported by hand so that a test build, whose runner has its own `main`,
// does not export a second one.
comptime {
    if (!builtin.is_test) @export(&main, .{ .name = "main" });
}

pub fn main(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    run(argc, argv) catch |err| {
        print("FATAL: {}\n", .{err});
        return 1;
    };
    return 0;
}

fn run(argc: c_int, argv: [*]const [*:0]const u8) !void {
    if (comptime builtin.os.tag != .linux) {
        print("zig-dpdk-xdp-echo runs on Linux only\n", .{});
        return error.Unsupported;
    }
    if (argc < 2) {
        print("Usage: zig-dpdk-xdp-echo <iface> [seconds]\n", .{});
        return error.Usage;
    }
    const iface = std.mem.span(argv[1]);
    const seconds: u64 = if (argc >= 3) try std.fmt.parseInt(u64, std.mem.span(argv[2]), 10) else 30;

    var dev_config = pmd.DeviceConfig{ .rx_ring_size = af_xdp.DEFAULT_RING_SIZE, .tx_ring_size = af_xdp.DEFAULT_RING_SIZE };
    if (iface.len >= dev_config.iface_name.len) return error.InterfaceNameTooLong;
    @memcpy(dev_config.iface_name[0..iface.len], iface);

    print("zig-dpdk-xdp-echo: {s}, queue 0, {d} s\n", .{ iface, seconds });
    const dev = try af_xdp.driver.initFn(&dev_config);
    defer dev.stop();
    print("XDP program: {s} hook\n", .{@tagName(af_xdp.attachMode(dev))});
    if (af_xdp.queueZeroCopy(dev, 0)) |zc| {
        print("socket bound: {s}\n", .{if (zc) "zero-copy" else "copy mode"});
    } else {
        print("socket bound: mode unknown (XDP_OPTIONS not readable)\n", .{});
    }
    const our_mac = dev.mac_addr;
    const our_ip = interfaceIpv4(iface);
    print("address: {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
        our_mac.bytes[0], our_mac.bytes[1], our_mac.bytes[2], our_mac.bytes[3], our_mac.bytes[4], our_mac.bytes[5],
    });
    if (our_ip) |ip| {
        print(", {d}.{d}.{d}.{d} (ARP answered)\n", .{ ip[0], ip[1], ip[2], ip[3] });
    } else {
        print(", no IPv4 address on the interface (ARP not answered)\n", .{});
    }

    var c = Counters{};
    var seen_other: u32 = 0;
    var rx_bufs: [config.max_burst_size]*MBuf = undefined;
    var tx_bufs: [config.max_burst_size]*MBuf = undefined;

    const start = nowNs();
    const deadline = start + seconds * 1_000_000_000;
    var next_report = start + 1_000_000_000;
    var last = Counters{};

    while (true) {
        const n = dev.rxBurst(0, &rx_bufs, config.max_burst_size);
        var ntx: u16 = 0;
        for (rx_bufs[0..n]) |m| {
            c.rx += 1;
            const frame = m.dataSlice();
            const kind = echoInPlace(frame);
            switch (kind) {
                .udp => {
                    c.echoed += 1;
                    tx_bufs[ntx] = m;
                    ntx += 1;
                    continue;
                },
                .arp => {
                    c.arp += 1;
                    if (our_ip) |ip| {
                        if (arpReplyInPlace(frame, our_mac, ip)) {
                            m.pkt_len = @intCast(ETH_HLEN + @sizeOf(arp.ArpHeader));
                            c.arp_replies += 1;
                            tx_bufs[ntx] = m;
                            ntx += 1;
                            continue;
                        }
                    }
                },
                .ipv4_other => c.ipv4_other += 1,
                .other => c.other += 1,
                .malformed => c.malformed += 1,
            }
            if (seen_other < 8 and frame.len >= ETH_HLEN) {
                seen_other += 1;
                print("  not echoed: {s} len={d} ethertype=0x{x:0>4} src={x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}\n", .{
                    @tagName(kind), frame.len, std.mem.readInt(u16, frame[12..14], .big),
                    frame[6],       frame[7],  frame[8],
                    frame[9],       frame[10], frame[11],
                });
            }
            m.free();
        }

        // Hand the replies to the driver; a full TX ring empties as the kernel
        // completes earlier frames, so retry a bounded number of times.
        var sent: u16 = 0;
        var attempts: u32 = 0;
        while (sent < ntx and attempts < 10_000) : (attempts += 1) {
            sent += dev.txBurst(0, tx_bufs[sent..ntx], ntx - sent);
        }
        c.tx += sent;
        for (tx_bufs[sent..ntx]) |m| {
            c.tx_dropped += 1;
            m.free();
        }
        // With nothing to send, still let the driver reclaim completed frames.
        if (ntx == 0) _ = dev.txBurst(0, tx_bufs[0..0], 0);

        const now = nowNs();
        if (now >= next_report) {
            print("  +{d:>3}s rx={d} echoed={d} tx={d} tx_dropped={d} (last second: rx {d}, tx {d})\n", .{
                (now - start) / 1_000_000_000, c.rx,           c.echoed,
                c.tx,                          c.tx_dropped, c.rx - last.rx,
                c.tx - last.tx,
            });
            last = c;
            next_report += 1_000_000_000;
        }
        if (now >= deadline) break;
    }

    print("totals: rx={d} echoed={d} tx={d} tx_dropped={d} arp={d} arp_replies={d} ipv4_other={d} other={d} malformed={d}\n", .{
        c.rx, c.echoed, c.tx, c.tx_dropped, c.arp, c.arp_replies, c.ipv4_other, c.other, c.malformed,
    });
}

const testing = std.testing;

test "xdp_echo: an IPv4/UDP frame becomes its own reply" {
    // Ethernet (dst 02:..:01, src 02:..:02), IPv4 10.0.0.1 -> 10.0.0.2, UDP 1111 -> 2222
    var frame = [_]u8{
        0x02, 0, 0, 0, 0, 0x01, 0x02, 0, 0, 0, 0, 0x02, 0x08, 0x00,
        0x45, 0,    0,    29,   0,    0,    0x40, 0,    64,   17, 0, 0,
        10,   0,    0,    1,    10,   0,    0,    2,
        0x04, 0x57, 0x08, 0xAE, 0,    9,    0,    0,
        0x58,
    };
    try testing.expectEqual(Kind.udp, echoInPlace(&frame));
    try testing.expectEqualSlices(u8, &.{ 0x02, 0, 0, 0, 0, 0x02 }, frame[0..6]);
    try testing.expectEqualSlices(u8, &.{ 0x02, 0, 0, 0, 0, 0x01 }, frame[6..12]);
    try testing.expectEqualSlices(u8, &.{ 10, 0, 0, 2, 10, 0, 0, 1 }, frame[26..34]);
    try testing.expectEqual(@as(u16, 2222), std.mem.readInt(u16, frame[34..36], .big));
    try testing.expectEqual(@as(u16, 1111), std.mem.readInt(u16, frame[36..38], .big));
    try testing.expectEqual(@as(u8, 0x58), frame[42]);
}

test "xdp_echo: an ARP request for our address becomes the reply" {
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

test "xdp_echo: frames that are not IPv4/UDP are left alone" {
    var arp_frame: [42]u8 = @splat(0);
    arp_frame[12] = 0x08;
    arp_frame[13] = 0x06;
    try testing.expectEqual(Kind.arp, echoInPlace(&arp_frame));
    var tcp: [54]u8 = @splat(0);
    tcp[12] = 0x08;
    tcp[14] = 0x45;
    tcp[23] = 6; // protocol: TCP
    const before = tcp;
    try testing.expectEqual(Kind.ipv4_other, echoInPlace(&tcp));
    try testing.expectEqualSlices(u8, &before, &tcp);
    var short = [_]u8{ 1, 2, 3 };
    try testing.expectEqual(Kind.malformed, echoInPlace(&short));
}
