/// IPv4 — parsing, sending, and protocol dispatch.

const uart = @import("uart.zig");
const ethernet = @import("ethernet.zig");
const checksum = @import("checksum.zig");
const arp = @import("arp.zig");
const icmp = @import("icmp.zig");
const udp = @import("udp.zig");
const tcp = @import("tcp.zig");
const nic = @import("nic.zig");

const IP_HEADER_SIZE: usize = 20;

pub const PROTO_ICMP: u8 = 1;
pub const PROTO_TCP: u8 = 6;
pub const PROTO_UDP: u8 = 17;

// Static network config — detect GCE vs QEMU at boot.
// GCE: IP from instance metadata (set in boot.zig), /20 subnet.
// QEMU SLIRP: 10.0.2.15, gateway 10.0.2.2, /24 subnet.
pub var our_ip: u32 = 0x0A00020F; // 10.0.2.15 (overridden for GCE)
pub var gateway_ip: u32 = 0x0A000202; // 10.0.2.2 (overridden for GCE)
pub var subnet_mask: u32 = 0xFFFFFF00; // 255.255.255.0 (overridden for GCE)
// DNS default is a PUBLIC resolver, not QEMU's 10.0.2.3: GCE guests have no
// resolver at 10.0.2.3 (DHCP overrides this when it provides one), and SLIRP
// forwards 8.8.8.8 through the host anyway — so 8.8.8.8 works everywhere.
pub var dns_ip: u32 = 0x08080808; // 8.8.8.8 (DHCP overrides)

var ip_id_counter: u16 = 1;

/// True for 127.0.0.0/8 destinations.
pub fn isLoopback(ip: u32) bool {
    return (ip & 0xFF000000) == 0x7F000000;
}

pub fn init() void {
    arp.setOurIp(our_ip);
}

/// Parse an IPv4 packet. Returns header info and payload.
pub fn parse(data: []const u8) ?struct { src_ip: u32, dst_ip: u32, proto: u8, ttl: u8, payload: []const u8 } {
    if (data.len < IP_HEADER_SIZE) return null;

    // Version + IHL
    const version = data[0] >> 4;
    const ihl = data[0] & 0x0F;
    if (version != 4 or ihl < 5) return null;

    const header_len: usize = @as(usize, ihl) * 4;
    const total_len = ethernet.getU16BE(data[2..4]);
    if (data.len < total_len) return null;

    // Verify header checksum
    const hdr_cksum = checksum.internetChecksum(data[0..header_len]);
    if (hdr_cksum != 0) return null;

    const proto = data[9];
    const ttl = data[8];
    const src_ip = ethernet.getU32BE(data[12..16]);
    const dst_ip = ethernet.getU32BE(data[16..20]);

    const payload_start = header_len;
    const payload_end: usize = total_len;

    return .{
        .src_ip = src_ip,
        .dst_ip = dst_ip,
        .proto = proto,
        .ttl = ttl,
        .payload = data[payload_start..payload_end],
    };
}

/// Handle an incoming IPv4 packet (dispatches to ICMP/UDP/TCP).
pub fn handleIpv4(data: []const u8) void {
    const parsed = parse(data) orelse return;

    // Only accept packets addressed to us (or broadcast)
    if (parsed.dst_ip != our_ip and parsed.dst_ip != 0xFFFFFFFF) return;

    switch (parsed.proto) {
        PROTO_ICMP => icmp.handleIcmp(parsed.src_ip, parsed.payload, parsed.ttl),
        PROTO_UDP => udp.handleUdp(parsed.src_ip, parsed.payload),
        PROTO_TCP => tcp.handleTcp(parsed.src_ip, parsed.payload),
        else => {},
    }
}

/// Send an IPv4 packet. Returns true on success.
///
/// Loopback: destinations in 127.0.0.0/8 or equal to our own IP never touch
/// ARP or the NIC — the finished packet is queued on the loopback ring and
/// delivered to the local receive dispatch from net.poll(). For 127/8 the
/// source address is normalized to the destination (127.x.y.z) so both
/// connection endpoints observe the same address pair; for dst == our_ip the
/// normal our_ip source already matches on both sides.
pub fn send(proto: u8, dst_ip: u32, payload: []const u8) bool {
    if (payload.len > 1480) return false; // MTU 1500 - 20 byte IP header

    const local_dst = isLoopback(dst_ip) or dst_ip == our_ip;
    const src_ip: u32 = if (isLoopback(dst_ip)) dst_ip else our_ip;

    // Build IPv4 header
    var ip_pkt: [1500]u8 = undefined;
    const total_len: u16 = @truncate(IP_HEADER_SIZE + payload.len);

    ip_pkt[0] = 0x45; // version=4, IHL=5
    ip_pkt[1] = 0; // DSCP/ECN
    ethernet.putU16BE(ip_pkt[2..4], total_len);
    ethernet.putU16BE(ip_pkt[4..6], ip_id_counter);
    ip_id_counter +%= 1;
    ip_pkt[6] = 0x40; // Don't Fragment
    ip_pkt[7] = 0;
    ip_pkt[8] = 64; // TTL
    ip_pkt[9] = proto;
    ip_pkt[10] = 0; // checksum (placeholder)
    ip_pkt[11] = 0;
    ethernet.putU32BE(ip_pkt[12..16], src_ip);
    ethernet.putU32BE(ip_pkt[16..20], dst_ip);

    // Compute header checksum
    const cksum = checksum.internetChecksum(ip_pkt[0..IP_HEADER_SIZE]);
    ip_pkt[10] = @truncate(cksum >> 8);
    ip_pkt[11] = @truncate(cksum);

    // Copy payload
    for (0..payload.len) |i| {
        ip_pkt[IP_HEADER_SIZE + i] = payload[i];
    }

    // Local destination — queue for loopback delivery instead of NIC transmit
    if (local_dst) {
        return loopbackEnqueue(ip_pkt[0..total_len]);
    }

    // Resolve next-hop MAC via ARP
    const next_hop = if ((dst_ip & subnet_mask) == (our_ip & subnet_mask))
        dst_ip // Same subnet — send directly
    else
        gateway_ip; // Different subnet — send to gateway

    const dst_mac = arp.resolve(next_hop) orelse {
        // Try a quick ARP resolve
        const mac_result = arp.resolveBlocking(next_hop, 500);
        if (mac_result) |m| {
            return sendFrame(m, ip_pkt[0..total_len]);
        }
        return false;
    };

    return sendFrame(dst_mac, ip_pkt[0..total_len]);
}

