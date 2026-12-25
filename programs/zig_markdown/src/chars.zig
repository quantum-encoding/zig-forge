//! Classes of characters, case folding, and character references.

const std = @import("std");
const tables = @import("tables.zig");

pub fn isSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

pub fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub fn isPunctuation(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

fn within(table: []const [2]u21, c: u21) bool {
    var lo: usize = 0;
    var hi = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (c > table[mid][1]) lo = mid + 1 else hi = mid;
    }
    return lo < table.len and c >= table[lo][0];
}

pub fn isUnicodePunctuation(c: u21) bool {
    return if (c < 128) isPunctuation(@intCast(c)) else within(&tables.punctuation, c);
}

pub fn isUnicodeSpace(c: u21) bool {
    return switch (c) {
        '\t', '\n', 0x0c, '\r', ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// Characters that show nothing themselves but can hide or reorder what is around them.
pub fn isHidden(c: u21) bool {
    return c >= 0x600 and within(&tables.hidden, c);
}

/// Columns that a character takes on a terminal.
pub fn width(c: u21) u2 {
    if (c < 0x300) return @intFromBool(c >= 0x20 and (c < 0x7f or c >= 0xa0));
    if (within(&tables.zero_width, c)) return 0;
    return if (within(&tables.wide, c)) 2 else 1;
}

pub const Decoded = struct { c: u21, len: u3, valid: bool = true };

/// The character that starts at `s[0]`. A byte that starts none counts as one U+FFFD.
pub fn decode(s: []const u8) Decoded {
    if (s[0] < 0x80) return .{ .c = s[0], .len = 1 };
    const bad: Decoded = .{ .c = 0xfffd, .len = 1, .valid = false };
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return bad;
    if (n > s.len) return bad;
    const c = std.unicode.utf8Decode(s[0..n]) catch return bad;
    return .{ .c = c, .len = n };
}

/// The character that ends where `s`, which is valid UTF-8, ends.
pub fn decodeLast(s: []const u8) u21 {
    var i = s.len - 1;
    while (i > 0 and s.len - i < 4 and s[i] & 0xc0 == 0x80) i -= 1;
    return decode(s[i..]).c;
}

/// Full case folding: one to three characters.
pub fn fold(c: u21, out: *[3]u21) []const u21 {
    if (c < 128) {
        out[0] = std.ascii.toLower(@intCast(c));
        return out[0..1];
    }
    var lo: usize = 0;
    var hi: usize = tables.fold_many.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const row = &tables.fold_many[mid];
        if (row[0] == c) {
            out.* = row[1..4].*;
            return if (row[3] == 0) out[0..2] else out[0..3];
        }
        if (row[0] < c) lo = mid + 1 else hi = mid;
    }
    out[0] = c;
    lo = 0;
    hi = tables.fold.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (c > tables.fold[mid][1]) lo = mid + 1 else hi = mid;
    }
    if (lo < tables.fold.len) {
        const from, _, const step, const add = tables.fold[lo];
        if (c >= from and (c - from) % step == 0) out[0] = @intCast(@as(i32, c) + add);
    }
    return out[0..1];
}

pub const Reference = struct { len: usize, bytes: [8]u8, bytes_len: u8 };

/// The character reference that `s`, which starts with '&', starts with.
pub fn reference(s: []const u8) ?Reference {
    if (s.len < 3) return null;
    var r: Reference = .{ .len = 0, .bytes = undefined, .bytes_len = 0 };
    if (s[1] == '#') {
        const hex = s[2] == 'x' or s[2] == 'X';
        const start: usize = if (hex) 3 else 2;
        const most: usize = if (hex) 6 else 7;
        var i = start;
        var value: u32 = 0;
        while (i < s.len and i - start < most) : (i += 1) {
            const digit = std.fmt.charToDigit(s[i], if (hex) 16 else 10) catch break;
            value = value * @as(u32, if (hex) 16 else 10) + digit;
        }
        if (i == start or i == s.len or s[i] != ';') return null;
        r.len = i + 1;
        const ok = value != 0 and value <= 0x10ffff and !(value >= 0xd800 and value < 0xe000);
        r.bytes_len = std.unicode.utf8Encode(if (ok) @intCast(value) else 0xfffd, &r.bytes) catch return null;
        return r;
    }
    var end: usize = 1;
    while (end < s.len and end <= tables.entity_longest and std.ascii.isAlphanumeric(s[end])) end += 1;
    if (end == s.len or s[end] != ';') return null;
    const name = s[1..end];
    var lo: usize = 0;
    var hi: usize = tables.entity_values.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, tables.entity_names[tables.entity_starts[mid]..tables.entity_starts[mid + 1]], name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => {
                const v = tables.entity_values[mid];
                r.len = end + 1;
                r.bytes_len = std.unicode.utf8Encode(@intCast(v & 0xffffff), &r.bytes) catch return null;
                if (v >> 24 != 0) r.bytes_len += std.unicode.utf8Encode(tables.entity_second[(v >> 24) - 1], r.bytes[r.bytes_len..]) catch return null;
                return r;
            },
        }
    }
    return null;
}

test "tables are sorted" {
    inline for (.{ tables.punctuation, tables.zero_width, tables.wide, tables.hidden, tables.fold }) |t| {
        for (t[0 .. t.len - 1], t[1..]) |a, b| try std.testing.expect(a[0] <= a[1] and a[1] < b[0]);
    }
    for (tables.fold_many[0 .. tables.fold_many.len - 1], tables.fold_many[1..]) |a, b| try std.testing.expect(a[0] < b[0]);
}

test "case folding" {
    // From CaseFolding.txt.
    var b: [3]u21 = undefined;
    for ([_]struct { u21, []const u21 }{
        .{ 'A', &.{'a'} },       .{ 0xdf, &.{ 's', 's' } },   .{ 0x130, &.{ 'i', 0x307 } }, .{ 0x101, &.{0x101} },
        .{ 0x100, &.{0x101} },   .{ 0x10400, &.{0x10428} },   .{ 0x13a0, &.{0x13a0} },      .{ 0xab70, &.{0x13a0} },
        .{ 0x3a3, &.{0x3c3} },   .{ 0x3c2, &.{0x3c3} },       .{ 0x1e9e, &.{ 's', 's' } },  .{ 0xfb03, &.{ 'f', 'f', 'i' } },
        .{ 0x4e2d, &.{0x4e2d} }, .{ 0x10ffff, &.{0x10ffff} },
    }) |x| try std.testing.expectEqualSlices(u21, x[1], fold(x[0], &b));
}

test "widths" {
    // From EastAsianWidth.txt and the general categories.
    for ([_]struct { u21, u2 }{
        .{ 0, 0 },      .{ 'a', 1 },    .{ 0x7f, 0 },   .{ 0x9b, 0 },    .{ 0xa0, 1 },   .{ 0xad, 1 },   .{ 0x301, 0 },
        .{ 0x200b, 0 }, .{ 0x1100, 2 }, .{ 0x4e2d, 2 }, .{ 0x1f600, 2 }, .{ 0xff71, 1 }, .{ 0x202e, 0 },
    }) |x| try std.testing.expectEqual(x[1], width(x[0]));
    for ([_]u21{ 0x202e, 0x2066, 0x200b, 0xfeff, 0xe0041, 0x2028 }) |c| try std.testing.expect(isHidden(c));
    for ([_]u21{ 'a', 0x200d, 0x5d0, 0x4e2d }) |c| try std.testing.expect(!isHidden(c));
}
