//! SQL text to tokens. Never allocates and never fails: a bad byte or an unterminated
//! literal is a token of kind `.bad`, which no grammar rule accepts.

const std = @import("std");

pub const Kind = enum {
    eof,
    bad,
    /// A bare word: keyword or name, decided by the parser.
    word,
    /// "x", `x` or [x]: always a name.
    quoted,
    string,
    blob,
    integer,
    float,
    /// ? ?NNN :name @name $name
    param,
    semi,
    comma,
    dot,
    lparen,
    rparen,
    star,
    plus,
    minus,
    slash,
    percent,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    concat,
    amp,
    pipe,
    tilde,
    shl,
    shr,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,

    pub fn text(t: Token, src: []const u8) []const u8 {
        return src[t.start..t.end];
    }
};

pub const Tokenizer = struct {
    src: []const u8,
    at: u32 = 0,

    pub fn next(t: *Tokenizer) Token {
        t.skipBlank();
        const start = t.at;
        if (start >= t.src.len) return .{ .kind = .eof, .start = start, .end = start };
        const kind = t.scan();
        return .{ .kind = kind, .start = start, .end = t.at };
    }

    fn peek(t: *const Tokenizer, ahead: u32) u8 {
        const i = @as(usize, t.at) + ahead;
        return if (i < t.src.len) t.src[i] else 0;
    }

    fn skipBlank(t: *Tokenizer) void {
        while (t.at < t.src.len) switch (t.src[t.at]) {
            ' ', '\t', '\n', '\r', 0x0c => t.at += 1,
            '-' => {
                if (t.peek(1) != '-') return;
                while (t.at < t.src.len and t.src[t.at] != '\n') t.at += 1;
            },
            '/' => {
                if (t.peek(1) != '*') return;
                // An unterminated comment runs to the end, as in SQLite.
                const close = std.mem.findPos(u8, t.src, t.at + 2, "*/");
                t.at = @intCast(if (close) |c| c + 2 else t.src.len);
            },
            else => return,
        };
    }

    fn scan(t: *Tokenizer) Kind {
        const c = t.src[t.at];
        t.at += 1;
        switch (c) {
            ';' => return .semi,
            ',' => return .comma,
            '(' => return .lparen,
            ')' => return .rparen,
            '*' => return .star,
            '+' => return .plus,
            '-' => return .minus,
            '/' => return .slash,
            '%' => return .percent,
            '&' => return .amp,
            '~' => return .tilde,
            '=' => {
                _ = t.accept('=');
                return .eq;
            },
            '!' => return if (t.accept('=')) .ne else .bad,
            '<' => return if (t.accept('=')) .le else if (t.accept('>')) .ne else if (t.accept('<')) .shl else .lt,
            '>' => return if (t.accept('=')) .ge else if (t.accept('>')) .shr else .gt,
            '|' => return if (t.accept('|')) .concat else .pipe,
            '\'' => return t.quotedBy('\'', .string),
            '"', '`' => return t.quotedBy(c, .quoted),
            '[' => {
                while (t.at < t.src.len) {
                    t.at += 1;
                    if (t.src[t.at - 1] == ']') return .quoted;
                }
                return .bad;
            },
            '.' => {
                if (!std.ascii.isDigit(t.peek(0))) return .dot;
                t.at -= 1;
                return t.number();
            },
            '0'...'9' => {
                t.at -= 1;
                return t.number();
            },
            '?' => {
                while (std.ascii.isDigit(t.peek(0))) t.at += 1;
                return .param;
            },
            ':', '@', '$' => {
                const from = t.at;
                while (isWordByte(t.peek(0))) t.at += 1;
                return if (t.at == from) .bad else .param;
            },
            'x', 'X' => {
                if (t.peek(0) == '\'') return t.blobLiteral();
                return t.word();
            },
            else => return if (isWordStart(c)) t.word() else .bad,
        }
    }

    fn accept(t: *Tokenizer, c: u8) bool {
        if (t.at < t.src.len and t.src[t.at] == c) {
            t.at += 1;
            return true;
        }
        return false;
    }

    fn word(t: *Tokenizer) Kind {
        while (t.at < t.src.len and isWordByte(t.src[t.at])) t.at += 1;
        return .word;
    }

    /// After the opening quote; a doubled quote stands for one.
    fn quotedBy(t: *Tokenizer, q: u8, kind: Kind) Kind {
        while (t.at < t.src.len) {
            t.at += 1;
            if (t.src[t.at - 1] == q and !t.accept(q)) return kind;
        }
        return .bad;
    }

    fn blobLiteral(t: *Tokenizer) Kind {
        t.at += 1;
        const from = t.at;
        while (std.ascii.isHex(t.peek(0))) t.at += 1;
        const even = (t.at - from) % 2 == 0;
        return if (t.accept('\'') and even) .blob else .bad;
    }

    fn number(t: *Tokenizer) Kind {
        var kind: Kind = .integer;
        if (t.peek(0) == '0' and (t.peek(1) | 0x20) == 'x' and std.ascii.isHex(t.peek(2))) {
            t.at += 2;
            while (std.ascii.isHex(t.peek(0))) t.at += 1;
        } else {
            while (std.ascii.isDigit(t.peek(0))) t.at += 1;
            if (t.accept('.')) {
                kind = .float;
                while (std.ascii.isDigit(t.peek(0))) t.at += 1;
            }
            if ((t.peek(0) | 0x20) == 'e') {
                const sign: u32 = @intFromBool(t.peek(1) == '+' or t.peek(1) == '-');
                if (std.ascii.isDigit(t.peek(1 + sign))) {
                    kind = .float;
                    t.at += 1 + sign;
                    while (std.ascii.isDigit(t.peek(0))) t.at += 1;
                }
            }
        }
        if (!isWordByte(t.peek(0))) return kind;
        // "12abc" is one bad token, not a number and an alias.
        while (isWordByte(t.peek(0))) t.at += 1;
        return .bad;
    }
};

fn isWordStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c >= 0x80;
}

fn isWordByte(c: u8) bool {
    return isWordStart(c) or std.ascii.isDigit(c) or c == '$';
}

test "tokens" {
    var t: Tokenizer = .{ .src = "SELECT a.\"b\"\"c\",'it''s' -- x\n<>0x1F 1.5e-3 .5 /* c */ x'0aFf' ?12 :n || 5e 'open" };
    const want = [_]Kind{ .word, .word, .dot, .quoted, .comma, .string, .ne, .integer, .float, .float, .blob, .param, .param, .concat, .bad, .bad, .eof };
    for (want) |k| try std.testing.expectEqual(k, t.next().kind);
}
