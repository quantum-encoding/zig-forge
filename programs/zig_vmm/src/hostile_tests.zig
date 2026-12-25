//! A hostile driver against the device model: rules of virtio 1.3 one at a time, then
//! random drivers. RAM ends at a page that cannot be touched, so running over faults.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const memory = @import("memory.zig");
const virtq = @import("virtq.zig");
const virtio = @import("virtio.zig");
const virtio_pci = @import("virtio_pci.zig");
const pci = @import("pci.zig");
const Block = @import("blk.zig").Block;
const Store = @import("blk.zig").Store;
const Net = @import("net.zig").Net;
const Console = @import("console.zig").Console;
const Rng = @import("rng.zig").Rng;

const ram_size = 256 << 10;
const page = 16 << 10;
const disk_size = 64 << 10;

/// RAM whose last byte is the last one before an unreadable page.
const Guarded = struct {
    all: []align(std.heap.page_size_min) u8,
    ram: []u8,

    fn init() !Guarded {
        const all = try std.posix.mmap(null, ram_size + 2 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        const none: [2][]u8 = .{ all[0..page], all[page + ram_size ..] };
        for (none) |n| {
            if (builtin.os.tag == .linux) {
                const rc = std.os.linux.mprotect(n.ptr, n.len, .{});
                try testing.expectEqual(.SUCCESS, std.os.linux.errno(rc));
            } else {
                try testing.expectEqual(@as(c_int, 0), std.c.mprotect(@alignCast(@ptrCast(n.ptr)), n.len, .{}));
            }
        }
        return .{ .all = all, .ram = all[page..][0..ram_size] };
    }
    fn deinit(g: *Guarded) void {
        std.posix.munmap(g.all);
    }
};

/// A disk, a network and a console that only exist here, and the interrupts they raise.
const World = struct {
    guarded: Guarded,
    mem: memory.Memory = .{},
    disk: [disk_size]u8 = undefined,
    syncs: usize = 0,
    broken: bool = false,
    sent: usize = 0,
    last: [64]u8 = undefined,
    refills: usize = 0,
    messages: usize = 0,
    last_message: u32 = 0,
    lines: u32 = 0,

    block: Block = undefined,
    net: Net = undefined,
    console: Console = undefined,
    rng: Rng = undefined,
    functions: [4]virtio_pci.Function = undefined,

    fn create() !*World {
        const w = try testing.allocator.create(World);
        w.* = .{ .guarded = try .init() };
        for (&w.disk, 0..) |*b, i| b.* = @truncate(i / 512 +% 1);
        try w.mem.add(.{ .base = 0, .bytes = w.guarded.ram });
        w.block = .init(.{ .ctx = w, .read = read, .write = write, .sync = sync }, disk_size / 512, false, "disk0");
        w.net = .init(w, send, refilled, .{ 2, 0, 0, 0, 0, 1 });
        w.console = .{ .ctx = w, .write = print, .refilled = refilled };
        w.rng = .{ .ctx = w, .fill = fill };
        const devices = [_]virtio.Device{ w.block.device(), w.net.device(), w.console.device(), w.rng.device() };
        for (&w.functions, devices, 1..) |*f, d, slot| {
            f.init(d, &w.mem, .{ .ctx = w, .level = level, .message = message }, .{
                .slot = @intCast(slot),
                .irq = 10,
                .io = @intCast(0xc000 + slot * 0x100),
                .table = @intCast(0xc000_0000 + slot * 0x10000),
                .modern = @intCast(0xc000_4000 + slot * 0x10000),
            });
        }
        return w;
    }
    fn destroy(w: *World) void {
        w.guarded.deinit();
        testing.allocator.destroy(w);
    }

    fn of(ctx: *anyopaque) *World {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, offset: u64, buffer: []u8) error{Failed}!void {
        if (of(ctx).broken) return error.Failed;
        @memcpy(buffer, of(ctx).disk[@intCast(offset)..][0..buffer.len]);
    }
    fn write(ctx: *anyopaque, offset: u64, buffer: []const u8) error{Failed}!void {
        if (of(ctx).broken) return error.Failed;
        @memcpy(of(ctx).disk[@intCast(offset)..][0..buffer.len], buffer);
    }
    fn sync(ctx: *anyopaque) error{Failed}!void {
        of(ctx).syncs += 1;
        if (of(ctx).broken) return error.Failed;
    }
    fn send(ctx: *anyopaque, frame: []const u8) void {
        std.debug.assert(frame.len >= 14 and frame.len <= 1518);
        of(ctx).sent = frame.len;
        const n = @min(frame.len, 64);
        @memcpy(of(ctx).last[0..n], frame[0..n]);
    }
    fn print(ctx: *anyopaque, bytes: []const u8) void {
        of(ctx).sent += bytes.len;
        const n = @min(bytes.len, 64);
        @memcpy(of(ctx).last[0..n], bytes[0..n]);
    }
    fn refilled(ctx: *anyopaque) void {
        of(ctx).refills += 1;
    }
    fn fill(_: *anyopaque, out: []u8) error{Failed}!void {
        @memset(out, 0x5a);
    }
    fn level(ctx: *anyopaque, slot: u5, asserted: bool) void {
        const bit = @as(u32, 1) << slot;
        const w = of(ctx);
        std.debug.assert((w.lines & bit != 0) != asserted); // only changes are told
        w.lines ^= bit;
    }
    fn message(ctx: *anyopaque, _: u64, data: u32) void {
        of(ctx).messages += 1;
        of(ctx).last_message = data;
    }
};

const Feature = virtio.Feature;
const f_next = 1;
const f_write = 2;
const f_indirect = 4;

/// A driver of one modern function, as chapter 3.1.1 has it.
const Driver = struct {
    w: *World,
    f: *virtio_pci.Function,
    size: u16 = 8,
    /// Where queue 0 is; each further one is 0x4000 on.
    base: u64 = 0x1000,
    avail_index: [2]u16 = @splat(0),

    fn put(d: *Driver, comptime T: type, offset: u32, v: T) void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        _ = d.f.writeBar(4, offset, &b);
    }
    fn get(d: *Driver, comptime T: type, offset: u32) T {
        var b: [@sizeOf(T)]u8 = undefined;
        _ = d.f.readBar(4, offset, &b);
        return std.mem.readInt(T, &b, .little);
    }
    fn negotiate(d: *Driver, features: u64) void {
        d.put(u8, 20, 0);
        d.put(u8, 20, 1);
        d.put(u8, 20, 3);
        for (0..2) |half| {
            d.put(u32, 8, @intCast(half));
            d.put(u32, 12, @truncate(features >> @intCast(32 * half)));
        }
        d.put(u8, 20, 11);
    }
    fn start(d: *Driver, features: u64) !void {
        d.negotiate(features | Feature.version_1);
        try testing.expectEqual(@as(u8, 11), d.get(u8, 20));
        for (0..d.f.core.device.queues.len) |q| {
            const at = d.base + 0x4000 * @as(u64, q);
            @memset(try d.w.mem.slice(at, 0x4000), 0);
            d.put(u16, 22, @intCast(q));
            d.put(u16, 24, d.size);
            d.put(u64, 32, at);
            d.put(u64, 40, at + 0x1000);
            d.put(u64, 48, at + 0x2000);
            d.put(u16, 28, 1);
            try testing.expectEqual(@as(u16, 1), d.get(u16, 28));
        }
        d.put(u8, 20, 15);
        d.avail_index = @splat(0);
    }
    fn desc(d: *Driver, q: usize, i: u16, addr: u64, len: u32, flags: u16, next: u16) !void {
        try writeDesc(&d.w.mem, d.base + 0x4000 * @as(u64, q) + 16 * @as(u64, i), addr, len, flags, next);
    }
    fn offer(d: *Driver, q: usize, head: u16) !void {
        const at = d.base + 0x4000 * @as(u64, q) + 0x1000;
        try d.w.mem.write(u16, at + 4 + 2 * @as(u64, d.avail_index[q] % d.size), head);
        d.avail_index[q] +%= 1;
        try d.w.mem.write(u16, at + 2, d.avail_index[q]);
    }
    fn kick(d: *Driver, q: u16) void {
        d.put(u16, 0x3000 + 4 * @as(u32, q), q);
    }
    fn usedIndex(d: *Driver, q: usize) !u16 {
        return d.w.mem.read(u16, d.base + 0x4000 * @as(u64, q) + 0x2002);
    }
    fn used(d: *Driver, q: usize, i: u16) ![2]u32 {
        const at = d.base + 0x4000 * @as(u64, q) + 0x2004 + 8 * @as(u64, i);
        return .{ try d.w.mem.read(u32, at), try d.w.mem.read(u32, at + 4) };
    }
    fn needsReset(d: *Driver) bool {
        return d.get(u8, 20) & 64 != 0;
    }
};

