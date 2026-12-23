//! The CSS Syntax 3 tokenizer. Input is UTF-8 with LF line endings; a token's text points into
//! the input unless it held an escape or U+0000, when it is a copy in the arena.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    ident,
    function,
    at_keyword,
    hash,
    string,
    bad_string,
    url,
    bad_url,
    number,
    percentage,
    dimension,
    whitespace,
    cdo,
    cdc,
    colon,
    semicolon,
    comma,
    open_square,
    close_square,
    open_paren,
    close_paren,
    open_curly,
    close_curly,
    delim,
    eof,
};

pub const Token = struct {
    kind: Kind,
    /// Name, string value, URL, unit or delimiter.
    text: []const u8 = "",
    num: f64 = 0,
    is_int: bool = false,
    /// The number was written with a `+` sign.
    plus: bool = false,
    /// A hash that is a valid identifier, so usable as `#id`.
    is_id: bool = false,
    /// A string or URL cut short by the end of the input.
    cut: bool = false,
    /// Byte range in the input.
    start: u32 = 0,
    end: u32 = 0,

    pub fn isDelim(t: Token, c: u8) bool {
        return t.kind == .delim and t.text.len == 1 and t.text[0] == c;
    }

    pub fn isFunction(t: Token, name: []const u8) bool {
        return t.kind == .function and std.ascii.eqlIgnoreCase(t.text, name);
    }

    pub fn isIdent(t: Token, name: []const u8) bool {
        return t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, name);
    }
};

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80 or c == 0;
}

fn isName(c: u8) bool {
    return isNameStart(c) or std.ascii.isDigit(c) or c == '-';
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0C or c == '\r';
}

fn isNewline(c: u8) bool {
    return c == '\n' or c == 0x0C or c == '\r';
}

