const std = @import("std");

/// Names come from the image or the host, which allows any bytes: nothing in them may reach the
/// terminal as a command.
pub fn show(out: *std.Io.Writer, path: []const u8) !void {
    var i: usize = 0;
    while (i < path.len) {
        const len = std.unicode.utf8ByteSequenceLength(path[i]) catch 0;
        const s = path[i..@min(path.len, i + @max(len, 1))];
        const c: ?u21 = if (s.len == len) std.unicode.utf8Decode(s) catch null else null;
        if (c == null or c.? < 0x20 or c.? == '\\' or (c.? >= 0x7f and c.? < 0xa0)) {
            // One byte at a time, as what follows a wrong one may be right.
            const n = if (c == null) 1 else s.len;
            for (s[0..n]) |b| try out.print("\\x{x:0>2}", .{b});
            i += n;
        } else {
            try out.writeAll(s);
            i += s.len;
        }
    }
}

test "names on a terminal" {
    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try show(&w, "a\xff\xc3é\x1b[1m\\\u{9b}\xed\xa0\x80\xe6\x97");
    try std.testing.expectEqualStrings("a\\xff\\xc3é\\x1b[1m\\x5c\\xc2\\x9b\\xed\\xa0\\x80\\xe6\\x97", w.buffered());
}
