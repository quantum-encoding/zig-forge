//! Tokens of a .proto file, and of the text format inside aggregate options.

const std = @import("std");

pub const Token = struct {
    kind: Kind,
    /// As it stands in the source; strings with their quotes.
    text: []const u8,
    line: u32,
    column: u32,

    pub const Kind = enum { identifier, integer, float, string, symbol, end };

    pub fn is(t: Token, text: []const u8) bool {
        return (t.kind == .identifier or t.kind == .symbol) and std.mem.eql(u8, t.text, text);
    }
};

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    line_start: usize = 0,
    /// Set when `next` returns error.Syntax.
    message: []const u8 = "",
    error_pos: usize = 0,

    pub fn init(src: []const u8) Lexer {
        return .{ .src = src, .pos = if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) 3 else 0 };
    }

    fn fail(l: *Lexer, message: []const u8) error{Syntax} {
        l.message = message;
        l.error_pos = l.pos;
        return error.Syntax;
    }

    fn peek(l: *const Lexer, ahead: usize) u8 {
        return if (l.pos + ahead < l.src.len) l.src[l.pos + ahead] else 0;
    }

    fn newline(l: *Lexer) void {
        l.line += 1;
        l.line_start = l.pos;
    }

    fn blank(l: *Lexer) error{Syntax}!void {
        while (l.pos < l.src.len) {
            switch (l.src[l.pos]) {
                '\n' => {
                    l.pos += 1;
                    l.newline();
                },
                ' ', '\t', '\r', 0x0b, 0x0c => l.pos += 1,
                '/' => switch (l.peek(1)) {
                    '/' => while (l.pos < l.src.len and l.src[l.pos] != '\n') {
                        l.pos += 1;
                    },
                    '*' => {
                        l.pos += 2;
                        while (true) {
                            if (l.pos >= l.src.len) return l.fail("end of file inside a block comment");
                            const c = l.src[l.pos];
                            if (c == '*' and l.peek(1) == '/') break;
                            if (c == '/' and l.peek(1) == '*') return l.fail("\"/*\" inside a block comment");
                            l.pos += 1;
                            if (c == '\n') l.newline();
                        }
                        l.pos += 2;
                    },
                    else => return,
                },
                else => return,
            }
        }
    }

    pub fn next(l: *Lexer) error{Syntax}!Token {
        try l.blank();
        const start = l.pos;
        var t: Token = .{ .kind = .end, .text = "", .line = l.line, .column = @truncate(start - l.line_start + 1) };
        if (start >= l.src.len) return t;
        const c = l.src[start];
        if (isLetter(c)) {
            while (isLetter(l.peek(0)) or isDigit(l.peek(0))) l.pos += 1;
            t.kind = .identifier;
        } else if (isDigit(c) or (c == '.' and isDigit(l.peek(1)))) {
            t.kind = try l.number();
        } else if (c == '"' or c == '\'') {
            l.pos += 1;
            while (true) {
                if (l.pos >= l.src.len) return l.fail("end of file inside a string");
                switch (l.src[l.pos]) {
                    '\n' => return l.fail("a string cannot go over a line end"),
                    '\\' => {
                        l.pos += 1;
                        if (l.pos >= l.src.len or l.src[l.pos] == '\n') return l.fail("a string cannot go over a line end");
                    },
                    else => |x| if (x == c) break,
                }
                l.pos += 1;
            }
            l.pos += 1;
            t.kind = .string;
        } else {
            if (c < 0x20 or c >= 0x7f) return l.fail("a character that is not allowed outside strings and comments");
            l.pos += 1;
            t.kind = .symbol;
        }
        t.text = l.src[start..l.pos];
        return t;
    }

    fn number(l: *Lexer) error{Syntax}!Token.Kind {
        var kind: Token.Kind = .integer;
        if (l.peek(0) == '0' and (l.peek(1) | 0x20) == 'x') {
            l.pos += 2;
            if (!std.ascii.isHex(l.peek(0))) return l.fail("\"0x\" must be followed by hex digits");
            while (std.ascii.isHex(l.peek(0))) l.pos += 1;
        } else if (l.peek(0) == '0' and isDigit(l.peek(1))) {
            while (l.peek(0) >= '0' and l.peek(0) <= '7') l.pos += 1;
            if (isDigit(l.peek(0))) return l.fail("numbers starting with a zero must be octal");
        } else {
            while (isDigit(l.peek(0))) l.pos += 1;
            if (l.peek(0) == '.') {
                kind = .float;
                l.pos += 1;
                while (isDigit(l.peek(0))) l.pos += 1;
            }
            if (l.peek(0) | 0x20 == 'e') {
                kind = .float;
                l.pos += 1;
                if (l.peek(0) == '+' or l.peek(0) == '-') l.pos += 1;
                if (!isDigit(l.peek(0))) return l.fail("\"e\" must be followed by an exponent");
                while (isDigit(l.peek(0))) l.pos += 1;
            }
        }
        if (isLetter(l.peek(0))) return l.fail("a space is needed between a number and a word");
        if (l.peek(0) == '.') return l.fail(if (kind == .float) "a second decimal point in a number" else "a decimal point after a hex or octal number");
        return kind;
    }
};