pub const Tokenizer = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,

    pub fn init(arena: Allocator, s: []const u8) Tokenizer {
        return .{ .arena = arena, .s = s };
    }

    fn at(t: *const Tokenizer, k: usize) u8 {
        // Past the end reads as a space, which starts and continues nothing below.
        return if (t.i + k < t.s.len) t.s[t.i + k] else ' ';
    }

    fn has(t: *const Tokenizer, k: usize) bool {
        return t.i + k < t.s.len;
    }

    fn validEscape(t: *const Tokenizer, k: usize) bool {
        return t.has(k) and t.at(k) == '\\' and !(t.has(k + 1) and isNewline(t.at(k + 1)));
    }

    fn startsIdent(t: *const Tokenizer, k: usize) bool {
        if (!t.has(k)) return false;
        const c = t.at(k);
        if (c == '-') return t.has(k + 1) and (isNameStart(t.at(k + 1)) or t.at(k + 1) == '-' or (t.validEscape(k + 1) and t.has(k + 2)));
        if (c == '\\') return t.validEscape(k);
        return isNameStart(c);
    }

    fn startsNumber(t: *const Tokenizer) bool {
        var k: usize = 0;
        if (t.at(0) == '+' or t.at(0) == '-') k = 1;
        if (std.ascii.isDigit(t.at(k))) return true;
        return t.at(k) == '.' and std.ascii.isDigit(t.at(k + 1));
    }

    pub fn next(t: *Tokenizer) Allocator.Error!Token {
        while (t.at(0) == '/' and t.at(1) == '*') {
            t.i = if (std.mem.indexOfPos(u8, t.s, t.i + 2, "*/")) |e| e + 2 else t.s.len;
        }
        const start = t.i;
        var tok = try t.one();
        tok.start = @intCast(start);
        tok.end = @intCast(t.i);
        return tok;
    }

    fn single(t: *Tokenizer, k: Kind) Token {
        t.i += 1;
        return .{ .kind = k, .text = t.s[t.i - 1 ..][0..1] };
    }

    fn one(t: *Tokenizer) Allocator.Error!Token {
        if (t.i >= t.s.len) return .{ .kind = .eof };
        const c = t.s[t.i];
        switch (c) {
            ' ', '\t', '\n', 0x0C, '\r' => {
                const b = t.i;
                while (t.i < t.s.len and isSpace(t.s[t.i])) t.i += 1;
                return .{ .kind = .whitespace, .text = t.s[b..t.i] };
            },
            '"', '\'' => return t.string(c),
            '#' => {
                if ((t.has(1) and isName(t.at(1))) or t.validEscape(1)) {
                    const id = t.startsIdent(1);
                    t.i += 1;
                    return .{ .kind = .hash, .text = try t.name(), .is_id = id };
                }
                return t.single(.delim);
            },
            '(' => return t.single(.open_paren),
            ')' => return t.single(.close_paren),
            '[' => return t.single(.open_square),
            ']' => return t.single(.close_square),
            '{' => return t.single(.open_curly),
            '}' => return t.single(.close_curly),
            ',' => return t.single(.comma),
            ':' => return t.single(.colon),
            ';' => return t.single(.semicolon),
            '+', '.' => return if (t.startsNumber()) t.numeric() else t.single(.delim),
            '-' => {
                if (t.startsNumber()) return t.numeric();
                if (t.at(1) == '-' and t.at(2) == '>') {
                    t.i += 3;
                    return .{ .kind = .cdc };
                }
                return if (t.startsIdent(0)) t.identLike() else t.single(.delim);
            },
            '<' => {
                if (std.mem.startsWith(u8, t.s[t.i..], "<!--")) {
                    t.i += 4;
                    return .{ .kind = .cdo };
                }
                return t.single(.delim);
            },
            '@' => {
                if (t.startsIdent(1)) {
                    t.i += 1;
                    return .{ .kind = .at_keyword, .text = try t.name() };
                }
                return t.single(.delim);
            },
            '\\' => return if (t.validEscape(0)) t.identLike() else t.single(.delim),
            '0'...'9' => return t.numeric(),
            else => return if (isNameStart(c)) t.identLike() else t.single(.delim),
        }
    }

    /// Consume an escape, the backslash already taken.
    fn escape(t: *Tokenizer, out: *std.ArrayList(u8)) !void {
        if (t.i >= t.s.len) return out.appendSlice(t.arena, "\u{FFFD}");
        var cp: u32 = 0;
        var n: usize = 0;
        while (n < 6 and t.i < t.s.len and std.ascii.isHex(t.s[t.i])) : (n += 1) {
            cp = cp * 16 + (std.fmt.charToDigit(t.s[t.i], 16) catch break);
            t.i += 1;
        }
        if (n == 0) {
            if (t.s[t.i] == 0) try out.appendSlice(t.arena, "\u{FFFD}") else try out.append(t.arena, t.s[t.i]);
            t.i += 1;
            return;
        }
        if (t.i < t.s.len and isSpace(t.s[t.i])) t.i += if (t.s[t.i] == '\r' and t.at(1) == '\n') 2 else 1;
        if (cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) cp = 0xFFFD;
        var b: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(cp), &b) catch return;
        try out.appendSlice(t.arena, b[0..len]);
    }

    fn name(t: *Tokenizer) Allocator.Error![]const u8 {
        const b = t.i;
        while (t.i < t.s.len and t.s[t.i] != 0 and isName(t.s[t.i])) t.i += 1;
        if (!t.validEscape(0) and !(t.has(0) and t.at(0) == 0)) return t.s[b..t.i];
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(t.arena, t.s[b..t.i]);
        while (t.i < t.s.len) {
            const c = t.s[t.i];
            if (c == 0) {
                try out.appendSlice(t.arena, "\u{FFFD}");
                t.i += 1;
            } else if (isName(c)) {
                try out.append(t.arena, c);
                t.i += 1;
            } else if (t.validEscape(0)) {
                t.i += 1;
                try t.escape(&out);
            } else break;
        }
        return out.items;
    }

    fn numeric(t: *Tokenizer) Allocator.Error!Token {
        const b = t.i;
        var int = true;
        if (t.at(0) == '+' or t.at(0) == '-') t.i += 1;
        while (std.ascii.isDigit(t.at(0))) t.i += 1;
        if (t.at(0) == '.' and std.ascii.isDigit(t.at(1))) {
            int = false;
            t.i += 1;
            while (std.ascii.isDigit(t.at(0))) t.i += 1;
        }
        if (t.at(0) == 'e' or t.at(0) == 'E') {
            const k: usize = if (t.at(1) == '+' or t.at(1) == '-') 2 else 1;
            if (std.ascii.isDigit(t.at(k))) {
                int = false;
                t.i += k;
                while (std.ascii.isDigit(t.at(0))) t.i += 1;
            }
        }
        var tok: Token = .{ .kind = .number, .num = parseNumber(t.s[b..t.i]), .is_int = int, .plus = t.s[b] == '+' };
        if (t.at(0) == '%') {
            t.i += 1;
            tok.kind = .percentage;
        } else if (t.startsIdent(0)) {
            tok.kind = .dimension;
            tok.text = try t.name();
        }
        return tok;
    }

    /// The value of a number, held to what `f32` layout arithmetic can take.
    fn parseNumber(s_in: []const u8) f64 {
        const s = if (s_in[0] == '+') s_in[1..] else s_in;
        if (s.len > 64) return 0;
        const v = std.fmt.parseFloat(f64, s) catch return 0;
        return std.math.clamp(v, -1e9, 1e9);
    }

    fn string(t: *Tokenizer, quote: u8) Allocator.Error!Token {
        t.i += 1;
        const b = t.i;
        while (t.i < t.s.len) : (t.i += 1) switch (t.s[t.i]) {
            '\\', 0, '\n', 0x0C, '\r' => break,
            else => |c| if (c == quote) {
                t.i += 1;
                return .{ .kind = .string, .text = t.s[b .. t.i - 1] };
            },
        };
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(t.arena, t.s[b..t.i]);
        while (t.i < t.s.len) {
            const c = t.s[t.i];
            if (c == quote) {
                t.i += 1;
                return .{ .kind = .string, .text = out.items };
            }
            if (isNewline(c)) return .{ .kind = .bad_string };
            t.i += 1;
            if (c == 0) {
                try out.appendSlice(t.arena, "\u{FFFD}");
            } else if (c != '\\') {
                try out.append(t.arena, c);
            } else if (t.i < t.s.len) {
                if (isNewline(t.s[t.i])) t.i += 1 else try t.escape(&out);
            }
        }
        return .{ .kind = .string, .text = out.items, .cut = true };
    }

    fn identLike(t: *Tokenizer) Allocator.Error!Token {
        const n = try t.name();
        if (t.at(0) != '(') return .{ .kind = .ident, .text = n };
        t.i += 1;
        if (std.ascii.eqlIgnoreCase(n, "url")) {
            var k: usize = 0;
            while (t.has(k) and isSpace(t.at(k))) k += 1;
            if (!t.has(k) or (t.at(k) != '"' and t.at(k) != '\'')) return t.url();
        }
        return .{ .kind = .function, .text = n };
    }

    fn url(t: *Tokenizer) Allocator.Error!Token {
        while (t.i < t.s.len and isSpace(t.s[t.i])) t.i += 1;
        var out: std.ArrayList(u8) = .empty;
        while (t.i < t.s.len) {
            const c = t.s[t.i];
            if (c == ')') {
                t.i += 1;
                return .{ .kind = .url, .text = out.items };
            }
            if (isSpace(c)) {
                while (t.i < t.s.len and isSpace(t.s[t.i])) t.i += 1;
                if (t.i >= t.s.len) break;
                if (t.s[t.i] == ')') continue;
                return t.badUrl();
            }
            if (c == 0) {
                try out.appendSlice(t.arena, "\u{FFFD}");
                t.i += 1;
                continue;
            }
            if (c == '"' or c == '\'' or c == '(' or c < 0x20 or c == 0x7F) return t.badUrl();
            if (c == '\\') {
                if (!t.validEscape(0)) return t.badUrl();
                t.i += 1;
                try t.escape(&out);
                continue;
            }
            try out.append(t.arena, c);
            t.i += 1;
        }
        return .{ .kind = .url, .text = out.items, .cut = true };
    }

    fn badUrl(t: *Tokenizer) Allocator.Error!Token {
        while (t.i < t.s.len) {
            if (t.s[t.i] == ')') {
                t.i += 1;
                break;
            }
            t.i += if (t.validEscape(0) and t.has(1)) 2 else 1;
        }
        return .{ .kind = .bad_url };
    }
};

