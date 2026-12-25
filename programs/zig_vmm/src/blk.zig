//! virtio-blk (virtio 1.3, section 5.2): reads, writes, flushes and the disk's name.
//!
//! Without VIRTIO_BLK_F_FLUSH the driver takes a finished write to be on the disk, so then
//! every write is followed by a sync.

const std = @import("std");
const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");

/// The most data in one request; a longer one is an error. Others wait while it is served.
pub const max_request = 64 << 20;
pub const sector = 512;

pub const Feature = struct {
    pub const seg_max: u64 = 1 << 2;
    pub const read_only: u64 = 1 << 5;
    pub const blk_size: u64 = 1 << 6;
    pub const flush: u64 = 1 << 9;
};

/// Where the disk's bytes are. Each call moves all of `buffer` or fails.
pub const Store = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, offset: u64, buffer: []u8) error{Failed}!void,
    write: *const fn (ctx: *anyopaque, offset: u64, buffer: []const u8) error{Failed}!void,
    sync: *const fn (ctx: *anyopaque) error{Failed}!void,
};

const Kind = enum(u32) { in = 0, out = 1, flush = 4, get_id = 8, _ };
const Answer = enum(u8) { ok = 0, io_error = 1, unsupported = 2 };

pub const Block = struct {
    store: Store,
    sectors: u64,
    read_only: bool,
    id: [20]u8 = @splat(0),
    config: [24]u8 = @splat(0),

    pub fn init(store: Store, sectors: u64, read_only: bool, name: []const u8) Block {
        var b: Block = .{ .store = store, .sectors = sectors, .read_only = read_only };
        const n = @min(name.len, b.id.len);
        @memcpy(b.id[0..n], name[0..n]);
        std.mem.writeInt(u64, b.config[0..8], sectors, .little);
        // A request also has a header and a status buffer.
        std.mem.writeInt(u32, b.config[12..16], virtq.max_size - 2, .little);
        std.mem.writeInt(u32, b.config[20..24], sector, .little);
        return b;
    }

    pub fn device(b: *Block) virtio.Device {
        return .{
            .ctx = b,
            .type = .block,
            .features = Feature.seg_max | Feature.blk_size | Feature.flush |
                if (b.read_only) Feature.read_only else 0,
            .queues = &.{virtq.max_size},
            .config = &b.config,
            .serve = serve,
        };
    }

    fn serve(ctx: *anyopaque, core: *virtio.Core, queue: u16) bool {
        const b: *Block = @ptrCast(@alignCast(ctx));
        return core.serveAll(queue, b, answer);
    }

    fn answer(b: *Block, core: *virtio.Core, chain: *const virtq.Chain) u32 {
        // The status is the last writable byte, wherever the buffers divide.
        const writable = virtq.length(chain.out());
        if (writable == 0) return 0;
        var filled: u64 = 0;
        const status: Answer = b.do(core, chain, writable - 1, &filled) catch .io_error;
        _ = virtq.scatter(chain.out(), writable - 1, &.{@backingInt(status)});
        // How many bytes from the first on were surely written.
        return std.math.lossyCast(u32, if (filled == writable - 1) writable else filled);
    }

    fn do(b: *Block, core: *virtio.Core, chain: *const virtq.Chain, room: u64, filled: *u64) error{Failed}!Answer {
        var header: [16]u8 = undefined;
        if (virtq.gather(chain.in(), 0, &header) != header.len) return .io_error;
        const kind: Kind = @fromBackingInt(@intCast(std.mem.readInt(u32, header[0..4], .little)));
        const first = std.mem.readInt(u64, header[8..16], .little);
        switch (kind) {
            .in => {
                const at = b.place(first, room) orelse return .io_error;
                var pieces: virtq.Pieces = .{ .segments = chain.out(), .limit = room };
                while (pieces.next()) |p| {
                    try b.store.read(b.store.ctx, at + filled.*, p);
                    filled.* += p.len;
                }
                return .ok;
            },
            .out => {
                if (b.read_only) return .io_error;
                const len = virtq.length(chain.in()) - header.len;
                const at = b.place(first, len) orelse return .io_error;
                var pieces: virtq.Pieces = .{ .segments = chain.in(), .skip = header.len };
                var done: u64 = 0;
                while (pieces.next()) |p| {
                    try b.store.write(b.store.ctx, at + done, p);
                    done += p.len;
                }
                if (!core.has(Feature.flush)) try b.store.sync(b.store.ctx);
                return .ok;
            },
            .flush => {
                try b.store.sync(b.store.ctx);
                return .ok;
            },
            .get_id => {
                filled.* = virtq.scatter(chain.out(), 0, b.id[0..@intCast(@min(room, b.id.len))]);
                return .ok;
            },
            else => return .unsupported,
        }
    }

    /// Where on the disk a transfer starts, or null if it is not wholly on it.
    fn place(b: *const Block, first: u64, len: u64) ?u64 {
        if (len % sector != 0 or len > max_request) return null;
        if (first > b.sectors or len / sector > b.sectors - first) return null;
        return first * sector;
    }
};

test "a request is bounded, however large the disk" {
    const testing = std.testing;
    const b: Block = .init(undefined, 1 << 40, false, "");
    try testing.expectEqual(@as(?u64, 512), b.place(1, max_request));
    try testing.expectEqual(@as(?u64, null), b.place(1, max_request + sector));
}
