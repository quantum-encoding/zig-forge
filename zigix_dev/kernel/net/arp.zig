/// ARP — Address Resolution Protocol.
/// Static ARP table with request/reply handling.

const serial = @import("../arch/x86_64/serial.zig");
const idt = @import("../arch/x86_64/idt.zig");
const ethernet = @import("ethernet.zig");
const nic = @import("../drivers/nic.zig");

const ARP_HTYPE_ETHER: u16 = 1;
const ARP_PTYPE_IPV4: u16 = 0x0800;
const ARP_OP_REQUEST: u16 = 1;
const ARP_OP_REPLY: u16 = 2;

// ARP packet: 28 bytes for Ethernet+IPv4
const ARP_PKT_SIZE: usize = 28;

const ArpEntry = struct {
    ip: u32,
    mac_addr: [6]u8,
    valid: bool,
    // Last touch (tick) — refreshed on update and successful resolve so a
    // full table evicts the least-recently-used neighbor instead of never
    // caching a 65th one.
    last_used: u64 = 0,
};

const ARP_TABLE_SIZE: usize = 64;
var arp_table: [ARP_TABLE_SIZE]ArpEntry = @as([ARP_TABLE_SIZE]ArpEntry, @splat(.{
    .ip = 0,
    .mac_addr = .{ 0, 0, 0, 0, 0, 0 },
    .valid = false,
}));

/// Our IP address (host byte order)
var our_ip: u32 = 0;

pub fn setOurIp(ip: u32) void {
    our_ip = ip;
}

/// Handle an incoming ARP packet (payload after Ethernet header).
pub fn handleArp(data: []const u8) void {
    if (data.len < ARP_PKT_SIZE) return;

    const htype = ethernet.getU16BE(data[0..2]);
    const ptype = ethernet.getU16BE(data[2..4]);
    const hlen = data[4];
    const plen = data[5];
    const oper = ethernet.getU16BE(data[6..8]);

    if (htype != ARP_HTYPE_ETHER or ptype != ARP_PTYPE_IPV4 or hlen != 6 or plen != 4) return;

    // Extract sender/target
    var sha: [6]u8 = undefined;
    for (0..6) |i| sha[i] = data[8 + i];
    const spa = ethernet.getU32BE(data[14..18]);
    // tha at data[18..24] (not needed for processing)
    const tpa = ethernet.getU32BE(data[24..28]);

    // Update ARP table with sender's info
    updateTable(spa, sha);

    if (oper == ARP_OP_REQUEST and tpa == our_ip) {
        // Reply: swap sender/target, set our MAC
        sendReply(sha, spa);
    }
}

/// Resolve an IP to a MAC address. Returns null if not in table.
pub fn resolve(ip: u32) ?[6]u8 {
    for (0..ARP_TABLE_SIZE) |i| {
        if (arp_table[i].valid and arp_table[i].ip == ip) {
            arp_table[i].last_used = idt.getTickCount();
            return arp_table[i].mac_addr;
        }
    }
    return null;
}

/// Send an ARP request for target_ip.
pub fn sendRequest(target_ip: u32) void {
    var arp_pkt: [ARP_PKT_SIZE]u8 = undefined;

    // Build ARP request
    ethernet.putU16BE(arp_pkt[0..2], ARP_HTYPE_ETHER);
    ethernet.putU16BE(arp_pkt[2..4], ARP_PTYPE_IPV4);
    arp_pkt[4] = 6; // hlen
    arp_pkt[5] = 4; // plen
    ethernet.putU16BE(arp_pkt[6..8], ARP_OP_REQUEST);

    // Sender: our MAC + IP
    for (0..6) |i| arp_pkt[8 + i] = nic.mac[i];
    ethernet.putU32BE(arp_pkt[14..18], our_ip);

    // Target: zero MAC + target IP
    for (0..6) |i| arp_pkt[18 + i] = 0;
    ethernet.putU32BE(arp_pkt[24..28], target_ip);

    // Wrap in Ethernet frame (broadcast)
    var frame: [ethernet.ETH_HEADER_SIZE + ARP_PKT_SIZE]u8 = undefined;
    const broadcast = [6]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    _ = ethernet.build(&frame, broadcast, nic.mac, ethernet.ETH_P_ARP, &arp_pkt);

    _ = nic.transmit(&frame);
}

