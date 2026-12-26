//! ISO 8859-1, in which old X11 programs hand out text: its numbers are those of Unicode.

const std = @import("std");

pub fn toUtf8(c: u8, buf: *[2]u8) []const u8 {
    return buf[0 .. std.unicode.utf8Encode(c, buf) catch unreachable];
}
