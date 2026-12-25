//! Loading an x86_64 kernel: the Linux boot protocol (bzImage, 64-bit entry), PVH, and
//! what Zigix's own loader does (a higher-half ELF entered in long mode with a BootInfo).
//!
//! The kernel file is not trusted to be well formed: every offset and size in it is checked
//! against the file and against the RAM it is to go to.

const std = @import("std");
const memory = @import("memory.zig");
const layout = @import("layout.zig");
const Memory = memory.Memory;

pub const Protocol = enum { linux, pvh, zigix };

/// The state of the first processor when it starts.
pub const Entry = struct {
    mode: enum { protected, long },
    rip: u64,
    rsp: u64 = 0,
    rbx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    cr3: u64 = 0,
    /// The no-execute bit works from the start (EFER.NXE).
    no_execute: bool = false,
};

pub const Error = error{
    /// Neither a bzImage nor an ELF file with a PVH entry.
    UnknownKernel,
    /// Damaged, or its parts point outside of it.
    BadKernel,
    /// No 64-bit entry, or made for a boot protocol before 2.12.
    UnsupportedKernel,
    CommandLineTooLong,
    /// The kernel, or it and the initrd, do not fit in RAM where they must go.
    NotEnoughMemory,
    /// Zigix takes neither.
    InitrdUnsupported,
};

pub const Input = struct {
    kernel: []const u8,
    initrd: []const u8 = &.{},
    cmdline: []const u8 = "",
    /// From a cryptographic source, for the guest's first keys.
    seed: *const [64]u8,
};

/// Bytes of RAM from address 0 up to the PCI window.
fn lowEnd(mem: *const Memory) u64 {
    return mem.regions[0].bytes.len;
}

/// Which protocol a kernel file speaks. Zigix's has no mark, so it must be asked for.
pub fn detect(kernel: []const u8) Error!Protocol {
    if (kernel.len > 0x206 and std.mem.eql(u8, kernel[0x202..0x206], "HdrS")) return .linux;
    if (Elf.parse(kernel)) |elf| {
        if (try elf.pvhEntry() != null) return .pvh;
    } else |_| {}
    return error.UnknownKernel;
}

/// Where the ACPI tables' caller has put them, `mem` holds RAM from address 0 on.
pub fn load(mem: *const Memory, protocol: Protocol, in: Input) Error!Entry {
    if (mem.count == 0 or mem.regions[0].base != 0 or lowEnd(mem) < layout.min_memory) return error.NotEnoughMemory;
    if (in.cmdline.len >= layout.cmdline_max or std.mem.indexOfScalar(u8, in.cmdline, 0) != null) return error.CommandLineTooLong;
    try put(mem, layout.cmdline, in.cmdline);
    mem.write(u8, layout.cmdline + in.cmdline.len, 0) catch return error.NotEnoughMemory;
    return switch (protocol) {
        .linux => loadLinux(mem, in),
        .pvh => loadPvh(mem, in),
        .zigix => loadZigix(mem, in),
    };
}

fn put(mem: *const Memory, at: u64, bytes: []const u8) Error!void {
    mem.copyIn(at, bytes) catch return error.NotEnoughMemory;
}

fn range(file: []const u8, offset: u64, len: u64) Error![]const u8 {
    if (offset > file.len or len > file.len - offset) return error.BadKernel;
    return file[@intCast(offset)..][0..@intCast(len)];
}

/// Put the initrd as high as it may go, above `floor`. Returns its address.
fn placeInitrd(mem: *const Memory, initrd: []const u8, floor: u64, ceiling: u64) Error!u64 {
    if (initrd.len == 0) return 0;
    const end = @min(lowEnd(mem), ceiling);
    if (initrd.len > end) return error.NotEnoughMemory;
    const at = std.mem.alignBackward(u64, end - initrd.len, layout.page);
    if (at < floor) return error.NotEnoughMemory;
    mem.copyIn(at, initrd) catch return error.NotEnoughMemory;
    return at;
}

/// A part of RAM, as each protocol's memory map wants to hear of it.
const Range = struct { base: u64, len: u64, usable: bool };

fn ranges(mem: *const Memory, buf: *[4]Range) []Range {
    buf[0] = .{ .base = 0, .len = layout.low_end, .usable = true };
    buf[1] = .{ .base = layout.low_end, .len = layout.high_start - layout.low_end, .usable = false };
    buf[2] = .{ .base = layout.high_start, .len = lowEnd(mem) - layout.high_start, .usable = true };
    if (mem.count < 2) return buf[0..3];
    buf[3] = .{ .base = mem.regions[1].base, .len = mem.regions[1].bytes.len, .usable = true };
    return buf[0..4];
}

