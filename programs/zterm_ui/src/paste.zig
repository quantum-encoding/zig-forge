//! What a paste sends to the program in the terminal. The text comes from another program, so
//! nothing in it may work as a key or a command of the terminal's: it is only text.

const std = @import("std");

const begin = "\x1b[200~";
const end = "\x1b[201~";

/// Append `text` as typed: Return for each end of line, and no other control character but Tab;
/// what is not UTF-8 is left out. `bracketed` (DEC 2004): between marks that tell the program it
/// is a paste, which the text cannot hold, having no ESC.
pub fn encode(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8, bracketed: bool) error{OutOfMemory}!void {
    // All of it or none: half a paste may be another command.
    const before = out.items.len;
    errdefer out.shrinkRetainingCapacity(before);
    // Nothing here is longer than what it stands for.
    try out.ensureUnusedCapacity(allocator, text.len + begin.len + end.len);
    if (bracketed) try out.appendSlice(allocator, begin);
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const cp = if (n > 0 and i + n <= text.len) std.unicode.utf8Decode(text[i..][0..n]) catch null else null;
        const c = cp orelse {
            i += 1;
            continue;
        };
        defer i += n;
        switch (c) {
            '\r' => try out.append(allocator, '\r'),
            '\n' => if (i == 0 or text[i - 1] != '\r') try out.append(allocator, '\r'),
            '\t' => try out.append(allocator, '\t'),
            0...8, 0xb, 0xc, 0xe...0x1f, 0x7f...0x9f => {},
            else => try out.appendSlice(allocator, text[i..][0..n]),
        }
    }
    if (bracketed) try out.appendSlice(allocator, end);
}

/// Lines a shell would run as they arrive.
pub fn lines(text: []const u8) usize {
    var n: usize = 0;
    for (text, 0..) |c, i| n += @intFromBool(c == '\r' or (c == '\n' and (i == 0 or text[i - 1] != '\r')));
    return n;
}
