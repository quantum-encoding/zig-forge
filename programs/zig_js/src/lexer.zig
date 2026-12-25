//! Tokens on demand. The parser decides whether `/` starts a regular expression and whether
//! `}` continues a template, and asks for a rescan.
const std = @import("std");
const unicode = @import("unicode.zig");
const number = @import("number.zig");
const string = @import("string.zig");
const String = string.String;
const View = string.View;
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("value.zig").Error;

pub const T = enum {
    eof,
    name,
    private_name,
    number,
    bigint,
    string,
    template,
    regexp,
    // Punctuators
    lbrace,
    rbrace,
    lparen,
    rparen,
    lbracket,
    rbracket,
    dot,
    ellipsis,
    semi,
    comma,
    lt,
    gt,
    le,
    ge,
    eq,
    ne,
    seq,
    sne,
    plus,
    minus,
    star,
    slash,
    percent,
    star_star,
    inc,
    dec,
    shl,
    sar,
    shr,
    amp,
    pipe,
    caret,
    bang,
    tilde,
    and_and,
    or_or,
    nullish,
    question,
    question_dot,
    colon,
    assign,
    plus_assign,
    minus_assign,
    star_assign,
    slash_assign,
    percent_assign,
    star_star_assign,
    shl_assign,
    sar_assign,
    shr_assign,
    amp_assign,
    pipe_assign,
    caret_assign,
    and_assign,
    or_assign,
    nullish_assign,
    arrow,
};

/// Words the grammar cares about. `.none` is any other identifier.
pub const Kw = enum {
    none,
    // Reserved everywhere
    @"break",
    case,
    @"catch",
    class,
    @"const",
    @"continue",
    debugger,
    default,
    delete,
    do,
    @"else",
    @"enum",
    @"export",
    extends,
    false,
    finally,
    @"for",
    function,
    @"if",
    import,
    in,
    instanceof,
    new,
    null,
    @"return",
    super,
    @"switch",
    this,
    throw,
    true,
    @"try",
    typeof,
    @"var",
    void,
    @"while",
    with,
    // Reserved in strict code
    implements,
    interface,
    let,
    package,
    private,
    protected,
    public,
    static,
    yield,
    // Contextual
    await,
    async,
    of,
    get,
    set,
    as,
    from,
    target,
    meta,

    pub fn reserved(k: Kw) bool {
        return k != .none and @intFromEnum(k) <= @intFromEnum(Kw.with);
    }
    pub fn strictReserved(k: Kw) bool {
        return @intFromEnum(k) >= @intFromEnum(Kw.implements) and @intFromEnum(k) <= @intFromEnum(Kw.yield);
    }
};

pub const Token = struct {
    t: T = .eof,
    start: u32 = 0,
    end: u32 = 0,
    nl_before: bool = false,
    kw: Kw = .none,
    escaped: bool = false,
    /// Identifier, string, cooked template chunk, regexp body, BigInt digits.
    str: ?*String = null,
    /// Raw template chunk, regexp flags.
    raw: ?*String = null,
    num: f64 = 0,
    /// Template chunk ends the literal.
    tail: bool = false,
    /// Legacy octal number or string escape (or `\8`), an error in strict code.
    octal: bool = false,
};

