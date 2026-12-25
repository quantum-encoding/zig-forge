//! The arm64 machine's parts: registers of virtio-mmio, damaged kernels, the device tree.

const std = @import("std");
const testing = std.testing;
const memory = @import("memory.zig");
const virtio = @import("virtio.zig");
const virtq = @import("virtq.zig");
const layout = @import("layout_arm64.zig");
const boot = @import("boot_arm64.zig");
const fdt = @import("fdt.zig");
const Slot = @import("virtio_mmio.zig").Slot;
const Rng = @import("rng.zig").Rng;

const Bench = struct {
    ram: [64 << 10]u8 align(4096) = @splat(0),
    mem: memory.Memory = .{},
    rng: Rng = undefined,
    slot: Slot = undefined,
    line: bool = false,

    fn init(b: *Bench, legacy: bool) !void {
        b.* = .{};
        try b.mem.add(.{ .base = 0, .bytes = &b.ram });
        b.rng = .{ .ctx = b, .fill = fill };
        b.slot.init(b.rng.device(), &b.mem, .{ .ctx = b, .level = level }, 7, legacy);
    }
    fn fill(_: *anyopaque, out: []u8) error{Failed}!void {
        @memset(out, 0x5a);
    }
    fn level(ctx: *anyopaque, slot: u5, asserted: bool) void {
        const b: *Bench = @ptrCast(@alignCast(ctx));
        std.debug.assert(slot == 7 and b.line != asserted);
        b.line = asserted;
    }
    fn get(b: *Bench, offset: u32) u32 {
        var v: [4]u8 = undefined;
        b.slot.read(offset, &v);
        return std.mem.readInt(u32, &v, .little);
    }
    fn put(b: *Bench, offset: u32, v: u32) void {
        _ = b.slot.write(offset, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
    }
    /// One buffer of 8 bytes at 0x8000 for the device to fill, in queue 0 at `desc`.
    fn ask(b: *Bench, desc: u64, avail: u64) !void {
        try b.mem.write(u64, desc, 0x8000);
        try b.mem.write(u32, desc + 8, 8);
        try b.mem.write(u16, desc + 12, 2);
        try b.mem.write(u16, avail + 2, (try b.mem.read(u16, avail + 2)) +% 1);
        b.put(0x50, 0);
    }
};

test "mmio version 2: from reset to an answer (3.1.1, 4.2.3)" {
    var b: Bench = undefined;
    try b.init(false);
    try testing.expectEqual(@as(u32, 0x74726976), b.get(0));
    try testing.expectEqual(@as(u32, 2), b.get(4));
    try testing.expectEqual(@as(u32, 4), b.get(8));
    b.put(0x70, 0);
    b.put(0x70, 1);
    b.put(0x70, 3);
    b.put(0x14, 1);
    try testing.expectEqual(@as(u32, 1), b.get(0x10)); // VERSION_1
    b.put(0x24, 1);
    b.put(0x20, 1);
    b.put(0x24, 2); // no such features
    b.put(0x20, 0xffff_ffff);
    b.put(0x70, 11);
    try testing.expectEqual(@as(u32, 11), b.get(0x70));
    try testing.expectEqual(@as(u32, 64), b.get(0x34));
    b.put(0x30, 1);
    try testing.expectEqual(@as(u32, 0), b.get(0x34)); // there is no queue 1
    b.put(0x44, 1);
    try testing.expectEqual(@as(u32, 0), b.get(0x44));
    b.put(0x30, 0);
    b.put(0x38, 0x1_0008); // more than 16 bits
    b.put(0x80, 0x1000);
    b.put(0x90, 0x2000);
    b.put(0xa0, 0x3000);
    b.put(0x44, 1);
    try testing.expectEqual(@as(u32, 0), b.get(0x44));
    b.put(0x38, 8);
    b.put(0x84, 1); // past the end of RAM
    b.put(0x44, 1);
    try testing.expectEqual(@as(u32, 0), b.get(0x44));
    b.put(0x84, 0);
    b.put(0x44, 1);
    try testing.expectEqual(@as(u32, 1), b.get(0x44));
    b.put(0x80, 0x5000); // a queue in use stays where it is
    b.put(0x70, 15);
    try b.ask(0x1000, 0x2000);
    try testing.expectEqual(@as(u16, 1), try b.mem.read(u16, 0x3002));
    try testing.expectEqual(@as(u8, 0x5a), b.ram[0x8007]);
    try testing.expect(b.line);
    try testing.expectEqual(@as(u32, 1), b.get(0x60));
    b.put(0x64, 1);
    try testing.expect(!b.line);
    // A queue that is taken back is not served.
    b.put(0x44, 0);
    try b.ask(0x1000, 0x2000);
    try testing.expectEqual(@as(u16, 1), try b.mem.read(u16, 0x3002));
    b.put(0x70, 0);
    try testing.expectEqual(@as(u32, 0), b.get(0x70));
}

test "mmio version 1: a queue by page number (4.2.4)" {
    var b: Bench = undefined;
    try b.init(true);
    try testing.expectEqual(@as(u32, 1), b.get(4));
    b.put(0x14, 1);
    try testing.expectEqual(@as(u32, 0), b.get(0x10)); // no feature past 31
    b.put(0x70, 3);
    b.put(0x38, 8);
    b.put(0x40, 1); // before the page size is known
    try testing.expectEqual(@as(u32, 0), b.get(0x40));
    b.put(0x28, 4096);
    b.put(0x70, 0); // Linux resets the device after it
    b.put(0x70, 3);
    b.put(0x38, 8);
    b.put(0x3c, 3000); // no power of two
    b.put(0x40, 1);
    try testing.expectEqual(@as(u32, 0), b.get(0x40));
    b.put(0x3c, 4096);
    b.put(0x40, 0xffff_ffff);
    try testing.expectEqual(@as(u32, 0), b.get(0x40));
    b.put(0x40, 1);
    try testing.expectEqual(@as(u32, 1), b.get(0x40));
    b.put(0x70, 7);
    try b.ask(0x1000, 0x1080);
    try testing.expectEqual(@as(u16, 1), try b.mem.read(u16, 0x2002));
    try testing.expect(b.line);
    b.put(0x40, 0);
    try testing.expectEqual(@as(u32, 0), b.get(0x40));
}

test "mmio: a slot without a device says so" {
    var v: [4]u8 = undefined;
    Slot.readEmpty(0, &v);
    try testing.expectEqualStrings("virt", &v);
    Slot.readEmpty(8, &v);
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, &v, .little));
}

