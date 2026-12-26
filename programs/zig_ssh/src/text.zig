//! Text from the other side, made fit for a terminal: whatever could move the cursor, change
//! colours, or make a line read otherwise than it is written appears as `\xNN` instead.

const std = @import("std");

/// For `{f}`: `print("{f}", .{text.shown(name)})`.
pub fn shown(bytes: []const u8) Shown {
    return .{ .bytes = bytes, .lines = false };
}

/// The same, but line breaks and tabs stay.
pub fn shownLines(bytes: []const u8) Shown {
    return .{ .bytes = bytes, .lines = true };
}

pub const Shown = struct {
    bytes: []const u8,
    lines: bool,

    pub fn format(s: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < s.bytes.len) {
            const n = harmless(s.bytes[i..], s.lines);
            if (n != 0) {
                try w.writeAll(s.bytes[i..][0..n]);
                i += n;
                continue;
            }
            // "\r\n" is how protocols end lines.
            if (s.lines and std.mem.startsWith(u8, s.bytes[i..], "\r\n")) {
                i += 1;
                continue;
            }
            try w.print("\\x{x:0>2}", .{s.bytes[i]});
            i += 1;
        }
    }
};

/// The length of the character at the start, or 0 if it is not to be shown.
fn harmless(b: []const u8, lines: bool) usize {
    const n = std.unicode.utf8ByteSequenceLength(b[0]) catch return 0;
    if (n > b.len) return 0;
    const c = std.unicode.utf8Decode(b[0..n]) catch return 0;
    return switch (c) {
        '\n', '\t' => if (lines) 1 else 0,
        0...8, 11...0x1f, 0x7f...0x9f => 0,
        // Marks and overrides of the direction of writing, and the separators of lines.
        0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => 0,
        // Without width or without ink: two names may look the same. The selectors of variants
        // (0xfe00...0xfe0f) stay, as many an emoji has one.
        0xad, 0x034f, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b...0x180f, 0x200b...0x200d => 0,
        0x2060...0x2065, 0x206a...0x206f, 0x3164, 0xfeff, 0xffa0, 0xfff9...0xfffb, 0xe0000...0xe0fff => 0,
        else => n,
    };
}

/// `*` is any number of characters, `?` one.
pub fn globMatches(pattern: []const u8, name: []const u8, case: enum { exact, fold }) bool {
    var p: usize = 0;
    var n: usize = 0;
    // Where to go on if what follows the last star does not fit.
    var star: ?usize = null;
    var after: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            after = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or same(pattern[p], name[n], case))) {
            p += 1;
            n += 1;
        } else if (star) |s| {
            after += 1;
            n = after;
            p = s + 1;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn same(a: u8, b: u8, case: anytype) bool {
    return a == b or (case == .fold and std.ascii.toLower(a) == std.ascii.toLower(b));
}
