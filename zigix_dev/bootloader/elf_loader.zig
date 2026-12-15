/// ELF64 Loader for UEFI Bootloader
///
/// Two-phase loading:
///   Phase 1 (during Boot Services): Parse and validate ELF headers from a
///     memory buffer. No allocation — the kernel file is already loaded.
///   Phase 2 (after ExitBootServices): Copy PT_LOAD segments from the buffer
///     to their ELF-specified physical addresses. At this point all RAM is
///     available since UEFI firmware has released its allocations.
///
/// This avoids conflicts with UEFI's memory reservation at the kernel's
/// load address (0x40080000 on QEMU virt).

const std = @import("std");
const uefi = std.os.uefi;

const PAGE_SIZE: u64 = 4096;

// ELF constants
const ELFMAG0: u8 = 0x7F;
const ELFMAG1: u8 = 'E';
const ELFMAG2: u8 = 'L';
const ELFMAG3: u8 = 'F';
const ELFCLASS64: u8 = 2;
const ELFDATA2LSB: u8 = 1;
const ET_EXEC: u16 = 2;
const EM_AARCH64: u16 = 183;
const PT_LOAD: u32 = 1;

// ELF64 structures (match spec, little-endian)
const Elf64Header = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

const Elf64Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

/// Maximum PT_LOAD segments we support
const MAX_SEGMENTS = 16;

/// Information about a single PT_LOAD segment to be placed after ExitBootServices.
pub const SegmentInfo = struct {
    file_offset: u64, // Offset into the ELF file buffer
    vaddr: u64, // Target virtual (= physical) address
    filesz: u64, // Bytes to copy from file
    memsz: u64, // Total memory size (filesz + BSS)
};

pub const ParseResult = struct {
    entry: u64,
    phys_base: u64,
    phys_end: u64,
    segments: [MAX_SEGMENTS]SegmentInfo,
    segment_count: u32,
};

pub const LoadError = error{
    InvalidElf,
    WrongMachine,
    WrongType,
    NoSegments,
    TooManySegments,
    SegmentOutOfBounds,
};

/// Phase 1: Parse ELF headers and extract segment information.
/// No memory allocation — just reads from the loaded file buffer.
/// Call this during UEFI Boot Services.
pub fn parseKernel(data: []const u8) LoadError!ParseResult {
    const header = try validateHeader(data);

    var result: ParseResult = .{
        .entry = header.e_entry,
        .phys_base = ~@as(u64, 0),
        .phys_end = 0,
        .segments = undefined,
        .segment_count = 0,
    };

    var i: u16 = 0;
    while (i < header.e_phnum) : (i += 1) {
        const phdr = try getPhdr(data, header, i);

        if (phdr.p_type != PT_LOAD) continue;
        if (phdr.p_memsz == 0) continue;

        if (result.segment_count >= MAX_SEGMENTS) return error.TooManySegments;

        // Validate file data is within buffer
        if (phdr.p_filesz > 0 and phdr.p_offset + phdr.p_filesz > data.len) {
            return error.SegmentOutOfBounds;
        }

        // Segments go where the image says they load (p_paddr). The kernel
        // is linked in the upper half and loaded low; e_entry is physical.
        const seg_start = pageAlignDown(phdr.p_paddr);
        const seg_end = pageAlignUp(phdr.p_paddr + phdr.p_memsz);

        if (seg_start < result.phys_base) result.phys_base = seg_start;
        if (seg_end > result.phys_end) result.phys_end = seg_end;

        result.segments[result.segment_count] = .{
            .file_offset = phdr.p_offset,
            .vaddr = phdr.p_paddr,
            .filesz = phdr.p_filesz,
            .memsz = phdr.p_memsz,
        };
        result.segment_count += 1;
    }

    if (result.segment_count == 0) return error.NoSegments;

    return result;
}

/// Phase 2: Copy PT_LOAD segments to their final physical addresses.
/// Call this AFTER ExitBootServices when all RAM is available.
/// The `data` buffer must still be in memory (it was allocated via UEFI).
///
/// IMPORTANT — BSS is deliberately NOT zeroed here.
///
/// The kernel's `_start` clears its own BSS (`[__bss_start, __bss_end)`) before
/// calling `kmain`; it must, because on the QEMU `-kernel` path there is no
/// bootloader at all. Zeroing the BSS a second time from the bootloader is not
/// only redundant, it is actively dangerous: the kernel's BSS is ~140 MiB and
/// the `[filesz..memsz]` gap of the data segment spans far past the copied file
/// image. On real UEFI firmware (e.g. GCE Axion) that gap overlaps live
/// EfiBootServicesCode/Data — including the bootloader's own stack — that is
/// still in use at this point (ExitBootServices only marks that memory
/// reclaimable, it does not vacate it, and we are still executing on it). A
/// blanket zero therefore wipes the running loader's stack mid-copy and faults.
///
/// So we copy each segment's file bytes only. The copy targets never reach past
/// the end of the on-disk image (well below the firmware/BootServices region),
/// and the kernel takes care of its own BSS once it is running on its own stack.
pub fn placeSegments(data: [*]const u8, parse: *const ParseResult) void {
    // Copy file data for each segment. The BSS gap [filesz..memsz] is left for
    // the kernel's _start to clear (see note above).
    var i: u32 = 0;
    while (i < parse.segment_count) : (i += 1) {
        const seg = parse.segments[i];
        if (seg.filesz == 0) continue;

        const src = data + seg.file_offset;
        const dest: [*]u8 = @ptrFromInt(seg.vaddr);

        var k: u64 = 0;
        while (k < seg.filesz) : (k += 1) {
            dest[k] = src[k];
        }
    }
}

// --- Internal helpers ---

fn validateHeader(data: []const u8) LoadError!*const Elf64Header {
    if (data.len < @sizeOf(Elf64Header)) return error.InvalidElf;

    const header: *const Elf64Header = @ptrCast(@alignCast(data.ptr));

    if (header.e_ident[0] != ELFMAG0 or header.e_ident[1] != ELFMAG1 or
        header.e_ident[2] != ELFMAG2 or header.e_ident[3] != ELFMAG3)
    {
        return error.InvalidElf;
    }

    if (header.e_ident[4] != ELFCLASS64) return error.InvalidElf;
    if (header.e_ident[5] != ELFDATA2LSB) return error.InvalidElf;

    if (header.e_machine != EM_AARCH64) return error.WrongMachine;
    if (header.e_type != ET_EXEC) return error.WrongType;

    if (header.e_phnum == 0) return error.NoSegments;

    return header;
}

fn getPhdr(data: []const u8, header: *const Elf64Header, index: u16) LoadError!*const Elf64Phdr {
    const offset = header.e_phoff + @as(u64, index) * @as(u64, header.e_phentsize);
    if (offset + @sizeOf(Elf64Phdr) > data.len) return error.InvalidElf;
    return @ptrCast(@alignCast(data.ptr + offset));
}

fn pageAlignDown(addr: u64) u64 {
    return addr & ~@as(u64, PAGE_SIZE - 1);
}

fn pageAlignUp(addr: u64) u64 {
    return (addr + PAGE_SIZE - 1) & ~@as(u64, PAGE_SIZE - 1);
}
