//! virtio-net (virtio 1.3, section 5.1): one pair of queues, whole Ethernet frames, no
//! offloads: the guest computes and checks its own checksums.

const std = @import("std");
const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");

pub const receive = 0;
pub const transmit = 1;

/// An Ethernet frame of 1500 bytes with a VLAN tag.
pub const max_frame = 1518;
pub const min_frame = 14;

pub const Feature = struct {
    pub const mac: u64 = 1 << 5;
    pub const status: u64 = 1 << 16;
};

pub const Net = struct {
    ctx: *anyopaque,
    /// Send a frame of min_frame to max_frame bytes. One that cannot be sent is lost.
    send: *const fn (ctx: *anyopaque, frame: []const u8) void,
    /// The guest has given buffers for frames.
    refilled: *const fn (ctx: *anyopaque) void,
    /// The address, and the status: 1, the link is up.
    config: [8]u8,
    dropped: u64 = 0,

    pub fn init(
        ctx: *anyopaque,
        send: *const fn (*anyopaque, []const u8) void,
        refilled: *const fn (*anyopaque) void,
        mac: [6]u8,
    ) Net {
        return .{ .ctx = ctx, .send = send, .refilled = refilled, .config = mac ++ [2]u8{ 1, 0 } };
    }

    pub fn device(n: *Net) virtio.Device {
        return .{
            .ctx = n,
            .type = .net,
            .features = Feature.mac | Feature.status,
            .queues = &.{ virtq.max_size, virtq.max_size },
            .config = &n.config,
            .serve = serve,
        };
    }

    /// struct virtio_net_hdr. Before 1.0 the last field was only there with MRG_RXBUF.
    fn headerLength(core: *const virtio.Core) usize {
        return if (core.modern()) 12 else 10;
    }

    fn serve(ctx: *anyopaque, core: *virtio.Core, queue: u16) bool {
        const n: *Net = @ptrCast(@alignCast(ctx));
        if (queue == receive) {
            n.refilled(n.ctx);
            return false;
        }
        return core.serveAll(queue, n, answer);
    }

    fn answer(n: *Net, core: *virtio.Core, chain: *const virtq.Chain) u32 {
        const header = headerLength(core);
        const total = virtq.length(chain.in());
        if (total < header + min_frame or total > header + max_frame) {
            n.dropped += 1;
            return 0;
        }
        var frame: [max_frame]u8 = undefined;
        const len = virtq.gather(chain.in(), header, &frame);
        n.send(n.ctx, frame[0..len]);
        return 0;
    }

    /// A frame for the guest. Dropped if there is no buffer, or only one too small.
    pub fn deliver(n: *Net, core: *virtio.Core, frame: []const u8) void {
        const q = &core.queues[receive];
        const chain = core.take(q) orelse {
            n.dropped += 1;
            return;
        };
        const header = headerLength(core);
        if (virtq.length(chain.out()) < header + frame.len) {
            q.unpop();
            n.dropped += 1;
            return;
        }
        var h: [12]u8 = @splat(0);
        h[10] = 1; // num_buffers
        _ = virtq.scatter(chain.out(), 0, h[0..header]);
        _ = virtq.scatter(chain.out(), header, frame);
        q.push(chain.head, @intCast(header + frame.len));
        core.signal(q, receive);
    }
};
