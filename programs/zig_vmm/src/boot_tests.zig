//! Kernels that are damaged, too large, or made to point somewhere else. That good ones
//! boot is shown with real kernels: tools/check_linux.py and tools/check_zigix.py.

const std = @import("std");
const testing = std.testing;
const memory = @import("memory.zig");
const layout = @import("layout.zig");
const boot = @import("boot.zig");

const seed: [64]u8 = @splat(7);

const Ram = struct {
    bytes: []u8,
    mem: memory.Memory = .{},
    fn init() !Ram {
        const bytes = try testing.allocator.alloc(u8, layout.min_memory);
        @memset(bytes, 0);
        var r: Ram = .{ .bytes = bytes };
        try r.mem.add(.{ .base = 0, .bytes = bytes });
        return r;
    }
    fn deinit(r: *Ram) void {
        testing.allocator.free(r.bytes);
    }
};

fn set(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}
fn get(comptime T: type, b: []const u8, at: u64) T {
    return std.mem.readInt(T, b[@intCast(at)..][0..@sizeOf(T)], .little);
}

/// The fields of Documentation/arch/x86/boot.rst that the loader looks at.
fn linuxImage(b: *[4096]u8) void {
    b.* = @splat(0x90);
    b[0x1f1] = 1;
    set(u16, b, 0x1fe, 0xaa55);
    b[0x201] = 0x6a;
    b[0x202..0x206].* = "HdrS".*;
    set(u16, b, 0x206, 0x20f);
    set(u32, b, 0x22c, 0x7fff_ffff);
    set(u16, b, 0x236, 1);
    set(u32, b, 0x238, 100);
    set(u64, b, 0x258, 0x100_0000);
    set(u32, b, 0x260, 0x20_0000);
}

test "linux: what the kernel is told" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var high: [layout.page]u8 = undefined;
    try ram.mem.add(.{ .base = layout.above_4g, .bytes = &high });
    var image: [4096]u8 = undefined;
    linuxImage(&image);
    try testing.expectEqual(boot.Protocol.linux, try boot.detect(&image));
    const e = try boot.load(&ram.mem, .linux, .{ .kernel = &image, .initrd = "initrd!", .cmdline = "a=b", .seed = &seed });
    try testing.expectEqual(@as(u64, 0x100_0200), e.rip);
    try testing.expectEqualSlices(u8, image[1024..], ram.bytes[0x100_0000..][0..3072]);
    const zero = ram.bytes[@intCast(e.rsi)..][0..4096];
    try testing.expectEqualStrings("a=b\x00", ram.bytes[get(u32, zero, 0x228)..][0..4]);
    const initrd = get(u32, zero, 0x218);
    try testing.expectEqual(@as(u32, 7), get(u32, zero, 0x21c));
    try testing.expectEqualStrings("initrd!", ram.bytes[initrd..][0..7]);
    try testing.expectEqual(@as(u64, layout.acpi), get(u64, zero, 0x70));
    // e820: three ranges of the low part and one above 4 GiB, none overlapping.
    try testing.expectEqual(@as(u8, 4), zero[0x1e8]);
    var end: u64 = 0;
    for (0..4) |i| {
        const at = 0x2d0 + 20 * i;
        try testing.expect(get(u64, zero, at) >= end);
        end = get(u64, zero, at) + get(u64, zero, at + 8);
    }
    try testing.expectEqual(layout.above_4g + layout.page, end);
    // The page tables map the first 4 GiB to themselves.
    for ([_]u64{ 0, 0x100_0200, 0xc000_0000, 0xffff_f000 }) |va| {
        const l4 = get(u64, ram.bytes, e.cr3 + 8 * (va >> 39)) & ~@as(u64, 0xfff);
        const l3 = get(u64, ram.bytes, l4 + 8 * (va >> 30 & 511)) & ~@as(u64, 0xfff);
        const l2 = get(u64, ram.bytes, l3 + 8 * (va >> 21 & 511));
        try testing.expectEqual((va & ~@as(u64, 0x1f_ffff)) | 0x83, l2);
    }
}

