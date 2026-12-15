/// AF_XDP traffic generator for zig_dpdk.
///
/// Standalone executable, not part of `zig build test`. Built with
/// `zig build xdp-blast` for a Linux target; run as root:
///
///   sudo zig-dpdk-xdp-blast <iface> <next-hop-mac> <dst-ipv4> <port> <seconds> [pps] [payload-bytes]
///
/// Transmits UDP datagrams to <dst-ipv4>:<port> through the af_xdp driver on
/// queue 0 of <iface>, as fast as the TX ring takes them or at <pps>, and
/// receives on the same queue what an echo (zig-dpdk-xdp-echo) sends back.
/// Reports the rates in both directions, how many returned, and the
/// round-trip time distribution, measured from handing a frame to the driver
/// to taking its echo from the driver.
///
/// <next-hop-mac> is the address frames are sent to: the peer's on a shared
/// wire, the subnet gateway's on a routed network (`ip neigh show dev
/// <iface>` before starting).
const std = @import("std");
const builtin = @import("builtin");
const config = @import("core/config.zig");
const mbuf_mod = @import("core/mbuf.zig");
const pmd = @import("drivers/pmd.zig");
const af_xdp = @import("drivers/af_xdp.zig");
const checksum = @import("net/checksum.zig");
const util = @import("net_tool_util.zig");

const MBuf = mbuf_mod.MBuf;
const print = std.debug.print;
const ETH_HLEN = util.ETH_HLEN;

const SRC_PORT: u16 = 9001;
const HEADERS_LEN: usize = ETH_HLEN + 20 + 8;
/// Payload: magic, sequence number, send time.
const MAGIC: u32 = 0x5a44504b; // "ZDPK"
const MIN_PAYLOAD: usize = 4 + 8 + 8;
const MAX_PAYLOAD: usize = 1400;

/// Round-trip times in 1 µs buckets; the last bucket holds everything slower.
const Histogram = struct {
    const BUCKETS: usize = 4096;
    counts: [BUCKETS + 1]u64 = @splat(0),
    total: u64 = 0,
    sum_ns: u64 = 0,
    min_ns: u64 = std.math.maxInt(u64),
    max_ns: u64 = 0,

    fn record(self: *Histogram, ns: u64) void {
        self.counts[@min(ns / 1000, BUCKETS)] += 1;
        self.total += 1;
        self.sum_ns += ns;
        self.min_ns = @min(self.min_ns, ns);
        self.max_ns = @max(self.max_ns, ns);
    }

    /// Upper edge, in µs, of the bucket holding the `per_mille`-th sample.
    fn percentileUs(self: *const Histogram, per_mille: u64) u64 {
        if (self.total == 0) return 0;
        const rank = @max(1, (self.total * per_mille + 999) / 1000);
        var seen: u64 = 0;
        for (self.counts, 0..) |n, bucket| {
            seen += n;
            if (seen >= rank) return bucket + 1;
        }
        return BUCKETS + 1;
    }
};

/// Ethernet + IPv4 + UDP headers for one flow. The UDP checksum is zero,
/// which IPv4 permits and which spares a per-packet sum.
fn buildHeaders(out: *[HEADERS_LEN]u8, dst_mac: pmd.MacAddr, src_mac: pmd.MacAddr, src_ip: [4]u8, dst_ip: [4]u8, dst_port: u16, payload_len: usize) void {
    @memcpy(out[0..6], &dst_mac.bytes);
    @memcpy(out[6..12], &src_mac.bytes);
    std.mem.writeInt(u16, out[12..14], util.ETHERTYPE_IPV4, .big);

    const ip = out[ETH_HLEN .. ETH_HLEN + 20];
    @memset(ip, 0);
    ip[0] = 0x45;
    std.mem.writeInt(u16, ip[2..4], @intCast(20 + 8 + payload_len), .big);
    ip[6] = 0x40; // don't fragment
    ip[8] = 64; // TTL
    ip[9] = util.IPPROTO_UDP;
    @memcpy(ip[12..16], &src_ip);
    @memcpy(ip[16..20], &dst_ip);
    std.mem.writeInt(u16, ip[10..12], checksum.ipv4HeaderChecksum(ip), .big);

    const udp = out[ETH_HLEN + 20 ..];
    std.mem.writeInt(u16, udp[0..2], SRC_PORT, .big);
    std.mem.writeInt(u16, udp[2..4], dst_port, .big);
    std.mem.writeInt(u16, udp[4..6], @intCast(8 + payload_len), .big);
    std.mem.writeInt(u16, udp[6..8], 0, .big);
}