test "mmio: random accesses do no harm" {
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..2) |kind| {
        var b: Bench = undefined;
        try b.init(kind == 1);
        for (0..200_000) |i| {
            if (i % 64 == 0) {
                r.bytes(b.ram[0..0x6000]);
                for ([_]u32{ 0, 1, 3 }) |v| b.put(0x70, v);
                if (kind == 0) {
                    b.put(0x24, 1);
                    b.put(0x20, 1);
                    b.put(0x70, 11);
                }
            }
            const registers = [_]u32{ 0x14, 0x20, 0x24, 0x28, 0x30, 0x38, 0x3c, 0x40, 0x44, 0x50, 0x64, 0x70, 0x80, 0x84, 0x90, 0x94, 0xa0, 0xa4 };
            const values = [_]u32{ 0, 1, 2, 8, 15, 64, 4096, 0x1000, 0x2000, 0x3000, r.int(u32) };
            b.put(registers[r.uintLessThan(usize, registers.len)], values[r.uintLessThan(usize, values.len)]);
            const len = @as(usize, 1) << r.int(u2);
            var any: [8]u8 = undefined;
            r.bytes(&any);
            const at = r.uintLessThan(u32, 0x200 - 8);
            _ = b.slot.write(at, any[0..len]);
            b.slot.read(at, any[0..len]);
        }
    }
}

