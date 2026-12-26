//! 64-bit little-endian ELF files: executables, shared objects, separate debug files and
//! core files.

const std = @import("std");
const bytes = @import("bytes.zig");
const image = @import("image.zig");
const Cursor = bytes.Cursor;
const Image = image.Image;

pub const Error = bytes.Error || std.mem.Allocator.Error || error{
    NotElf,
    /// 32-bit or big-endian.
    Unsupported,
};

pub const Note = struct { owner: []const u8, type: u32, desc: []const u8 };

/// The notes of a PT_NOTE segment or an SHT_NOTE section. A damaged note ends the list.
pub const Notes = struct {
    c: Cursor,
    alignment: u64 = 4,

    pub fn next(n: *Notes) ?Note {
        return n.read() catch null;
    }

    fn read(n: *Notes) bytes.Error!Note {
        const name_len = try n.c.int(u32);
        const desc_len = try n.c.int(u32);
        const kind = try n.c.int(u32);
        const name = try n.c.take(name_len);
        n.pad();
        const desc = try n.c.take(desc_len);
        n.pad();
        return .{ .owner = std.mem.trimEnd(u8, name, "\x00"), .type = kind, .desc = desc };
    }

    fn pad(n: *Notes) void {
        const a: usize = if (n.alignment == 8) 8 else 4;
        n.c.at = @min(std.mem.alignForward(usize, n.c.at, a), n.c.b.len);
    }
};

const Header = struct { type: u32, flags: u64, offset: u64, addr: u64, size: u64, link: u32, name: u32, alignment: u64, entry: u64 };

fn sectionHeader(c: *Cursor) bytes.Error!Header {
    var h: Header = undefined;
    h.name = try c.int(u32);
    h.type = try c.int(u32);
    h.flags = try c.int(u64);
    h.addr = try c.int(u64);
    h.offset = try c.int(u64);
    h.size = try c.int(u64);
    h.link = try c.int(u32);
    _ = try c.int(u32);
    h.alignment = try c.int(u64);
    h.entry = try c.int(u64);
    return h;
}

/// The part of the file that a header describes. What lies behind the end of a file that was
/// cut short is missing.
fn part(file: []const u8, offset: u64, size: u64) []const u8 {
    if (offset >= file.len) return "";
    const rest = file[@intCast(offset)..];
    return rest[0..@intCast(@min(size, rest.len))];
}

const SHT_SYMTAB = 2;
const SHT_NOTE = 7;
const SHT_NOBITS = 8;
const SHT_DYNSYM = 11;
const SHF_EXECINSTR = 4;
const SHF_COMPRESSED = 0x800;
const PN_XNUM = 0xffff;
/// Notes are searched in this many places, and names of sections are this long. Without a
/// limit, a file of headers that all refer to the same large area would take hours.
const note_places_max = 64;
const section_name_max = 4096;

