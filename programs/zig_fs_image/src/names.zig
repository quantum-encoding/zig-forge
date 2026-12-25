//! Names: UTF-16 on the disk, UTF-8 for the caller, compared without regard to case.

const std = @import("std");

pub const max_units = 255;
/// The most bytes that `max_units` units take in UTF-8.
pub const max_bytes = max_units * 3;

/// The recommended up-case table of the exFAT specification, section 7.2.5.1, in its
/// compressed form. The specification gives its checksum, E619D30Dh.
pub const compressed_upcase = @embedFile("upcase.bin");

/// The same table for looking up: for each upper byte the number of a page, and then the pages,
/// 256 differences each. Both files are written by tools/upcase.py; a test compares them.
const pages = @embedFile("upcase_pages.bin");

pub fn up(c: u16) u16 {
    const page: usize = pages[c >> 8];
    return c +% std.mem.readInt(u16, pages[256 + page * 512 + @as(usize, c & 255) * 2 ..][0..2], .little);
}

pub fn eql(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y and up(x) != up(y)) return false;
    return true;
}

pub const Error = error{ BadName, NameTooLong };

/// A name in UTF-16, in memory of its own.
pub const Units = struct {
    buf: [max_units]u16 = undefined,
    len: usize = 0,

    pub fn slice(u: *const Units) []const u16 {
        return u.buf[0..u.len];
    }

    /// Any name, to look for it. Not found is the worst that a strange one can be.
    pub fn from(name: []const u8) Error!Units {
        if (name.len > max_bytes) return error.NameTooLong;
        var wide: [max_bytes]u16 = undefined;
        const n = std.unicode.wtf8ToWtf16Le(&wide, name) catch return error.BadName;
        if (n > max_units) return error.NameTooLong;
        var u: Units = .{ .len = n };
        for (u.buf[0..n], wide[0..n]) |*d, s| d.* = std.mem.littleToNative(u16, s);
        return u;
    }

    /// A name to be written.
    pub fn new(name: []const u8) Error!Units {
        if (!std.unicode.utf8ValidateSlice(name)) return error.BadName;
        if (!safe(name)) return error.BadName;
        for (name) |c| if (std.mem.indexOfScalar(u8, "\"*:<>?\\|", c) != null) return error.BadName;
        // Windows takes these off, and then finds no such file.
        if (name[name.len - 1] == '.' or name[name.len - 1] == ' ') return error.BadName;
        return from(name);
    }
};

/// Whether a name from an image can be one step of a path and nothing else.
pub fn safe(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| if (c < 0x20 or c == '/' or c == 0x7f) return false;
    return true;
}

/// A path without its last step, and that step.
pub fn split(path: []const u8) Error!struct { parent: []const u8, name: []const u8 } {
    const p = std.mem.trimEnd(u8, path, "/");
    if (p.len == 0) return error.BadName;
    const cut = std.mem.lastIndexOfScalar(u8, p, '/') orelse return .{ .parent = "", .name = p };
    return .{ .parent = p[0..cut], .name = p[cut + 1 ..] };
}

/// To UTF-8. A surrogate without its other half becomes the three bytes of WTF-8, so that
/// every name can be found again by what is given here.
pub fn toUtf8(out: *[max_bytes]u8, units: []const u16) []const u8 {
    std.debug.assert(units.len <= max_units);
    var wide: [max_units]u16 = undefined;
    for (wide[0..units.len], units) |*d, s| d.* = std.mem.nativeToLittle(u16, s);
    return out[0..std.unicode.wtf16LeToWtf8(out, wide[0..units.len])];
}

/// The upper half of code page 437, from the Unicode Consortium's CP437.TXT.
const cp437 = [128]u16{
    0x00c7, 0x00fc, 0x00e9, 0x00e2, 0x00e4, 0x00e0, 0x00e5, 0x00e7, 0x00ea, 0x00eb, 0x00e8, 0x00ef, 0x00ee, 0x00ec, 0x00c4, 0x00c5,
    0x00c9, 0x00e6, 0x00c6, 0x00f4, 0x00f6, 0x00f2, 0x00fb, 0x00f9, 0x00ff, 0x00d6, 0x00dc, 0x00a2, 0x00a3, 0x00a5, 0x20a7, 0x0192,
    0x00e1, 0x00ed, 0x00f3, 0x00fa, 0x00f1, 0x00d1, 0x00aa, 0x00ba, 0x00bf, 0x2310, 0x00ac, 0x00bd, 0x00bc, 0x00a1, 0x00ab, 0x00bb,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255d, 0x255c, 0x255b, 0x2510,
    0x2514, 0x2534, 0x252c, 0x251c, 0x2500, 0x253c, 0x255e, 0x255f, 0x255a, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256c, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256b, 0x256a, 0x2518, 0x250c, 0x2588, 0x2584, 0x258c, 0x2590, 0x2580,
    0x03b1, 0x00df, 0x0393, 0x03c0, 0x03a3, 0x03c3, 0x00b5, 0x03c4, 0x03a6, 0x0398, 0x03a9, 0x03b4, 0x221e, 0x03c6, 0x03b5, 0x2229,
    0x2261, 0x00b1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00f7, 0x2248, 0x00b0, 0x2219, 0x00b7, 0x221a, 0x207f, 0x00b2, 0x25a0, 0x00a0,
};

/// One character of a short name. What cannot be in a name becomes '_'.
pub fn fromOem(c: u8) u16 {
    if (c >= 0x80) return cp437[c - 0x80];
    return if (c < 0x20 or c == 0x7f or c == '/') '_' else c;
}

test "up-case table: the checksum in the specification, and characters from several scripts" {
    var sum: u32 = 0;
    for (compressed_upcase) |b| sum = std.math.rotr(u32, sum, 1) +% b;
    try std.testing.expectEqual(@as(u32, 0xe619d30d), sum);
    var c: usize = 0;
    var i: usize = 0;
    while (i < compressed_upcase.len) : (i += 2) {
        const v = std.mem.readInt(u16, compressed_upcase[i..][0..2], .little);
        if (v == 0xffff and i + 2 < compressed_upcase.len) {
            i += 2;
            for (0..std.mem.readInt(u16, compressed_upcase[i..][0..2], .little)) |_| {
                try std.testing.expectEqual(c, up(@intCast(c)));
                c += 1;
            }
        } else {
            try std.testing.expectEqual(v, up(@intCast(c)));
            c += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 65536), c);
    // From UnicodeData.txt.
    for ([_][2]u16{ .{ 'a', 'A' }, .{ 'Z', 'Z' }, .{ 0xe9, 0xc9 }, .{ 0xff, 0x178 }, .{ 0x3b1, 0x391 }, .{ 0x44f, 0x42f }, .{ 0x24d0, 0x24b6 }, .{ 0xff41, 0xff21 }, .{ 0x4e00, 0x4e00 } }) |p|
        try std.testing.expectEqual(p[1], up(p[0]));
}