fn sendFrame(dst_mac: [6]u8, ip_pkt: []const u8) bool {
    var frame: [1514]u8 = undefined;
    const len = ethernet.build(&frame, dst_mac, nic.mac, ethernet.ETH_P_IP, ip_pkt);
    if (len == 0) return false;
    return nic.transmit(frame[0..len]);
}

// ---- Loopback delivery ring ----
//
// Design: queued delivery, NOT synchronous dispatch. Two reasons:
//  1. Stack depth — a synchronous loopback would recurse one full
//     TCP-handler + 1500-byte packet buffer frame per segment exchanged
//     (data → ACK → next segment → …), unbounded for a large transfer.
//  2. Locking — tcp_lock is held across sendSegment → ipv4.send; a
//     synchronous dispatch into handleTcp would re-acquire tcp_lock and
//     self-deadlock. Enqueueing is lock-free, so it is safe under tcp_lock.
// Producers (any CPU, syscall or poll context) reserve a slot with a CAS on
// lb_tail and publish it with a release-store on `ready`; the single consumer
// (net.poll under its poll_busy guard) drains in order and stops at the first
// unpublished slot. A full ring drops the packet — send() returns false and
// the TCP retransmit path recovers, same as a full NIC TX ring.

const LB_RING_SIZE: usize = 16; // power of two
const LB_PKT_MAX: usize = 1500;

const LbSlot = struct {
    len: u16 = 0,
    ready: u8 = 0,
    data: [LB_PKT_MAX]u8 = undefined,
};

var lb_slots: [LB_RING_SIZE]LbSlot = @splat(.{});
var lb_head: usize = 0; // consumer index (only net.poll advances)
var lb_tail: usize = 0; // producer reservation index (CAS)

fn loopbackEnqueue(ip_pkt: []const u8) bool {
    if (ip_pkt.len > LB_PKT_MAX) return false;
    while (true) {
        const tail = @atomicLoad(usize, &lb_tail, .monotonic);
        const head = @atomicLoad(usize, &lb_head, .acquire);
        if (tail -% head >= LB_RING_SIZE) return false; // ring full — drop
        if (@cmpxchgWeak(usize, &lb_tail, tail, tail +% 1, .acq_rel, .monotonic) == null) {
            const slot = &lb_slots[tail % LB_RING_SIZE];
            slot.len = @truncate(ip_pkt.len);
            @memcpy(slot.data[0..ip_pkt.len], ip_pkt);
            @atomicStore(u8, &slot.ready, 1, .release);
            return true;
        }
    }
}

/// Drain queued loopback packets. Called from net.poll() only (single
/// consumer, serialized by poll_busy). Handlers invoked here may enqueue
/// replies; those are picked up within the same drain until the budget is
/// spent, so a full handshake or several data/ACK exchanges complete per poll.
pub fn loopbackDrain() void {
    var budget: usize = 64;
    while (budget > 0) : (budget -= 1) {
        const head = @atomicLoad(usize, &lb_head, .monotonic);
        const tail = @atomicLoad(usize, &lb_tail, .acquire);
        if (head == tail) break;
        const slot = &lb_slots[head % LB_RING_SIZE];
        if (@atomicLoad(u8, &slot.ready, .acquire) == 0) break; // producer mid-copy
        deliverLocal(slot.data[0..slot.len]);
        @atomicStore(u8, &slot.ready, 0, .monotonic);
        @atomicStore(usize, &lb_head, head +% 1, .release);
    }
}

/// Local receive dispatch for loopback packets. Unlike handleIpv4() this
/// accepts 127.0.0.0/8 destinations — deliberately NOT merged into the NIC
/// receive path, so 127/8 packets arriving from the wire (martians) are
/// still dropped there.
fn deliverLocal(data: []const u8) void {
    const parsed = parse(data) orelse return;
    if (!isLoopback(parsed.dst_ip) and parsed.dst_ip != our_ip) return;

    switch (parsed.proto) {
        PROTO_ICMP => icmp.handleIcmp(parsed.src_ip, parsed.payload, parsed.ttl),
        PROTO_UDP => udp.handleUdp(parsed.src_ip, parsed.payload),
        PROTO_TCP => tcp.handleTcp(parsed.src_ip, parsed.payload),
        else => {},
    }
}
