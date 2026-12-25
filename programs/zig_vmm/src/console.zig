//! virtio-console (virtio 1.3, section 5.3): one port, no control queues.

const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");

pub const receive = 0;
pub const transmit = 1;

/// The most a single buffer chain prints; the rest of it is dropped.
pub const max_output = 1 << 20;

pub const Console = struct {
    ctx: *anyopaque,
    /// Where the guest's output goes. It is the guest's: escape sequences and all.
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// The guest has given buffers for input.
    refilled: *const fn (ctx: *anyopaque) void,

    pub fn device(c: *Console) virtio.Device {
        return .{ .ctx = c, .type = .console, .features = 0, .queues = &.{ 64, 64 }, .config = &.{}, .serve = serve };
    }

    fn serve(ctx: *anyopaque, core: *virtio.Core, queue: u16) bool {
        const c: *Console = @ptrCast(@alignCast(ctx));
        if (queue == receive) {
            // They are taken when there is something to put in them.
            c.refilled(c.ctx);
            return false;
        }
        return core.serveAll(queue, c, answer);
    }

    fn answer(c: *Console, _: *virtio.Core, chain: *const virtq.Chain) u32 {
        var pieces: virtq.Pieces = .{ .segments = chain.in(), .limit = max_output };
        while (pieces.next()) |p| {
            // Through a copy: what is written is then one state of the guest's memory.
            var rest = p;
            var buf: [512]u8 = undefined;
            while (rest.len > 0) {
                const n = @min(rest.len, buf.len);
                @memcpy(buf[0..n], rest[0..n]);
                c.write(c.ctx, buf[0..n]);
                rest = rest[n..];
            }
        }
        return 0;
    }

    /// Input for the guest. Returns how much of it was taken.
    pub fn input(_: *Console, core: *virtio.Core, bytes: []const u8) usize {
        const q = &core.queues[receive];
        var done: usize = 0;
        var left: usize = virtio.batch;
        while (done < bytes.len and left > 0) : (left -= 1) {
            const chain = core.take(q) orelse break;
            const n = virtq.scatter(chain.out(), 0, bytes[done..]);
            q.push(chain.head, @intCast(n));
            done += n;
        }
        core.signal(q, receive);
        return done;
    }
};
