/// Network stack entry point — init and polling dispatcher.

const serial = @import("../arch/x86_64/serial.zig");
const smp = @import("../arch/x86_64/smp.zig");
const ethernet = @import("ethernet.zig");
const klog = @import("../klog/klog.zig");
const arp = @import("arp.zig");
const ipv4 = @import("ipv4.zig");
const icmp = @import("icmp.zig");
const tcp = @import("tcp.zig");
const virtio_net = @import("../drivers/nic.zig");
const zcnet = @import("zcnet.zig");

/// Network boot phase state machine (ported from the aarch64 tree).
/// Replaces an implicit "initialized" check with typed ring-ownership states.
/// Each state owns the NIC kernel rx_ring exclusively — no consumer races.
///
/// Transitions:
///   .uninitialized → .dhcp     (NIC probe complete, DHCP starts)
///   .dhcp          → .running  (DHCP complete, hand off to net.poll)
///
/// This gate is load-bearing on SMP: the APs' LAPIC timer ticks call poll()
/// while the BSP's boot-time DHCP loop is consuming the same single-consumer
/// rx_ring. Two concurrent consumers advance rx_ring_tail past rx_ring_head,
/// after which the producer's fullness check (head -% tail >= ring size) sees
/// a wrapped ~2^32 value and drops every packet forever — the NIC goes
/// permanently deaf right after boot (observed on GCE c3 as endless
/// "[gvnic] RX ring full" with zero inbound HTTP).
pub const NetPhase = enum(u32) {
    /// NIC not yet probed. net.poll is a no-op.
    uninitialized = 0,
    /// DHCP owns the rx_ring. net.poll must not touch it.
    dhcp = 1,
    /// Normal operation. net.poll owns the rx_ring.
    running = 2,
};

var net_phase: u32 = @intFromEnum(NetPhase.uninitialized);

/// Transition to a new network phase. Caller must be on the boot CPU.
pub fn setPhase(phase: NetPhase) void {
    @atomicStore(u32, &net_phase, @intFromEnum(phase), .release);
}

/// Read current phase (safe from any CPU).
pub fn getPhase() NetPhase {
    return @enumFromInt(@atomicLoad(u32, &net_phase, .acquire));
}

/// True when the phase is .running (net.poll owns the rx_ring).
pub fn isRunning() bool {
    return getPhase() == .running;
}

pub fn init() void {
    ipv4.init();

    const log = klog.scoped(.net);
    log.info("ready", .{ .ip = @as(u64, ipv4.our_ip) });
}

/// Called from timer tick — drains virtio-net rx_ring and dispatches by ethertype.
/// Also polls zero-copy ring for TX drain and RX buffer repost.
/// Single-flight guard: the tick sites gate poll() behind tickElect() (one
/// elected CPU per tick period), but the whole net stack below (NIC rings,
/// kernel RX ring consumer, TCP timers) is written single-threaded, so this
/// inner guard stays: syscall-context guard users (pollGuardTryAcquire) and
/// a stalled ex-claimant resuming inside poll() are still excluded. Only one
/// CPU may be in poll() at a time; on contention the call is skipped — the
/// next tick re-polls, nothing is lost.
var poll_busy: u32 = 0;

/// Try to take exclusive ownership of the RX consumer path from outside the
/// timer tick (e.g. arp.resolveBlocking in syscall context). Returns true on
/// success; the caller MUST call pollGuardRelease(). On failure the caller
/// must not touch the rx_ring — the concurrent poll() holder is draining it.
pub fn pollGuardTryAcquire() bool {
    return @cmpxchgStrong(u32, &poll_busy, 0, 1, .acquire, .monotonic) == null;
}

pub fn pollGuardRelease() void {
    @atomicStore(u32, &poll_busy, 0, .release);
}

// ---- Housekeeping election (claim-by-CAS) ----
//
// Every CPU's timer tick used to call poll() directly; the poll_busy
// single-flight guard prevented corruption but meant N-1 failed CAS
// attempts per tick period (thousands/sec at high CPU counts). Instead,
// one CPU holds the housekeeping claim and polls every tick, bumping a
// heartbeat counter. Non-claimants only read the claim word + heartbeat
// on their tick; if the heartbeat makes no progress for HK_STALE_TICKS
// consecutive ticks of the observer (claimant blocked in a syscall with
// IRQs off, or dead), any observer CAS-takes the claim. The CAS compares
// against the observed claimant, so concurrent takeover attempts elect
// exactly one winner. The poll_busy guard above stays as an inner
// belt-and-braces layer: a stalled ex-claimant resuming inside poll()
// cannot corrupt the single-threaded net stack under the new claimant.
//
// Staleness is measured in the OBSERVER's ticks (clock-free): at 100 Hz
// per CPU, takeover happens ~50-60 ms after the claimant stops ticking.
const HK_NONE: u32 = 0xFFFF_FFFF;
const HK_STALE_TICKS: u8 = 5;
var housekeeping_cpu: u32 = HK_NONE;
var hk_heartbeat: u64 = 0;
var hk_last_seen: [smp.MAX_CPUS]u64 = @splat(0);
var hk_stale_ticks: [smp.MAX_CPUS]u8 = @splat(0);
pub var hk_takeovers: u64 = 0; // written only by the winning claimant