/// Everything but the file itself belongs to `arena`.
pub fn parse(arena: std.mem.Allocator, file: []const u8) Error!Image {
    if (file.len < 4 or !std.mem.eql(u8, file[0..4], "\x7fELF")) return error.NotElf;
    var c: Cursor = .{ .b = file };
    const ident = try c.take(16);
    if (ident[4] != 2 or ident[5] != 1) return error.Unsupported;
    const file_type = try c.int(u16);
    const machine = try c.int(u16);
    try c.skip(4);
    const entry = try c.int(u64);
    const ph_offset = try c.int(u64);
    const sh_offset = try c.int(u64);
    try c.skip(6);
    const ph_size = try c.int(u16);
    var ph_count: u64 = try c.int(u16);
    const sh_size = try c.int(u16);
    var sh_count: u64 = try c.int(u16);
    var sh_names: u64 = try c.int(u16);

    if (sh_offset != 0) {
        // Counts that do not fit their fields are in the first section header.
        var first = try Cursor.from(file, sh_offset);
        if (sectionHeader(&first)) |h| {
            if (sh_count == 0) sh_count = h.size;
            if (sh_names == 0xffff) sh_names = h.link;
            if (ph_count == PN_XNUM) {
                first.at -= 20;
                ph_count = try first.int(u32);
            }
        } else |_| {}
    } else sh_count = 0;

    var tls: @FieldType(Image, "tls") = null;
    const segments: []image.Segment = if (ph_count == 0) &.{} else s: {
        if (ph_size < 56) return error.Malformed;
        const table = try Cursor.from(file, ph_offset);
        if (ph_count > table.left() / ph_size) return error.Truncated;
        const list = try arena.alloc(image.Segment, @intCast(ph_count));
        var n: usize = 0;
        for (0..list.len) |i| {
            var p: Cursor = .{ .b = file, .at = table.at + i * ph_size };
            const kind = try p.int(u32);
            if (kind == 7) tls = .{ .size = std.mem.readInt(u64, file[p.at + 36 ..][0..8], .little), .alignment = std.mem.readInt(u64, file[p.at + 44 ..][0..8], .little) }; // PT_TLS
            if (kind != 1) continue; // PT_LOAD
            const flags = try p.int(u32);
            const offset = try p.int(u64);
            const addr = try p.int(u64);
            try p.skip(8);
            const size = try p.int(u64);
            const mem_size = try p.int(u64);
            list[n] = .{
                .addr = addr,
                .mem_size = mem_size,
                .offset = offset,
                .data = part(file, offset, @min(size, mem_size)),
                .exec = flags & 1 != 0,
                .write = flags & 2 != 0,
                .read = flags & 4 != 0,
            };
            n += 1;
        }
        break :s list[0..n];
    };

    var im: Image = .{
        .format = .elf,
        .arch = switch (machine) {
            62 => .x86_64,
            183 => .aarch64,
            else => .other,
        },
        .kind = switch (file_type) {
            1 => .relocatable,
            2 => .executable,
            3 => .shared,
            4 => .core,
            else => .other,
        },
        .file = file,
        .entry = entry,
        .segments = segments,
        .tls = tls,
    };
    if (sh_count == 0) {
        im.build_id = segmentBuildId(file, ph_offset, ph_size, ph_count);
        return im;
    }

    if (sh_size < 64) return error.Malformed;
    const table = try Cursor.from(file, sh_offset);
    if (sh_count > table.left() / sh_size) return error.Truncated;
    const headers = try arena.alloc(Header, @intCast(sh_count));
    for (headers, 0..) |*h, i| {
        var p: Cursor = .{ .b = file, .at = table.at + i * sh_size };
        h.* = try sectionHeader(&p);
    }
    const section_names = if (sh_names < headers.len) part(file, headers[@intCast(sh_names)].offset, headers[@intCast(sh_names)].size) else "";

    const sections = try arena.alloc(image.Section, headers.len);
    var symbols: ?Header = null;
    var note_places: u32 = 0;
    for (sections, headers) |*s, h| {
        const name = bytes.stringAt(section_names[0..@min(section_names.len, @as(usize, h.name) + section_name_max)], h.name) orelse "";
        const old_style = std.mem.startsWith(u8, name, ".zdebug_");
        s.* = .{
            // .zdebug_info is .debug_info, compressed the way GNU tools once did.
            .name = if (old_style) try std.fmt.allocPrint(arena, ".{s}", .{name[2..]}) else name,
            .addr = h.addr,
            .size = h.size,
            .data = if (h.type == SHT_NOBITS) "" else part(file, h.offset, h.size),
            .compression = if (h.flags & SHF_COMPRESSED != 0) .elf else if (old_style) .gnu else .none,
            .code = h.flags & SHF_EXECINSTR != 0,
        };
        if (h.type == SHT_SYMTAB or (h.type == SHT_DYNSYM and symbols == null)) {
            // A separate debug file keeps the header of a .dynsym without its contents.
            if (s.data.len != 0) symbols = h;
        }
        if (h.type == SHT_NOTE and im.build_id.len == 0 and note_places < note_places_max) {
            note_places += 1;
            im.build_id = buildId(s.data, h.alignment);
        }
        if (h.type != SHT_NOBITS and std.mem.eql(u8, name, ".gnu_debuglink")) im.debug_link = debugLink(s.data) catch null;
    }
    im.sections = sections;
    if (im.build_id.len == 0) im.build_id = segmentBuildId(file, ph_offset, ph_size, ph_count);

    if (symbols) |h| if (h.link < headers.len and h.entry >= 24) {
        const names = headers[h.link];
        im.names = part(file, names.offset, names.size);
        const data = part(file, h.offset, h.size);
        const count = data.len / @as(usize, @intCast(@min(h.entry, std.math.maxInt(u32))));
        var list: std.ArrayList(image.Symbol) = try .initCapacity(arena, count);
        for (0..count) |i| {
            var p: Cursor = .{ .b = data, .at = i * @as(usize, @intCast(h.entry)) };
            const name = try p.int(u32);
            const info = try p.int(u8);
            try p.skip(1);
            const index = try p.int(u16);
            const addr = try p.int(u64);
            const size = try p.int(u64);
            // Undefined and absolute symbols are not in the image.
            if (index == 0 or index == 0xfff1 or index == 0xfff2) continue;
            const kind: @FieldType(image.Symbol, "kind") = switch (info & 0xf) {
                0 => .other,
                1 => .object,
                2, 10 => .function,
                else => continue, // sections, files, thread-local offsets
            };
            if (name >= im.names.len or im.names[name] == 0) continue;
            // $x and $d tell AArch64 code from data.
            if (im.arch == .aarch64 and kind == .other and im.names[name] == '$') continue;
            try list.append(arena, .{ .addr = addr, .size = size, .name = name, .kind = kind, .bind = switch (info >> 4) {
                0 => .local,
                2 => .weak,
                else => .global,
            } });
        }
        image.sortSymbols(list.items);
        im.symbols = list.items;
    };
    return im;
}

