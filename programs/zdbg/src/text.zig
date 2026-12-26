//! Text from files and programs, for a terminal.

const std = @import("std");
const Io = std.Io;

/// Control characters are shown, not obeyed.
pub const Shown = struct {
    s: []const u8,

    pub fn format(t: Shown, w: *Io.Writer) Io.Writer.Error!void {
        var i: usize = 0;
        while (i < t.s.len) {
            const n = std.unicode.utf8ByteSequenceLength(t.s[i]) catch 0;
            const whole = n != 0 and i + n <= t.s.len;
            const c: ?u21 = if (whole) std.unicode.utf8Decode(t.s[i..][0..n]) catch null else null;
            // C0, DEL, C1, and the characters that reorder a line.
            const plain = if (c) |x| switch (x) {
                0...0x1f, 0x7f...0x9f, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => false,
                else => true,
            } else false;
            if (plain) {
                try w.writeAll(t.s[i..][0..n]);
                i += n;
            } else {
                try w.print("\\x{x:0>2}", .{t.s[i]});
                i += 1;
            }
        }
    }
};

pub fn shown(s: []const u8) Shown {
    return .{ .s = s };
}

test "a name cannot command the terminal" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\\x1b[2Jé\\xff\\xc2\\x9b", try std.fmt.bufPrint(&b, "{f}", .{shown("a\x1b[2Jé\xff\xc2\x9b")}));
}