/// Blocking ARP resolve — send request, poll for reply.
/// timeout_ticks: number of timer ticks to wait (~10ms each at 100Hz).
///
/// Tick-based wait (ported from the aarch64 tree): RX is polled through the
/// nic.zig dispatch, so the wait works identically on virtio-net, gvnic and
/// rtl8126. The previous implementation spun a fixed 50M-iteration budget,
/// which tied the effective timeout to CPU speed and ignored timeout_ticks.
///
/// NOTE: This function may be called with IF=0 (e.g. from timer IRQ context).
/// The tick counter still advances in that case on SMP — every online CPU's
/// LAPIC timer increments it — but with a single online CPU and IF=0 it
/// freezes. The stagnation failsafe below bounds the wait for that case
/// (~50M pause iterations, matching the old spin budget) instead of hanging.
pub fn resolveBlocking(ip: u32, timeout_ticks: u32) ?[6]u8 {
    const net = @import("net.zig");

    // Check table first
    if (resolve(ip)) |m| return m;

    // Send request
    sendRequest(ip);

    // RX-ring ownership: the NIC kernel rx_ring is single-consumer.
    // - IF=0 → we are in IRQ context, i.e. inside net.poll()'s call chain
    //   (the only IRQ-context path that reaches ipv4.send → resolveBlocking).
    //   poll_busy is already held by this CPU, so touching the ring directly
    //   is safe — and try-acquiring would self-deadlock the wait.
    // - IF=1 → syscall context; another CPU's timer tick may be inside
    //   net.poll() concurrently. Consume the ring ONLY under the poll guard;
    //   when the guard is busy, the concurrent poll() dispatches the ARP
    //   reply into the table for us and the resolve(ip) re-check picks it up.
    const rflags = asm volatile (
        \\pushfq
        \\popq %[f]
        : [f] "=r" (-> u64),
    );
    const in_irq_ctx = (rflags & 0x200) == 0;

    const start = idt.getTickCount();
    var last_tick = start;
    var stagnant_polls: u32 = 0;
    while (idt.getTickCount() -% start < timeout_ticks) {
        // Poll the active NIC RX path for the ARP reply
        if (in_irq_ctx) {
            processRxPackets();
        } else if (net.pollGuardTryAcquire()) {
            processRxPackets();
            net.pollGuardRelease();
        }
        if (resolve(ip)) |m| return m;

        // Brief pause window between device polls (same cadence as before)
        var p: u32 = 0;
        while (p < 10_000) : (p += 1) {
            asm volatile ("pause");
        }

        const now = idt.getTickCount();
        if (now == last_tick) {
            stagnant_polls += 1;
            // Ticks frozen (single CPU, IF=0) — fall back to a bounded spin.
            if (stagnant_polls > 5_000) return null;
        } else {
            last_tick = now;
            stagnant_polls = 0;
        }
    }

    return null;
}

fn processRxPackets() void {
    // Check the active NIC (virtio-net / gvnic / rtl8126) for received
    // packets and process any ARP replies.
    nic.handleIrq();

    while (nic.receive()) |pkt| {
        if (ethernet.parse(pkt.data)) |parsed| {
            if (parsed.hdr.ethertype == ethernet.ETH_P_ARP) {
                handleArp(parsed.payload);
            }
        }
        nic.receiveConsume();
    }
}

fn sendReply(dst_mac: [6]u8, dst_ip: u32) void {
    var arp_pkt: [ARP_PKT_SIZE]u8 = undefined;

    ethernet.putU16BE(arp_pkt[0..2], ARP_HTYPE_ETHER);
    ethernet.putU16BE(arp_pkt[2..4], ARP_PTYPE_IPV4);
    arp_pkt[4] = 6;
    arp_pkt[5] = 4;
    ethernet.putU16BE(arp_pkt[6..8], ARP_OP_REPLY);

    // Sender: us
    for (0..6) |i| arp_pkt[8 + i] = nic.mac[i];
    ethernet.putU32BE(arp_pkt[14..18], our_ip);

    // Target: requester
    for (0..6) |i| arp_pkt[18 + i] = dst_mac[i];
    ethernet.putU32BE(arp_pkt[24..28], dst_ip);

    var frame: [ethernet.ETH_HEADER_SIZE + ARP_PKT_SIZE]u8 = undefined;
    _ = ethernet.build(&frame, dst_mac, nic.mac, ethernet.ETH_P_ARP, &arp_pkt);
    _ = nic.transmit(&frame);
}

fn updateTable(ip: u32, mac_addr: [6]u8) void {
    const now = idt.getTickCount();
    // Update existing entry
    for (0..ARP_TABLE_SIZE) |i| {
        if (arp_table[i].valid and arp_table[i].ip == ip) {
            arp_table[i].mac_addr = mac_addr;
            arp_table[i].last_used = now;
            return;
        }
    }
    // Add new entry — prefer a free slot, else evict least-recently-used
    var slot: usize = ARP_TABLE_SIZE;
    var oldest_tick: u64 = ~@as(u64, 0);
    for (0..ARP_TABLE_SIZE) |i| {
        if (!arp_table[i].valid) {
            slot = i;
            break;
        }
        if (arp_table[i].last_used < oldest_tick) {
            oldest_tick = arp_table[i].last_used;
            slot = i;
        }
    }
    arp_table[slot].ip = ip;
    arp_table[slot].mac_addr = mac_addr;
    arp_table[slot].valid = true;
    arp_table[slot].last_used = now;

    serial.writeString("[net]  ARP: ");
    ethernet.writeIpAddr(ip);
    serial.writeString(" -> ");
    for (0..6) |j| {
        if (j > 0) serial.writeByte(':');
        writeHex8(mac_addr[j]);
    }
    serial.writeString("\n");
}

fn writeHex8(val: u8) void {
    const hex = "0123456789abcdef";
    serial.writeByte(hex[@as(usize, val >> 4)]);
    serial.writeByte(hex[@as(usize, val & 0xf)]);
}