const pte_present_write = 3;
const pte_large = 0x80;

fn entry(mem: *const Memory, table: u64, index: u64, value: u64) Error!void {
    mem.write(u64, table + 8 * index, value) catch return error.NotEnoughMemory;
}

fn clearTables(mem: *const Memory) Error!void {
    const all = mem.slice(layout.page_tables, layout.page_tables_end - layout.page_tables) catch return error.NotEnoughMemory;
    @memset(all, 0);
}

// Linux: Documentation/arch/x86/boot.rst

fn loadLinux(mem: *const Memory, in: Input) Error!Entry {
    const k = in.kernel;
    if (k.len < 0x270 or std.mem.readInt(u16, k[0x1fe..0x200], .little) != 0xaa55 or
        !std.mem.eql(u8, k[0x202..0x206], "HdrS")) return error.BadKernel;
    const header = struct {
        fn get(file: []const u8, comptime T: type, at: usize) T {
            return std.mem.readInt(T, file[at..][0..@sizeOf(T)], .little);
        }
    };
    if (header.get(k, u16, 0x206) < 0x20c) return error.UnsupportedKernel;
    const xloadflags = header.get(k, u16, 0x236);
    if (xloadflags & 1 == 0) return error.UnsupportedKernel; // XLF_KERNEL_64
    if (in.cmdline.len > header.get(k, u32, 0x238)) return error.CommandLineTooLong;

    const setup_sectors: u64 = if (k[0x1f1] == 0) 4 else k[0x1f1];
    const start = (setup_sectors + 1) * 512;
    const body = try range(k, start, k.len -| start);
    if (body.len == 0) return error.BadKernel;

    const at = header.get(k, u64, 0x258); // pref_address
    const needed = @max(header.get(k, u32, 0x260), body.len); // init_size
    if (at < layout.high_start or at % layout.page != 0) return error.UnsupportedKernel;
    const end = std.math.add(u64, at, needed) catch return error.BadKernel;
    if (end > lowEnd(mem)) return error.NotEnoughMemory;
    mem.copyIn(at, body) catch return error.NotEnoughMemory;
    const initrd = try placeInitrd(mem, in.initrd, end, @as(u64, header.get(k, u32, 0x22c)) + 1);

    var zero: [4096]u8 = @splat(0);
    const setup_end = 0x202 + @as(usize, k[0x201]);
    if (setup_end <= 0x1f1 or setup_end > 0x290) return error.BadKernel;
    const setup = try range(k, 0x1f1, setup_end - 0x1f1);
    @memcpy(zero[0x1f1..][0..setup.len], setup);
    const set = struct {
        fn int(b: []u8, comptime T: type, offset: usize, v: T) void {
            std.mem.writeInt(T, b[offset..][0..@sizeOf(T)], v, .little);
        }
    }.int;
    zero[0x210] = 0xff; // a loader without a number
    set(&zero, u32, 0x218, @intCast(initrd));
    set(&zero, u32, 0x21c, @intCast(in.initrd.len));
    set(&zero, u32, 0x228, layout.cmdline);
    set(&zero, u64, 0x070, layout.acpi);
    var buf: [4]Range = undefined;
    const map = ranges(mem, &buf);
    zero[0x1e8] = @intCast(map.len);
    for (map, 0..) |r, i| {
        const e = zero[0x2d0 + 20 * i ..];
        set(e, u64, 0, r.base);
        set(e, u64, 8, r.len);
        set(e, u32, 16, if (r.usable) 1 else 2);
    }
    try put(mem, layout.boot_params, &zero);

    // The first 4 GiB where they are, in pages of 2 MiB.
    try clearTables(mem);
    const top = layout.page_tables;
    try entry(mem, top, 0, top + 0x1000 | pte_present_write);
    for (0..4) |g| {
        const directory = top + 0x2000 + 0x1000 * @as(u64, g);
        try entry(mem, top + 0x1000, g, directory | pte_present_write);
        for (0..512) |i| {
            try entry(mem, directory, i, (@as(u64, g) << 30) + (@as(u64, i) << 21) | pte_present_write | pte_large);
        }
    }
    return .{ .mode = .long, .rip = at + 0x200, .rsi = layout.boot_params, .cr3 = top, .rsp = layout.stack_top };
}

// ELF

