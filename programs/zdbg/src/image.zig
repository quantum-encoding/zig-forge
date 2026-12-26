//! What ELF and Mach-O files have in common once they are read: sections, segments and
//! symbols at the addresses the linker gave them.

const std = @import("std");
const bytes = @import("bytes.zig");
const inflate = @import("zig_inflate");
const zstd = @import("zig_zstd");
const Allocator = std.mem.Allocator;

pub const Arch = enum { x86_64, aarch64, other };
pub const Format = enum { elf, macho };
pub const Kind = enum { relocatable, executable, shared, core, debug, other };

pub const Section = struct {
    name: []const u8,
    /// Mach-O: the segment that names the section's group.
    group: []const u8 = "",
    addr: u64,
    size: u64,
    /// As the file has it; empty for a section without contents.
    data: []const u8,
    compression: Compression = .none,
    code: bool,

    pub const Compression = enum { none, elf, gnu };
};

pub const Segment = struct {
    addr: u64,
    mem_size: u64,
    offset: u64,
    /// The part that is in the file; the rest is zero.
    data: []const u8,
    read: bool,
    write: bool,
    exec: bool,
};

pub const Symbol = struct {
    addr: u64,
    /// 0: unknown, the symbol reaches to the next one.
    size: u64,
    name: u32,
    kind: enum(u8) { function, object, other },
    bind: enum(u8) { local, weak, global },

    fn before(_: void, a: Symbol, b: Symbol) bool {
        if (a.addr != b.addr) return a.addr < b.addr;
        if (a.size != b.size) return a.size < b.size;
        if (a.kind != b.kind) return @backingInt(a.kind) > @backingInt(b.kind);
        return @backingInt(a.bind) < @backingInt(b.bind);
    }
};

pub const Image = struct {
    format: Format,
    arch: Arch,
    kind: Kind,
    /// The whole file, or the slice of a universal file. Borrowed from the caller.
    file: []const u8,
    entry: u64 = 0,
    sections: []const Section = &.{},
    /// The block of thread-local variables that each thread gets a copy of.
    tls: ?struct { size: u64, alignment: u64 } = null,
    segments: []const Segment = &.{},
    /// Sorted by address.
    symbols: []const Symbol = &.{},
    names: []const u8 = "",
    /// ELF: the contents of NT_GNU_BUILD_ID. Mach-O: LC_UUID.
    build_id: []const u8 = "",
    debug_link: ?DebugLink = null,

    pub const DebugLink = struct { name: []const u8, crc: u32 };

    pub fn section(im: *const Image, name: []const u8) ?*const Section {
        for (im.sections) |*s| if (std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    /// The lowest address of the image when it is not moved: what a load address is
    /// measured from.
    pub fn base(im: *const Image) u64 {
        var low: u64 = std.math.maxInt(u64);
        for (im.segments) |s| if (s.mem_size != 0) {
            // Mach-O's __PAGEZERO reserves addresses, it holds nothing.
            if (im.format == .macho and !s.read and !s.write and !s.exec) continue;
            low = @min(low, s.addr);
        };
        return if (low == std.math.maxInt(u64)) 0 else low;
    }

    /// Below this address the image has no code. Linkers leave the line and range entries
    /// of functions they dropped at addresses near 0.
    pub fn codeStart(im: *const Image) u64 {
        var low: u64 = std.math.maxInt(u64);
        for (im.sections) |s| if (s.code and s.size != 0) {
            low = @min(low, s.addr);
        };
        return if (low == std.math.maxInt(u64)) 0 else low;
    }

    pub fn symbolName(im: *const Image, s: Symbol) []const u8 {
        const n = bytes.stringAt(im.names, s.name) orelse return "";
        // C's names carry an underscore in Mach-O.
        return if (im.format == .macho and n.len > 1 and n[0] == '_') n[1..] else n;
    }

    /// The symbol that an address belongs to.
    pub fn symbolAt(im: *const Image, addr: u64) ?Symbol {
        const list = im.symbols;
        var i = std.sort.upperBound(Symbol, list, addr, struct {
            fn order(a: u64, s: Symbol) std.math.Order {
                return std.math.order(a, s.addr);
            }
        }.order);
        const nearest = if (i > 0) list[i - 1].addr else return null;
        // A small symbol can lie inside a larger one, such as a label in hand-written code.
        var tries: u32 = 16;
        while (i > 0 and tries > 0) : (tries -= 1) {
            i -= 1;
            const s = list[i];
            if (s.size != 0) {
                if (addr - s.addr < s.size) return s;
            } else if (s.addr == nearest and im.sameSection(s.addr, addr)) return s;
        }
        return null;
    }

    fn sameSection(im: *const Image, a: u64, b: u64) bool {
        for (im.sections) |s| {
            if (s.addr == 0 and im.kind != .relocatable) continue;
            if (a >= s.addr and a - s.addr < s.size) return b >= s.addr and b - s.addr < s.size;
        }
        return false;
    }

    /// Bytes of the image as they are in memory before anything runs.
    pub fn memory(im: *const Image, addr: u64, out: []u8) bool {
        for (im.segments) |s| {
            if (addr < s.addr) continue;
            const off = addr - s.addr;
            if (off >= s.mem_size or out.len > s.mem_size - off) continue;
            @memset(out, 0);
            if (off < s.data.len) {
                const have = s.data[@intCast(off)..];
                const n = @min(have.len, out.len);
                @memcpy(out[0..n], have[0..n]);
            }
            return true;
        }
        return false;
    }
};

/// Of names for the same thing the last one in the table is used.
pub fn sortSymbols(list: []Symbol) void {
    std.mem.sort(Symbol, list, {}, Symbol.before);
}

pub const ContentsError = bytes.Error || Allocator.Error || error{
    /// The section unpacks to more than the caller allows.
    TooLarge,
    /// Compressed in a way this library does not know.
    Unsupported,
};

/// The contents of a section, unpacked if they are compressed. What is unpacked belongs to
/// `arena`; memory grows with the output and not from the size the section claims.
pub fn contents(arena: Allocator, s: *const Section, max: usize) ContentsError![]const u8 {
    if (s.compression == .none) return s.data;
    var c: bytes.Cursor = .{ .b = s.data };
    const Method = enum { zlib, zstd };
    const method: Method, const size: u64 = switch (s.compression) {
        .none => unreachable,
        .elf => h: {
            const m: Method = switch (try c.int(u32)) {
                1 => .zlib,
                2 => .zstd,
                else => return error.Unsupported,
            };
            try c.skip(4);
            const n = try c.int(u64);
            try c.skip(8);
            break :h .{ m, n };
        },
        .gnu => h: {
            if (!std.mem.eql(u8, try c.take(4), "ZLIB")) return error.Malformed;
            break :h .{ .zlib, std.mem.readInt(u64, (try c.take(8))[0..8], .big) };
        },
    };
    if (size > max) return error.TooLarge;
    const packed_bytes = c.b[c.at..];
    const out = switch (method) {
        .zlib => inflate.decodeAlloc(arena, packed_bytes, .zlib, @intCast(size)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Truncated => return error.Truncated,
            else => return error.Malformed,
        },
        .zstd => zstd.decompressAlloc(arena, packed_bytes, @intCast(size), .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        },
    };
    if (out.len != size) return error.Malformed;
    return out;
}
