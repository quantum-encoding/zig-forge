//! 64-bit Mach-O files, alone or in a universal file.

const std = @import("std");
const bytes = @import("bytes.zig");
const image = @import("image.zig");
const Cursor = bytes.Cursor;
const Image = image.Image;

pub const Error = bytes.Error || std.mem.Allocator.Error || error{
    NotMachO,
    /// 32-bit or big-endian.
    Unsupported,
    /// A universal file without the wanted architecture.
    WrongArch,
};

const cpu_x86_64 = 0x01000007;
const cpu_arm64 = 0x0100000c;

pub fn detect(file: []const u8) bool {
    if (file.len < 8) return false;
    return switch (std.mem.readInt(u32, file[0..4], .big)) {
        // Java's class files have the same magic, and a version of 45 or more after it.
        0xcafebabe, 0xcafebabf => std.mem.readInt(u32, file[4..8], .big) < 32,
        0xcffaedfe, 0xcefaedfe => true,
        else => false,
    };
}

/// The slice of a universal file for `want`, or its first one.
fn slice(file: []const u8, want: ?image.Arch) Error![]const u8 {
    if (file.len < 8) return error.NotMachO;
    const wide = switch (std.mem.readInt(u32, file[0..4], .big)) {
        0xcafebabe => false,
        0xcafebabf => true,
        else => return file,
    };
    const count = std.mem.readInt(u32, file[4..8], .big);
    if (count >= 32) return error.Malformed;
    var c: Cursor = .{ .b = file, .at = 8 };
    for (0..count) |_| {
        const cpu = @byteSwap(try c.int(u32));
        try c.skip(4);
        const offset = if (wide) @byteSwap(try c.int(u64)) else @byteSwap(try c.int(u32));
        const size = if (wide) @byteSwap(try c.int(u64)) else @byteSwap(try c.int(u32));
        try c.skip(if (wide) 8 else 4);
        if (want) |w| if (archOf(cpu) != w) continue;
        var s = try Cursor.from(file, offset);
        return s.take(size);
    }
    return error.WrongArch;
}

fn archOf(cpu: u32) image.Arch {
    return switch (cpu) {
        cpu_x86_64 => .x86_64,
        cpu_arm64 => .aarch64,
        else => .other,
    };
}

fn fixedName(b: []const u8) []const u8 {
    return b[0 .. std.mem.findScalar(u8, b, 0) orelse b.len];
}

/// Everything but the file itself belongs to `arena`.
pub fn parse(arena: std.mem.Allocator, whole: []const u8, want: ?image.Arch) Error!Image {
    const file = try slice(whole, want);
    var c: Cursor = .{ .b = file };
    switch (c.int(u32) catch return error.NotMachO) {
        0xfeedfacf => {},
        0xfeedface, 0xcefaedfe, 0xcffaedfe => return error.Unsupported,
        else => return error.NotMachO,
    }
    const arch = archOf(try c.int(u32));
    if (want) |w| if (w != arch) return error.WrongArch;
    try c.skip(4);
    const file_type = try c.int(u32);
    const count = try c.int(u32);
    const commands_size = try c.int(u32);
    try c.skip(8);
    var commands: Cursor = .{ .b = try c.take(commands_size) };

    var im: Image = .{
        .format = .macho,
        .arch = arch,
        .kind = switch (file_type) {
            1 => .relocatable,
            2 => .executable,
            4 => .core,
            6, 7, 8, 11 => .shared,
            10 => .debug,
            else => .other,
        },
        .file = file,
    };
    var sections: std.ArrayList(image.Section) = .empty;
    var segments: std.ArrayList(image.Segment) = .empty;
    var symtab: ?[4]u32 = null;
    var starts: ?[2]u32 = null;
    var entry_offset: ?u64 = null;

    for (0..count) |_| {
        const at = commands.at;
        const kind = try commands.int(u32);
        const size = try commands.int(u32);
        if (size < 8) return error.Malformed;
        commands.at = at;
        var l: Cursor = .{ .b = try commands.take(size), .at = 8 };
        switch (kind) {
            0x19 => { // LC_SEGMENT_64
                _ = try l.take(16);
                const addr = try l.int(u64);
                const mem_size = try l.int(u64);
                const offset = try l.int(u64);
                const file_size = try l.int(u64);
                try l.skip(4);
                const protection = try l.int(u32);
                const n = try l.int(u32);
                try l.skip(4);
                try segments.append(arena, .{
                    .addr = addr,
                    .mem_size = mem_size,
                    .offset = offset,
                    .data = part(file, offset, @min(file_size, mem_size)),
                    .read = protection & 1 != 0,
                    .write = protection & 2 != 0,
                    .exec = protection & 4 != 0,
                });
                for (0..n) |_| {
                    const name = fixedName(try l.take(16));
                    const group = fixedName(try l.take(16));
                    const section_addr = try l.int(u64);
                    const section_size = try l.int(u64);
                    const section_offset = try l.int(u32);
                    try l.skip(12);
                    const flags = try l.int(u32);
                    try l.skip(12);
                    // S_ZEROFILL, S_GB_ZEROFILL, S_THREAD_LOCAL_ZEROFILL
                    const zero = switch (flags & 0xff) {
                        1, 12, 18 => true,
                        else => false,
                    };
                    try sections.append(arena, .{
                        .name = name,
                        .group = group,
                        .addr = section_addr,
                        .size = section_size,
                        // In a dSYM the sections of the program have addresses but no contents.
                        .data = if (zero or section_offset == 0) "" else part(file, section_offset, section_size),
                        // S_ATTR_PURE_INSTRUCTIONS, S_ATTR_SOME_INSTRUCTIONS
                        .code = flags & 0x80000400 != 0,
                    });
                }
            },
            0x2 => symtab = .{ try l.int(u32), try l.int(u32), try l.int(u32), try l.int(u32) },
            0x1b => im.build_id = try l.take(16),
            0x26 => starts = .{ try l.int(u32), try l.int(u32) },
            0x80000028 => entry_offset = try l.int(u64),
            else => {},
        }
    }
    im.sections = sections.items;
    im.segments = segments.items;
    if (entry_offset) |e| im.entry = im.base() +% e;

    if (symtab) |t| {
        im.names = part(file, t[2], t[3]);
        const data = part(file, t[0], @as(u64, t[1]) * 16);
        var list: std.ArrayList(image.Symbol) = try .initCapacity(arena, data.len / 16);
        for (0..data.len / 16) |i| {
            var p: Cursor = .{ .b = data, .at = i * 16 };
            const name = try p.int(u32);
            const kind = try p.int(u8);
            const section = try p.int(u8);
            const desc = try p.int(u16);
            const addr = try p.int(u64);
            // Debugger entries (N_STAB), and what is not defined in a section.
            if (kind & 0xe0 != 0 or kind & 0x0e != 0x0e) continue;
            if (name >= im.names.len or im.names[name] == 0) continue;
            const code = section != 0 and section <= sections.items.len and sections.items[section - 1].code;
            try list.append(arena, .{
                .addr = addr,
                .size = 0,
                .name = name,
                .kind = if (code) .function else .object,
                .bind = if (kind & 1 == 0) .local else if (desc & 0x80 != 0) .weak else .global,
            });
        }
        image.sortSymbols(list.items);
        im.symbols = list.items;
    }
    if (starts) |s| try limitByStarts(arena, &im, part(file, s[0], s[1]));
    return im;
}