const Elf = struct {
    file: []const u8,
    headers: []const u8,
    count: usize,
    entry: u64,

    const Segment = struct { kind: u32, offset: u64, vaddr: u64, paddr: u64, filesz: u64, memsz: u64 };

    fn parse(file: []const u8) Error!Elf {
        if (file.len < 64 or !std.mem.eql(u8, file[0..7], "\x7fELF\x02\x01\x01")) return error.BadKernel;
        const g = struct {
            fn get(b: []const u8, comptime T: type, at: usize) T {
                return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
            }
        }.get;
        if (g(file, u16, 18) != 62) return error.UnsupportedKernel; // x86_64
        if (g(file, u16, 54) != 56) return error.BadKernel;
        const count = g(file, u16, 56);
        if (count == 0 or count > 64) return error.BadKernel;
        return .{
            .file = file,
            .headers = try range(file, g(file, u64, 32), @as(u64, count) * 56),
            .count = count,
            .entry = g(file, u64, 24),
        };
    }

    fn segment(e: *const Elf, i: usize) Segment {
        const h = e.headers[56 * i ..][0..56];
        return .{
            .kind = std.mem.readInt(u32, h[0..4], .little),
            .offset = std.mem.readInt(u64, h[8..16], .little),
            .vaddr = std.mem.readInt(u64, h[16..24], .little),
            .paddr = std.mem.readInt(u64, h[24..32], .little),
            .filesz = std.mem.readInt(u64, h[32..40], .little),
            .memsz = std.mem.readInt(u64, h[40..48], .little),
        };
    }

    /// The address in the note XEN_ELFNOTE_PHYS32_ENTRY, if there is one.
    fn pvhEntry(e: *const Elf) Error!?u32 {
        for (0..e.count) |i| {
            const s = e.segment(i);
            if (s.kind != 4) continue;
            var rest = try range(e.file, s.offset, s.filesz);
            while (rest.len >= 12) {
                const name_len = std.mem.readInt(u32, rest[0..4], .little);
                const len = std.mem.readInt(u32, rest[4..8], .little);
                const kind = std.mem.readInt(u32, rest[8..12], .little);
                const name_end = 12 + std.mem.alignForward(u64, name_len, 4);
                const end = name_end + std.mem.alignForward(u64, len, 4);
                if (end > rest.len) break;
                if (kind == 18 and len >= 4 and std.mem.eql(u8, rest[12..][0..name_len], "Xen\x00")) {
                    return std.mem.readInt(u32, rest[@intCast(name_end)..][0..4], .little);
                }
                rest = rest[@intCast(end)..];
            }
        }
        return null;
    }

    /// Copy the segments to RAM; `offset` is added to each one's address of `kind`.
    /// Returns where the highest ends.
    fn place(e: *const Elf, mem: *const Memory, comptime virtual: bool, offset: u64) Error!u64 {
        var top: u64 = 0;
        for (0..e.count) |i| {
            const s = e.segment(i);
            if (s.kind != 1 or s.memsz == 0) continue;
            if (s.filesz > s.memsz) return error.BadKernel;
            const at = (if (virtual) s.vaddr else s.paddr) +% offset;
            if (at < layout.high_start) return error.UnsupportedKernel;
            const end = std.math.add(u64, at, s.memsz) catch return error.BadKernel;
            if (end > lowEnd(mem)) return error.NotEnoughMemory;
            // The rest is zero already: RAM starts as zeros and nothing else goes there.
            mem.copyIn(at, try range(e.file, s.offset, s.filesz)) catch return error.NotEnoughMemory;
            top = @max(top, end);
        }
        if (top == 0) return error.BadKernel;
        return top;
    }
};

// PVH: https://xenbits.xen.org/docs/unstable/misc/pvh.html, start_info.h

fn loadPvh(mem: *const Memory, in: Input) Error!Entry {
    const elf = try Elf.parse(in.kernel);
    const start = try elf.pvhEntry() orelse return error.UnsupportedKernel;
    const end = try elf.place(mem, false, 0);
    const initrd = try placeInitrd(mem, in.initrd, end, lowEnd(mem));

    const modules = layout.start_info + 0x40;
    const map_at = layout.start_info + 0x80;
    var info: [56]u8 = @splat(0);
    std.mem.writeInt(u32, info[0..4], 0x336ec578, .little);
    std.mem.writeInt(u32, info[4..8], 1, .little);
    if (initrd != 0) {
        std.mem.writeInt(u32, info[12..16], 1, .little);
        std.mem.writeInt(u64, info[16..24], modules, .little);
        var module: [32]u8 = @splat(0);
        std.mem.writeInt(u64, module[0..8], initrd, .little);
        std.mem.writeInt(u64, module[8..16], in.initrd.len, .little);
        try put(mem, modules, &module);
    }
    std.mem.writeInt(u64, info[24..32], layout.cmdline, .little);
    std.mem.writeInt(u64, info[32..40], layout.acpi, .little);
    std.mem.writeInt(u64, info[40..48], map_at, .little);
    var buf: [4]Range = undefined;
    const map = ranges(mem, &buf);
    std.mem.writeInt(u32, info[48..52], @intCast(map.len), .little);
    for (map, 0..) |r, i| {
        var e: [24]u8 = @splat(0);
        std.mem.writeInt(u64, e[0..8], r.base, .little);
        std.mem.writeInt(u64, e[8..16], r.len, .little);
        std.mem.writeInt(u32, e[16..20], if (r.usable) 1 else 2, .little);
        try put(mem, map_at + 24 * @as(u64, i), &e);
    }
    try put(mem, layout.start_info, &info);
    return .{ .mode = .protected, .rip = start, .rbx = layout.start_info };
}