/// The send time carried by an echo of one of our datagrams, or null if the
/// frame is anything else.
fn echoedSendTime(frame: []const u8) ?u64 {
    if (frame.len < HEADERS_LEN + MIN_PAYLOAD) return null;
    if (std.mem.readInt(u16, frame[12..14], .big) != util.ETHERTYPE_IPV4) return null;
    const ip = frame[ETH_HLEN..];
    if (ip[0] != 0x45 or ip[9] != util.IPPROTO_UDP) return null;
    const udp = ip[20..];
    if (std.mem.readInt(u16, udp[2..4], .big) != SRC_PORT) return null;
    const payload = udp[8..];
    if (std.mem.readInt(u32, payload[0..4], .little) != MAGIC) return null;
    return std.mem.readInt(u64, payload[12..20], .little);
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
        print("zig-dpdk-xdp-blast runs on Linux only\n", .{});
        return error.Unsupported;
    }
    if (argc < 6) {
        print("Usage: zig-dpdk-xdp-blast <iface> <next-hop-mac> <dst-ipv4> <port> <seconds> [pps] [payload-bytes]\n", .{});
        return error.Usage;
    }
    const iface = std.mem.span(argv[1]);
    const next_hop = util.parseMac(std.mem.span(argv[2])) orelse return error.BadMacAddress;
    const dst_ip = util.parseIpv4(std.mem.span(argv[3])) orelse return error.BadAddress;
    const dst_port = try std.fmt.parseInt(u16, std.mem.span(argv[4]), 10);
    const seconds = try std.fmt.parseInt(u64, std.mem.span(argv[5]), 10);
    const pps: u64 = if (argc >= 7) try std.fmt.parseInt(u64, std.mem.span(argv[6]), 10) else 0;
    const payload_len: usize = if (argc >= 8) try std.fmt.parseInt(usize, std.mem.span(argv[7]), 10) else 64;
    if (payload_len < MIN_PAYLOAD or payload_len > MAX_PAYLOAD) return error.BadPayloadSize;

    var dev_config = pmd.DeviceConfig{ .rx_ring_size = af_xdp.DEFAULT_RING_SIZE, .tx_ring_size = af_xdp.DEFAULT_RING_SIZE };
    if (iface.len >= dev_config.iface_name.len) return error.InterfaceNameTooLong;
    @memcpy(dev_config.iface_name[0..iface.len], iface);

    const our_ip = util.interfaceIpv4(iface) orelse return error.NoAddressOnInterface;
    const dev = try af_xdp.driver.initFn(&dev_config);
    defer dev.stop();
    const pool = af_xdp.umemPool(dev);
    const our_mac = dev.mac_addr;

    print("zig-dpdk-xdp-blast: {s} -> {d}.{d}.{d}.{d}:{d}, {d}-byte payload ({d}-byte frame), {d} s, ", .{
        iface, dst_ip[0], dst_ip[1], dst_ip[2], dst_ip[3], dst_port, payload_len, HEADERS_LEN + payload_len, seconds,
    });
    if (pps == 0) print("unpaced\n", .{}) else print("{d}/s\n", .{pps});
    print("XDP program: {s} hook, socket: {s}\n", .{
        @tagName(af_xdp.attachMode(dev)),
        if (af_xdp.queueZeroCopy(dev, 0)) |zc| (if (zc) "zero-copy" else "copy mode") else "mode unknown",
    });

    var headers: [HEADERS_LEN]u8 = undefined;
    buildHeaders(&headers, next_hop, our_mac, our_ip, dst_ip, dst_port, payload_len);
    const frame_len: u16 = @intCast(HEADERS_LEN + payload_len);

    var hist = Histogram{};
    var sent: u64 = 0;
    var returned: u64 = 0;
    var ring_full: u64 = 0;
    var pool_empty: u64 = 0;
    var arp_replies: u64 = 0;
    var other_rx: u64 = 0;
    var rx_bufs: [config.max_burst_size]*MBuf = undefined;
    var tx_bufs: [config.max_burst_size]*MBuf = undefined;

    const start = util.nowNs();
    const send_until = start + seconds * 1_000_000_000;
    // Echoes still on their way when sending stops.
    const listen_until = send_until + 200_000_000;
    var next_report = start + 1_000_000_000;
    var last_sent: u64 = 0;
    var last_returned: u64 = 0;

    while (true) {
        const now = util.nowNs();

        // ── Transmit ──
        var want: u64 = 0;
        if (now < send_until) {
            want = config.max_burst_size;
            if (pps != 0) {
                const due = (now - start) * pps / 1_000_000_000;
                want = @min(want, due -| sent);
            }
        }
        var n: u16 = 0;
        while (n < want) : (n += 1) {
            const m = pool.get() orelse {
                pool_empty += 1;
                break;
            };
            const frame = m.data()[0..frame_len];
            @memcpy(frame[0..HEADERS_LEN], &headers);
            const payload = frame[HEADERS_LEN..];
            std.mem.writeInt(u32, payload[0..4], MAGIC, .little);
            std.mem.writeInt(u64, payload[4..12], sent + n, .little);
            std.mem.writeInt(u64, payload[12..20], now, .little);
            m.pkt_len = frame_len;
            tx_bufs[n] = m;
        }
        // Also with nothing to send: txBurst is where completed frames return to the pool.
        const accepted = dev.txBurst(0, tx_bufs[0..n], n);
        sent += accepted;
        for (tx_bufs[accepted..n]) |m| {
            ring_full += 1;
            m.free();
        }

        // ── Receive ──
        const got = dev.rxBurst(0, &rx_bufs, config.max_burst_size);
        if (got > 0) {
            const rx_time = util.nowNs();
            var ntx: u16 = 0;
            for (rx_bufs[0..got]) |m| {
                const frame = m.dataSlice();
                if (echoedSendTime(frame)) |sent_at| {
                    returned += 1;
                    hist.record(rx_time -| sent_at);
                } else if (util.arpReplyInPlace(frame, our_mac, our_ip)) {
                    m.pkt_len = @intCast(util.ARP_FRAME_LEN);
                    arp_replies += 1;
                    tx_bufs[ntx] = m;
                    ntx += 1;
                    continue;
                } else {
                    other_rx += 1;
                }
                m.free();
            }
            if (ntx > 0) {
                const replied = dev.txBurst(0, tx_bufs[0..ntx], ntx);
                for (tx_bufs[replied..ntx]) |m| m.free();
            }
        }

        if (now >= next_report) {
            print("  +{d:>3}s sent {d}/s, returned {d}/s\n", .{ (now - start) / 1_000_000_000, sent - last_sent, returned - last_returned });
            last_sent = sent;
            last_returned = returned;
            next_report += 1_000_000_000;
        }
        if (now >= listen_until) break;
    }

    const secs: f64 = @floatFromInt(seconds);
    print("sent {d} ({d:.0}/s), TX ring full {d} times, pool empty {d} times\n", .{
        sent, @as(f64, @floatFromInt(sent)) / secs, ring_full, pool_empty,
    });
    print("returned {d} of {d} ({d:.3}%), ARP answered {d}, other frames {d}\n", .{
        returned,    sent,
        if (sent == 0) 0.0 else @as(f64, @floatFromInt(returned)) * 100.0 / @as(f64, @floatFromInt(sent)),
        arp_replies, other_rx,
    });
    if (hist.total > 0) {
        print("round trip (us): min {d:.1}  p50 <{d}  p99 <{d}  p99.9 <{d}  max {d:.1}  mean {d:.1}\n", .{
            @as(f64, @floatFromInt(hist.min_ns)) / 1000.0,
            hist.percentileUs(500),
            hist.percentileUs(990),
            hist.percentileUs(999),
            @as(f64, @floatFromInt(hist.max_ns)) / 1000.0,
            @as(f64, @floatFromInt(hist.sum_ns / hist.total)) / 1000.0,
        });
    }
}

