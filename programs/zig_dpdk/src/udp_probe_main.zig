/// UDP probe: the traffic source for zig-dpdk-xdp-echo.
///
/// Standalone executable, not part of `zig build test`. Built with
/// `zig build udp-probe` for a Linux target:
///
///   zig-dpdk-udp-probe <dst-ipv4> <port> <count> <pps> [payload-bytes]
///
/// Sends <count> datagrams to an echo at <pps> through an ordinary kernel
/// socket, each carrying its sequence number and send time, and matches what
/// comes back. Reports how many returned, how many were duplicated or
/// damaged, and the round-trip time distribution.
///
/// It measures the echo together with this machine's own kernel stack: the
/// times are a ceiling on the echo's latency, not a measurement of it.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const print = std.debug.print;

const HEADER_LEN: usize = 16; // sequence (u64 LE) + send time in ns (u64 LE)
const MAX_PAYLOAD: usize = 1400;
const MSG_DONTWAIT: u32 = 0x40;
const UNSEEN: u32 = std.math.maxInt(u32);

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn failed(rc: usize) bool {
    return @as(isize, @bitCast(rc)) < 0;
}

fn parseIpv4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 4) return null;
        out[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (i == 4) out else null;
}

/// The byte every payload position past the header must hold for `seq`.
inline fn fillByte(seq: u64, pos: usize) u8 {
    return @truncate(seq +% pos);
}

const Results = struct {
    received: u64 = 0,
    duplicates: u64 = 0,
    damaged: u64 = 0,
    unknown: u64 = 0,
};