/// All tokens of `s`, without the final `eof`.
pub fn tokenize(arena: Allocator, s: []const u8) Allocator.Error![]Token {
    var t = Tokenizer.init(arena, s);
    var out: std.ArrayList(Token) = .empty;
    while (true) {
        const tok = try t.next();
        if (tok.kind == .eof) return out.items;
        try out.append(arena, tok);
    }
}

// ---- tests -----------------------------------------------------------------------------------------

const testing = std.testing;

/// Component values in the shape css-parsing-tests uses, from `toks[i.*]` to the closing token.
fn writeValues(w: *std.json.Stringify, input: []const u8, toks: []const Token, i: *usize, close: ?Kind) !void {
    while (i.* < toks.len) {
        const t = toks[i.*];
        i.* += 1;
        if (close != null and t.kind == close.?) return;
        switch (t.kind) {
            .whitespace => try w.write(" "),
            .colon, .semicolon, .comma => try w.write(input[t.start..t.end]),
            .delim => {
                // The suite predates the 2021 syntax draft: `~=` and `||` are one token there.
                const joins = i.* < toks.len and toks[i.*].start == t.end and
                    ((toks[i.*].isDelim('=') and std.mem.indexOfScalar(u8, "~|^$*", input[t.start]) != null) or
                        (toks[i.*].isDelim('|') and t.isDelim('|')));
                if (joins) i.* += 1;
                try w.write(input[t.start..if (joins) t.end + 1 else t.end]);
            },
            .cdo => try w.write("<!--"),
            .cdc => try w.write("-->"),
            .ident => try pair(w, "ident", t.text),
            .at_keyword => try pair(w, "at-keyword", t.text),
            .string => {
                try pair(w, "string", t.text);
                if (t.cut) try pair(w, "error", "eof-in-string");
            },
            .url => {
                try pair(w, "url", t.text);
                if (t.cut) try pair(w, "error", "eof-in-url");
            },
            .bad_string => try pair(w, "error", "bad-string"),
            .bad_url => try pair(w, "error", "bad-url"),
            .close_paren => try pair(w, "error", ")"),
            .close_square => try pair(w, "error", "]"),
            .close_curly => try pair(w, "error", "}"),
            .hash => {
                try w.beginArray();
                try w.write("hash");
                try w.write(t.text);
                try w.write(if (t.is_id) "id" else "unrestricted");
                try w.endArray();
            },
            .number, .percentage, .dimension => {
                try w.beginArray();
                try w.write(@tagName(t.kind));
                var raw = input[t.start..t.end];
                if (t.kind == .percentage) raw = raw[0 .. raw.len - 1];
                if (t.kind == .dimension) {
                    // The number as written: everything before the unit.
                    raw = raw[0..numberLen(raw)];
                }
                try w.write(raw);
                try w.write(t.num);
                try w.write(if (t.is_int) "integer" else "number");
                if (t.kind == .dimension) try w.write(t.text);
                try w.endArray();
            },
            .function => {
                try w.beginArray();
                try w.write("function");
                try w.write(t.text);
                try writeValues(w, input, toks, i, .close_paren);
                try w.endArray();
            },
            .open_paren, .open_square, .open_curly => {
                try w.beginArray();
                try w.write(switch (t.kind) {
                    .open_paren => "()",
                    .open_square => "[]",
                    else => "{}",
                });
                try writeValues(w, input, toks, i, switch (t.kind) {
                    .open_paren => .close_paren,
                    .open_square => .close_square,
                    else => .close_curly,
                });
                try w.endArray();
            },
            .eof => unreachable,
        }
    }
}