const testing = std.testing;

test "xdp_blast: headers carry a valid IPv4 checksum and the right lengths" {
    var h: [HEADERS_LEN]u8 = undefined;
    const dst = pmd.MacAddr{ .bytes = .{ 0x42, 0x01, 0x0a, 0x3d, 0x00, 0x01 } };
    const src = pmd.MacAddr{ .bytes = .{ 0x42, 0x01, 0x0a, 0x3d, 0x00, 0x02 } };
    buildHeaders(&h, dst, src, .{ 10, 61, 0, 2 }, .{ 10, 61, 0, 3 }, 9000, 64);
    try testing.expectEqualSlices(u8, &dst.bytes, h[0..6]);
    try testing.expectEqualSlices(u8, &src.bytes, h[6..12]);
    try testing.expect(checksum.verify(h[ETH_HLEN .. ETH_HLEN + 20]));
    try testing.expectEqual(@as(u16, 20 + 8 + 64), std.mem.readInt(u16, h[16..18], .big));
    try testing.expectEqual(@as(u16, 8 + 64), std.mem.readInt(u16, h[38..40], .big));
    try testing.expectEqual(@as(u16, 9000), std.mem.readInt(u16, h[36..38], .big));
}

test "xdp_blast: an echo is recognised by port and magic" {
    var frame: [HEADERS_LEN + 64]u8 = @splat(0);
    const a = pmd.MacAddr{ .bytes = .{ 2, 0, 0, 0, 0, 1 } };
    // As the echo returns it: our source port is now the destination port.
    buildHeaders(frame[0..HEADERS_LEN], a, a, .{ 10, 61, 0, 3 }, .{ 10, 61, 0, 2 }, SRC_PORT, 64);
    std.mem.writeInt(u32, frame[HEADERS_LEN..][0..4], MAGIC, .little);
    std.mem.writeInt(u64, frame[HEADERS_LEN + 12 ..][0..8], 123_456_789, .little);
    try testing.expectEqual(@as(?u64, 123_456_789), echoedSendTime(&frame));

    frame[HEADERS_LEN] ^= 0xFF; // not our magic
    try testing.expectEqual(@as(?u64, null), echoedSendTime(&frame));
    frame[HEADERS_LEN] ^= 0xFF;
    std.mem.writeInt(u16, frame[36..38], 53, .big); // some other port
    try testing.expectEqual(@as(?u64, null), echoedSendTime(&frame));
    try testing.expectEqual(@as(?u64, null), echoedSendTime(frame[0..20]));
}

test "xdp_blast: histogram percentiles" {
    var h = Histogram{};
    var i: u64 = 1;
    while (i <= 1000) : (i += 1) h.record(i * 1000 - 500); // one sample in each of the buckets 0..999
    try testing.expectEqual(@as(u64, 500), h.percentileUs(500));
    try testing.expectEqual(@as(u64, 990), h.percentileUs(990));
    try testing.expectEqual(@as(u64, 1000), h.percentileUs(1000));
    h.record(10_000_000_000); // slower than the last bucket
    try testing.expectEqual(@as(u64, Histogram.BUCKETS + 1), h.percentileUs(1000));
}

test {
    _ = util;
}