// Zigix: its kernel/core/bootinfo.zig. Version 1 is the first 104 bytes of version 3.

const zigix_virtual = 0xffff_ffff_8000_0000;
const zigix_physical = 0x20_0000;
const zigix_direct_map = 0xffff_8000_0000_0000;

fn loadZigix(mem: *const Memory, in: Input) Error!Entry {
    if (in.initrd.len != 0) return error.InitrdUnsupported;
    const elf = try Elf.parse(in.kernel);
    const offset = @as(u64, zigix_physical) -% zigix_virtual;
    const end = std.mem.alignForward(u64, try elf.place(mem, true, offset), layout.page);
    if (end > zigix_physical + (1 << 30)) return error.UnsupportedKernel; // one page directory

    var buf: [4]Range = undefined;
    var info: [208 + 24 * 6]u8 = @splat(0);
    const set = struct {
        fn int(b: []u8, comptime T: type, at: usize, v: T) void {
            std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
        }
    }.int;
    var count: u32 = 0;
    const add = struct {
        fn range(b: []u8, n: *u32, base: u64, len: u64, kind: u32) void {
            const e = b[208 + 24 * @as(usize, n.*) ..];
            std.mem.writeInt(u64, e[0..8], base, .little);
            std.mem.writeInt(u64, e[8..16], len, .little);
            std.mem.writeInt(u32, e[16..20], kind, .little);
            n.* += 1;
        }
    }.range;
    for (ranges(mem, &buf)) |r| {
        // Low memory holds the page tables the kernel goes on using, and its first stack.
        add(&info, &count, r.base, r.len, if (r.usable and r.base != 0) 0 else 1);
    }
    add(&info, &count, zigix_physical, end - zigix_physical, 3);
    set(&info, u64, 0, 0x5a49474958424f4f);
    set(&info, u32, 8, 3);
    set(&info, u32, 12, 208);
    set(&info, u64, 24, layout.acpi);
    set(&info, u64, 32, layout.boot_info + 208);
    set(&info, u32, 40, count);
    set(&info, u32, 44, 24);
    set(&info, u32, 48, 1);
    set(&info, u64, 80, zigix_physical);
    set(&info, u64, 88, end);
    set(&info, u64, 96, zigix_direct_map);
    @memcpy(info[136..200], in.seed);
    set(&info, u32, 200, in.seed.len);
    try put(mem, layout.boot_info, &info);

    try clearTables(mem);
    const top = layout.page_tables;
    const last = mem.regions[mem.count - 1];
    const gigabytes = @max(4, (last.base + last.bytes.len + (1 << 30) - 1) >> 30);
    if (gigabytes > 512) return error.UnsupportedKernel; // one table
    try entry(mem, top, 0, top + 0x1000 | pte_present_write);
    try entry(mem, top, 256, top + 0x2000 | pte_present_write);
    try entry(mem, top, 511, top + 0x3000 | pte_present_write);
    for (0..4) |g| try entry(mem, top + 0x1000, g, @as(u64, g) << 30 | pte_present_write | pte_large);
    for (0..@intCast(gigabytes)) |g| try entry(mem, top + 0x2000, g, @as(u64, g) << 30 | pte_present_write | pte_large);
    try entry(mem, top + 0x3000, 510, top + 0x4000 | pte_present_write);
    const pages = (end - zigix_physical + (1 << 21) - 1) >> 21;
    for (0..@intCast(pages)) |i| {
        try entry(mem, top + 0x4000, i, zigix_physical + (@as(u64, i) << 21) | pte_present_write | pte_large);
    }
    // As after a call: the stack is 8 short of a multiple of 16. UEFI leaves NXE on, and
    // the kernel marks pages with it without looking.
    return .{ .mode = .long, .rip = elf.entry, .rdi = layout.boot_info, .cr3 = top, .rsp = layout.stack_top - 8, .no_execute = true };
}