test "linux: refused" {
    var ram: Ram = try .init();
    defer ram.deinit();
    const Case = struct { at: usize, bytes: []const u8, gives: boot.Error };
    const cases = [_]Case{
        .{ .at = 0x1fe, .bytes = &.{0}, .gives = error.BadKernel },
        .{ .at = 0x202, .bytes = "X", .gives = error.BadKernel },
        .{ .at = 0x206, .bytes = &.{ 0x0b, 2 }, .gives = error.UnsupportedKernel },
        .{ .at = 0x236, .bytes = &.{0}, .gives = error.UnsupportedKernel },
        .{ .at = 0x238, .bytes = &.{ 2, 0, 0, 0 }, .gives = error.CommandLineTooLong },
        .{ .at = 0x1f1, .bytes = &.{7}, .gives = error.BadKernel }, // the setup is the whole file
        .{ .at = 0x1f1, .bytes = &.{255}, .gives = error.BadKernel },
        .{ .at = 0x201, .bytes = &.{0x8f}, .gives = error.BadKernel }, // the header runs on over the map
        .{ .at = 0x258, .bytes = &.{ 0, 0, 0, 0 }, .gives = error.UnsupportedKernel },
        .{ .at = 0x258, .bytes = &.{ 0, 0xf0, 0xff, 0x01 }, .gives = error.NotEnoughMemory },
        .{ .at = 0x258, .bytes = &.{ 0, 0xf0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .gives = error.BadKernel },
        .{ .at = 0x260, .bytes = &.{ 0, 0, 0, 0xff }, .gives = error.NotEnoughMemory },
        .{ .at = 0x22c, .bytes = &.{ 0, 0, 0, 1 }, .gives = error.NotEnoughMemory }, // the initrd must be below the kernel
        .{ .at = 0x22c, .bytes = &.{ 1, 0, 0, 0 }, .gives = error.NotEnoughMemory },
    };
    for (cases) |c| {
        var image: [4096]u8 = undefined;
        linuxImage(&image);
        @memcpy(image[c.at..][0..c.bytes.len], c.bytes);
        try testing.expectError(c.gives, boot.load(&ram.mem, .linux, .{ .kernel = &image, .initrd = "initrd!", .cmdline = "abc", .seed = &seed }));
    }
    var image: [4096]u8 = undefined;
    // What the kernel needs beyond its file, without an initrd that would find no room either.
    linuxImage(&image);
    set(u32, &image, 0x260, layout.min_memory - 0x100_0000 + 1);
    try testing.expectError(error.NotEnoughMemory, boot.load(&ram.mem, .linux, .{ .kernel = &image, .seed = &seed }));
    linuxImage(&image);
    for ([_]usize{ 0, 0x1ff, 0x26f, 1024 }) |n| {
        try testing.expectError(error.BadKernel, boot.load(&ram.mem, .linux, .{ .kernel = image[0..n], .seed = &seed }));
    }
    try testing.expectError(error.CommandLineTooLong, boot.load(&ram.mem, .linux, .{ .kernel = &image, .cmdline = "a\x00b", .seed = &seed }));
    const long: [layout.cmdline_max]u8 = @splat('x');
    try testing.expectError(error.CommandLineTooLong, boot.load(&ram.mem, .linux, .{ .kernel = &image, .cmdline = &long, .seed = &seed }));
    const large = try testing.allocator.alloc(u8, (14 << 20) + 1);
    defer testing.allocator.free(large);
    @memset(large, 0);
    _ = try boot.load(&ram.mem, .linux, .{ .kernel = &image, .initrd = large[1..], .seed = &seed });
    try testing.expectError(error.NotEnoughMemory, boot.load(&ram.mem, .linux, .{ .kernel = &image, .initrd = large, .seed = &seed }));
}

const zigix_base = 0xffff_ffff_8000_0000;

/// An ELF file with one segment of 256 bytes at 0x200 and one with a note at 0x300.
fn elfImage(b: *[1024]u8, vaddr: u64) void {
    b.* = @splat(0);
    b[0..7].* = "\x7fELF\x02\x01\x01".*;
    set(u16, b, 16, 2);
    set(u16, b, 18, 62);
    set(u64, b, 24, vaddr + 16);
    set(u64, b, 32, 64);
    set(u16, b, 54, 56);
    set(u16, b, 56, 2);
    set(u32, b, 64, 1);
    set(u64, b, 72, 0x200);
    set(u64, b, 80, vaddr);
    set(u64, b, 88, 0x100_0000);
    set(u64, b, 96, 256);
    set(u64, b, 104, 8192);
    @memset(b[0x200..0x300], 0xcc);
    set(u32, b, 120, 4);
    set(u64, b, 128, 0x300);
    set(u64, b, 152, 36);
    // Another's note first.
    b[0x300..0x310].* = .{ 4, 0, 0, 0, 0, 0, 0, 0, 18, 0, 0, 0, 'G', 'N', 'U', 0 };
    b[0x310..0x324].* = .{ 4, 0, 0, 0, 4, 0, 0, 0, 18, 0, 0, 0, 'X', 'e', 'n', 0, 0x40, 0, 0, 1 };
}

test "pvh: the entry of the note, and what the kernel is told" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var image: [1024]u8 = undefined;
    elfImage(&image, zigix_base);
    try testing.expectEqual(boot.Protocol.pvh, try boot.detect(&image));
    const e = try boot.load(&ram.mem, .pvh, .{ .kernel = &image, .initrd = "initrd!", .cmdline = "a=b", .seed = &seed });
    try testing.expectEqual(@as(u64, 0x100_0040), e.rip);
    try testing.expectEqual(.protected, e.mode);
    const info = ram.bytes[@intCast(e.rbx)..];
    try testing.expectEqual(@as(u32, 0x336ec578), get(u32, info, 0));
    try testing.expectEqualStrings("a=b\x00", ram.bytes[@intCast(get(u64, info, 24))..][0..4]);
    const module = get(u64, info, 16);
    try testing.expectEqual(@as(u64, 7), get(u64, ram.bytes, module + 8));
    try testing.expectEqualStrings("initrd!", ram.bytes[@intCast(get(u64, ram.bytes, module))..][0..7]);
    try testing.expectEqual(@as(u32, 3), get(u32, info, 48));
    try testing.expectEqual(@as(u8, 0xcc), ram.bytes[0x100_00ff]);
    try testing.expectEqual(@as(u8, 0), ram.bytes[0x100_0100]);
}