fn buildId(data: []const u8, alignment: u64) []const u8 {
    var notes: Notes = .{ .c = .{ .b = data }, .alignment = alignment };
    while (notes.next()) |n| {
        if (n.type == 3 and std.mem.eql(u8, n.owner, "GNU")) return n.desc;
    }
    return "";
}

/// For a file without section headers.
fn segmentBuildId(file: []const u8, offset: u64, size: u16, count: u64) []const u8 {
    var list = SegmentNotes{ .file = file, .offset = offset, .size = size, .count = count };
    for (0..note_places_max) |_| {
        const s = list.next() orelse break;
        const id = buildId(s.data, s.alignment);
        if (id.len != 0) return id;
    }
    return "";
}

pub const SegmentNotes = struct {
    file: []const u8,
    offset: u64,
    size: u16,
    count: u64,
    i: u64 = 0,

    /// The PT_NOTE segments of a file: where a core file keeps registers and mappings.
    pub fn of(file: []const u8) SegmentNotes {
        const none: SegmentNotes = .{ .file = file, .offset = 0, .size = 0, .count = 0 };
        if (file.len < 64) return none;
        return .{
            .file = file,
            .offset = std.mem.readInt(u64, file[32..40], .little),
            .size = std.mem.readInt(u16, file[54..56], .little),
            .count = std.mem.readInt(u16, file[56..58], .little),
        };
    }

    pub fn next(l: *SegmentNotes) ?struct { data: []const u8, alignment: u64 } {
        if (l.size < 56) return null;
        while (l.i < l.count) {
            const at = std.math.add(u64, l.offset, l.i * l.size) catch return null;
            l.i += 1;
            const h = part(l.file, at, 56);
            if (h.len < 56) return null;
            if (std.mem.readInt(u32, h[0..4], .little) != 4) continue;
            return .{
                .data = part(l.file, std.mem.readInt(u64, h[8..16], .little), std.mem.readInt(u64, h[32..40], .little)),
                .alignment = std.mem.readInt(u64, h[48..56], .little),
            };
        }
        return null;
    }
};

fn debugLink(data: []const u8) bytes.Error!Image.DebugLink {
    var c: Cursor = .{ .b = data };
    const name = try c.string();
    // The name is joined to a directory.
    if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) return error.Malformed;
    c.at = std.mem.alignForward(usize, c.at, 4);
    if (c.at > c.b.len) return error.Truncated;
    return .{ .name = name, .crc = try c.int(u32) };
}