/// Timer-tick housekeeping election. Returns true when the calling CPU
/// holds (or just took) the housekeeping claim and should run poll().
/// Cheap for non-claimants: two atomic loads, no stores in steady state
/// beyond the per-CPU (unshared) observation slots.
pub fn tickElect() bool {
    const cpu_id = smp.cpuId();
    if (cpu_id >= smp.MAX_CPUS) return false;

    const cur = @atomicLoad(u32, &housekeeping_cpu, .acquire);
    if (cur == cpu_id) {
        _ = @atomicRmw(u64, &hk_heartbeat, .Add, 1, .monotonic);
        return true;
    }

    const hb = @atomicLoad(u64, &hk_heartbeat, .monotonic);
    if (cur != HK_NONE) {
        if (hb != hk_last_seen[cpu_id]) {
            // Claimant is alive — remember progress, reset staleness.
            hk_last_seen[cpu_id] = hb;
            hk_stale_ticks[cpu_id] = 0;
            return false;
        }
        hk_stale_ticks[cpu_id] +|= 1;
        if (hk_stale_ticks[cpu_id] <= HK_STALE_TICKS) return false;
    }

    // Unclaimed, or heartbeat stale: try to take the claim over.
    if (@cmpxchgStrong(u32, &housekeeping_cpu, cur, cpu_id, .acq_rel, .acquire) == null) {
        hk_stale_ticks[cpu_id] = 0;
        hk_last_seen[cpu_id] = hb;
        _ = @atomicRmw(u64, &hk_heartbeat, .Add, 1, .monotonic);
        if (cur != HK_NONE) {
            hk_takeovers += 1;
            if (hk_takeovers <= 5) {
                const log = klog.scoped(.net);
                log.warn("hk_takeover", .{ .cpu = @as(u64, cpu_id), .from = @as(u64, cur), .total = hk_takeovers });
            }
        }
        return true;
    }

    // Lost the takeover race — another CPU claimed; observe afresh.
    hk_stale_ticks[cpu_id] = 0;
    return false;
}

// Rate-limited liveness stats: proves the consumer is running on real
// hardware without flooding serial. ~60 s between reports at the elected
// single-poller rate (100 Hz).
var poll_count: u64 = 0;
var rx_consumed_total: u64 = 0;

pub fn poll() void {
    if (!virtio_net.isInitialized()) return;
    if (getPhase() != .running) return;

    if (@cmpxchgStrong(u32, &poll_busy, 0, 1, .acquire, .monotonic) != null) return;
    defer @atomicStore(u32, &poll_busy, 0, .release);

    poll_count += 1;

    // TCP retransmission timer check
    tcp.tcpTimerPoll();

    // Deliver queued loopback (127.0.0.0/8 / own-IP) packets
    ipv4.loopbackDrain();

    // Zero-copy ring maintenance (TX drain + RX repost)
    zcnet.poll();

    // Poll NIC for received packets (gVNIC needs explicit poll since
    // MSI-X interrupts may not be routed to the x86_64 PIC/LAPIC yet)
    virtio_net.handleIrq();

    // Process up to 32 packets per poll to avoid spending too long in timer
    // context. (Was 8 when every CPU's tick polled; with the housekeeping
    // election exactly one CPU polls at 100 Hz, so the per-poll budget rises
    // to keep the aggregate drain rate.)
    var count: u32 = 0;
    while (count < 32) : (count += 1) {
        const pkt = virtio_net.receive() orelse break;

        if (ethernet.parse(pkt.data)) |parsed| {
            switch (parsed.hdr.ethertype) {
                ethernet.ETH_P_ARP => arp.handleArp(parsed.payload),
                ethernet.ETH_P_IP => ipv4.handleIpv4(parsed.payload),
                else => {},
            }
        }

        virtio_net.receiveConsume();
    }
    rx_consumed_total += count;

    // A heartbeat for debugging the poller: trace level, so it stays off the
    // console (where a program may be drawing) unless the build asks for it.
    if (poll_count % 6000 == 0) {
        const log = klog.scoped(.net);
        log.trace("poll_alive", .{ .polls = poll_count, .rx = rx_consumed_total, .hk_cpu = @as(u64, @atomicLoad(u32, &housekeeping_cpu, .monotonic)), .hk_takeovers = hk_takeovers });
    }
}
