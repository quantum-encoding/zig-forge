//! Bytes from the network to the UTF-8 the parsers read: pick the encoding (byte-order mark,
//! Content-Type, `<meta>`), decode, and turn CR and CRLF into LF.
//!
//! Every single-byte encoding of the WHATWG Encoding standard, UTF-8 and UTF-16 are decoded.
//! The multi-byte Asian ones are recognised but not decoded; `Decoded.unsupported` names them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tables = @import("charset_table.zig");

pub const Decoded = struct {
    text: []u8,
    /// The encoding used, by its standard name.
    encoding: []const u8,
    /// Set when the page asked for an encoding this build cannot decode.
    unsupported: ?[]const u8 = null,
};

/// The standard name for an encoding label, or null.
pub fn fromLabel(label_in: []const u8) ?[]const u8 {
    const label = std.mem.trim(u8, label_in, " \t\n\r\x0c");
    for (tables.labels) |l| if (std.ascii.eqlIgnoreCase(l[0], label)) return l[1];
    return null;
}

/// The value of `charset` in a Content-Type.
pub fn fromContentType(value: []const u8) ?[]const u8 {
    var rest = value;
    while (std.ascii.findIgnoreCase(rest, "charset")) |i| {
        rest = std.mem.trimStart(u8, rest[i + 7 ..], " \t\n\r\x0c");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t\n\r\x0c");
        if (rest.len == 0) return null;
        if (rest[0] == '"' or rest[0] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return null;
            return fromLabel(rest[1..end]);
        }
        return fromLabel(rest[0 .. std.mem.indexOfAny(u8, rest, " \t\n\r\x0c;\"'/>") orelse rest.len]);
    }
    return null;
}

/// Look for a `<meta>` encoding declaration in the first 1024 bytes.
pub fn prescan(bytes: []const u8) ?[]const u8 {
    const s = bytes[0..@min(bytes.len, 1024)];
    var i: usize = 0;
    while (i < s.len) {
        const rest = s[i..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.indexOf(u8, rest[2..], "-->") orelse return null;
            i += 2 + end + 3;
        } else if (rest.len > 5 and std.ascii.startsWithIgnoreCase(rest, "<meta") and (std.ascii.isWhitespace(rest[5]) or rest[5] == '/')) {
            const end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
            const tag = rest[5..end];
            if (fromContentType(tag)) |e| {
                // A page that says UTF-16 in ASCII-readable bytes is not UTF-16.
                return if (std.mem.startsWith(u8, e, "utf-16")) "utf-8" else e;
            }
            i += end + 1;
        } else i += 1;
    }
    return null;
}

/// Decode an HTML page. `content_type` is the header's value, when there was one.
pub fn decodeHtml(gpa: Allocator, bytes: []const u8, content_type: ?[]const u8) !Decoded {
    const declared = (if (content_type) |c| fromContentType(c) else null) orelse prescan(bytes);
    // Without a declaration most pages today are UTF-8; bytes that are not valid UTF-8 are
    // read as windows-1252, which is what an old undeclared page nearly always is.
    const fallback: []const u8 = if (std.unicode.utf8ValidateSlice(bytes)) "utf-8" else "windows-1252";
    return decode(gpa, bytes, declared orelse fallback);
}

/// Decode a style sheet or text file, whose encoding defaults to `fallback`.
pub fn decodeText(gpa: Allocator, bytes: []const u8, content_type: ?[]const u8, fallback: []const u8) !Decoded {
    return decode(gpa, bytes, (if (content_type) |c| fromContentType(c) else null) orelse fallback);
}

fn decode(gpa: Allocator, bytes_in: []const u8, encoding_in: []const u8) !Decoded {
    var bytes = bytes_in;
    var encoding = encoding_in;
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) {
        encoding = "utf-8";
        bytes = bytes[3..];
    } else if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) {
        encoding = "utf-16be";
        bytes = bytes[2..];
    } else if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) {
        encoding = "utf-16le";
        bytes = bytes[2..];
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, bytes.len);
    if (std.mem.eql(u8, encoding, "utf-8")) {
        try utf8(gpa, &out, bytes);
    } else if (std.mem.startsWith(u8, encoding, "utf-16")) {
        try utf16(gpa, &out, bytes, if (std.mem.endsWith(u8, encoding, "be")) .big else .little);
    } else {
        const known = for (&tables.tables) |*t| {
            if (std.mem.eql(u8, t.name, encoding)) break t;
        } else null;
        const table = known orelse for (&tables.tables) |*t| {
            if (std.mem.eql(u8, t.name, "windows-1252")) break t;
        } else unreachable;
        for (bytes) |c| if (c < 0x80) try out.append(gpa, c) else try appendCp(gpa, &out, table.high[c - 0x80]);
        if (known == null) {
            normaliseNewlines(&out);
            return .{ .text = try out.toOwnedSlice(gpa), .encoding = "windows-1252", .unsupported = encoding };
        }
    }
    normaliseNewlines(&out);
    return .{ .text = try out.toOwnedSlice(gpa), .encoding = encoding };
}