test "elf: refused" {
    var ram: Ram = try .init();
    defer ram.deinit();
    const Case = struct { at: usize, value: u64, gives: boot.Error };
    const cases = [_]Case{
        .{ .at = 0, .value = 0, .gives = error.BadKernel },
        .{ .at = 72, .value = 1024 - 255, .gives = error.BadKernel }, // past the file's end by one
        .{ .at = 72, .value = std.math.maxInt(u64), .gives = error.BadKernel },
        .{ .at = 104, .value = 255, .gives = error.BadKernel }, // more in the file than in memory
        .{ .at = 32, .value = 1024 - 111, .gives = error.BadKernel },
        .{ .at = 88, .value = layout.high_start - 1, .gives = error.UnsupportedKernel },
        .{ .at = 88, .value = layout.min_memory - 8191, .gives = error.NotEnoughMemory },
        .{ .at = 88, .value = std.math.maxInt(u64) - 10, .gives = error.BadKernel },
        .{ .at = 104, .value = std.math.maxInt(u64), .gives = error.BadKernel },
        .{ .at = 128, .value = 1000, .gives = error.BadKernel },
        .{ .at = 152, .value = 35, .gives = error.UnsupportedKernel }, // the note is cut off
        .{ .at = 0x310, .value = 0x4_ffff_ffff, .gives = error.UnsupportedKernel },
        .{ .at = 0x310, .value = 0xffff_ffff_0000_0004, .gives = error.UnsupportedKernel },
    };
    for (cases) |c| {
        var image: [1024]u8 = undefined;
        elfImage(&image, zigix_base);
        set(u64, &image, c.at, c.value);
        try testing.expectError(c.gives, boot.load(&ram.mem, .pvh, .{ .kernel = &image, .seed = &seed }));
    }
}

