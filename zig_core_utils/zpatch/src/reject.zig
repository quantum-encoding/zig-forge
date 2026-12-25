//! Writes hunks that could not be applied, as unified or context diffs.

const std = @import("std");
const Writer = std.Io.Writer;
const patch = @import("patch.zig");
const Hunk = patch.Hunk;

const missing_newline = "\\ No newline at end of file\n";

fn put(w: *Writer, mark: []const u8, text: []const u8) Writer.Error!void {
    try w.writeAll(mark);
    try w.writeAll(text);
    if (!std.mem.endsWith(u8, text, "\n")) try w.writeAll("\n" ++ missing_newline);
}

/// `shift` is added to the line numbers of both sides.
pub fn unified(w: *Writer, h: Hunk, shift: i64) Writer.Error!void {
    try w.writeAll("@@ -");
    try range(w, h.old, h.old_count, shift);
    try w.writeAll(" +");
    try range(w, h.new, h.new_count, shift);
    try w.print(" @@{s}\n", .{h.section});
    for (h.lines) |l| try put(w, switch (l.op) {
        .keep => " ",
        .delete => "-",
        .add => "+",
    }, l.text);
}

fn moved(line: usize, shift: i64) i64 {
    return @as(i64, @intCast(line)) + shift;
}

fn range(w: *Writer, first: usize, count: usize, shift: i64) Writer.Error!void {
    // An empty range is named by the line before it.
    const from = moved(first, shift) - @intFromBool(count == 0);
    if (count == 1) try w.print("{d}", .{from}) else try w.print("{d},{d}", .{ from, count });
}

pub fn context(w: *Writer, h: Hunk, shift: i64) Writer.Error!void {
    try w.print("***************{s}\n*** ", .{h.section});
    try contextRange(w, h.old, h.old_count, shift);
    try w.writeAll(" ****\n");
    try half(w, h, .delete);
    try w.writeAll("--- ");
    try contextRange(w, h.new, h.new_count, shift);
    try w.writeAll(" ----\n");
    try half(w, h, .add);
}

fn contextRange(w: *Writer, first: usize, count: usize, shift: i64) Writer.Error!void {
    const from = moved(first, shift);
    if (count > 1) {
        try w.print("{d},{d}", .{ from, from + @as(i64, @intCast(count)) - 1 });
    } else try w.print("{d}", .{from - @intFromBool(count == 0)});
}

/// The lines of one side, if any of them changed. A change with lines on both sides is
/// marked with "!".
fn half(w: *Writer, h: Hunk, side: patch.Op) Writer.Error!void {
    for (h.lines) |l| {
        if (l.op == side) break;
    } else return;
    var i: usize = 0;
    while (i < h.lines.len) {
        if (h.lines[i].op == .keep) {
            try put(w, "  ", h.lines[i].text);
            i += 1;
            continue;
        }
        var end = i;
        var both = [2]bool{ false, false };
        while (end < h.lines.len and h.lines[end].op != .keep) : (end += 1) both[@intFromBool(h.lines[end].op == .add)] = true;
        for (h.lines[i..end]) |l| if (l.op == side)
            try put(w, if (both[0] and both[1]) "! " else if (side == .delete) "- " else "+ ", l.text);
        i = end;
    }
}
