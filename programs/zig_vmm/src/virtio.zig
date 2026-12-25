//! What every virtio device has in common, whatever bus it is on (virtio 1.3, chapters 2
//! and 3): status, feature negotiation, queues, and the state it is in when the driver
//! breaks the rules. The transports (virtio_pci.zig, virtio_mmio.zig) translate registers
//! into calls here; the devices (blk.zig, net.zig, console.zig, rng.zig) serve queues.
//!
//! One lock, held by the caller, protects a device and its transport.

const std = @import("std");
const memory = @import("memory.zig");
const virtq = @import("virtq.zig");
const Memory = memory.Memory;

pub const max_queues = 2;
/// Requests served before the lock is given up once.
pub const batch = 256;
/// And no request more once these many bytes were moved.
pub const batch_bytes = 16 << 20;

pub const Status = struct {
    pub const acknowledge: u8 = 1;
    pub const driver: u8 = 2;
    pub const driver_ok: u8 = 4;
    pub const features_ok: u8 = 8;
    pub const needs_reset: u8 = 64;
    pub const failed: u8 = 128;
};

pub const Feature = struct {
    pub const indirect_desc: u64 = 1 << 28;
    pub const event_idx: u64 = 1 << 29;
    pub const version_1: u64 = 1 << 32;
    /// Transport features every device here offers.
    pub const common = indirect_desc | event_idx | version_1;
};

pub const Type = enum(u16) { net = 1, block = 2, console = 3, entropy = 4 };

/// A kind of device: what it is and how it serves a queue.
pub const Device = struct {
    ctx: *anyopaque,
    type: Type,
    /// Device features (bits 0 to 23).
    features: u64,
    /// The largest size of each queue.
    queues: []const u16,
    /// Configuration space; the driver only reads it.
    config: []const u8,
    /// Serve what is available on `queue`, at most `batch` requests. True if there may be more.
    serve: *const fn (ctx: *anyopaque, core: *Core, queue: u16) bool,
    /// The driver has reset the device.
    reset: *const fn (ctx: *anyopaque) void = ignoreReset,

    fn ignoreReset(_: *anyopaque) void {}
};

/// How the transport tells the driver.
pub const Interrupt = struct {
    ctx: *anyopaque,
    /// `queue` has used buffers, or, if null, the configuration (or status) changed.
    raise: *const fn (ctx: *anyopaque, queue: ?u16) void,
};