pub fn isLetter(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Null when it does not fit in 64 bits.
pub fn integer(text: []const u8) ?u64 {
    if (text.len > 2 and text[1] | 0x20 == 'x') return std.fmt.parseInt(u64, text[2..], 16) catch null;
    if (text.len > 1 and text[0] == '0') return std.fmt.parseInt(u64, text[1..], 8) catch null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// The octets of a string token, appended to `out`.
pub fn unquote(gpa: std.mem.Allocator, out: *std.ArrayList(u8), token: []const u8) error{ OutOfMemory, BadEscape }!void {
    const s = token[1 .. token.len - 1];
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\') {
            try out.append(gpa, s[i]);
            i += 1;
            continue;
        }
        i += 1;
        const c = s[i]; // the lexer never ends a string on a backslash
        i += 1;
        switch (c) {
            'a' => try out.append(gpa, 7),
            'b' => try out.append(gpa, 8),
            'f' => try out.append(gpa, 12),
            'n' => try out.append(gpa, '\n'),
            'r' => try out.append(gpa, '\r'),
            't' => try out.append(gpa, '\t'),
            'v' => try out.append(gpa, 11),
            '\\', '?', '\'', '"' => try out.append(gpa, c),
            '0'...'7' => {
                var v: u32 = c - '0';
                var n: usize = 1;
                while (n < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : (n += 1) {
                    v = v * 8 + (s[i] - '0');
                    i += 1;
                }
                try out.append(gpa, @truncate(v));
            },
            'x', 'X' => {
                var v: u32 = 0;
                var n: usize = 0;
                while (n < 2 and i < s.len) : (n += 1) {
                    v = v * 16 + (std.fmt.charToDigit(s[i], 16) catch break);
                    i += 1;
                }
                if (n == 0) return error.BadEscape;
                try out.append(gpa, @truncate(v));
            },
            'u', 'U' => {
                var v = try hex(s, &i, if (c == 'u') 4 else 8);
                if (v >= 0xd800 and v < 0xdc00 and std.mem.startsWith(u8, s[i..], "\\u")) {
                    var at = i + 2;
                    const low = try hex(s, &at, 4);
                    if (low >= 0xdc00 and low < 0xe000) {
                        v = 0x10000 + ((v - 0xd800) << 10) + (low - 0xdc00);
                        i = at;
                    }
                }
                if (v > 0x10ffff) return error.BadEscape;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(v), &buf) catch return error.BadEscape;
                try out.appendSlice(gpa, buf[0..n]);
            },
            else => return error.BadEscape,
        }
    }
}

fn hex(s: []const u8, i: *usize, n: usize) error{BadEscape}!u32 {
    if (s.len - i.* < n) return error.BadEscape;
    var v: u32 = 0;
    for (s[i.*..][0..n]) |c| v = (v << 4) | (std.fmt.charToDigit(c, 16) catch return error.BadEscape);
    i.* += n;
    return v;
}