fn numberLen(s: []const u8) usize {
    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') i = 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i + 1 < s.len and s[i] == '.' and std.ascii.isDigit(s[i + 1])) {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        var k = i + 1;
        if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
        if (k < s.len and std.ascii.isDigit(s[k])) {
            while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
            i = k;
        }
    }
    return i;
}

fn pair(w: *std.json.Stringify, a: []const u8, b: []const u8) !void {
    try w.beginArray();
    try w.write(a);
    try w.write(b);
    try w.endArray();
}

fn same(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .array => |x| {
            if (b != .array or x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |p, q| if (!same(p, q)) return false;
            return true;
        },
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .null => return b == .null,
        .integer, .float => {
            const p = number(a) orelse return false;
            const q = number(b) orelse return false;
            return @abs(p - q) <= 1e-6 * @max(1, @abs(p));
        },
        else => return false,
    }
}

fn number(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |x| @floatFromInt(x),
        .float => |x| x,
        else => null,
    };
}

test "css-parsing-tests component_value_list.json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const json = try std.Io.Dir.cwd().readFileAlloc(testing.io, "testdata/css-parsing-tests/component_value_list.json", a, .limited(1 << 20));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const items = root.array.items;
    var failed: usize = 0;
    var i: usize = 0;
    var skipped: usize = 0;
    while (i < items.len) : (i += 2) {
        var input = items[i].string;
        // `unicode-range` tokens were dropped from the standard; fonts from the web are not used.
        const text = try std.json.Stringify.valueAlloc(a, items[i + 1], .{});
        if (std.mem.indexOf(u8, text, "\"unicode-range\"") != null) {
            skipped += 1;
            continue;
        }
        input = try std.mem.replaceOwned(u8, a, input, "\r\n", "\n");
        input = try std.mem.replaceOwned(u8, a, input, "\r", "\n");
        const toks = try tokenize(a, input);
        var out: std.Io.Writer.Allocating = .init(a);
        var w: std.json.Stringify = .{ .writer = &out.writer };
        try w.beginArray();
        var k: usize = 0;
        try writeValues(&w, input, toks, &k, null);
        try w.endArray();
        const got = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
        if (!same(items[i + 1], got)) {
            failed += 1;
            std.debug.print("css {s}\n want {s}\n got  {s}\n", .{ input, try std.json.Stringify.valueAlloc(a, items[i + 1], .{}), out.written() });
        }
    }
    std.debug.print("css-parsing-tests component values: {d} run, {d} failed, {d} skipped (unicode-range)\n", .{ items.len / 2 - skipped, failed, skipped });
    try testing.expectEqual(@as(usize, 0), failed);
}