const seed: [64]u8 = @splat(7);

const Ram = struct {
    bytes: []align(16) u8,
    mem: memory.Memory = .{},
    fn init() !Ram {
        var r: Ram = .{ .bytes = try testing.allocator.alignedAlloc(u8, .@"16", layout.min_memory) };
        @memset(r.bytes, 0);
        try r.mem.add(.{ .base = layout.ram, .bytes = r.bytes });
        return r;
    }
    fn deinit(r: *Ram) void {
        testing.allocator.free(r.bytes);
    }
};

fn image(b: *[4096]u8) void {
    b.* = @splat(0x1f);
    std.mem.writeInt(u64, b[8..16], 0, .little);
    std.mem.writeInt(u64, b[16..24], 0x10_0000, .little);
    std.mem.writeInt(u64, b[24..32], 0x0a, .little);
    b[56..60].* = "ARM\x64".*;
}

test "arm64: an Image goes to the start of RAM, the tree and the initrd to its end" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var k: [4096]u8 = undefined;
    image(&k);
    const e = try boot.load(&ram.mem, .{ .kernel = &k, .initrd = "initrd!", .cmdline = "a=b", .seed = &seed, .cpus = 2 });
    try testing.expectEqual(@as(u64, layout.ram), e.pc);
    try testing.expectEqualSlices(u8, &k, ram.bytes[0..4096]);
    try testing.expectEqual(@as(u64, 0), e.tree % (2 << 20));
    const tree = ram.bytes[@intCast(e.tree - layout.ram)..];
    try testing.expectEqualSlices(u8, "\xd0\x0d\xfe\xed", tree[0..4]);
    try testing.expectEqualStrings("initrd!", ram.bytes[@intCast(e.tree - layout.ram - 4096)..][0..7]);

    const Case = struct { at: usize, value: u64, gives: boot.Error };
    for ([_]Case{
        .{ .at = 8, .value = 2 << 20, .gives = error.BadKernel },
        .{ .at = 8, .value = 8, .gives = error.BadKernel },
        .{ .at = 16, .value = 0, .gives = error.UnsupportedKernel },
        .{ .at = 16, .value = layout.min_memory - (2 << 20) + 1, .gives = error.NotEnoughMemory },
        .{ .at = 16, .value = std.math.maxInt(u64), .gives = error.BadKernel },
        .{ .at = 24, .value = 1, .gives = error.UnsupportedKernel },
        .{ .at = 56, .value = 0, .gives = error.UnknownKernel },
    }) |c| {
        image(&k);
        std.mem.writeInt(u64, k[c.at..][0..8], c.value, .little);
        try testing.expectError(c.gives, boot.load(&ram.mem, .{ .kernel = &k, .seed = &seed, .cpus = 1 }));
    }
    image(&k);
    std.mem.writeInt(u64, k[16..24], layout.min_memory - (2 << 20), .little);
    _ = try boot.load(&ram.mem, .{ .kernel = &k, .seed = &seed, .cpus = 1 });
    try testing.expectError(error.NotEnoughMemory, boot.load(&ram.mem, .{ .kernel = &k, .initrd = "x", .seed = &seed, .cpus = 1 }));
    // A size only; nothing is there to be read.
    const huge = @as([*]const u8, @ptrFromInt(4096))[0 .. 1 << 62];
    try testing.expectError(error.NotEnoughMemory, boot.load(&ram.mem, .{ .kernel = &k, .initrd = huge, .seed = &seed, .cpus = 1 }));
    try testing.expectError(error.UnknownKernel, boot.load(&ram.mem, .{ .kernel = k[0..63], .seed = &seed, .cpus = 1 }));
    try testing.expectError(error.CommandLineTooLong, boot.load(&ram.mem, .{ .kernel = &k, .cmdline = &@as([2048]u8, @splat('x')), .seed = &seed, .cpus = 1 }));
}