pub const Lexer = struct {
    rt: *Runtime,
    src: View,
    pos: u32 = 0,
    strict: bool = false,
    module: bool = false,

    fn peek(l: *const Lexer, off: u32) u16 {
        const i = @as(usize, l.pos) + off;
        return if (i < l.src.len()) l.src.at(i) else 0;
    }

    fn atEnd(l: *const Lexer) bool {
        return l.pos >= l.src.len();
    }

    pub fn fail(l: *Lexer, pos: usize, comptime fmt: []const u8, args: anytype) Error {
        return l.rt.throwSyntax(l.src, pos, fmt, args);
    }

    fn skipSpace(l: *Lexer, nl: *bool) Error!void {
        while (!l.atEnd()) {
            const c = l.src.at(l.pos);
            switch (c) {
                '\n', '\r', 0x2028, 0x2029 => {
                    nl.* = true;
                    l.pos += 1;
                },
                ' ', '\t', 11, 12 => l.pos += 1,
                '/' => {
                    const n = l.peek(1);
                    if (n == '/') {
                        l.skipLine();
                    } else if (n == '*') {
                        const start = l.pos;
                        l.pos += 2;
                        while (true) {
                            if (l.pos + 1 >= l.src.len()) return l.fail(start, "Unterminated comment", .{});
                            const d = l.src.at(l.pos);
                            if (d == '*' and l.src.at(l.pos + 1) == '/') break;
                            if (unicode.isLineTerminator(d)) nl.* = true;
                            l.pos += 1;
                        }
                        l.pos += 2;
                    } else return;
                },
                '<' => if (!l.module and l.peek(1) == '!' and l.peek(2) == '-' and l.peek(3) == '-') {
                    l.skipLine();
                } else return,
                '-' => if (!l.module and nl.* and l.peek(1) == '-' and l.peek(2) == '>') {
                    l.skipLine();
                } else return,
                else => if (c >= 0x80 and unicode.isSpace(c)) {
                    l.pos += 1;
                } else return,
            }
        }
    }

    pub fn skipLine(l: *Lexer) void {
        while (!l.atEnd() and !unicode.isLineTerminator(l.src.at(l.pos))) l.pos += 1;
    }

    pub fn next(l: *Lexer) Error!Token {
        var tok: Token = .{};
        // `-->` is a comment at the start of input as well as after a newline.
        var nl = l.pos == 0;
        try l.skipSpace(&nl);
        tok.nl_before = nl;
        tok.start = l.pos;
        if (l.atEnd()) {
            tok.end = l.pos;
            return tok;
        }
        const c = l.src.at(l.pos);
        switch (c) {
            'a'...'z', 'A'...'Z', '$', '_', '\\' => try l.identifier(&tok),
            '#' => {
                l.pos += 1;
                try l.identifier(&tok);
                if (tok.end == tok.start + 1) return l.fail(tok.start, "Invalid or unexpected token", .{});
                tok.t = .private_name;
                tok.kw = .none;
                var b: string.Builder = .init(l.rt);
                defer b.deinit();
                try b.unit('#');
                try b.string(tok.str.?);
                tok.str = try l.rt.internString(try b.finish());
            },
            '0'...'9' => try l.numeric(&tok),
            '.' => if (l.peek(1) >= '0' and l.peek(1) <= '9') {
                try l.numeric(&tok);
            } else if (l.peek(1) == '.' and l.peek(2) == '.') {
                l.punct(&tok, .ellipsis, 3);
            } else l.punct(&tok, .dot, 1),
            '"', '\'' => try l.stringLiteral(&tok, c),
            '`' => {
                l.pos += 1;
                try l.templateChunk(&tok);
            },
            '{' => l.punct(&tok, .lbrace, 1),
            '}' => l.punct(&tok, .rbrace, 1),
            '(' => l.punct(&tok, .lparen, 1),
            ')' => l.punct(&tok, .rparen, 1),
            '[' => l.punct(&tok, .lbracket, 1),
            ']' => l.punct(&tok, .rbracket, 1),
            ';' => l.punct(&tok, .semi, 1),
            ',' => l.punct(&tok, .comma, 1),
            '~' => l.punct(&tok, .tilde, 1),
            ':' => l.punct(&tok, .colon, 1),
            '?' => if (l.peek(1) == '?') {
                if (l.peek(2) == '=') l.punct(&tok, .nullish_assign, 3) else l.punct(&tok, .nullish, 2);
            } else if (l.peek(1) == '.' and !(l.peek(2) >= '0' and l.peek(2) <= '9')) {
                l.punct(&tok, .question_dot, 2);
            } else l.punct(&tok, .question, 1),
            '<' => if (l.peek(1) == '<') {
                if (l.peek(2) == '=') l.punct(&tok, .shl_assign, 3) else l.punct(&tok, .shl, 2);
            } else if (l.peek(1) == '=') l.punct(&tok, .le, 2) else l.punct(&tok, .lt, 1),
            '>' => if (l.peek(1) == '>') {
                if (l.peek(2) == '>') {
                    if (l.peek(3) == '=') l.punct(&tok, .shr_assign, 4) else l.punct(&tok, .shr, 3);
                } else if (l.peek(2) == '=') l.punct(&tok, .sar_assign, 3) else l.punct(&tok, .sar, 2);
            } else if (l.peek(1) == '=') l.punct(&tok, .ge, 2) else l.punct(&tok, .gt, 1),
            '=' => if (l.peek(1) == '=') {
                if (l.peek(2) == '=') l.punct(&tok, .seq, 3) else l.punct(&tok, .eq, 2);
            } else if (l.peek(1) == '>') l.punct(&tok, .arrow, 2) else l.punct(&tok, .assign, 1),
            '!' => if (l.peek(1) == '=') {
                if (l.peek(2) == '=') l.punct(&tok, .sne, 3) else l.punct(&tok, .ne, 2);
            } else l.punct(&tok, .bang, 1),
            '+' => if (l.peek(1) == '+') l.punct(&tok, .inc, 2) else l.opAssign(&tok, .plus, .plus_assign),
            '-' => if (l.peek(1) == '-') l.punct(&tok, .dec, 2) else l.opAssign(&tok, .minus, .minus_assign),
            '*' => if (l.peek(1) == '*') {
                if (l.peek(2) == '=') l.punct(&tok, .star_star_assign, 3) else l.punct(&tok, .star_star, 2);
            } else l.opAssign(&tok, .star, .star_assign),
            '/' => l.opAssign(&tok, .slash, .slash_assign),
            '%' => l.opAssign(&tok, .percent, .percent_assign),
            '&' => if (l.peek(1) == '&') {
                if (l.peek(2) == '=') l.punct(&tok, .and_assign, 3) else l.punct(&tok, .and_and, 2);
            } else l.opAssign(&tok, .amp, .amp_assign),
            '|' => if (l.peek(1) == '|') {
                if (l.peek(2) == '=') l.punct(&tok, .or_assign, 3) else l.punct(&tok, .or_or, 2);
            } else l.opAssign(&tok, .pipe, .pipe_assign),
            '^' => l.opAssign(&tok, .caret, .caret_assign),
            else => if (c >= 0x80 and unicode.isIdStart(l.src.codePoint(l.pos).cp)) {
                try l.identifier(&tok);
            } else return l.fail(l.pos, "Invalid or unexpected token", .{}),
        }
        return tok;
    }

    fn punct(l: *Lexer, tok: *Token, t: T, len: u32) void {
        l.pos += len;
        tok.t = t;
        tok.end = l.pos;
    }

    fn opAssign(l: *Lexer, tok: *Token, plain: T, assign: T) void {
        if (l.peek(1) == '=') l.punct(tok, assign, 2) else l.punct(tok, plain, 1);
    }

    fn identifier(l: *Lexer, tok: *Token) Error!void {
        const start = l.pos;
        const n = l.src.len();
        tok.t = .name;
        // ASCII without escapes is nearly every identifier.
        while (l.pos < n) {
            const c = l.src.at(l.pos);
            if (c < 0x80 and unicode.isIdContinue(c)) l.pos += 1 else break;
        }
        if (l.pos < n and (l.src.at(l.pos) == '\\' or l.src.at(l.pos) >= 0x80)) {
            l.pos = start;
            var b: string.Builder = .init(l.rt);
            defer b.deinit();
            while (l.pos < n) {
                const at = l.pos;
                var c = l.src.codePoint(l.pos);
                if (c.cp == '\\') {
                    tok.escaped = true;
                    l.pos += 1;
                    if (l.peek(0) != 'u') return l.fail(at, "Invalid Unicode escape sequence", .{});
                    l.pos += 1;
                    c.cp = (try l.unicodeEscape()) orelse return l.fail(at, "Invalid Unicode escape sequence", .{});
                    const ok = if (b.len() == 0) unicode.isIdStart(c.cp) else unicode.isIdContinue(c.cp);
                    if (!ok) return l.fail(at, "Invalid Unicode escape sequence", .{});
                } else {
                    const ok = if (b.len() == 0) unicode.isIdStart(c.cp) else unicode.isIdContinue(c.cp);
                    if (!ok) break;
                    l.pos += c.len;
                }
                try b.codePoint(c.cp);
            }
            tok.str = try l.rt.internString(try b.finish());
        } else tok.str = try l.rt.intern(l.src.slice(start, l.pos));
        tok.end = l.pos;
        const f = tok.str.?.flat();
        if (f == .latin1 and f.len() >= 2 and f.len() <= 10)
            tok.kw = std.meta.stringToEnum(Kw, f.latin1) orelse .none;
    }

    /// After `\u`: four hex digits or `{...}`. Null when malformed.
    fn unicodeEscape(l: *Lexer) Error!?u21 {
        if (l.peek(0) == '{' and !l.atEnd()) {
            l.pos += 1;
            var cp: u32 = 0;
            var any = false;
            while (hexDigit(l.peek(0))) |d| {
                cp = cp * 16 + d;
                if (cp > 0x10ffff) return null;
                any = true;
                l.pos += 1;
            }
            if (!any or l.peek(0) != '}') return null;
            l.pos += 1;
            return @intCast(cp);
        }
        return l.hex(4);
    }

    fn hex(l: *Lexer, n: u32) ?u21 {
        var cp: u21 = 0;
        for (0..n) |_| {
            cp = cp * 16 + (hexDigit(l.peek(0)) orelse return null);
            l.pos += 1;
        }
        return cp;
    }

    fn numeric(l: *Lexer, tok: *Token) Error!void {
        const start = l.pos;
        const gpa = l.rt.gpa;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        tok.t = .number;
        var radix: u8 = 10;
        var legacy = false;
        if (l.peek(0) == '0') {
            switch (l.peek(1)) {
                'x', 'X' => radix = 16,
                'o', 'O' => radix = 8,
                'b', 'B' => radix = 2,
                '0'...'9' => {
                    legacy = true;
                    radix = 8;
                    var i: u32 = 1;
                    while (l.peek(i) >= '0' and l.peek(i) <= '9') : (i += 1) if (l.peek(i) >= '8') {
                        radix = 10;
                    };
                },
                else => {},
            }
        }
        var is_int = true;
        if (radix != 10 or legacy) {
            if (!legacy) l.pos += 2;
            try l.digits(&buf, radix, !legacy);
            if (buf.items.len == 0) return l.fail(start, "Invalid or unexpected token", .{});
        } else {
            try l.digits(&buf, 10, true);
        }
        if (radix == 10) {
            if (l.peek(0) == '.') {
                is_int = false;
                l.pos += 1;
                try buf.append(gpa, '.');
                if (l.peek(0) == '_') return l.fail(l.pos, "Numeric separators are not allowed here", .{});
                try l.digits(&buf, 10, !legacy);
            }
            if (l.peek(0) == 'e' or l.peek(0) == 'E') {
                is_int = false;
                l.pos += 1;
                try buf.append(gpa, 'e');
                if (l.peek(0) == '+' or l.peek(0) == '-') {
                    try buf.append(gpa, @intCast(l.peek(0)));
                    l.pos += 1;
                }
                const before = buf.items.len;
                try l.digits(&buf, 10, !legacy);
                if (buf.items.len == before) return l.fail(start, "Invalid or unexpected token", .{});
            }
        }
        if (l.peek(0) == 'n' and is_int and !legacy) {
            l.pos += 1;
            tok.t = .bigint;
            tok.num = @floatFromInt(radix);
            tok.str = try string.fromLatin1(l.rt, buf.items);
        } else if (radix == 10) {
            tok.num = number.parseDecimal(buf.items);
        } else {
            tok.num = number.parseRadix(.{ .latin1 = buf.items }, radix);
        }
        tok.octal = legacy;
        tok.end = l.pos;
        if (!l.atEnd()) {
            const c = l.src.codePoint(l.pos).cp;
            if (c == '\\' or unicode.isIdContinue(c)) return l.fail(l.pos, "Invalid or unexpected token", .{});
        }
    }

    fn digits(l: *Lexer, buf: *std.ArrayList(u8), radix: u8, separators: bool) Error!void {
        var last_sep = true;
        while (!l.atEnd()) {
            const c = l.src.at(l.pos);
            if (c == '_' and separators) {
                if (last_sep) return l.fail(l.pos, "Numeric separators are not allowed here", .{});
                last_sep = true;
                l.pos += 1;
                // `0_1` is not a legacy octal and not a decimal either.
                if (radix == 10 and buf.items.len == 1 and buf.items[0] == '0')
                    return l.fail(l.pos, "Numeric separator can not be used after leading 0", .{});
                continue;
            }
            const d = hexDigit(c) orelse break;
            if (d >= radix) break;
            try buf.append(l.rt.gpa, @intCast(c));
            last_sep = false;
            l.pos += 1;
        }
        if (last_sep and l.pos > 0 and l.src.at(l.pos - 1) == '_')
            return l.fail(l.pos, "Numeric separators are not allowed at the end of numeric literals", .{});
    }

    fn stringLiteral(l: *Lexer, tok: *Token, quote: u16) Error!void {
        const start = l.pos;
        l.pos += 1;
        tok.t = .string;
        var b: string.Builder = .init(l.rt);
        defer b.deinit();
        while (true) {
            // Copy the plain run before the next interesting unit.
            const run = l.pos;
            while (l.pos < l.src.len()) : (l.pos += 1) {
                const c = l.src.at(l.pos);
                if (c == quote or c == '\\' or c == '\n' or c == '\r') break;
            }
            try b.view(l.src.slice(run, l.pos));
            if (l.atEnd()) return l.fail(start, "Invalid or unexpected token", .{});
            const c = l.src.at(l.pos);
            if (c == quote) break;
            if (c != '\\') return l.fail(start, "Invalid or unexpected token", .{});
            l.pos += 1;
            if (!try l.escape(&b, tok, false)) return l.fail(l.pos, "Invalid escape sequence", .{});
        }
        l.pos += 1;
        tok.end = l.pos;
        tok.str = try b.finish();
    }

    /// The escape after a backslash. False when malformed.
    fn escape(l: *Lexer, b: *string.Builder, tok: *Token, in_template: bool) Error!bool {
        if (l.atEnd()) return false;
        const cp = l.src.codePoint(l.pos);
        l.pos += cp.len;
        switch (cp.cp) {
            'n' => try b.unit('\n'),
            't' => try b.unit('\t'),
            'r' => try b.unit('\r'),
            'b' => try b.unit(8),
            'v' => try b.unit(11),
            'f' => try b.unit(12),
            '\r' => if (l.peek(0) == '\n') {
                l.pos += 1;
            },
            '\n', 0x2028, 0x2029 => {},
            'x' => try b.unit(@intCast(l.hex(2) orelse return false)),
            'u' => try b.codePoint((try l.unicodeEscape()) orelse return false),
            '0'...'7' => {
                const d = l.peek(0);
                if (cp.cp == '0' and !(d >= '0' and d <= '9')) {
                    try b.unit(0);
                    return true;
                }
                if (in_template) return false;
                tok.octal = true;
                var x: u16 = @intCast(cp.cp - '0');
                const max: u32 = if (cp.cp <= '3') 2 else 1;
                for (0..max) |_| {
                    const e = l.peek(0);
                    if (e < '0' or e > '7' or l.atEnd()) break;
                    x = x * 8 + (e - '0');
                    l.pos += 1;
                }
                try b.unit(x);
            },
            '8', '9' => {
                if (in_template) return false;
                tok.octal = true;
                try b.unit(@intCast(cp.cp));
            },
            else => try b.codePoint(cp.cp),
        }
        return true;
    }

    /// The chunk after '`' or `}`, up to and including '`' or '${'.
    fn templateChunk(l: *Lexer, tok: *Token) Error!void {
        const start = l.pos;
        tok.t = .template;
        var cooked: string.Builder = .init(l.rt);
        defer cooked.deinit();
        var raw: string.Builder = .init(l.rt);
        defer raw.deinit();
        var valid = true;
        while (true) {
            if (l.atEnd()) return l.fail(start, "Unterminated template literal", .{});
            const c = l.src.at(l.pos);
            if (c == '`') {
                l.pos += 1;
                tok.tail = true;
                break;
            }
            if (c == '$' and l.peek(1) == '{') {
                l.pos += 2;
                break;
            }
            if (c == '\\') {
                const at = l.pos;
                l.pos += 1;
                var scratch: Token = .{};
                if (!try l.escape(&cooked, &scratch, true)) {
                    valid = false;
                    // Resume right after the backslash and its unit; the raw text is all
                    // that is left to collect.
                    l.pos = at + 1;
                    if (!l.atEnd()) l.pos += 1;
                }
                try rawText(&raw, l.src.slice(at, l.pos));
                continue;
            }
            l.pos += 1;
            if (c == '\r') {
                if (l.peek(0) == '\n') l.pos += 1;
                try cooked.unit('\n');
                try raw.unit('\n');
                continue;
            }
            try cooked.unit(c);
            try raw.unit(c);
        }
        tok.end = l.pos;
        tok.str = if (valid) try cooked.finish() else null;
        tok.raw = try raw.finish();
    }

    fn rawText(b: *string.Builder, v: View) Error!void {
        var i: usize = 0;
        while (i < v.len()) : (i += 1) {
            const c = v.at(i);
            if (c == '\r') {
                if (i + 1 < v.len() and v.at(i + 1) == '\n') i += 1;
                try b.unit('\n');
            } else try b.unit(c);
        }
    }

    /// Continue a template at the `}` token `tok`.
    pub fn rescanTemplate(l: *Lexer, tok: Token) Error!Token {
        l.pos = tok.start + 1;
        var out: Token = .{ .start = tok.start };
        try l.templateChunk(&out);
        return out;
    }

    /// Read a regular expression at the `/` or `/=` token `tok`.
    pub fn rescanRegExp(l: *Lexer, tok: Token) Error!Token {
        l.pos = tok.start + 1;
        var out: Token = .{ .t = .regexp, .start = tok.start, .nl_before = tok.nl_before };
        var in_class = false;
        while (true) : (l.pos += 1) {
            if (l.atEnd() or unicode.isLineTerminator(l.src.at(l.pos)))
                return l.fail(tok.start, "Invalid regular expression: missing /", .{});
            switch (l.src.at(l.pos)) {
                '[' => in_class = true,
                ']' => in_class = false,
                '/' => if (!in_class) break,
                '\\' => {
                    l.pos += 1;
                    if (l.atEnd() or unicode.isLineTerminator(l.src.at(l.pos)))
                        return l.fail(tok.start, "Invalid regular expression: missing /", .{});
                },
                else => {},
            }
        }
        out.str = try string.fromView(l.rt, l.src.slice(tok.start + 1, l.pos));
        l.pos += 1;
        const flags = l.pos;
        while (!l.atEnd()) {
            const c = l.src.codePoint(l.pos);
            if (c.cp == '\\') return l.fail(l.pos, "Invalid regular expression flags", .{});
            if (!unicode.isIdContinue(c.cp)) break;
            l.pos += c.len;
        }
        out.raw = try string.fromView(l.rt, l.src.slice(flags, l.pos));
        out.end = l.pos;
        return out;
    }
};

pub fn hexDigit(c: u21) ?u8 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}
