// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! CSV as in RFC 4180: the rows of a batch, and the files with its results.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Reader = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn init(text: []const u8) Reader {
        // Spreadsheets put a byte order mark before the first name.
        return .{ .text = if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) text[3..] else text };
    }

    /// The next row that isn't empty, without the spaces around its fields; null at the end.
    /// A quoted field can have commas and new lines. The caller frees it with `free`.
    pub fn next(self: *Reader, allocator: Allocator) !?[][]const u8 {
        while (self.pos < self.text.len) {
            const row = try self.record(allocator);
            if (row.len > 1 or row[0].len > 0) return row;
            free(allocator, row);
        }
        return null;
    }

    fn record(self: *Reader, allocator: Allocator) ![][]const u8 {
        var fields: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (fields.items) |f| allocator.free(f);
            fields.deinit(allocator);
        }
        var field: std.ArrayListUnmanaged(u8) = .empty;
        defer field.deinit(allocator);
        var quoted = false;
        while (true) {
            const c: u8 = if (self.pos < self.text.len) self.text[self.pos] else 0;
            const at_end = self.pos >= self.text.len;
            self.pos += 1;
            if (at_end and quoted) return error.UnclosedQuote;
            if (at_end or (!quoted and (c == ',' or c == '\n'))) {
                const value = try allocator.dupe(u8, std.mem.trim(u8, field.items, &std.ascii.whitespace));
                errdefer allocator.free(value);
                try fields.append(allocator, value);
                field.clearRetainingCapacity();
                if (at_end or c == '\n') return fields.toOwnedSlice(allocator);
            } else if (c == '"') {
                if (quoted and self.pos < self.text.len and self.text[self.pos] == '"') {
                    try field.append(allocator, '"');
                    self.pos += 1;
                } else quoted = !quoted;
            } else try field.append(allocator, c);
        }
    }
};

pub fn free(allocator: Allocator, row: []const []const u8) void {
    for (row) |f| allocator.free(f);
    allocator.free(row);
}

/// Appends a field of text. A spreadsheet runs a field that starts like a formula, and what is
/// written here is a model's or a server's: those get an apostrophe before them
/// (https://owasp.org/www-community/attacks/CSV_Injection).
pub fn append(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
    const first = std.mem.trimStart(u8, text, " ");
    const formula = first.len > 0 and std.mem.indexOfScalar(u8, "=+-@\t\r\n", first[0]) != null;
    if (!formula and std.mem.indexOfAny(u8, text, ",\"\r\n") == null) return out.appendSlice(allocator, text);
    try out.append(allocator, '"');
    if (formula) try out.append(allocator, '\'');
    for (text) |c| {
        if (c == '"') try out.append(allocator, '"');
        try out.append(allocator, c);
    }
    try out.append(allocator, '"');
}

/// The start of `text`, at most `max` bytes and whole characters.
pub fn start(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

test "rows as RFC 4180 has them" {
    const a = std.testing.allocator;
    // Section 2, examples 1, 5, 6 and 7, with the line ends of rule 1.
    const text = "\xef\xbb\xbfaaa,bbb,ccc\r\nzzz,yyy,xxx\r\n\r\n\"aaa\",\"b\r\nbb\",\"ccc\"\r\n\"aaa\",\"b\"\"bb\",\"c,cc\"";
    const want = [_][3][]const u8{ .{ "aaa", "bbb", "ccc" }, .{ "zzz", "yyy", "xxx" }, .{ "aaa", "b\r\nbb", "ccc" }, .{ "aaa", "b\"bb", "c,cc" } };
    var r: Reader = .init(text);
    for (want) |w| {
        const row = (try r.next(a)).?;
        defer free(a, row);
        try std.testing.expectEqual(3, row.len);
        for (w, row) |x, y| try std.testing.expectEqualStrings(x, y);
    }
    try std.testing.expectEqual(null, try r.next(a));

    var open: Reader = .init("a,\"b\nc,d\n");
    try std.testing.expectError(error.UnclosedQuote, open.next(a));
    var ends: Reader = .init("a,\n,\n");
    for ([_][2][]const u8{ .{ "a", "" }, .{ "", "" } }) |w| {
        const row = (try ends.next(a)).?;
        defer free(a, row);
        for (w, row) |x, y| try std.testing.expectEqualStrings(x, y);
    }
    try std.testing.expectEqual(null, try ends.next(a));
}

test "a written field is one field, and no formula" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "plain", "plain" },    .{ "a,b", "\"a,b\"" },                                    .{ "a\"b\nc", "\"a\"\"b\nc\"" },
        .{ "=1+1", "\"'=1+1\"" }, .{ " =HYPERLINK(\"x\")", "\"' =HYPERLINK(\"\"x\"\")\"" }, .{ "@x", "\"'@x\"" },
        .{ "-1", "\"'-1\"" },     .{ "\t=1", "\"'\t=1\"" },                                 .{ "", "" },
    };
    for (cases) |c| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(a);
        try append(a, &out, c[0]);
        try std.testing.expectEqualStrings(c[1], out.items);
    }
    try std.testing.expectEqualStrings("x", start("x\u{e9}y", 2));
    try std.testing.expectEqualStrings("x\u{e9}", start("x\u{e9}y", 3));
}
