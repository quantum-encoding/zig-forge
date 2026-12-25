//! Header fields (RFC 5322 section 2.2) and the lexical parts that structured ones share.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");

/// All three are slices of the message.
pub const Field = struct {
    /// Without white space before the colon. Empty for a line that starts with a colon.
    name: []const u8,
    /// Everything after the colon, folds included, without the last line end.
    value: []const u8,
    /// The whole field with its last line end, for signatures.
    raw: []const u8,

    pub fn is(f: Field, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(f.name, name);
    }
};

/// Fields from the start of `bytes`. A blank line ends the header, and so does a line that is
/// no field: the body starts with that line then, as in CPython's and Go's readers.
pub const Iterator = struct {
    bytes: []const u8,
    pos: usize = 0,
    /// Set at the end: where the body starts.
    body: ?usize = null,
    /// The header ended without a blank line.
    unterminated: bool = false,

    pub fn next(it: *Iterator) ?Field {
        if (it.body != null) return null;
        const start = it.pos;
        if (start == it.bytes.len) return it.end(start, true);
        const first = text.lineAt(it.bytes, start);
        if (first.text.len == 0) return it.end(first.next, !first.ended);
        const colon = nameEnd(first.text) orelse return it.end(start, true);
        var stop = start + first.text.len;
        var pos = first.next;
        // A line of white space only still belongs to the field (RFC 5322 section 4.2).
        while (pos < it.bytes.len and text.isWsp(it.bytes[pos])) {
            const line = text.lineAt(it.bytes, pos);
            stop = pos + line.text.len;
            pos = line.next;
        }
        it.pos = pos;
        return .{
            .name = std.mem.trimEnd(u8, first.text[0..colon], " \t"),
            .value = it.bytes[start + colon + 1 .. stop],
            .raw = it.bytes[start..pos],
        };
    }

    fn end(it: *Iterator, body: usize, unterminated: bool) ?Field {
        it.body = body;
        it.unterminated = unterminated;
        return null;
    }
};

/// Where the colon is, if the line starts a field.
pub fn nameEnd(line: []const u8) ?usize {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const name = std.mem.trimEnd(u8, line[0..colon], " \t");
    for (name) |c| if (c <= ' ' or c >= 0x7f) return null;
    // White space with no name before it would make this a continuation.
    return if (name.len == 0 and colon != 0) null else colon;
}

/// The value on one line: every line end goes, the white space after it stays.
pub fn unfold(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, value, '\n') == null) return value;
    var out: text.List = try .initCapacity(a, value.len);
    var at: usize = 0;
    while (at < value.len) {
        const line = text.lineAt(value, at);
        try out.appendSlice(a, line.text);
        at = line.next;
    }
    return out.items;
}

/// Reads an unfolded structured value.
pub const Lexer = struct {
    s: []const u8,
    i: usize = 0,
    /// The inside of the last comment that was skipped.
    comment: ?[]const u8 = null,

    pub const Error = error{Syntax};

    pub fn peek(l: *const Lexer) ?u8 {
        return if (l.i < l.s.len) l.s[l.i] else null;
    }

    pub fn take(l: *Lexer, c: u8) bool {
        if (l.peek() != c) return false;
        l.i += 1;
        return true;
    }

    /// White space and comments, nested ones too.
    pub fn skip(l: *Lexer) Error!void {
        while (l.peek()) |c| {
            if (text.isWsp(c)) {
                l.i += 1;
            } else if (c == '(') {
                const start = l.i + 1;
                var depth: usize = 0;
                while (true) : (l.i += 1) switch (l.peek() orelse return error.Syntax) {
                    '(' => depth += 1,
                    ')' => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    '\\' => l.i += 1,
                    else => {},
                };
                l.comment = l.s[start..l.i];
                l.i += 1;
            } else return;
        }
    }

    pub fn run(l: *Lexer, comptime ok: fn (u8) bool) Error![]const u8 {
        const start = l.i;
        while (l.i < l.s.len and ok(l.s[l.i])) l.i += 1;
        return if (l.i == start) error.Syntax else l.s[start..l.i];
    }

    /// The opening quote is next. Appends what is inside, without the backslashes.
    pub fn quoted(l: *Lexer, a: Allocator, out: *text.List) (Error || Allocator.Error)!void {
        if (!l.take('"')) return error.Syntax;
        while (l.peek()) |c| {
            l.i += 1;
            switch (c) {
                '"' => return,
                '\\' => {
                    try out.append(a, l.peek() orelse return error.Syntax);
                    l.i += 1;
                },
                else => try out.append(a, c),
            }
        }
        return error.Syntax;
    }
};

/// A comment's text without the backslashes of its quoted pairs.
pub fn unescape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: text.List = try .initCapacity(a, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
        try out.append(a, s[i]);
    }
    return out.items;
}

test "fields" {
    const t = std.testing;
    var it: Iterator = .{ .bytes = "A: 1\r\nB :\n  \n x\n: y\r\n\r\nbody" };
    const a = it.next().?;
    try t.expectEqualStrings("A", a.name);
    try t.expectEqualStrings(" 1", a.value);
    try t.expectEqualStrings("A: 1\r\n", a.raw);
    const b = it.next().?;
    try t.expectEqualStrings("B", b.name);
    try t.expectEqualStrings("\n  \n x", b.value);
    try t.expectEqualStrings("", it.next().?.name);
    try t.expect(it.next() == null and it.next() == null);
    try t.expectEqualStrings("body", it.bytes[it.body.?..]);
    try t.expect(!it.unterminated);

    for ([_][]const u8{ "", "A: 1", "A: 1\r\nno field\r\n", " A: 1\n\n", "A: 1\n\rB: 2\n\n" }, [_]usize{ 0, 4, 6, 0, 5 }) |s, body| {
        var i: Iterator = .{ .bytes = s };
        while (i.next()) |_| {}
        try t.expectEqual(body, i.body.?);
        try t.expect(i.unterminated);
    }
}

test "comments nest without recursion" {
    const s = "(" ++ "(a\\)" ++ "b))x";
    var l: Lexer = .{ .s = s };
    try l.skip();
    try std.testing.expectEqual('x', l.peek().?);
    try std.testing.expectEqualStrings("(a\\)b)", l.comment.?);
    for ([_][]const u8{ "(", "(a", "(a\\", "(()", "(\\)" }) |bad| {
        l = .{ .s = bad };
        try std.testing.expectError(error.Syntax, l.skip());
    }
    const deep: [100_000]u8 = @splat('(');
    l = .{ .s = &deep };
    try std.testing.expectError(error.Syntax, l.skip());
}