fn writeDesc(mem: *const memory.Memory, at: u64, addr: u64, len: u32, flags: u16, next: u16) !void {
    try mem.write(u64, at, addr);
    try mem.write(u32, at + 8, len);
    try mem.write(u16, at + 12, flags);
    try mem.write(u16, at + 14, next);
}

fn blockHeader(mem: *const memory.Memory, at: u64, kind: u32, sector: u64) !void {
    try mem.write(u32, at, kind);
    try mem.write(u32, at + 4, 0);
    try mem.write(u64, at + 8, sector);
}

const header_at = 0x20000;
const data_at = 0x21000;
const status_at = 0x2f000;

/// One request to the disk in three buffers. Returns its status and used length.
fn request(d: *Driver, kind: u32, sector: u64, len: u32) ![2]u32 {
    try blockHeader(&d.w.mem, header_at, kind, sector);
    try d.w.mem.write(u8, status_at, 0xee);
    const towards: u16 = if (kind == 1) 0 else f_write;
    try d.desc(0, 0, header_at, 16, f_next, 1);
    try d.desc(0, 1, data_at, len, f_next | towards, 2);
    try d.desc(0, 2, status_at, 1, f_write, 0);
    const before = try d.usedIndex(0);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(before +% 1, try d.usedIndex(0));
    const u = try d.used(0, before % d.size);
    try testing.expectEqual(@as(u32, 0), u[0]);
    return .{ try d.w.mem.read(u8, status_at), u[1] };
}

