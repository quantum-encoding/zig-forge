//! Loading an arm64 kernel: Linux's Image (Documentation/arch/arm64/booting.rst), or an ELF
//! file whose entry is a physical address, as Zigix's is. Both find the device tree by X0.

const std = @import("std");
const Memory = @import("memory.zig").Memory;
const layout = @import("layout_arm64.zig");
const fdt = @import("fdt.zig");
const elf = @import("elf.zig");

pub const Error = error{
    /// Neither an Image nor an ELF file.
    UnknownKernel,
    CommandLineTooLong,
} || elf.Error;

pub const Input = struct {
    kernel: []const u8,
    initrd: []const u8 = &.{},
    cmdline: []const u8 = "",
    /// From a cryptographic source, for the guest's first keys.
    seed: *const [64]u8,
    cpus: u32,
};

/// The first processor starts here, at EL1 with the MMU off, with `tree` in X0.
pub const Entry = struct { pc: u64, tree: u64 };

pub const cmdline_max = 2048; // COMMAND_LINE_SIZE
/// What the tree may take, at the top of RAM; Linux wants it within one block of 2 MiB.
const tree_size = 64 << 10;
const block = 2 << 20;

pub fn load(mem: *const Memory, in: Input) Error!Entry {
    if (mem.count == 0 or mem.regions[0].base != layout.ram or mem.regions[0].bytes.len < layout.min_memory) return error.NotEnoughMemory;
    if (in.cpus == 0 or in.cpus > layout.max_cpus) return error.UnsupportedKernel;
    if (in.cmdline.len >= cmdline_max or std.mem.indexOfScalar(u8, in.cmdline, 0) != null) return error.CommandLineTooLong;
    const len = mem.regions[0].bytes.len;
    const tree_at = std.mem.alignBackward(u64, layout.ram + len - tree_size, block);

    const k = in.kernel;
    var end: u64 = undefined;
    const pc = if (k.len >= 64 and std.mem.eql(u8, k[56..60], "ARM\x64")) image: {
        const text_offset = std.mem.readInt(u64, k[8..16], .little);
        const image_size = std.mem.readInt(u64, k[16..24], .little);
        const flags = std.mem.readInt(u64, k[24..32], .little);
        // 0: an old kernel that does not say; bit 0: big-endian.
        if (image_size == 0 or flags & 1 != 0) return error.UnsupportedKernel;
        if (text_offset >= block or text_offset % layout.page != 0) return error.BadKernel;
        const at = layout.ram + text_offset;
        end = std.math.add(u64, at, @max(image_size, k.len)) catch return error.BadKernel;
        if (end > tree_at) return error.NotEnoughMemory;
        mem.copyIn(at, k) catch return error.NotEnoughMemory;
        break :image at;
    } else if (k.len >= 4 and std.mem.eql(u8, k[0..4], "\x7fELF")) file: {
        const e: elf.Elf = try .parse(k, .aarch64);
        end = try e.place(mem, .{ .floor = layout.ram, .ceiling = tree_at });
        // Of a kernel that is linked elsewhere the entry would be a virtual address.
        if (e.entry < layout.ram or e.entry >= end) return error.UnsupportedKernel;
        break :file e.entry;
    } else return error.UnknownKernel;

    var initrd: [2]u64 = .{ 0, 0 };
    if (in.initrd.len > 0) {
        if (in.initrd.len > tree_at - end) return error.NotEnoughMemory;
        const at = std.mem.alignBackward(u64, tree_at - in.initrd.len, layout.page);
        if (at < end) return error.NotEnoughMemory;
        mem.copyIn(at, in.initrd) catch return error.NotEnoughMemory;
        initrd = .{ at, at + in.initrd.len };
    }

    const buf = mem.slice(tree_at, tree_size) catch return error.NotEnoughMemory;
    _ = fdt.machine(buf, .{ .memory = len, .cpus = in.cpus, .cmdline = in.cmdline, .initrd = initrd, .seed = in.seed }) catch return error.NotEnoughMemory;
    return .{ .pc = pc, .tree = tree_at };
}
