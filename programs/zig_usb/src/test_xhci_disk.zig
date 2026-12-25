//! Disk traffic through the xHCI driver over the register model.

const std = @import("std");
const usb = @import("root.zig");
const bench = @import("testing/bench.zig");
const Bench = @import("testing/xhci_bench.zig").Bench;
const plain = @import("testing/xhci_bench.zig").plain;
const testing = std.testing;
const gpa = testing.allocator;

test "disk data through rings that wrap many times" {
    var b: Bench = undefined;
    try b.init(plain);
    defer b.deinit();
    const memory = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(memory);
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    r.bytes(memory);
    const truth = try gpa.dupe(u8, memory);
    defer gpa.free(truth);
    var disk = bench.disk(memory);
    b.model.plug(1, disk.device());
    b.run(500);
    const mem = try b.dma(300 * 1024);
    defer b.platform.platform().dmaFree(mem);
    for (0..400) |i| {
        const blocks = r.intRangeAtMost(u32, 1, if (i % 8 == 0) 512 else 9);
        const lba = r.uintLessThan(u64, 2048 - blocks + 1);
        const at = r.uintAtMost(usize, 80) * 4; // not even sector aligned
        const len = blocks * 512;
        var q: usb.DiskRequest = .{ .op = if (r.boolean()) .read else .write, .lba = lba, .blocks = blocks, .buffer = mem.phys + at };
        const window = truth[@intCast(lba * 512)..][0..len];
        if (q.op == .write) {
            r.bytes(window);
            @memcpy(mem.bytes[at..][0..len], window);
        } else @memset(mem.bytes[at..][0..len], 0);
        try b.host.submitDisk(0, &q);
        try testing.expectEqual(.ok, try b.wait(&q));
        try testing.expectEqual(blocks, q.completed);
        if (q.op == .read) try testing.expectEqualSlices(u8, window, mem.bytes[at..][0..len]);
    }
    try testing.expectEqualSlices(u8, truth, memory);
}