test "blk: reads and writes land where they should, and nowhere past the end" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    try d.start(1 << 9);
    try testing.expectEqual([2]u32{ 0, 1025 }, try request(&d, 0, 5, 1024));
    try testing.expectEqual(@as(u8, 6), try w.mem.read(u8, data_at));
    try testing.expectEqual(@as(u8, 7), try w.mem.read(u8, data_at + 512));
    @memset(try w.mem.slice(data_at, 512), 0xab);
    try testing.expectEqual([2]u32{ 0, 1 }, try request(&d, 1, 127, 512)); // the last sector
    try testing.expectEqual(@as(u8, 0xab), w.disk[disk_size - 1]);
    try testing.expectEqual(@as(u8, 127), w.disk[disk_size - 513]);
    // Block device, "Device Requirements: Device Operation": past the capacity, or a length that is no multiple of 512.
    const good = w.disk;
    try testing.expectEqual(@as(u32, 1), (try request(&d, 1, 127, 1024))[0]);
    try testing.expectEqual(@as(u32, 1), (try request(&d, 1, 128, 512))[0]);
    try testing.expectEqual(@as(u32, 1), (try request(&d, 1, std.math.maxInt(u64), 512))[0]);
    try testing.expectEqual(@as(u32, 1), (try request(&d, 1, 1 << 55, 512))[0]); // times 512 wraps to 0
    try testing.expectEqual(@as(u32, 1), (try request(&d, 1, 0, 511))[0]);
    try testing.expectEqualSlices(u8, &good, &w.disk);
    try testing.expectEqual(@as(u32, 1), (try request(&d, 0, 128, 512))[0]);
    try testing.expectEqual(@as(u32, 2), (try request(&d, 77, 0, 512))[0]); // unsupported
    try testing.expectEqual(@as(u32, 0), (try request(&d, 8, 0, 20))[0]);
    try testing.expectEqualStrings("disk0\x00", (try w.mem.slice(data_at, 6)));
    try testing.expectEqual(@as(usize, 0), w.syncs);
    w.broken = true;
    try testing.expectEqual(@as(u32, 1), (try request(&d, 0, 0, 512))[0]);
    try testing.expectEqual(@as(u32, 1), (try request(&d, 4, 0, 0))[0]);
}

test "blk: a header that is cut off is an error, not a guess" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    try d.start(1 << 9);
    try blockHeader(&w.mem, header_at, 8, 0); // the disk's name: the sector plays no part
    try d.desc(0, 0, header_at, 15, f_next, 1);
    try d.desc(0, 1, data_at, 513, f_write, 0);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(@as(u8, 1), try w.mem.read(u8, data_at + 512));
}

test "rng: a large request gets the most there is for one" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[3] };
    try d.start(0);
    try d.desc(0, 0, data_at, 5000, f_write, 0);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual([2]u32{ 0, 4096 }, try d.used(0, 0));
    try testing.expectEqual(@as(u8, 0x5a), try w.mem.read(u8, data_at + 4095));
    try testing.expectEqual(@as(u8, 0), try w.mem.read(u8, data_at + 4096));
}

test "blk: without the flush feature a finished write has been synced" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    try d.start(0);
    _ = try request(&d, 1, 0, 512);
    try testing.expectEqual(@as(usize, 1), w.syncs);
}

test "blk: a read-only disk is not written" {
    const w = try World.create();
    defer w.destroy();
    w.block = .init(w.block.store, disk_size / 512, true, "ro");
    w.functions[0].core.device = w.block.device();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    d.put(u32, 0, 0);
    try testing.expect(d.get(u32, 4) & 1 << 5 != 0); // VIRTIO_BLK_F_RO
    try d.start(1 << 5);
    const good = w.disk;
    try testing.expectEqual(@as(u32, 1), (try request(&d, 1, 0, 512))[0]);
    try testing.expectEqualSlices(u8, &good, &w.disk);
}

test "blk: buffers may be divided anywhere (2.7.4.1)" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    try d.start(1 << 9);
    // Header in 7 + 9 bytes; data and status in 100, 0 and 413 bytes.
    try blockHeader(&w.mem, header_at, 0, 3);
    try d.desc(0, 0, header_at, 7, f_next, 1);
    try d.desc(0, 1, header_at + 7, 9, f_next, 2);
    try d.desc(0, 2, data_at, 100, f_next | f_write, 3);
    try d.desc(0, 3, data_at + 0x1000, 0, f_next | f_write, 4);
    try d.desc(0, 4, data_at + 100, 413, f_write, 0);
    try w.mem.write(u8, data_at + 512, 0xee);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual([2]u32{ 0, 513 }, try d.used(0, 0));
    try testing.expectEqual(@as(u8, 4), try w.mem.read(u8, data_at + 511));
    try testing.expectEqual(@as(u8, 0), try w.mem.read(u8, data_at + 512));
}