pub const Core = struct {
    device: Device,
    mem: *const Memory,
    interrupt: Interrupt,
    status: u8 = 0,
    driver_features: u64 = 0,
    queues: [max_queues]virtq.Queue = @splat(.{}),
    /// Requests are copied here; too large for a stack that may be small.
    chain: virtq.Chain = .{},
    /// What went wrong last, for whoever looks after the machine.
    trouble: ?virtq.Error = null,

    pub fn init(device: Device, mem: *const Memory, interrupt: Interrupt) Core {
        std.debug.assert(device.queues.len <= max_queues);
        for (device.queues) |n| std.debug.assert(n <= virtq.max_size and std.math.isPowerOfTwo(n));
        var c: Core = .{ .device = device, .mem = mem, .interrupt = interrupt };
        c.resetQueues();
        return c;
    }

    pub fn offered(c: *const Core) u64 {
        return c.device.features | Feature.common;
    }

    /// The driver speaks virtio 1.x and not the interface before it.
    pub fn modern(c: *const Core) bool {
        return c.driver_features & Feature.version_1 != 0;
    }

    pub fn has(c: *const Core, feature: u64) bool {
        return c.driver_features & feature != 0;
    }

    fn resetQueues(c: *Core) void {
        for (&c.queues, 0..) |*q, i| {
            q.* = .{};
            if (i < c.device.queues.len) q.size = c.device.queues[i];
        }
    }

    pub fn reset(c: *Core) void {
        c.status = 0;
        c.driver_features = 0;
        c.trouble = null;
        c.resetQueues();
        c.device.reset(c.device.ctx);
    }

    /// Half of the driver's features, while it may still choose them.
    pub fn setDriverFeatures(c: *Core, high: bool, value: u32) void {
        if (c.status & (Status.features_ok | Status.driver_ok) != 0) return;
        if (high) {
            c.driver_features = (c.driver_features & 0xffff_ffff) | @as(u64, value) << 32;
        } else {
            c.driver_features = (c.driver_features & ~@as(u64, 0xffff_ffff)) | value;
        }
    }

    /// The driver writes the status. `legacy`: through the interface from before 1.0, where
    /// there is no FEATURES_OK and features not offered are dropped.
    pub fn setStatus(c: *Core, value: u8, legacy: bool) void {
        if (value == 0) return c.reset();
        var v = value & ~Status.needs_reset;
        if (legacy) {
            c.driver_features &= c.offered() & 0xffff_ffff;
        } else {
            const ok = c.driver_features & ~c.offered() == 0 and c.modern();
            // Refused features: FEATURES_OK stays clear, and the driver reads that (3.1.1).
            if (!ok) v &= ~(Status.features_ok | Status.driver_ok);
            if (v & Status.features_ok == 0) v &= ~Status.driver_ok;
        }
        // Bits are only ever added, except by a reset (2.1.1).
        c.status |= v;
    }

    pub fn running(c: *const Core) bool {
        return c.status & Status.driver_ok != 0 and
            c.status & (Status.needs_reset | Status.failed) == 0;
    }

    pub fn queue(c: *Core, index: u32) ?*virtq.Queue {
        return if (index < c.device.queues.len) &c.queues[index] else null;
    }

    pub fn setQueueSize(c: *Core, index: u32, size: u16) void {
        const q = c.queue(index) orelse return;
        // One that is no power of two or too large is refused by enable().
        if (!q.enabled) q.size = if (size <= c.device.queues[index]) size else 0;
    }

    pub fn enableQueue(c: *Core, index: u32) void {
        const q = c.queue(index) orelse return;
        if (q.enabled) return;
        q.indirect = c.has(Feature.indirect_desc);
        q.event_idx = c.has(Feature.event_idx);
        // A queue in the wrong place stays off: the driver reads that it is not enabled.
        q.enable(c.mem) catch {};
    }

    /// The interface from before 1.0: a queue whose areas follow each other from `at` on, the
    /// used ring at the next multiple of `alignment`, a power of two. 0 takes the queue away.
    pub fn placeLegacyQueue(c: *Core, index: u32, at: u64, alignment: u32) void {
        const q = c.queue(index) orelse return;
        if (at == 0) {
            q.* = .{ .size = c.device.queues[index] };
            return;
        }
        if (q.enabled) return;
        const n: u64 = q.size;
        const avail = std.math.add(u64, at, 16 * n) catch return;
        const end = std.math.add(u64, avail, 6 + 2 * n + alignment) catch return;
        q.desc_addr = at;
        q.avail_addr = avail;
        q.used_addr = std.mem.alignBackward(u64, end - 1, alignment);
        c.enableQueue(index);
    }

    /// The driver says there is something on a queue. True: call again, after giving
    /// others a chance at the lock.
    pub fn notify(c: *Core, index: u32) bool {
        const q = c.queue(index) orelse return false;
        if (!c.running() or !q.enabled) return false;
        return c.device.serve(c.device.ctx, c, @intCast(index));
    }

    /// The next request on `q`, or null if there is none or the driver broke the queue.
    pub fn take(c: *Core, q: *virtq.Queue) ?*virtq.Chain {
        if (!c.running()) return null;
        return q.pop(c.mem, &c.chain) catch |e| {
            c.fail(e);
            return null;
        };
    }

    /// Stop until the driver resets the device (2.1.2).
    pub fn fail(c: *Core, e: virtq.Error) void {
        c.trouble = e;
        c.status |= Status.needs_reset;
        c.interrupt.raise(c.interrupt.ctx, null);
    }

    pub fn signal(c: *Core, q: *virtq.Queue, index: u16) void {
        if (c.running() and q.wantsInterrupt()) c.interrupt.raise(c.interrupt.ctx, index);
    }

    /// Whether a queue the device fills holds a buffer. If not, the driver will notify when
    /// it has added one.
    pub fn awaiting(c: *Core, index: u16) bool {
        return c.running() and c.queues[index].rearm();
    }

    /// The loop of a device that answers every request at once. `answer` gets the request
    /// and returns how many bytes it wrote to it.
    pub fn serveAll(c: *Core, index: u16, ctx: anytype, comptime answer: fn (@TypeOf(ctx), *Core, *const virtq.Chain) u32) bool {
        const q = &c.queues[index];
        var left: usize = batch;
        var bytes: u64 = 0;
        const more = while (left > 0 and bytes < batch_bytes) {
            if (c.take(q)) |chain| {
                left -= 1;
                bytes += virtq.length(chain.in()) + virtq.length(chain.out());
                const written = answer(ctx, c, chain);
                q.push(chain.head, written);
            } else if (!c.running() or !q.rearm()) break false;
        } else true;
        c.signal(q, index);
        return more;
    }

    /// Configuration space, from any offset and of any length; zeros past its end.
    pub fn readConfig(c: *const Core, offset: u64, out: []u8) void {
        @memset(out, 0);
        const config = c.device.config;
        if (offset >= config.len) return;
        const from = config[@intCast(offset)..];
        const n = @min(from.len, out.len);
        @memcpy(out[0..n], from[0..n]);
    }
};
