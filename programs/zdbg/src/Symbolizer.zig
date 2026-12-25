//! A program and its debugging information, which may be in a second file, together.

const std = @import("std");
const image = @import("image.zig");
const dwarf = @import("dwarf.zig");
const Allocator = std.mem.Allocator;
const Image = image.Image;
const Symbolizer = @This();

program: Image,
/// Where the symbols are: the program or its separate debug file.
symbols: Image,
info: ?dwarf.Dwarf,

/// Debug sections may unpack to this much, together.
pub const Limits = struct { unpacked_max: usize = 2 << 30 };

pub const Error = dwarf.Error || image.ContentsError;

/// `debug` is the program itself or its separate debug file. Both files must outlive the
/// result, and so must `arena`, which gets what is unpacked.
pub fn init(gpa: Allocator, arena: Allocator, program: Image, debug: Image, limits: Limits) Error!Symbolizer {
    var s: dwarf.Sections = .{};
    var left = limits.unpacked_max;
    inline for (@typeInfo(dwarf.Sections).@"struct".field_names) |f| {
        if (find(&debug, f)) |x| {
            const data = try image.contents(arena, x, left);
            if (x.compression != .none) left -= data.len;
            @field(s, f) = data;
        }
    }
    // The code sections of a separate file have their addresses too, but not in a dSYM.
    const start = program.codeStart();
    return .{
        .program = program,
        .symbols = if (debug.symbols.len != 0) debug else program,
        .info = if (s.info.len != 0) try .init(gpa, s, start) else null,
    };
}

pub fn deinit(s: *Symbolizer) void {
    if (s.info) |*d| d.deinit();
    s.* = undefined;
}

/// ELF says .debug_info, Mach-O __debug_info and cuts names at 16 bytes.
fn find(im: *const Image, comptime name: []const u8) ?*const image.Section {
    if (im.format == .elf) return im.section(".debug_" ++ name);
    const full = "__debug_" ++ name;
    return im.section(full[0..@min(full.len, 16)]);
}

pub const Result = struct {
    /// The innermost inlined function first. Empty without debugging information.
    locations: []const dwarf.Location,
    symbol: ?Symbol,

    pub const Symbol = struct { name: []const u8, offset: u64, size: u64 };
};

/// What is at an address of the image, that is, before it is moved to where it was loaded.
/// For the return address of a call, ask for the address minus 1: the call is what matters,
/// and it may be the last instruction of its function.
pub fn lookup(s: *Symbolizer, addr: u64, arena: Allocator) dwarf.Error!Result {
    var list: std.ArrayList(dwarf.Location) = .empty;
    if (s.info) |*d| d.locate(addr, arena, &list) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // The symbol table can still tell something.
        else => list.clearRetainingCapacity(),
    };
    const sym = s.symbols.symbolAt(addr) orelse s.program.symbolAt(addr);
    const from = if (s.symbols.symbolAt(addr) != null) &s.symbols else &s.program;
    return .{
        .locations = list.items,
        .symbol = if (sym) |x| .{ .name = from.symbolName(x), .offset = addr - x.addr, .size = x.size } else null,
    };
}