/// Whether `decodeRaw` reads this encoding.
pub fn isKnown(encoding: []const u8) bool {
    if (std.mem.startsWith(u8, encoding, "utf-")) return true;
    for (&tables.tables) |*t| if (std.mem.eql(u8, t.name, encoding)) return true;
    return false;
}

/// Decode without looking for a byte-order mark and with line endings as they are. False when
/// something in it was damaged and became U+FFFD.
pub fn decodeRaw(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8, encoding: []const u8) !bool {
    if (std.mem.eql(u8, encoding, "utf-8")) {
        try utf8(gpa, out, bytes);
        return std.unicode.utf8ValidateSlice(bytes);
    }
    if (std.mem.startsWith(u8, encoding, "utf-16")) {
        const endian: std.builtin.Endian = if (std.mem.endsWith(u8, encoding, "be")) .big else .little;
        try utf16(gpa, out, bytes, endian);
        if (bytes.len % 2 != 0) return false;
        var i: usize = 0;
        while (i < bytes.len) : (i += 2) {
            const u = std.mem.readInt(u16, bytes[i..][0..2], endian);
            if (u & 0xf800 != 0xd800) continue;
            if (u >= 0xdc00 or i + 4 > bytes.len or std.mem.readInt(u16, bytes[i + 2 ..][0..2], endian) & 0xfc00 != 0xdc00) return false;
            i += 2;
        }
        return true;
    }
    for (&tables.tables) |*t| if (std.mem.eql(u8, t.name, encoding)) {
        var whole = true;
        for (bytes) |c| if (c < 0x80) try out.append(gpa, c) else {
            if (t.high[c - 0x80] == 0xfffd) whole = false;
            try appendCp(gpa, out, t.high[c - 0x80]);
        };
        return whole;
    };
    unreachable;
}

/// How many bytes at the end are the start of a character whose rest may still come.
pub fn unfinished(encoding: []const u8, bytes: []const u8) usize {
    if (std.mem.startsWith(u8, encoding, "utf-16")) {
        const odd = bytes.len % 2;
        const even = bytes[0 .. bytes.len - odd];
        if (even.len < 2) return odd;
        const last = std.mem.readInt(u16, even[even.len - 2 ..][0..2], if (std.mem.endsWith(u8, encoding, "be")) .big else .little);
        return odd + @as(usize, if (last & 0xfc00 == 0xd800) 2 else 0);
    }
    if (!std.mem.eql(u8, encoding, "utf-8")) return 0;
    for (1..@min(4, bytes.len + 1)) |n| {
        const s = bytes[bytes.len - n ..];
        if (s[0] & 0xc0 == 0x80) continue;
        const n_all: usize = if (s[0] >= 0xf0) 4 else if (s[0] >= 0xe0) 3 else if (s[0] >= 0xc2) 2 else 1;
        // Damaged before its end: nothing to wait for.
        return if (n < n_all and s[0] <= 0xf4 and sequenceLength(s).len == n) n else 0;
    }
    return 0;
}

fn appendCp(gpa: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch return out.appendSlice(gpa, "\u{FFFD}");
    try out.appendSlice(gpa, b[0..n]);
}

pub fn utf8(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(bytes)) return out.appendSlice(gpa, bytes);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = sequenceLength(bytes[i..]);
        if (n.ok) try out.appendSlice(gpa, bytes[i..][0..n.len]) else try out.appendSlice(gpa, "\u{FFFD}");
        i += n.len;
    }
}

