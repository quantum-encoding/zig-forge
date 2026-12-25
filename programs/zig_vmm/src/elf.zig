//! Reading a kernel's ELF file. Every offset and size in it is checked against the file and
//! against the RAM it is to go to.

const std = @import("std");
const Memory = @import("memory.zig").Memory;

pub const Error = error{ BadKernel, UnsupportedKernel, NotEnoughMemory };

/// A part of a file that must have it.
pub fn range(file: []const u8, offset: u64, len: u64) Error![]const u8 {
    if (offset > file.len or len > file.len - offset) return error.BadKernel;
    return file[@intCast(offset)..][0..@intCast(len)];
}

/// A 64-bit little-endian ELF file.
pub const Elf = struct {
    file: []const u8,
    headers: []const u8,
    count: usize,
    entry: u64,

    const Segment = struct { kind: u32, offset: u64, vaddr: u64, paddr: u64, filesz: u64, memsz: u64 };

    pub const Machine = enum(u16) { x86_64 = 62, aarch64 = 183 };

    pub fn parse(file: []const u8, machine: Machine) Error!Elf {
        if (file.len < 64 or !std.mem.eql(u8, file[0..7], "\x7fELF\x02\x01\x01")) return error.BadKernel;
        const g = struct {
            fn get(b: []const u8, comptime T: type, at: usize) T {
                return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
            }
        }.get;
        if (g(file, u16, 18) != @backingInt(machine)) return error.UnsupportedKernel;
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
    pub fn pvhEntry(e: *const Elf) Error!?u32 {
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

    pub const Place = struct {
        /// Go by the segments' virtual addresses.
        virtual: bool = false,
        /// Added to each address.
        offset: u64 = 0,
        /// What the segments must stay within.
        floor: u64,
        ceiling: u64,
    };

    /// Copy the segments to RAM. Returns where the highest ends.
    pub fn place(e: *const Elf, mem: *const Memory, p: Place) Error!u64 {
        var top: u64 = 0;
        for (0..e.count) |i| {
            const s = e.segment(i);
            if (s.kind != 1 or s.memsz == 0) continue;
            if (s.filesz > s.memsz) return error.BadKernel;
            const at = (if (p.virtual) s.vaddr else s.paddr) +% p.offset;
            if (at < p.floor) return error.UnsupportedKernel;
            const end = std.math.add(u64, at, s.memsz) catch return error.BadKernel;
            if (end > p.ceiling) return error.NotEnoughMemory;
            // The rest is zero already: RAM starts as zeros and nothing else goes there.
            mem.copyIn(at, try range(e.file, s.offset, s.filesz)) catch return error.NotEnoughMemory;
            top = @max(top, end);
        }
        if (top == 0) return error.BadKernel;
        return top;
    }
};
