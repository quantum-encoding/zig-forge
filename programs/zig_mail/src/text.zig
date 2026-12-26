//! Bytes, UTF-8 and line ends: what every other file here needs.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const List = std.ArrayList(u8);

/// RFC 5322 section 3.2.3, widened by RFC 6532 to all non-ASCII bytes.
pub fn isAtext(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '/', '=', '?', '^', '_', '`', '{', '|', '}', '~' => true,
        0x80...0xff => true,
        else => false,
    };
}

/// RFC 2045 section 5.1.
pub fn isToken(c: u8) bool {
    return switch (c) {
        0...' ', 0x7f...0xff => false,
        '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=' => false,
        else => true,
    };
}

pub fn isWsp(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Everything below space except the tab, and DEL.
pub fn isControl(c: u8) bool {
    return (c < ' ' and c != '\t') or c == 0x7f;
}

pub fn isAscii(s: []const u8) bool {
    for (s) |c| if (c >= 0x80) return false;
    return true;
}

pub fn hasControl(s: []const u8) bool {
    for (s) |c| if (isControl(c)) return true;
    return false;
}

/// UTF-8 without control characters, those from U+0080 to U+009F included.
pub fn isPlain(s: []const u8) bool {
    if (hasControl(s) or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s, 0..) |c, i| if (c == 0xc2 and s[i + 1] < 0xa0) return false;
    return true;
}

pub fn allOf(s: []const u8, comptime ok: fn (u8) bool) bool {
    for (s) |c| if (!ok(c)) return false;
    return s.len != 0;
}

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub const replacement = "\u{FFFD}";

/// What `appendUtf8` does with control characters.
pub const Controls = enum {
    /// Header text: U+FFFD for every one but the tab, so that decoded text never holds a line end.
    replace,
    /// Bodies.
    keep,
};

/// Append `s` with every ill-formed sequence replaced by U+FFFD, one for each maximal subpart
/// (Unicode chapter 3, "U+FFFD Substitution of Maximal Subparts"). Grows at most threefold.
pub fn appendUtf8(a: Allocator, out: *List, s: []const u8, controls: Controls) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c < 0x80) {
            if (controls == .replace and isControl(c)) try out.appendSlice(a, replacement) else try out.append(a, c);
            i += 1;
            continue;
        }
        const len: usize = switch (c) {
            0xc2...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf4 => 4,
            else => 1,
        };
        var n: usize = 1;
        while (n < len and i + n < s.len) : (n += 1) {
            const low: u8, const high: u8 = if (n != 1) .{ 0x80, 0xbf } else switch (c) {
                0xe0 => .{ 0xa0, 0xbf },
                0xed => .{ 0x80, 0x9f },
                0xf0 => .{ 0x90, 0xbf },
                0xf4 => .{ 0x80, 0x8f },
                else => .{ 0x80, 0xbf },
            };
            if (s[i + n] < low or s[i + n] > high) break;
        }
        // C1 controls (U+0080 to U+009F) drive terminals as the C0 ones do.
        const c1 = controls == .replace and n == 2 and c == 0xc2 and s[i + 1] < 0xa0;
        if (len == 1 or n < len or c1) try out.appendSlice(a, replacement) else try out.appendSlice(a, s[i..][0..n]);
        i += n;
    }
}

pub fn appendCodepoint(a: Allocator, out: *List, cp: u16, controls: Controls) Allocator.Error!void {
    if (controls == .replace and (cp < ' ' and cp != '\t' or cp >= 0x7f and cp < 0xa0)) return out.appendSlice(a, replacement);
    var buf: [3]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return out.appendSlice(a, replacement);
    try out.appendSlice(a, buf[0..n]);
}

/// The line that starts at `at`, without its end, and where the next one starts. A line ends
/// with LF or CRLF. A CR anywhere else is an ordinary byte.
pub const Line = struct {
    text: []const u8,
    next: usize,
    /// False for the last line when nothing ends it.
    ended: bool,
};

pub fn lineAt(s: []const u8, at: usize) Line {
    const lf = std.mem.indexOfScalarPos(u8, s, at, '\n') orelse return .{ .text = s[at..], .next = s.len, .ended = false };
    const end = if (lf > at and s[lf - 1] == '\r') lf - 1 else lf;
    return .{ .text = s[at..end], .next = lf + 1, .ended = true };
}

test "ill-formed UTF-8" {
    // The table of Unicode 15 chapter 3, "U+FFFD for Other Ill-Formed Sequences" and its neighbours.
    const cases = [_][2][]const u8{
        .{ "\xc0\xaf\xe0\x80\xbf\xf0\x81\x82\x41", "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}A" },
        .{ "\xed\xa0\x80\xed\xbf\xbf\xed\xaf\x41", "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}A" },
        .{ "\xf4\x91\x92\x93\xff\x41\x80\xbf\x42", "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}A\u{FFFD}\u{FFFD}B" },
        .{ "\xe1\x80\xe2\xf0\x91\x92\xf1\xbf\x41", "\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}A" },
    };
    for (cases) |c| {
        var out: List = .empty;
        defer out.deinit(std.testing.allocator);
        try appendUtf8(std.testing.allocator, &out, c[0], .keep);
        try std.testing.expectEqualStrings(c[1], out.items);
    }
}