test "queue: what breaks the rules stops the device until a reset (2.1.2)" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    const Case = struct { trouble: virtq.Error, desc: [3][4]u64, indirect: bool = false, head: u16 = 0 };
    const cases = [_]Case{
        // A loop, of one descriptor and of two.
        .{ .trouble = error.ChainTooLong, .desc = .{ .{ data_at, 1, f_next, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.ChainTooLong, .desc = .{ .{ data_at, 1, f_next, 1 }, .{ data_at, 1, f_next, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadDescriptorIndex, .desc = .{ .{ data_at, 1, f_next, 8 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadDescriptorIndex, .desc = @splat(.{ 0, 0, 0, 0 }), .head = 8 },
        // Across the end of RAM, past it, and wrapping round.
        .{ .trouble = error.BadAddress, .desc = .{ .{ ram_size - 1, 2, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadAddress, .desc = .{ .{ std.math.maxInt(u64), 2, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadAddress, .desc = .{ .{ 0, 0xffff_ffff, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        // 2.7.4.2: readable ones come first.
        .{ .trouble = error.ReadableAfterWritable, .desc = .{ .{ data_at, 1, f_next | f_write, 1 }, .{ data_at, 1, 0, 0 }, .{ 0, 0, 0, 0 } } },
        // 2.7.5.3: indirect tables. Not negotiated, chained, empty, ragged, outside, nested.
        .{ .trouble = error.BadIndirect, .desc = .{ .{ data_at, 16, f_indirect, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadIndirect, .indirect = true, .desc = .{ .{ data_at, 16, f_indirect | f_next, 1 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadIndirect, .indirect = true, .desc = .{ .{ data_at, 0, f_indirect, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadIndirect, .indirect = true, .desc = .{ .{ data_at, 24, f_indirect, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadAddress, .indirect = true, .desc = .{ .{ ram_size - 16, 32, f_indirect, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } } },
        .{ .trouble = error.BadIndirect, .indirect = true, .desc = .{ .{ 0x1010, 16, f_indirect, 0 }, .{ data_at, 16, f_indirect, 0 }, .{ 0, 0, 0, 0 } } },
        // Within an indirect table of one, a second descriptor.
        .{ .trouble = error.BadDescriptorIndex, .indirect = true, .desc = .{ .{ 0x1010, 16, f_indirect, 0 }, .{ data_at, 1, f_next, 1 }, .{ 0, 0, 0, 0 } } },
    };
    for (cases) |c| {
        try d.start(if (c.indirect) Feature.indirect_desc else 0);
        for (c.desc, 0..) |x, i| try d.desc(0, @intCast(i), x[0], @intCast(x[1]), @intCast(x[2]), @intCast(x[3]));
        try d.offer(0, c.head);
        d.kick(0);
        try testing.expect(d.needsReset());
        try testing.expectEqual(c.trouble, w.functions[0].core.trouble.?);
        try testing.expectEqual(@as(u16, 0), try d.usedIndex(0));
        try testing.expect(w.functions[0].readIsrForTest() & 2 != 0);
        // Nothing moves until the reset, not even a good request.
        try d.desc(0, 0, status_at, 1, f_write, 0);
        try d.offer(0, 0);
        d.kick(0);
        try testing.expectEqual(@as(u16, 0), try d.usedIndex(0));
    }
    // More made available than the queue holds.
    try d.start(0);
    try w.mem.write(u16, 0x1000 + 0x1002, 9);
    d.kick(0);
    try testing.expectEqual(error.BadAvailIndex, w.functions[0].core.trouble.?);
}

test "queue: an indirect chain of the queue's size works, one longer does not" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[3] };
    for ([_]u16{ 8, 9 }) |n| {
        try d.start(Feature.indirect_desc);
        const table = 0x30000;
        for (0..n) |i| {
            const last = i + 1 == n;
            try writeDesc(&w.mem, table + 16 * i, data_at + 4 * i, 4, f_write | @as(u16, if (last) 0 else f_next), @intCast(i + 1));
        }
        // 2.7.5.3.2: the write flag of the descriptor that names the table means nothing.
        try d.desc(0, 5, table, 16 * @as(u32, n), f_indirect | f_write, 0);
        try d.offer(0, 5);
        d.kick(0);
        try testing.expectEqual(n == 9, d.needsReset());
        if (n == 8) try testing.expectEqual([2]u32{ 5, 32 }, try d.used(0, 0));
    }
}

test "queue: areas must be aligned, in RAM, and of an allowed size (2.7)" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    const good = [4]u64{ 8, 0x1000, 0x2000, 0x3000 };
    const Case = struct { set: [4]u64, ok: bool };
    const cases = [_]Case{
        .{ .set = good, .ok = true },
        .{ .set = .{ 0, 0x1000, 0x2000, 0x3000 }, .ok = false },
        .{ .set = .{ 7, 0x1000, 0x2000, 0x3000 }, .ok = false },
        .{ .set = .{ 512, 0x1000, 0x2000, 0x3000 }, .ok = false },
        .{ .set = .{ 256, 0x1000, 0x2000, 0x3000 }, .ok = true },
        .{ .set = .{ 8, 0x1008, 0x2000, 0x3000 }, .ok = false },
        .{ .set = .{ 8, 0x1000, 0x2001, 0x3000 }, .ok = false },
        .{ .set = .{ 8, 0x1000, 0x2000, 0x3002 }, .ok = false },
        // The last that fits, and one step on.
        .{ .set = .{ 8, ram_size - 128, 0x2000, 0x3000 }, .ok = true },
        .{ .set = .{ 8, ram_size - 112, 0x2000, 0x3000 }, .ok = false },
        .{ .set = .{ 8, 0x1000, ram_size - 22, 0x3000 }, .ok = true },
        .{ .set = .{ 8, 0x1000, ram_size - 20, 0x3000 }, .ok = false },
        .{ .set = .{ 8, 0x1000, 0x2000, ram_size - 72 }, .ok = true },
        .{ .set = .{ 8, 0x1000, 0x2000, ram_size - 68 }, .ok = false },
        .{ .set = .{ 8, 0xffff_ffff_ffff_fff0, 0x2000, 0x3000 }, .ok = false },
    };
    for (cases) |c| {
        d.negotiate(Feature.version_1);
        d.put(u16, 22, 0);
        d.put(u16, 24, @intCast(c.set[0]));
        for (0..3) |i| d.put(u64, @intCast(32 + 8 * i), c.set[1 + i]);
        d.put(u16, 28, 1);
        try testing.expectEqual(@intFromBool(c.ok), d.get(u16, 28));
        // Moving it while it is on does nothing.
        const was = w.functions[0].core.queues[0].desc_addr;
        if (c.ok) {
            d.put(u32, 32, 0x5000);
            try testing.expectEqual(was, w.functions[0].core.queues[0].desc_addr);
        }
    }
}

test "features: only offered ones, only with VERSION_1, and only before FEATURES_OK" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    d.negotiate(Feature.version_1 | 1 << 13); // CONFIG_WCE + 2: not offered
    try testing.expectEqual(@as(u8, 3), d.get(u8, 20));
    d.negotiate(1 << 9);
    try testing.expectEqual(@as(u8, 3), d.get(u8, 20));
    d.put(u8, 20, 15); // DRIVER_OK all the same
    try testing.expectEqual(@as(u8, 3), d.get(u8, 20));
    d.negotiate(Feature.version_1);
    d.put(u32, 8, 0);
    d.put(u32, 12, 1 << 9);
    try testing.expectEqual(@as(u32, 0), d.get(u32, 12));
    d.put(u8, 20, 0);
    try testing.expectEqual(@as(u8, 0), d.get(u8, 20));
    try testing.expectEqual(@as(u64, 0), w.functions[0].core.driver_features);
}

test "interrupts: INTA# until ISR is read, MSI-X by vector, masked ones kept" {
    const w = try World.create();
    defer w.destroy();
    const f = &w.functions[3];
    var d: Driver = .{ .w = w, .f = f };
    try d.start(0);
    try d.desc(0, 0, data_at, 8, f_write, 0);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(@as(u32, 1 << 4), w.lines);
    var status: [2]u8 = undefined;
    f.readConfig(6, &status);
    try testing.expect(status[0] & 8 != 0);
    try testing.expectEqual(@as(u8, 1), d.get(u8, 0x1000));
    try testing.expectEqual(@as(u32, 0), w.lines);
    try testing.expectEqual(@as(u8, 0), d.get(u8, 0x1000));

    // The driver may ask not to be told.
    try w.mem.write(u16, 0x2000, 1);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(@as(u32, 0), w.lines);
    try w.mem.write(u16, 0x2000, 0);

    _ = f.writeConfig(f.msix_cap + 2, &.{ 0, 0x80 });
    d.put(u16, 22, 0);
    d.put(u16, 26, 99); // no such vector
    try testing.expectEqual(@as(u16, 0xffff), d.get(u16, 26));
    d.put(u16, 26, 2);
    var v: [4]u8 = .{ 0x41, 0, 0, 0 };
    _ = f.writeBar(1, 2 * 16 + 8, &v);
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(@as(usize, 0), w.messages); // masked
    var pending: [4]u8 = undefined;
    _ = f.readBar(1, 0x800, &pending);
    try testing.expectEqual(@as(u8, 4), pending[0]);
    v = @splat(0);
    _ = f.writeBar(1, 2 * 16 + 12, &v);
    try testing.expectEqual(@as(usize, 1), w.messages);
    try testing.expectEqual(@as(u32, 0x41), w.last_message);
    try testing.expectEqual(@as(u32, 0), w.lines);
}

test "interrupts: with EVENT_IDX only past the index the driver named (2.7.7)" {
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[3] };
    try d.start(Feature.event_idx);
    try d.desc(0, 0, data_at, 8, f_write, 0);
    const used_event = 0x2004 + 2 * 8;
    try w.mem.write(u16, used_event, 1); // tell me after the second
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(@as(u32, 0), w.lines);
    // avail_event: the device wants to hear of the next one.
    try testing.expectEqual(@as(u16, 1), try w.mem.read(u16, 0x3004 + 8 * 8));
    try d.offer(0, 0);
    d.kick(0);
    try testing.expectEqual(@as(u32, 1 << 4), w.lines);
}

test "net: frames out and in, with the header of each interface" {
    const w = try World.create();
    defer w.destroy();
    const f = &w.functions[1];
    var d: Driver = .{ .w = w, .f = f };
    try d.start(1 << 5);
    const frame = try w.mem.slice(data_at, 12 + 60);
    for (frame, 0..) |*b, i| b.* = @intCast(i);
    try d.desc(1, 0, data_at, 72, 0, 0);
    try d.offer(1, 0);
    d.kick(1);
    try testing.expectEqual(@as(usize, 60), w.sent);
    try testing.expectEqualSlices(u8, frame[12..], w.last[0..60]);
    // Too short for a header and an Ethernet header, and too long.
    for ([_]u32{ 0, 12, 25, 12 + 1519, 0x10000 }) |len| {
        w.sent = 0;
        try d.desc(1, 0, data_at, len, 0, 0);
        try d.offer(1, 0);
        d.kick(1);
        try testing.expectEqual(@as(usize, 0), w.sent);
    }
    try testing.expect(!d.needsReset());

    try testing.expect(!f.core.awaiting(0));
    try d.desc(0, 0, data_at, 100, f_write, 0);
    try d.offer(0, 0);
    try testing.expect(f.core.awaiting(0));
    @memset(try w.mem.slice(data_at, 200), 0xee);
    const in: [64]u8 = @splat(0x77);
    w.net.deliver(&f.core, &in);
    try testing.expectEqual([2]u32{ 0, 76 }, try d.used(0, 0));
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0x77 }, try w.mem.slice(data_at, 13));
    try testing.expectEqual(@as(u8, 0xee), try w.mem.read(u8, data_at + 76));
    // A buffer that is too small is kept for a frame that fits.
    try d.offer(0, 0);
    const large: [1514]u8 = @splat(1);
    w.net.deliver(&f.core, &large);
    try testing.expectEqual(@as(u16, 1), try d.usedIndex(0));
    w.net.deliver(&f.core, &in);
    try testing.expectEqual(@as(u16, 2), try d.usedIndex(0));
}

test "the interface from before 1.0: queues by page number, ten byte network header" {
    const w = try World.create();
    defer w.destroy();
    const f = &w.functions[1];
    const put = struct {
        fn put(g: *virtio_pci.Function, comptime T: type, at: u32, v: T) void {
            var b: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &b, v, .little);
            _ = g.writeBar(0, at, &b);
        }
    }.put;
    put(f, u8, 18, 0);
    put(f, u8, 18, 3);
    put(f, u32, 4, 0xffff_ffff);
    put(f, u16, 14, 1);
    var size: [2]u8 = undefined;
    _ = f.readBar(0, 12, &size);
    try testing.expectEqual(@as(u16, 256), std.mem.readInt(u16, &size, .little));
    put(f, u32, 8, 0x10); // at 0x10000: 256 * 16, 6 + 512, then the next page
    put(f, u8, 18, 7);
    try testing.expectEqual(f.core.offered() & 0xffff_ffff, f.core.driver_features);
    var mac: [6]u8 = undefined;
    _ = f.readBar(0, 20, &mac);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 1 }, &mac);
    try writeDesc(&w.mem, 0x10000, data_at, 10 + 60, 0, 0);
    try w.mem.write(u8, data_at + 10, 0x99);
    try w.mem.write(u16, 0x11002, 1);
    put(f, u16, 16, 1);
    try testing.expectEqual(@as(usize, 60), w.sent);
    try testing.expectEqual(@as(u8, 0x99), w.last[0]);
    try testing.expectEqual(@as(u16, 1), try w.mem.read(u16, 0x12002));
    // A page number past RAM leaves the queue off.
    put(f, u32, 8, 0);
    put(f, u32, 8, ram_size / 4096 - 1);
    try testing.expect(!f.core.queues[1].enabled);
    put(f, u32, 8, 0xffff_ffff);
    try testing.expect(!f.core.queues[1].enabled);
}

test "console: output, and input into the buffers there are" {
    const w = try World.create();
    defer w.destroy();
    const f = &w.functions[2];
    var d: Driver = .{ .w = w, .f = f };
    try d.start(0);
    try w.mem.copyIn(data_at, "hello");
    try d.desc(1, 0, data_at, 5, 0, 0);
    try d.offer(1, 0);
    d.kick(1);
    try testing.expectEqualStrings("hello", w.last[0..5]);
    try testing.expectEqual(@as(usize, 0), w.console.input(&f.core, "abc"));
    try d.desc(0, 0, data_at, 2, f_write, 0);
    try d.offer(0, 0);
    try testing.expectEqual(@as(usize, 2), w.console.input(&f.core, "abc"));
    try testing.expectEqualStrings("ab", try w.mem.slice(data_at, 2));
    // Buffers without room are used up, not waited for.
    try d.desc(0, 0, data_at, 0, f_write, 0);
    try d.offer(0, 0);
    try testing.expectEqual(@as(usize, 0), w.console.input(&f.core, "c"));
}

test "console: a huge chain prints a bounded part, and others get their turn after it" {
    const w = try World.create();
    defer w.destroy();
    const f = &w.functions[2];
    var d: Driver = .{ .w = w, .f = f, .size = 64 };
    try d.start(0);
    // 64 times all of RAM: 16 MiB, the most between two chances for others.
    for (0..64) |i| try d.desc(1, @intCast(i), 0, ram_size, if (i == 63) 0 else f_next, @intCast(i + 1));
    w.sent = 0;
    for (0..3) |_| try d.offer(1, 0);
    var queue: ?u16 = f.writeBar(4, 0x3004, &.{ 1, 0 });
    try testing.expectEqual(@as(usize, 1 << 20), w.sent);
    for (1..4) |n| {
        try testing.expectEqual(@as(u16, @intCast(n)), try d.usedIndex(1));
        queue = f.notify(queue orelse return error.TestUnexpectedResult);
    }
    try testing.expectEqual(@as(?u16, null), queue);
}

test "BARs can be reached through configuration space (4.1.4)" {
    const w = try World.create();
    defer w.destroy();
    const f = &w.functions[0];
    const cap = f.window_cap;
    const set = struct {
        fn set(g: *virtio_pci.Function, at: u8, v: u32) void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .little);
            _ = g.writeConfig(at, &b);
        }
    }.set;
    _ = f.writeConfig(cap + 4, &.{4});
    set(f, cap + 8, 18);
    set(f, cap + 12, 2);
    var out: [2]u8 = undefined;
    f.readConfig(cap + 16, &out);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, &out, .little)); // num_queues
    // Outside of the BAR, of no BAR, and of no length.
    for ([_][3]u32{ .{ 4, 0x4000, 4 }, .{ 4, 0xffff_fffc, 4 }, .{ 3, 0, 4 }, .{ 255, 0, 4 }, .{ 4, 0, 8 }, .{ 4, 0, 0 }, .{ 4, 2, 4 } }) |c| {
        _ = f.writeConfig(cap + 4, &.{@intCast(c[0])});
        set(f, cap + 8, c[1]);
        set(f, cap + 12, c[2]);
        var four: [4]u8 = undefined;
        f.readConfig(cap + 16, &four);
        _ = f.writeConfig(cap + 16, &four);
    }
}

/// A driver that does anything: random accesses to registers, and RAM full of
/// descriptors that are sometimes nearly right.
fn random(w: *World, r: std.Random, steps: usize) !void {
    for (0..steps) |_| {
        const f = &w.functions[r.uintLessThan(usize, w.functions.len)];
        var bytes: [8]u8 = undefined;
        r.bytes(&bytes);
        const len = @as(usize, 1) << r.int(u2);
        const io_len: usize = @min(len, 4);
        switch (r.uintLessThan(u8, 16)) {
            // A proper start, so that the queues are reached.
            0 => {
                var d: Driver = .{ .w = w, .f = f, .size = @as(u16, 1) << r.uintLessThan(u4, 7) };
                try d.start(if (r.boolean()) Feature.indirect_desc | (if (r.boolean()) Feature.event_idx else 0) else 0);
            },
            1...5 => { // a descriptor
                const table = 0x1000 + 0x4000 * r.uintLessThan(u64, 2);
                const near = r.uintLessThan(u64, 4) != 0;
                const addr = if (near) r.uintLessThan(u64, ram_size + 64) else r.int(u64);
                const lens = [_]u32{ 1, 16, 32, 512, 513, 1024, 72, r.int(u32), r.uintLessThan(u32, 4096) };
                try writeDesc(&w.mem, table + 16 * r.uintLessThan(u64, 64), addr & ~@as(u64, if (r.boolean()) 15 else 0), lens[r.uintLessThan(usize, lens.len)], r.int(u3), r.uintLessThan(u16, 66));
            },
            6 => { // a header for the disk
                try blockHeader(&w.mem, r.uintLessThan(u64, ram_size - 16) & ~@as(u64, 15), r.uintLessThan(u32, 10), r.uintLessThan(u64, 140));
            },
            7, 8 => { // more available
                const q = r.uintLessThan(u64, 2);
                const at = 0x2000 + 0x4000 * q;
                const n = (try w.mem.read(u16, at + 2)) +% r.uintLessThan(u16, 4);
                try w.mem.write(u16, at + 4 + 2 * r.uintLessThan(u64, 64), r.uintLessThan(u16, 66));
                try w.mem.write(u16, at + 2, if (r.uintLessThan(u8, 50) == 0) r.int(u16) else n);
                const queue: u16 = @intCast(q);
                var tries: usize = 0;
                var more = f.writeBar(4, 0x3000 + 4 * @as(u32, queue), std.mem.asBytes(&queue));
                while (more) |again| : (tries += 1) {
                    if (tries == 4) break;
                    more = f.notify(again);
                }
            },
            9 => _ = f.writeBar(4, r.uintLessThan(u32, 64) & ~@as(u32, @intCast(len - 1)), bytes[0..len]),
            10 => _ = f.writeBar(4, r.uintLessThan(u32, @intCast(virtio_pci.modern_size - len + 1)), bytes[0..len]),
            11 => _ = f.readBar(4, r.uintLessThan(u32, @intCast(virtio_pci.modern_size - len + 1)), bytes[0..len]),
            12 => _ = f.writeBar(0, r.uintLessThan(u32, @intCast(virtio_pci.legacy_size - io_len + 1)), bytes[0..io_len]),
            13 => {
                _ = f.readBar(0, r.uintLessThan(u32, @intCast(virtio_pci.legacy_size - io_len + 1)), bytes[0..io_len]);
                _ = f.readBar(1, r.uintLessThan(u32, @intCast(virtio_pci.msix_size - len + 1)), bytes[0..len]);
            },
            14 => {
                _ = f.writeBar(1, r.uintLessThan(u32, 64) & ~@as(u32, 3), bytes[0..4]);
                const at = r.int(u8);
                _ = f.writeConfig(at, bytes[0..io_len]);
                f.readConfig(at, bytes[0..io_len]);
                _ = f.config.hit(r.boolean(), r.int(u32), len);
            },
            else => { // the outside world
                var frame: [1518]u8 = undefined;
                w.net.deliver(&w.functions[1].core, frame[0..r.intRangeAtMost(usize, 14, 1518)]);
                _ = w.console.input(&w.functions[2].core, frame[0..r.uintLessThan(usize, 200)]);
                _ = w.functions[1].core.awaiting(0);
            },
        }
    }
}

test "random drivers do no harm" {
    // ZVMM_FUZZ_SEEDS in the build (-Dfuzz-seeds) runs more.
    const seeds = @import("options").fuzz_seeds;
    for (0..seeds) |seed| {
        const w = try World.create();
        defer w.destroy();
        var prng: std.Random.DefaultPrng = .init(seed);
        errdefer std.debug.print("seed {d}\n", .{seed});
        try random(w, prng.random(), 3000);
    }
}

test "another processor rewrites a request while it is served" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const w = try World.create();
    defer w.destroy();
    var d: Driver = .{ .w = w, .f = &w.functions[0] };
    var done: std.atomic.Value(bool) = .init(false);
    const attacker = struct {
        fn run(mem: *const memory.Memory, stop: *std.atomic.Value(bool)) void {
            var prng: std.Random.DefaultPrng = .init(1);
            const r = prng.random();
            while (!stop.load(.monotonic)) {
                const table = mem.slice(0x1000, 64 * 16) catch unreachable;
                const p: *volatile [16]u32 = @ptrCast(@alignCast(table.ptr));
                p[r.uintLessThan(usize, 12)] = r.int(u32);
                p[1] = 0;
                p[0] = header_at;
                p[4] = if (r.boolean()) data_at else ram_size - 1;
                p[5] = 0;
                p[6] = if (r.boolean()) 512 else 0xffff_ffff;
                const h: *volatile u32 = @ptrCast(@alignCast((mem.slice(header_at + 8, 4) catch unreachable).ptr));
                h.* = r.uintLessThan(u32, 200);
            }
        }
    };
    const t = try std.Thread.spawn(.{}, attacker.run, .{ &w.mem, &done });
    defer {
        done.store(true, .monotonic);
        t.join();
    }
    for (0..3000) |i| {
        if (i % 8 == 0 or d.needsReset()) try d.start(0);
        try blockHeader(&w.mem, header_at, @intCast(i % 2), 0);
        try d.desc(0, 0, header_at, 16, f_next, 1);
        try d.desc(0, 1, data_at, 512, f_next | f_write, 2);
        try d.desc(0, 2, status_at, 1, f_write, 0);
        try d.offer(0, 0);
        d.kick(0);
    }
}