/// LC_FUNCTION_STARTS lists every function, also those whose symbols were stripped. A symbol
/// ends where the next function starts, so that a nameless one does not get its name.
fn limitByStarts(arena: std.mem.Allocator, im: *Image, data: []const u8) std.mem.Allocator.Error!void {
    var starts: std.ArrayList(u64) = .empty;
    defer starts.deinit(arena);
    var c: Cursor = .{ .b = data };
    var addr = im.base();
    while (c.left() > 0) {
        const step = c.uleb() catch break;
        if (step == 0) break;
        addr = std.math.add(u64, addr, step) catch break;
        try starts.append(arena, addr);
    }
    const symbols = @constCast(im.symbols);
    var j: usize = 0;
    for (symbols) |*s| {
        if (s.kind != .function) continue;
        while (j < starts.items.len and starts.items[j] <= s.addr) j += 1;
        if (j < starts.items.len) s.size = starts.items[j] - s.addr;
    }
    // The next symbol can come before the next function starts, as a second entry does.
    var next: ?u64 = null;
    var i = symbols.len;
    while (i > 0) {
        i -= 1;
        const s = &symbols[i];
        if (i + 1 < symbols.len and symbols[i + 1].addr != s.addr) next = symbols[i + 1].addr;
        if (next) |n| if (s.size != 0) {
            s.size = @min(s.size, n - s.addr);
        };
    }
}

fn part(file: []const u8, offset: u64, size: u64) []const u8 {
    if (offset >= file.len) return "";
    const rest = file[@intCast(offset)..];
    return rest[0..@intCast(@min(size, rest.len))];
}

test "a symbol ends where the next function or symbol starts" {
    // Functions at 0x10, 0x30 and 0x50 of the segment; the one at 0x30 lost its name.
    var symbols = [_]image.Symbol{
        .{ .addr = 0x1010, .size = 0, .name = 1, .kind = .function, .bind = .global },
        .{ .addr = 0x1050, .size = 0, .name = 1, .kind = .function, .bind = .global },
        .{ .addr = 0x1058, .size = 0, .name = 1, .kind = .function, .bind = .global },
        .{ .addr = 0x1100, .size = 0, .name = 1, .kind = .object, .bind = .global },
    };
    var im: Image = .{ .format = .macho, .arch = .aarch64, .kind = .executable, .file = "", .symbols = &symbols };
    im.segments = &.{.{ .addr = 0x1000, .mem_size = 0x1000, .offset = 0, .data = "", .read = true, .write = false, .exec = true }};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try limitByStarts(arena.allocator(), &im, "\x10\x20\x20\x20\x00");
    try std.testing.expectEqual(0x20, symbols[0].size);
    try std.testing.expectEqual(8, symbols[1].size);
    try std.testing.expectEqual(0x18, symbols[2].size);
    try std.testing.expectEqual(0, symbols[3].size);
}