test "zigix: loaded at 2 MiB, mapped at its own and at the direct map's addresses" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var image: [1024]u8 = undefined;
    elfImage(&image, zigix_base);
    const e = try boot.load(&ram.mem, .zigix, .{ .kernel = &image, .seed = &seed });
    try testing.expectEqual(zigix_base + 16, e.rip);
    try testing.expectEqual(@as(u8, 0xcc), ram.bytes[0x20_0000]);
    const info = ram.bytes[@intCast(e.rdi)..];
    try testing.expectEqualStrings("OOBXIGIZ", info[0..8]);
    try testing.expectEqual(@as(u32, 208), get(u32, info, 12));
    try testing.expectEqual(@as(u64, 0x20_2000), get(u64, info, 88));
    try testing.expectEqualSlices(u8, &seed, info[136..200]);
    try testing.expectEqual(@as(u32, 64), get(u32, info, 200));
    // Low memory, where page tables and stack are, is not offered as free.
    const map = get(u64, info, 32);
    for (0..get(u32, info, 40)) |i| {
        if (get(u32, ram.bytes, map + 24 * i + 16) == 0) try testing.expect(get(u64, ram.bytes, map + 24 * i) >= layout.high_start);
    }
    try testing.expectError(error.InitrdUnsupported, boot.load(&ram.mem, .zigix, .{ .kernel = &image, .initrd = "x", .seed = &seed }));
    // RAM that ends past what the one table of the direct map reaches.
    var far: [layout.page]u8 = undefined;
    var wide = ram.mem;
    try wide.add(.{ .base = 512 << 30, .bytes = &far });
    try testing.expectError(error.UnsupportedKernel, boot.load(&wide, .zigix, .{ .kernel = &image, .seed = &seed }));
    elfImage(&image, zigix_base - 0x20_0000);
    try testing.expectError(error.UnsupportedKernel, boot.load(&ram.mem, .zigix, .{ .kernel = &image, .seed = &seed }));
}

test "zigix: a kernel larger than its page directory is refused" {
    // 1 GiB and a page of address space; nothing is touched but the first pages.
    const size = 1100 << 20;
    const all = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    defer std.posix.munmap(all);
    var mem: memory.Memory = .{};
    try mem.add(.{ .base = 0, .bytes = all });
    var image: [1024]u8 = undefined;
    elfImage(&image, zigix_base);
    set(u64, &image, 104, 1 << 30);
    _ = try boot.load(&mem, .zigix, .{ .kernel = &image, .seed = &seed });
    set(u64, &image, 104, (1 << 30) + 1);
    try testing.expectError(error.UnsupportedKernel, boot.load(&mem, .zigix, .{ .kernel = &image, .seed = &seed }));
}

test "damaged kernels do no harm" {
    var ram: Ram = try .init();
    defer ram.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..6000) |i| {
        var linux_image: [4096]u8 = undefined;
        linuxImage(&linux_image);
        var elf_image: [1024]u8 = undefined;
        elfImage(&elf_image, zigix_base);
        const image: []u8 = if (i % 3 == 0) linux_image[0..] else elf_image[0..];
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            const from: usize = if (i % 3 == 0) 0x1f0 else 0;
            const at = from + r.uintLessThan(usize, if (i % 3 == 0) 0x80 else 0x40 * 13);
            const v = [_]u8{ 0, 1, 0x7f, 0x80, 0xff, r.int(u8) };
            image[@min(at, image.len - 1)] = v[r.uintLessThan(usize, v.len)];
        }
        const n = if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(usize, image.len) else image.len;
        _ = boot.detect(image[0..n]) catch {};
        const p: boot.Protocol = ([_]boot.Protocol{ .linux, .pvh, .zigix })[i % 3];
        _ = boot.load(&ram.mem, p, .{ .kernel = image[0..n], .seed = &seed }) catch {};
    }
}
