//! Debugging information for x86_64 and AArch64: what an address in a program means.
//!
//! Everything here works on bytes the caller has read, takes the caller's allocator and
//! needs no operating system. The bytes may be hostile.

pub const bytes = @import("bytes.zig");
pub const text = @import("text.zig");
pub const image = @import("image.zig");
pub const elf = @import("elf.zig");
pub const macho = @import("macho.zig");
pub const abbrev = @import("abbrev.zig");
pub const line = @import("line.zig");
pub const dwarf = @import("dwarf.zig");
pub const machine = @import("machine.zig");
pub const expression = @import("expression.zig");
pub const cfi = @import("cfi.zig");
pub const compact = @import("compact.zig");
pub const unwind = @import("unwind.zig");
pub const core = @import("core.zig");
/// Addresses for breakpoints.
pub const places = @import("places.zig");
pub const variables = @import("variables.zig");
pub const Symbolizer = @import("Symbolizer.zig");
/// System calls of Linux, in words.
pub const trace = @import("trace/decode.zig");
pub const trace_calls = @import("trace/calls.zig");
pub const trace_names = @import("trace/names.zig");

pub const Image = image.Image;
pub const Dwarf = dwarf.Dwarf;

/// ELF or Mach-O, by the magic. `arch` chooses from a universal Mach-O file.
pub fn parse(arena: @import("std").mem.Allocator, file: []const u8, arch: ?image.Arch) (elf.Error || macho.Error)!Image {
    if (macho.detect(file)) return macho.parse(arena, file, arch);
    return elf.parse(arena, file);
}

test {
    _ = bytes;
    _ = text;
    _ = image;
    _ = elf;
    _ = macho;
    _ = abbrev;
    _ = line;
    _ = dwarf;
    _ = expression;
    _ = cfi;
    _ = compact;
    _ = unwind;
    _ = variables;
    _ = places;
    _ = core;
    _ = Symbolizer;
    _ = trace;
    _ = @import("trace/calls.zig");
    _ = @import("trace/names.zig");
}
