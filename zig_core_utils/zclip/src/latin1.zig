//! ISO 8859-1, in which old X11 programs hand out text: its numbers are those of Unicode.

pub fn toUtf8(c: u8, buf: *[2]u8) []const u8 {
    if (c < 0x80) {
        buf[0] = c;
        return buf[0..1];
    }
    buf.* = .{ 0xc0 | (c >> 6), 0x80 | (c & 0x3f) };
    return buf;
}
