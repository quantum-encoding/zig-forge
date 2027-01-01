//! Rows against a plain reading of the same text.

const std = @import("std");
const core = @import("zedit").core;
const e = @import("zedit_ui");
const lines = e.lines;
const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;

fn doc(text: []const u8) !core.Document {
    var d = try core.Document.init(testing.allocator, 1);
    errdefer d.deinit();
    try d.appendCopy(text);
    return d;
}

/// Each row's text, in brackets; "|" where the line ends.
fn cut(text: []const u8, cols: u32) ![]u8 {
    var d = try doc(text);
    defer d.deinit();
    const l: lines.Lines = .{ .text = &d.text, .cols = cols };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var row: ?lines.Row = l.rowOf(0);
    while (row) |r| {
        const s = try d.text.dupeRange(testing.allocator, r.start, r.end);
        defer testing.allocator.free(s);
        try out.print(testing.allocator, "[{s}]{s}", .{ s, if (r.last()) "|" else "" });
        row = l.after(r);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn cutsTo(want: []const u8, text: []const u8, cols: u32) !void {
    const got = try cut(text, cols);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "rows: words stay whole, blanks stay with the word before them" {
    try cutsTo("[]|", "", 10);
    try cutsTo("[one]|[]|", "one\n", 10);
    try cutsTo("[one]|[two]|", "one\r\ntwo", 0);
    try cutsTo("[one two ][three]|", "one two three", 8);
    // The blank after a word that fills the row hangs over the edge.
    try cutsTo("[one two ][three]|", "one two three", 7);
    try cutsTo("[one      ][two]|", "one      two", 4);
    // A word with no room in any row is cut.
    try cutsTo("[a ][abcde][fghij][k b]|", "a abcdefghijk b", 5);
    // What is spelled out takes the room that takes.
    try cutsTo("[ab\x1b][cd]|", "ab\x1bcd", 6);
    try cutsTo("[\u{6f22}\u{5b57}][\u{6f22}]|", "\u{6f22}\u{5b57}\u{6f22}", 5);
    // A lone return is a character of the line; a tab goes to every eighth cell.
    try cutsTo("[a\rb]|", "a\rb", 0);
    try cutsTo("[a\t][b]|", "a\tb", 8);
}

test "rows: a random text has all of its bytes in order, whichever way it is gone through" {
    var prng = std.Random.DefaultPrng.init(0x11e5);
    const r = prng.random();
    const parts = [_][]const u8{ "a", "word ", " ", "\t", "\n", "\r\n", "\u{e4}", "\u{6f22}", "e\u{301}", "\u{202e}", "\x1b", "\r", "\u{1f469}\u{200d}\u{1f4bb}", "12345678901234567890" };
    for (0..300) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        for (0..r.uintLessThan(usize, 120)) |_| try text.appendSlice(testing.allocator, parts[r.uintLessThan(usize, parts.len)]);
        // Some with lines longer than a segment.
        if (r.uintLessThan(u8, 40) == 0) for (0..3000) |_| try text.appendSlice(testing.allocator, parts[r.uintLessThan(usize, 4)]);
        if (r.uintLessThan(u8, 60) == 0) {
            try text.append(testing.allocator, 'x');
            for (0..4000) |_| try text.appendSlice(testing.allocator, "\u{6f22}");
        }
        if (r.uintLessThan(u8, 40) == 0) try text.appendNTimes(testing.allocator, 'x', 3 * lines.segment);
        var d = try doc(text.items);
        defer d.deinit();
        const l: lines.Lines = .{ .text = &d.text, .cols = if (r.boolean()) 0 else r.intRangeAtMost(u32, 1, 40) };
        var row = l.rowOf(0);
        var before: ?lines.Row = null;
        var at: u64 = 0;
        var line: u64 = 0;
        while (true) {
            try equal(at, row.start);
            try equal(line, row.line);
            try equal(d.text.contentEnd(line), row.line_end);
            if (d.text.byteAt(row.end)) |b| try expect(b & 0xc0 != 0x80);
            try expect(row.end >= row.start and (row.end > row.start or row.last()));
            try expect(row.end - row.start <= lines.segment + 3);
            try expect(l.cols == 0 or !tooWide(l, row));
            try equal(before, l.before(row));
            // From any place in it one comes to this row.
            for ([_]u64{ row.start, row.start + (row.end - row.start) / 2, if (row.last()) row.end else row.end - 1 }) |p| try equal(row, l.rowOf(p));
            before = row;
            const next = l.after(row) orelse break;
            at = if (row.last()) d.text.lineStart(line + 1).? else row.end;
            line += @intFromBool(row.last());
            row = next;
        }
        try equal(d.text.newlines(), row.line);
        try equal(d.len(), row.end);
    }
}

/// Anything but blanks past the edge, in a row of more than one character.
fn tooWide(l: lines.Lines, row: lines.Row) bool {
    var it = l.chars(row);
    while (it.next()) |c| {
        if (c.unit.is(' ') or c.unit.is('\t')) continue;
        if (c.off > row.start and c.cols > 0 and c.col + c.cols > l.cols) return true;
    }
    return false;
}

test "places: the nearest, never inside characters that belong together" {
    var d = try doc("ab\u{6f22}e\u{301}\tx");
    defer d.deinit();
    const l: lines.Lines = .{ .text = &d.text, .cols = 0 };
    const row = l.rowOf(0);
    try equal(0, l.offAt(row, -5));
    try equal(0, l.offAt(row, 0.4));
    try equal(1, l.offAt(row, 0.6));
    try equal(2, l.offAt(row, 2.9)); // the left half of the wide one
    try equal(5, l.offAt(row, 3.1));
    try equal(8, l.offAt(row, 4.9)); // after the e with its mark
    try equal(8, l.offAt(row, 5.1));
    try equal(9, l.offAt(row, 7));
    try equal(10, l.offAt(row, 100));
    try equal(4, l.colOf(row, 5));
    try equal(5, l.colOf(row, 8));
    try equal(8, l.colOf(row, 9));
    try equal(9, l.width(row));
}

test "places: a picture made of two is one character, though the joiner between them is spelled out" {
    var d = try doc("\u{1f469}\u{200d}\u{1f4bb}x");
    defer d.deinit();
    const l: lines.Lines = .{ .text = &d.text, .cols = 0 };
    const row = l.rowOf(0);
    try equal(13, l.width(row));
    for ([_]f32{ 0.5, 2.1, 6, 10.4 }) |x| try equal(0, l.offAt(row, x));
    try equal(11, l.offAt(row, 12.2));
}

test "a byte order mark is before the first row" {
    var d = try doc("\u{feff}one\ntwo");
    defer d.deinit();
    const l: lines.Lines = .{ .text = &d.text, .cols = 2, .origin = 3 };
    try equal(3, l.rowOf(0).start);
    try equal(3, l.before(l.rowOf(5)).?.start);
    try equal(null, l.before(l.rowOf(3)));
}