fn elfFile(k: *[512]u8) void {
    k.* = @splat(0);
    k[0..7].* = "\x7fELF\x02\x01\x01".*;
    std.mem.writeInt(u16, k[18..20], 183, .little);
    std.mem.writeInt(u64, k[24..32], 0x4008_0010, .little);
    std.mem.writeInt(u64, k[32..40], 64, .little);
    std.mem.writeInt(u16, k[54..56], 56, .little);
    std.mem.writeInt(u16, k[56..58], 1, .little);
    std.mem.writeInt(u32, k[64..68], 1, .little);
    std.mem.writeInt(u64, k[72..80], 256, .little);
    std.mem.writeInt(u64, k[80..88], 0xffff_0000_4008_0000, .little);
    std.mem.writeInt(u64, k[88..96], 0x4008_0000, .little);
    std.mem.writeInt(u64, k[96..104], 256, .little);
    std.mem.writeInt(u64, k[104..112], 4096, .little);
    @memset(k[256..], 0xd5);
}

test "arm64: an ELF file enters at a physical address inside itself" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var k: [512]u8 = undefined;
    elfFile(&k);
    const e = try boot.load(&ram.mem, .{ .kernel = &k, .seed = &seed, .cpus = 1 });
    try testing.expectEqual(@as(u64, 0x4008_0010), e.pc);
    try testing.expectEqual(@as(u8, 0xd5), ram.bytes[0x8_00ff]);
    std.mem.writeInt(u64, k[24..32], 0xffff_0000_4008_0010, .little);
    try testing.expectError(error.UnsupportedKernel, boot.load(&ram.mem, .{ .kernel = &k, .seed = &seed, .cpus = 1 }));
    std.mem.writeInt(u64, k[24..32], 0x4008_0010, .little);
    std.mem.writeInt(u16, k[18..20], 62, .little);
    try testing.expectError(error.UnsupportedKernel, boot.load(&ram.mem, .{ .kernel = &k, .seed = &seed, .cpus = 1 }));
}

test "arm64: damaged kernels do no harm" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    var loaded: usize = 0;
    for (0..4000) |n| {
        var k: [4096]u8 = undefined;
        image(&k);
        if (n % 2 == 1) elfFile(k[0..512]);
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const at = 8 * r.uintLessThan(usize, 14);
            const interesting = [_]u64{ 0, 1, 0x1000, layout.ram, layout.ram + layout.min_memory, std.math.maxInt(u64), std.math.maxInt(i64), r.int(u64), r.int(u32) };
            std.mem.writeInt(u64, k[at..][0..8], interesting[r.uintLessThan(usize, interesting.len)], .little);
        }
        const len = if (r.boolean()) k.len else r.uintAtMost(usize, k.len);
        const e = boot.load(&ram.mem, .{ .kernel = k[0..len], .initrd = k[0..r.uintAtMost(usize, 64)], .seed = &seed, .cpus = 1 }) catch continue;
        try testing.expect(e.pc >= layout.ram and e.pc < layout.ram + layout.min_memory);
        loaded += 1;
    }
    try testing.expect(loaded > 100 and loaded < 3900);
}

test "fdt: a tree that does not fit is an error at every size" {
    var buf: [32 << 10]u8 = undefined;
    const m: fdt.Machine = .{ .memory = 1 << 30, .cpus = layout.max_cpus, .cmdline = "console=ttyAMA0", .initrd = .{ 1, 2 }, .seed = &seed };
    const whole = try fdt.machine(&buf, m);
    const need = whole.len;
    var n: usize = 60;
    while (n < need) : (n += 4) try testing.expectError(error.TreeTooLarge, fdt.machine(buf[0..n], m));
    _ = try fdt.machine(buf[0..need], m);
}