/// The length of the character at the start of `s`, or of the maximal ill-formed subpart that
/// becomes one U+FFFD (Unicode §3.9, Table 3-7).
fn sequenceLength(s: []const u8) struct { len: usize, ok: bool } {
    const need: usize, const lo: u8, const hi: u8 = switch (s[0]) {
        0...0x7F => return .{ .len = 1, .ok = true },
        0xC2...0xDF => .{ 2, 0x80, 0xBF },
        0xE0 => .{ 3, 0xA0, 0xBF },
        0xE1...0xEC, 0xEE...0xEF => .{ 3, 0x80, 0xBF },
        0xED => .{ 3, 0x80, 0x9F },
        0xF0 => .{ 4, 0x90, 0xBF },
        0xF1...0xF3 => .{ 4, 0x80, 0xBF },
        0xF4 => .{ 4, 0x80, 0x8F },
        else => return .{ .len = 1, .ok = false },
    };
    var k: usize = 1;
    while (k < need) : (k += 1) {
        if (k >= s.len) return .{ .len = k, .ok = false };
        const a: u8 = if (k == 1) lo else 0x80;
        const b: u8 = if (k == 1) hi else 0xBF;
        if (s[k] < a or s[k] > b) return .{ .len = k, .ok = false };
    }
    return .{ .len = need, .ok = true };
}

fn utf16(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8, endian: std.builtin.Endian) !void {
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        const u = std.mem.readInt(u16, bytes[i..][0..2], endian);
        if (u >= 0xD800 and u < 0xDC00 and i + 3 < bytes.len) {
            const v = std.mem.readInt(u16, bytes[i + 2 ..][0..2], endian);
            if (v >= 0xDC00 and v < 0xE000) {
                try appendCp(gpa, out, 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (v - 0xDC00));
                i += 2;
                continue;
            }
        }
        try appendCp(gpa, out, u);
    }
    if (bytes.len % 2 == 1) try appendCp(gpa, out, 0xFFFD);
}

fn normaliseNewlines(out: *std.ArrayList(u8)) void {
    const s = out.items;
    var w = std.mem.indexOfScalar(u8, s, '\r') orelse return;
    var r = w;
    while (r < s.len) : (r += 1) {
        if (s[r] == '\r') {
            s[w] = '\n';
            if (r + 1 < s.len and s[r + 1] == '\n') r += 1;
        } else s[w] = s[r];
        w += 1;
    }
    out.items.len = w;
}

const testing = std.testing;

fn expectHtml(want: []const u8, encoding: []const u8, bytes: []const u8, ct: ?[]const u8) !void {
    const d = try decodeHtml(testing.allocator, bytes, ct);
    defer testing.allocator.free(d.text);
    try testing.expectEqualStrings(encoding, d.encoding);
    try testing.expectEqualStrings(want, d.text);
}

test "the header wins over meta, a byte-order mark over both" {
    // Byte sequences from Python's codecs.
    try expectHtml("\u{41F}\u{440}\u{438}", "windows-1251", "\xcf\xf0\xe8", "text/html; charset=windows-1251");
    try expectHtml("<meta charset=koi8-r>\u{41F}\u{440}", "koi8-r", "<meta charset=koi8-r>\xf0\xd2", null);
    try expectHtml("<meta charset=koi8-r>\u{e9}", "windows-1252", "<meta charset=koi8-r>\xe9", "text/html;charset=ISO-8859-1");
    try expectHtml("\u{e9}", "utf-8", "\xEF\xBB\xBF\xc3\xa9", "text/html; charset=windows-1251");
    try expectHtml("a\u{20AC}\u{1F600}", "utf-16le", "\xff\xfea\x00\xac\x20\x3d\xd8\x00\xde", null);
    try expectHtml("\u{e9}\u{20AC}", "windows-1252", "\xe9\x80", null);
    try expectHtml("<meta http-equiv=\"Content-Type\" content=\"text/html; charset=iso-8859-15\">\u{20AC}", "iso-8859-15", "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=iso-8859-15\">\xa4", null);
}

test "line endings and ill-formed UTF-8" {
    try expectHtml("a\nb\nc\n", "utf-8", "a\r\nb\rc\n", null);
    try expectHtml("a\u{FFFD}\u{FFFD}b", "utf-8", "a\xE1\x80\xE2b", "text/html; charset=utf-8");
}

test "an undecodable encoding is named" {
    const d = try decodeHtml(testing.allocator, "\x82\xa0", "text/html; charset=shift_jis");
    defer testing.allocator.free(d.text);
    try testing.expectEqualStrings("shift_jis", d.unsupported.?);
}