/// Take every datagram waiting on the socket and record it.
fn drain(fd: i32, payload_len: usize, rtt_ns: []u32, r: *Results) void {
    var buf: [MAX_PAYLOAD + 64]u8 = undefined;
    while (true) {
        const rc = linux.recvfrom(fd, &buf, buf.len, MSG_DONTWAIT, null, null);
        if (failed(rc)) return;
        const now = nowNs();
        if (rc != payload_len) {
            r.damaged += 1;
            continue;
        }
        const seq = std.mem.readInt(u64, buf[0..8], .little);
        const sent_at = std.mem.readInt(u64, buf[8..16], .little);
        if (seq >= rtt_ns.len) {
            r.unknown += 1;
            continue;
        }
        var intact = true;
        for (buf[HEADER_LEN..payload_len], HEADER_LEN..) |byte, pos| {
            if (byte != fillByte(seq, pos)) {
                intact = false;
                break;
            }
        }
        if (!intact) {
            r.damaged += 1;
            continue;
        }
        const index: usize = @intCast(seq);
        if (rtt_ns[index] != UNSEEN) {
            r.duplicates += 1;
            continue;
        }
        const elapsed = now -| sent_at;
        rtt_ns[index] = @intCast(@min(elapsed, UNSEEN - 1));
        r.received += 1;
    }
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
        print("zig-dpdk-udp-probe runs on Linux only\n", .{});
        return error.Unsupported;
    }
    if (argc < 5) {
        print("Usage: zig-dpdk-udp-probe <dst-ipv4> <port> <count> <pps> [payload-bytes]\n", .{});
        return error.Usage;
    }
    const dst_ip = parseIpv4(std.mem.span(argv[1])) orelse return error.BadAddress;
    const port = try std.fmt.parseInt(u16, std.mem.span(argv[2]), 10);
    const count = try std.fmt.parseInt(u32, std.mem.span(argv[3]), 10);
    const pps = try std.fmt.parseInt(u64, std.mem.span(argv[4]), 10);
    const payload_len: usize = if (argc >= 6) try std.fmt.parseInt(usize, std.mem.span(argv[5]), 10) else 64;
    if (payload_len < HEADER_LEN or payload_len > MAX_PAYLOAD) return error.BadPayloadSize;
    if (count == 0 or pps == 0) return error.BadCount;

    const sock_rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    if (failed(sock_rc)) return error.SocketFailed;
    const fd: i32 = @intCast(sock_rc);
    defer _ = linux.close(fd);

    // sockaddr_in: family (host order), port and address (network order).
    var dst: [16]u8 = @splat(0);
    std.mem.writeInt(u16, dst[0..2], linux.AF.INET, .little);
    std.mem.writeInt(u16, dst[2..4], port, .big);
    @memcpy(dst[4..8], &dst_ip);
    // Connected, so only the echo's own replies are delivered to this socket.
    if (failed(linux.connect(fd, @ptrCast(&dst), dst.len))) return error.ConnectFailed;

    const rtt_ns = try std.heap.page_allocator.alloc(u32, count);
    defer std.heap.page_allocator.free(rtt_ns);
    @memset(rtt_ns, UNSEEN);

    print("zig-dpdk-udp-probe: {d} datagrams of {d} bytes to {d}.{d}.{d}.{d}:{d} at {d}/s\n", .{
        count, payload_len, dst_ip[0], dst_ip[1], dst_ip[2], dst_ip[3], port, pps,
    });

    var r = Results{};
    var send_failed: u64 = 0;
    var packet: [MAX_PAYLOAD]u8 = undefined;
    const gap_ns: u64 = 1_000_000_000 / pps;
    const start = nowNs();

    var seq: u64 = 0;
    while (seq < count) : (seq += 1) {
        const due = start + seq * gap_ns;
        while (nowNs() < due) drain(fd, payload_len, rtt_ns, &r);

        std.mem.writeInt(u64, packet[0..8], seq, .little);
        std.mem.writeInt(u64, packet[8..16], nowNs(), .little);
        for (packet[HEADER_LEN..payload_len], HEADER_LEN..) |*byte, pos| byte.* = fillByte(seq, pos);
        if (failed(linux.sendto(fd, &packet, payload_len, 0, null, 0))) send_failed += 1;
    }
    const send_done = nowNs();

    // Late replies: up to one second after the last datagram left.
    while (nowNs() < send_done + 1_000_000_000 and r.received + send_failed < count) {
        drain(fd, payload_len, rtt_ns, &r);
    }

    const sent = count - send_failed;
    const send_seconds = @as(f64, @floatFromInt(send_done - start)) / 1e9;
    print("sent {d} in {d:.3} s ({d:.0}/s), send errors {d}\n", .{
        sent, send_seconds, @as(f64, @floatFromInt(sent)) / @max(send_seconds, 1e-9), send_failed,
    });
    print("returned {d} of {d} ({d:.3}%), duplicates {d}, damaged {d}, unknown sequence {d}\n", .{
        r.received,                                                                         sent,
        if (sent == 0) 0.0 else @as(f64, @floatFromInt(r.received)) * 100.0 / @as(f64, @floatFromInt(sent)),
        r.duplicates,                                                                       r.damaged,
        r.unknown,
    });

    // Round-trip times of the datagrams that came back, in place.
    var n: usize = 0;
    for (rtt_ns) |v| {
        if (v != UNSEEN) {
            rtt_ns[n] = v;
            n += 1;
        }
    }
    if (n == 0) return;
    const seen = rtt_ns[0..n];
    std.mem.sort(u32, seen, {}, std.sort.asc(u32));
    var sum: u64 = 0;
    for (seen) |v| sum += v;
    const us = struct {
        fn of(ns: u64) f64 {
            return @as(f64, @floatFromInt(ns)) / 1000.0;
        }
    }.of;
    print("round trip (us): min {d:.1}  p50 {d:.1}  p99 {d:.1}  p99.9 {d:.1}  max {d:.1}  mean {d:.1}\n", .{
        us(seen[0]),               us(seen[n / 2]),     us(seen[@min(n - 1, n * 99 / 100)]),
        us(seen[@min(n - 1, n * 999 / 1000)]), us(seen[n - 1]), us(sum / n),
    });
}

const testing = std.testing;

test "udp_probe: dotted IPv4 parsing" {
    try testing.expectEqual([4]u8{ 10, 61, 0, 3 }, parseIpv4("10.61.0.3").?);
    try testing.expect(parseIpv4("10.61.0") == null);
    try testing.expect(parseIpv4("10.61.0.3.1") == null);
    try testing.expect(parseIpv4("10.61.0.256") == null);
    try testing.expect(parseIpv4("ten.61.0.3") == null);
}
