//! The little of ELF that BPF object files need: 64-bit, little-endian, relocatable. Every
//! offset and length is checked when it is used.

const std = @import("std");

pub const Error = error{BadElf};

/// Longer names are refused, so that many of them in one long string cost little.
pub const max_name = 4096;

pub const Section = struct {
    name: []const u8,
    type: u32,
    flags: u64,
    /// Empty when the section has no bytes in the file.
    data: []const u8,
    size: u64,
    link: u32,
    info: u32,

    pub const progbits = 1;
    pub const symtab = 2;
    pub const rela = 4;
    pub const nobits = 8;
    pub const rel = 9;
    pub const flag_exec = 4;
};

pub const Symbol = struct {
    name: []const u8,
    /// STT_*: 0 none, 1 object, 2 function, 3 section
    type: u4,
    /// STB_*: 0 local, 1 global, 2 weak
    bind: u4,
    /// Number of the section; 0 when it is defined elsewhere.
    section: u16,
    value: u64,
    size: u64,
};

pub const Rel = struct { offset: u64, type: u32, symbol: u32 };

fn int(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

fn cut(b: []const u8, off: u64, len: u64) Error![]const u8 {
    if (off > b.len or len > b.len - off) return error.BadElf;
    return b[@intCast(off)..][0..@intCast(len)];
}

fn string(table: []const u8, off: u32) Error![]const u8 {
    if (off >= table.len) return error.BadElf;
    const rest = table[off..];
    const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, max_name + 1)], 0) orelse return error.BadElf;
    return rest[0..end];
}

pub const Elf = struct {
    bytes: []const u8,
    sections: []const u8,
    names: []const u8 = &.{},
    symbols: []const u8 = &.{},
    symbol_names: []const u8 = &.{},

    pub fn is(bytes: []const u8) bool {
        return std.mem.startsWith(u8, bytes, "\x7fELF");
    }

    pub fn parse(bytes: []const u8) Error!Elf {
        const h = try cut(bytes, 0, 64);
        // 64 bits, little-endian, relocatable, for BPF, with section headers of the usual size.
        if (!is(h) or h[4] != 2 or h[5] != 1 or int(u16, h, 16) != 1 or int(u16, h, 18) != 247 or int(u16, h, 58) != 64) return error.BadElf;
        const n = int(u16, h, 60);
        var e: Elf = .{ .bytes = bytes, .sections = try cut(bytes, int(u64, h, 40), @as(u64, n) * 64) };
        const names = int(u16, h, 62);
        if (names >= n) return error.BadElf;
        e.names = (try e.raw(names)).data;
        // Sections do not overlap, so whoever copies or reads each of them once has no more to
        // do than for the file.
        var rest = bytes.len;
        for (0..n) |i| {
            const s = try e.raw(i);
            rest = std.math.sub(usize, rest, s.data.len) catch return error.BadElf;
            if (s.type != Section.symtab) continue;
            if (e.symbols.len != 0 or s.link >= n or s.data.len % 24 != 0) return error.BadElf;
            e.symbols = s.data;
            e.symbol_names = (try e.raw(s.link)).data;
        }
        return e;
    }

    pub fn sectionCount(e: *const Elf) usize {
        return e.sections.len / 64;
    }

    /// Without its name.
    fn raw(e: *const Elf, i: usize) Error!Section {
        const h = e.sections[i * 64 ..][0..64];
        const kind = int(u32, h, 4);
        const size = int(u64, h, 32);
        return .{
            .name = "",
            .type = kind,
            .flags = int(u64, h, 8),
            .data = if (kind == Section.nobits or kind == 0) &.{} else try cut(e.bytes, int(u64, h, 24), size),
            .size = size,
            .link = int(u32, h, 40),
            .info = int(u32, h, 44),
        };
    }

    pub fn section(e: *const Elf, i: usize) Error!Section {
        if (i >= e.sectionCount()) return error.BadElf;
        var s = try e.raw(i);
        s.name = try string(e.names, int(u32, e.sections[i * 64 ..], 0));
        return s;
    }

    pub fn symbolCount(e: *const Elf) usize {
        return e.symbols.len / 24;
    }

    pub fn symbol(e: *const Elf, i: usize) Error!Symbol {
        if (i >= e.symbolCount()) return error.BadElf;
        const b = e.symbols[i * 24 ..][0..24];
        return .{
            .name = try string(e.symbol_names, int(u32, b, 0)),
            .type = @truncate(b[4]),
            .bind = @truncate(b[4] >> 4),
            .section = int(u16, b, 6),
            .value = int(u64, b, 8),
            .size = int(u64, b, 16),
        };
    }

    pub fn relCount(s: Section) usize {
        return s.data.len / 16;
    }

    pub fn relocation(s: Section, i: usize) Rel {
        const b = s.data[i * 16 ..][0..16];
        return .{ .offset = int(u64, b, 0), .type = int(u32, b, 8), .symbol = int(u32, b, 12) };
    }
};
