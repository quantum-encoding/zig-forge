//! virtio-rng (virtio 1.3, section 5.4): random bytes for the guest.

const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");

/// The most a single request gets. The driver is told how much it got.
pub const max_request = 4096;

pub const Rng = struct {
    ctx: *anyopaque,
    /// Fill `out` from a cryptographic source, or fail; the request then gets nothing.
    fill: *const fn (ctx: *anyopaque, out: []u8) error{Failed}!void,

    pub fn device(r: *Rng) virtio.Device {
        return .{ .ctx = r, .type = .entropy, .features = 0, .queues = &.{64}, .config = &.{}, .serve = serve };
    }

    fn serve(ctx: *anyopaque, core: *virtio.Core, queue: u16) bool {
        const r: *Rng = @ptrCast(@alignCast(ctx));
        return core.serveAll(queue, r, answer);
    }

    fn answer(r: *Rng, _: *virtio.Core, chain: *const virtq.Chain) u32 {
        var pieces: virtq.Pieces = .{ .segments = chain.out(), .limit = max_request };
        var n: u32 = 0;
        while (pieces.next()) |p| {
            r.fill(r.ctx, p) catch return n;
            n += @intCast(p.len);
        }
        return n;
    }
};
