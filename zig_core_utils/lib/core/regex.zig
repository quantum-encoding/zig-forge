//! POSIX regular expressions with GNU's extensions: \w \W \s \S \b \B \< \> \` \',
//! and in basic syntax \+ \? \|. The longest of the leftmost matches is found.
//!
//! Without back-references the time is proportional to pattern times text: all
//! paths advance together, one character at a time. A pattern with back-references
//! has to try paths one after another; that is bounded by a step limit.

const std = @import("std");
const Dfa = @import("dfa.zig").Dfa;

pub const Syntax = enum {
    basic,
    extended,
    /// Emacs: + and ? are operators, groups and | take a backslash, no intervals.
    emacs,
    /// No operators: the pattern is the text to find.
    fixed,
};

/// What must surround a match.
pub const Wrap = enum {
    none,
    /// No word character right before or after, as grep -w.
    word,
    /// The match is the whole line, as grep -x.
    line,
};

pub const Options = struct {
    syntax: Syntax = .basic,
    icase: bool = false,
    /// ^ and $ also match around newlines, and "." and [^x] do not match one.
    newline: bool = false,
    /// What `newline` takes for a newline.
    eol: u8 = '\n',
    /// Extended syntax as sed has it: a repetition with nothing to repeat, or a
    /// brace that starts no interval, is an error.
    strict: bool = false,
    /// Characters are UTF-8 sequences; bytes that are not valid match nothing but
    /// themselves.
    utf8: bool = false,
    /// The text is many lines, and no match crosses from one to the next: the end of
    /// a line matches no part of a pattern, and \` and \' hold at its ends.
    confined: bool = false,
    wrap: Wrap = .none,
};

pub const CompileError = error{
    BadBracket,
    BadParen,
    BadParenClose,
    BadRepeat,
    BadBrace,
    BadInterval,
    TrailingBackslash,
    BadBackref,
    BadClass,
    BadRange,
    TooBig,
    OutOfMemory,
};

/// glibc's wording for a pattern that cannot be used.
pub fn message(e: CompileError) []const u8 {
    return switch (e) {
        error.BadBracket => "Unmatched [, [^, [:, [., or [=",
        error.BadParen => "Unmatched ( or \\(",
        error.BadParenClose => "Unmatched ) or \\)",
        error.BadRepeat => "Invalid preceding regular expression",
        error.BadBrace => "Unmatched \\{",
        error.BadInterval => "Invalid content of \\{\\}",
        error.TrailingBackslash => "Trailing backslash",
        error.BadBackref => "Invalid back reference",
        error.BadClass => "Invalid character class name",
        error.BadRange => "Invalid range end",
        error.TooBig => "Regular expression too big",
        error.OutOfMemory => "Memory exhausted",
    };
}

pub const Span = struct { start: usize, end: usize };

pub const Assert = enum(u8) { line_start, line_end, text_start, text_end, word_edge, not_word_edge, word_start, word_end, no_word_before, no_word_after };

pub const Inst = union(enum) {
    char: u32,
    any,
    set: u32,
    split: struct { a: u32, b: u32 },
    jump: u32,
    save: u32,
    assert: Assert,
    backref: u32,
    match,
};

const Range = struct { lo: u32, hi: u32 };
const Set = struct {
    bits: [4]u64 = @splat(0),
    ranges: []const Range = &.{},
    negated: bool = false,

    fn add(s: *Set, c: u8) void {
        s.bits[c >> 6] |= @as(u64, 1) << @intCast(c & 63);
    }
    fn has(s: *const Set, c: u32, o: Options) bool {
        if (s.negated and o.newline and c == o.eol) return false;
        return s.raw(c) != s.negated;
    }
    fn raw(s: *const Set, c: u32) bool {
        if (c < 256 and s.bits[c >> 6] >> @intCast(c & 63) & 1 != 0) return true;
        for (s.ranges) |r| if (c >= r.lo and c <= r.hi) return true;
        return false;
    }
};

const Node = union(enum) {
    empty,
    char: u32,
    any,
    set: u32,
    assert: Assert,
    backref: u32,
    group: struct { n: u32, sub: *Node },
    cat: []const *Node,
    alt: struct { a: *Node, b: *Node },
    repeat: struct { sub: *Node, min: u32, max: u32 },
};

const inf = std.math.maxInt(u32);
const max_program = 1 << 20;

/// Simple upper-case mapping for ASCII, Latin-1, Greek and Cyrillic letters.
pub fn upper(c: u32) u32 {
    return switch (c) {
        'a'...'z' => c - 32,
        0xe0...0xf6, 0xf8...0xfe => c - 32,
        0x3b1...0x3c1, 0x3c3...0x3c9 => c - 32,
        0x430...0x44f => c - 32,
        0x450...0x45f => c - 80,
        else => c,
    };
}
/// The reverse of `upper`.
pub fn lowerOf(c: u32) u32 {
    return switch (c) {
        'A'...'Z' => c + 32,
        0xc0...0xd6, 0xd8...0xde => c + 32,
        0x391...0x3a1, 0x3a3...0x3a9 => c + 32,
        0x410...0x42f => c + 32,
        0x400...0x40f => c + 80,
        else => c,
    };
}

pub fn isWord(c: u32) bool {
    return c == '_' or (c < 128 and std.ascii.isAlphanumeric(@intCast(c))) or
        (c >= 0xaa and c != 0xd7 and c != 0xf7 and (c < 0x2000 or c > 0x2bff) and c < 0x110000 and !(c >= 0xab and c <= 0xb4) and !(c >= 0xb6 and c <= 0xb9) and !(c >= 0xbb and c <= 0xbf));
}

/// How common a byte is in text and programs, roughly: rarer ones are better to
/// look for.
fn commonness(c: u8) u8 {
    return switch (c) {
        ' ', 'e' => 9,
        't', 'a', 'o', 'i', 'n', 's', 'r' => 8,
        'h', 'l', 'd', 'c', 'u', 'm' => 7,
        'f', 'p', 'g', '0', '1', '.', '\n', '/', '_' => 6,
        'w', 'y', 'b', 'v', '2'...'9', ',', '-', '=', ':', '"' => 5,
        'k', 'x', 'S', 'T', 'A', 'C', 'E', 'I', '(', ')' => 4,
        'A' + 1, 'D', 'F'...'H', 'J'...'R', 'U'...'Z' => 3,
        else => if (c < 128) 2 else 6,
    };
}

/// The first `needle`, which is not empty, in `text` from `from` on. Jumps from one
/// of its rarest byte to the next.
pub fn find(text: []const u8, from: usize, needle: []const u8) ?usize {
    var k: usize = 0;
    for (needle, 0..) |c, i| if (commonness(c) < commonness(needle[k])) {
        k = i;
    };
    var i = from;
    var misses: usize = 0;
    while (i + needle.len <= text.len) {
        const at = std.mem.indexOfScalarPos(u8, text, i + k, needle[k]) orelse return null;
        const start = at - k;
        if (start + needle.len > text.len) return null;
        if (std.mem.eql(u8, text[start..][0..needle.len], needle)) return start;
        i = start + 1;
        misses += 1;
        // The byte is common here after all, or the text is built to be slow.
        if (misses > 64 and misses * 8 > i - from) return std.mem.indexOfPos(u8, text, i, needle);
    }
    return null;
}

fn s8(c: u32) u8 {
    return if (c < 128) @intCast(c) else 0;
}

pub const Char = struct { c: u32, len: u3 };
/// Value given to a byte that is not part of a valid character: outside Unicode.
pub const invalid_base = 0x110000;

/// The character at `i`; one byte unless `utf8`.
pub fn decode(s: []const u8, i: usize, utf8: bool) Char {
    const b = s[i];
    if (!utf8 or b < 0x80) return .{ .c = b, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ .c = invalid_base + @as(u32, b), .len = 1 };
    if (i + n > s.len) return .{ .c = invalid_base + @as(u32, b), .len = 1 };
    const c = std.unicode.utf8Decode(s[i..][0..n]) catch return .{ .c = invalid_base + @as(u32, b), .len = 1 };
    return .{ .c = c, .len = n };
}

// ── Parsing ─────────────────────────────────────────────────────────────────

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    o: Options,
    i: usize = 0,
    depth: u32 = 0,
    groups: u32 = 0,
    /// Groups already closed, which a back-reference may name.
    closed: [1024]bool = @splat(false),
    refs: bool = false,
    sets: std.ArrayListUnmanaged(Set) = .empty,

    fn node(p: *Parser, n: Node) CompileError!*Node {
        const r = try p.a.create(Node);
        r.* = n;
        return r;
    }

    fn ere(p: *Parser) bool {
        return p.o.syntax == .extended;
    }

    fn at(p: *Parser, t: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], t);
    }

    fn atBar(p: *Parser) bool {
        return if (p.ere()) p.at("|") else p.at("\\|");
    }
    fn atClose(p: *Parser) bool {
        return if (p.ere()) p.depth > 0 and p.at(")") else p.at("\\)");
    }

    fn alternation(p: *Parser) CompileError!*Node {
        const before = p.closed;
        var l = try p.sequence();
        if (!p.atBar()) return l;
        var after = p.closed;
        while (p.atBar()) {
            p.i += if (p.ere()) 1 else 2;
            // A group in one alternative means nothing in another.
            p.closed = before;
            const r = try p.sequence();
            for (&after, p.closed) |*x, y| x.* = x.* or y;
            l = try p.node(.{ .alt = .{ .a = l, .b = r } });
        }
        p.closed = after;
        return l;
    }

    /// Any of these, as a balanced tree so that many do not nest deeply.
    fn anyOf(p: *Parser, list: []const *Node) CompileError!*Node {
        if (list.len == 0) return p.newSet(.{});
        if (list.len == 1) return list[0];
        const h = list.len / 2;
        return p.node(.{ .alt = .{ .a = try p.anyOf(list[0..h]), .b = try p.anyOf(list[h..]) } });
    }

    /// Any of these texts. Common beginnings are shared, so that thousands of words
    /// leave few paths to follow.
    fn anyText(p: *Parser, patterns: []const []const u8) CompileError!*Node {
        const list = try p.a.dupe([]const u8, patterns);
        std.mem.sort([]const u8, list, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        return p.texts(list, 0, 0);
    }

    fn chars(p: *Parser, s: []const u8, all: *std.ArrayListUnmanaged(*Node)) CompileError!void {
        var i: usize = 0;
        while (i < s.len) {
            const ch = decode(s, i, p.o.utf8);
            try all.append(p.a, try p.node(.{ .char = ch.c }));
            i += ch.len;
        }
    }

    /// `list` is sorted and its texts agree up to `from`.
    fn texts(p: *Parser, list: []const []const u8, from: usize, depth: usize) CompileError!*Node {
        if (list.len == 0) return p.newSet(.{});
        // What the first and the last agree on, all do.
        const a = list[0];
        const b = list[list.len - 1];
        var end = from;
        while (end < a.len and end < b.len) {
            const x = decode(a, end, p.o.utf8);
            const y = decode(b, end, p.o.utf8);
            if (x.c != y.c) break;
            end += x.len;
        }
        var all: std.ArrayListUnmanaged(*Node) = .empty;
        try p.chars(a[from..end], &all);
        var rest = list;
        const ends = a.len == end;
        while (rest.len > 0 and rest[0].len == end) rest = rest[1..];
        if (rest.len > 0) {
            var branches: std.ArrayListUnmanaged(*Node) = .empty;
            if (ends) try branches.append(p.a, try p.node(.empty));
            while (rest.len > 0) {
                const c = decode(rest[0], end, p.o.utf8).c;
                var n: usize = 1;
                while (n < rest.len and decode(rest[n], end, p.o.utf8).c == c) n += 1;
                if (depth < 200) {
                    try branches.append(p.a, try p.texts(rest[0..n], end, depth + 1));
                } else for (rest[0..n]) |s| {
                    var one: std.ArrayListUnmanaged(*Node) = .empty;
                    try p.chars(s[end..], &one);
                    try branches.append(p.a, try p.node(.{ .cat = one.items }));
                }
                rest = rest[n..];
            }
            try all.append(p.a, try p.anyOf(branches.items));
        }
        if (all.items.len == 0) return p.node(.empty);
        if (all.items.len == 1) return all.items[0];
        return p.node(.{ .cat = all.items });
    }

    fn sequence(p: *Parser) CompileError!*Node {
        var list: std.ArrayListUnmanaged(*Node) = .empty;
        const begin = p.i;
        while (p.i < p.s.len and !p.atBar() and !p.atClose()) {
            var n = try p.atom(p.i == begin or (list.items.len > 0 and list.items[list.items.len - 1].* == .assert and
                list.items[list.items.len - 1].assert == .line_start and !p.ere()));
            // In basic syntax a star right after "^" is an ordinary star.
            const anchor = n.* == .assert and n.assert == .line_start and !p.ere();
            if (!anchor) while (try p.repeatOf(n)) |r| {
                if (p.o.strict and n.* == .assert and n.assert == .line_start) return error.BadRepeat;
                n = r;
            };
            try list.append(p.a, n);
        }
        if (list.items.len == 0) return p.node(.empty);
        if (list.items.len == 1) return list.items[0];
        return p.node(.{ .cat = list.items });
    }

    /// A repetition operator after `n`, or null.
    fn repeatOf(p: *Parser, n: *Node) CompileError!?*Node {
        if (p.i >= p.s.len) return null;
        const esc = p.s[p.i] == '\\' and p.i + 1 < p.s.len;
        const c = if (esc) p.s[p.i + 1] else p.s[p.i];
        const plus = switch (p.o.syntax) {
            .basic => esc,
            else => !esc,
        };
        if (c == '*' and !esc) {
            p.i += 1;
            return try p.node(.{ .repeat = .{ .sub = n, .min = 0, .max = inf } });
        }
        if ((c == '+' or c == '?') and plus) {
            p.i += if (esc) 2 else 1;
            return try p.node(.{ .repeat = .{ .sub = n, .min = @intFromBool(c == '+'), .max = if (c == '+') inf else 1 } });
        }
        const brace = switch (p.o.syntax) {
            .basic => esc,
            .extended => !esc,
            .emacs, .fixed => return null,
        };
        if (c != '{' or !brace) return null;
        const save = p.i;
        p.i += if (esc) 2 else 1;
        const min = p.number();
        var max = min;
        if (p.at(",")) {
            p.i += 1;
            max = p.number() orelse inf;
            if (min == null and max == null) max = inf;
        }
        const close: []const u8 = if (esc) "\\}" else "}";
        if (!p.at(close) or (min == null and max == null)) {
            // In extended syntax a brace that starts no interval is ordinary.
            if (!esc and p.o.strict) {
                return if (std.mem.indexOfScalarPos(u8, p.s, save, '}') == null) error.BadBrace else error.BadInterval;
            }
            if (!esc) {
                p.i = save;
                return null;
            }
            return if (p.i >= p.s.len) error.BadBrace else error.BadInterval;
        }
        p.i += close.len;
        const lo = min orelse 0;
        if (max.? != inf and lo > max.?) return error.BadInterval;
        if (lo > 32767 or (max.? != inf and max.? > 32767)) return error.TooBig;
        return try p.node(.{ .repeat = .{ .sub = n, .min = lo, .max = max.? } });
    }

    fn number(p: *Parser) ?u32 {
        const b = p.i;
        var v: u32 = 0;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (p.i += 1) v = @min(v *| 10 +| (p.s[p.i] - '0'), 99999);
        return if (p.i > b) v else null;
    }

    fn atom(p: *Parser, first: bool) CompileError!*Node {
        const ch = decode(p.s, p.i, p.o.utf8);
        const c = ch.c;
        p.i += ch.len;
        if (p.o.strict and p.ere() and std.mem.indexOfScalar(u8, "*+?{", s8(c)) != null) return error.BadRepeat;
        switch (c) {
            '\\' => return p.escape(),
            '[' => return p.bracket(),
            '.' => return p.node(.any),
            '^' => if (p.ere() or first) return p.node(.{ .assert = .line_start }),
            '$' => if (p.ere() or p.i == p.s.len or p.atBar() or p.at("\\)")) return p.node(.{ .assert = .line_end }),
            '*' => {
                // Nothing to repeat: literal in basic syntax, ignored in extended.
                if (p.ere() and first) return p.node(.empty);
            },
            '+', '?' => if (p.o.syntax != .basic and first) {
                if (p.ere()) return p.node(.empty);
            },
            '(' => if (p.ere()) return p.group(),
            // An interval with nothing before it applies to nothing.
            '{' => if (p.ere() and first) {
                p.i -= 1;
                if (try p.repeatOf(try p.node(.empty))) |_| return p.node(.empty);
                p.i += 1;
            },
            ')' => if (p.ere() and p.o.strict) return error.BadParenClose,
            else => {},
        }
        return p.node(.{ .char = c });
    }

    fn group(p: *Parser) CompileError!*Node {
        p.groups += 1;
        const n = p.groups;
        if (n >= 1024) return error.TooBig;
        p.depth += 1;
        if (p.depth > 500) return error.TooBig;
        const sub = try p.alternation();
        if (!p.atClose()) return error.BadParen;
        p.i += if (p.ere()) 1 else 2;
        p.depth -= 1;
        p.closed[n] = true;
        return p.node(.{ .group = .{ .n = n, .sub = sub } });
    }

    fn escape(p: *Parser) CompileError!*Node {
        if (p.i >= p.s.len) return error.TrailingBackslash;
        const ch = decode(p.s, p.i, p.o.utf8);
        p.i += ch.len;
        switch (ch.c) {
            '(' => if (!p.ere()) return p.group(),
            ')' => if (!p.ere()) return error.BadParenClose,
            '{' => if (p.o.syntax == .basic) return error.BadRepeat,
            '1'...'9' => {
                const n = ch.c - '0';
                if (!p.closed[n]) return error.BadBackref;
                p.refs = true;
                return p.node(.{ .backref = n });
            },
            'w', 'W', 's', 'S' => {
                var set: Set = .{ .negated = ch.c == 'W' or ch.c == 'S' };
                if (ch.c == 'w' or ch.c == 'W') {
                    for (0..128) |x| if (isWord(@intCast(x))) set.add(@intCast(x));
                    if (p.o.utf8) set.ranges = &wide_word;
                } else for ([_]u8{ ' ', '\t', '\n', 11, 12, '\r' }) |x| set.add(x);
                return p.newSet(set);
            },
            'b' => return p.node(.{ .assert = .word_edge }),
            'B' => return p.node(.{ .assert = .not_word_edge }),
            '<' => return p.node(.{ .assert = .word_start }),
            '>' => return p.node(.{ .assert = .word_end }),
            '`' => return p.node(.{ .assert = if (p.o.confined) .line_start else .text_start }),
            '\'' => return p.node(.{ .assert = if (p.o.confined) .line_end else .text_end }),
            else => {},
        }
        return p.node(.{ .char = ch.c });
    }

    const wide_word = [_]Range{ .{ .lo = 0xaa, .hi = 0xaa }, .{ .lo = 0xb5, .hi = 0xb5 }, .{ .lo = 0xba, .hi = 0xba }, .{ .lo = 0xc0, .hi = 0xd6 }, .{ .lo = 0xd8, .hi = 0xf6 }, .{ .lo = 0xf8, .hi = 0x1fff }, .{ .lo = 0x2c00, .hi = 0x10ffff } };

    fn newSet(p: *Parser, s: Set) CompileError!*Node {
        try p.sets.append(p.a, s);
        return p.node(.{ .set = @intCast(p.sets.items.len - 1) });
    }

    fn addRange(p: *Parser, set: *Set, ranges: *std.ArrayListUnmanaged(Range), lo: u32, hi: u32) CompileError!void {
        var c = lo;
        while (c <= hi and c < 256) : (c += 1) {
            if (c < 128 or !p.o.utf8) set.add(@intCast(c));
            if (p.o.icase and c < 128) {
                set.add(@intCast(upper(c)));
                set.add(@intCast(lowerOf(c)));
            }
        }
        if (hi >= 128 and p.o.utf8) {
            try ranges.append(p.a, .{ .lo = @max(lo, 128), .hi = hi });
            if (p.o.icase and hi - lo < 0x500) {
                c = @max(lo, 128);
                while (c <= hi) : (c += 1) for ([_]u32{ upper(c), lowerOf(c) }) |x| if (x != c)
                    try ranges.append(p.a, .{ .lo = x, .hi = x });
            }
        }
    }

    fn bracket(p: *Parser) CompileError!*Node {
        var set: Set = .{};
        var ranges: std.ArrayListUnmanaged(Range) = .empty;
        if (p.at("^")) {
            set.negated = true;
            p.i += 1;
        }
        var first = true;
        while (true) : (first = false) {
            if (p.i >= p.s.len) return error.BadBracket;
            if (p.s[p.i] == ']' and !first) {
                p.i += 1;
                break;
            }
            if (p.at("[:")) {
                const e = std.mem.indexOfPos(u8, p.s, p.i + 2, ":]") orelse return error.BadBracket;
                try p.class(&set, &ranges, p.s[p.i + 2 .. e]);
                p.i = e + 2;
                continue;
            }
            const lo = try p.element();
            var hi = lo;
            if (p.at("-") and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
                p.i += 1;
                hi = try p.element();
                if (hi < lo) return error.BadRange;
            }
            try p.addRange(&set, &ranges, lo, hi);
        }
        set.ranges = ranges.items;
        return p.newSet(set);
    }

    /// One end of a range: a character, "[.x.]" or "[=x=]".
    fn element(p: *Parser) CompileError!u32 {
        inline for (.{ ".", "=" }) |k| if (p.at("[" ++ k)) {
            const e = std.mem.indexOfPos(u8, p.s, p.i + 2, k ++ "]") orelse return error.BadBracket;
            if (e == p.i + 2) return error.BadBracket;
            const c = decode(p.s, p.i + 2, p.o.utf8);
            if (p.i + 2 + c.len != e) return error.BadRange;
            p.i = e + 2;
            return c.c;
        };
        const c = decode(p.s, p.i, p.o.utf8);
        p.i += c.len;
        return c.c;
    }

    fn class(p: *Parser, set: *Set, ranges: *std.ArrayListUnmanaged(Range), name: []const u8) CompileError!void {
        const A = std.ascii;
        const K = enum { alpha, digit, alnum, upper, lower, space, blank, punct, print, graph, cntrl, xdigit };
        const k = std.meta.stringToEnum(K, name) orelse return error.BadClass;
        for (0..128) |x| {
            const c: u8 = @intCast(x);
            if (switch (k) {
                .alpha => A.isAlphabetic(c),
                .digit => A.isDigit(c),
                .alnum => A.isAlphanumeric(c),
                .upper => A.isUpper(c) or (p.o.icase and A.isLower(c)),
                .lower => A.isLower(c) or (p.o.icase and A.isUpper(c)),
                .space => A.isWhitespace(c),
                .blank => c == ' ' or c == '\t',
                .punct => A.isPrint(c) and c != ' ' and !A.isAlphanumeric(c),
                .print => A.isPrint(c),
                .graph => A.isPrint(c) and c != ' ',
                .cntrl => A.isControl(c),
                .xdigit => A.isHex(c),
            }) set.add(c);
        }
        if (!p.o.utf8) return;
        // Beyond ASCII: letters by block, everything visible for print and graph.
        switch (k) {
            .alpha, .alnum => try ranges.appendSlice(p.a, &wide_word),
            .print, .graph => try ranges.append(p.a, .{ .lo = 0xa0, .hi = 0x10ffff }),
            .upper, .lower => for ([_]Range{ .{ .lo = 0xc0, .hi = 0xfe }, .{ .lo = 0x391, .hi = 0x3c9 }, .{ .lo = 0x400, .hi = 0x45f } }) |r| {
                var c = r.lo;
                while (c <= r.hi) : (c += 1) {
                    const is_upper = lowerOf(c) != c;
                    const is_lower = upper(c) != c;
                    if ((k == .upper and is_upper) or (k == .lower and is_lower) or (p.o.icase and (is_upper or is_lower)))
                        try ranges.append(p.a, .{ .lo = c, .hi = c });
                }
            },
            .punct => try ranges.append(p.a, .{ .lo = 0x2010, .hi = 0x205e }),
            else => {},
        }
    }
};

// ── The compiled form ───────────────────────────────────────────────────────

pub const Regex = struct {
    prog: []const Inst,
    sets: []const Set,
    o: Options,
    /// Number of parenthesised groups.
    groups: u32,
    has_backref: bool,
    /// The whole pattern when it is plain text, for a direct search.
    literal: ?[]const u8 = null,
    /// Text that every match contains, when that is known.
    must: ?[]const u8 = null,
    /// Bytes a match can start with, when that is known.
    first: ?[256]bool = null,
    a: std.mem.Allocator,
    work: Work = .{},
    dfa: Dfa,
    /// Set when a pattern with back-references needed too many steps for some text,
    /// so that "no match" may be wrong. Programs should say so.
    gave_up: bool = false,

    const Thread = struct { pc: u32, caps: u32 };
    const List = struct { t: []Thread = &.{}, n: usize = 0 };
    /// Scratch memory, kept between searches.
    const Work = struct {
        now: List = .{},
        next: List = .{},
        /// Step at which each instruction was last added.
        mark: []u64 = &.{},
        step: u64 = 0,
        caps: []usize = &.{},
        free: []u32 = &.{},
        free_n: usize = 0,
        stack: std.ArrayListUnmanaged(Frame) = .empty,
        seen: []usize = &.{},
        // For patterns with back-references.
        back: std.ArrayListUnmanaged(Back) = .empty,
        trail: std.ArrayListUnmanaged(Undo) = .empty,
        groups: []usize = &.{},
        best: []usize = &.{},
    };
    const Back = struct { pc: u32, i: usize, trail: usize };
    const Undo = struct { slot: u32, old: usize, seen: bool };
    const Frame = union(enum) { visit: u32, restore: struct { slot: u32, old: usize } };

    /// Compile a pattern. Memory comes from `a` and lives as long as it does.
    pub fn compile(a: std.mem.Allocator, pattern: []const u8, o: Options) CompileError!Regex {
        return compileAny(a, &.{pattern}, o);
    }

    /// Compile several patterns into one that matches where any of them does. With
    /// more than one, groups cannot be told apart and back-references are an error.
    pub fn compileAny(a: std.mem.Allocator, patterns: []const []const u8, o: Options) CompileError!Regex {
        var p: Parser = .{ .a = a, .s = "", .o = o };
        const parts = try a.alloc(*Node, patterns.len);
        const root = if (o.syntax == .fixed) try p.anyText(patterns) else root: {
            for (patterns, parts) |s, *n| {
                p.s = s;
                p.i = 0;
                n.* = try p.alternation();
                if (p.i < p.s.len) return error.BadParenClose;
                if (p.refs and patterns.len > 1) return error.BadBackref;
            }
            break :root try p.anyOf(parts);
        };
        var c: Coder = .{ .a = a, .o = o };
        try c.emit(.{ .save = 0 });
        switch (o.wrap) {
            .none => try c.gen(root),
            .word => {
                try c.emit(.{ .assert = .no_word_before });
                try c.gen(root);
                try c.emit(.{ .assert = .no_word_after });
            },
            .line => {
                try c.emit(.{ .assert = .line_start });
                try c.gen(root);
                try c.emit(.{ .assert = .line_end });
            },
        }
        try c.emit(.{ .save = 1 });
        try c.emit(.match);
        var r: Regex = .{
            .prog = c.prog.items,
            .sets = p.sets.items,
            .o = o,
            .groups = p.groups,
            .has_backref = p.refs,
            .a = a,
            .dfa = .init(a),
        };
        r.literal = if (o.wrap == .none) try literalOf(a, root, o) else null;
        r.must = r.literal orelse try mustOf(a, root, o);
        r.first = r.firstBytes();
        return r;
    }

    fn literalOf(a: std.mem.Allocator, n: *const Node, o: Options) CompileError!?[]const u8 {
        if (o.icase) return null;
        var b: std.ArrayListUnmanaged(u8) = .empty;
        const one = [1]*const Node{n};
        const list: []const *const Node = if (n.* == .cat) @ptrCast(n.cat) else &one;
        for (list) |x| {
            if (x.* != .char) return null;
            if (x.char >= invalid_base) {
                try b.append(a, @intCast(x.char - invalid_base));
            } else if (!o.utf8) {
                try b.append(a, @intCast(x.char));
            } else {
                var t: [4]u8 = undefined;
                const k = std.unicode.utf8Encode(@intCast(x.char), &t) catch return null;
                try b.appendSlice(a, t[0..k]);
            }
        }
        // In UTF-8 a search for a stray byte must not hit the middle of a character.
        if (o.utf8 and !std.unicode.utf8ValidateSlice(b.items)) return null;
        return if (b.items.len > 0) b.items else null;
    }

    /// Which bytes can begin a match, by following the program to its first
    /// characters. Null when an empty match or a back-reference is reachable.
    fn firstBytes(r: *Regex) ?[256]bool {
        var out: [256]bool = @splat(false);
        const seen = r.a.alloc(bool, r.prog.len) catch return null;
        @memset(seen, false);
        var todo: std.ArrayListUnmanaged(u32) = .empty;
        todo.append(r.a, 0) catch return null;
        while (todo.pop()) |pc| {
            if (seen[pc]) continue;
            seen[pc] = true;
            switch (r.prog[pc]) {
                .match, .backref => return null,
                .jump => |x| todo.append(r.a, x) catch return null,
                .save, .assert => todo.append(r.a, pc + 1) catch return null,
                .split => |x| {
                    todo.append(r.a, x.a) catch return null;
                    todo.append(r.a, x.b) catch return null;
                },
                .any => @memset(&out, true),
                .char => |c| {
                    if (c < 128 or (!r.o.utf8 and c < 256)) {
                        out[c] = true;
                        if (r.o.icase) {
                            out[@intCast(upper(c) & 0xff)] = true;
                            out[@intCast(lowerOf(c) & 0xff)] = true;
                        }
                    } else for (128..256) |b| {
                        out[b] = true;
                    }
                },
                .set => |s| for (0..256) |b| {
                    if ((b >= 128 and r.o.utf8) or r.sets[s].has(@intCast(b), r.o)) out[b] = true;
                },
            }
        }
        if (r.o.confined) out[r.o.eol] = false;
        return out;
    }

    /// The longest text that every match has to contain, from the parts that stand
    /// one after the other.
    fn mustOf(a: std.mem.Allocator, n: *const Node, o: Options) CompileError!?[]const u8 {
        if (o.icase) return null;
        var best: []const u8 = "";
        var run: std.ArrayListUnmanaged(u8) = .empty;
        try gather(a, n, o, &run, &best);
        if (run.items.len > best.len) best = run.items;
        if (best.len == 0 or (o.utf8 and !std.unicode.utf8ValidateSlice(best))) return null;
        return best;
    }

    fn gather(a: std.mem.Allocator, n: *const Node, o: Options, run: *std.ArrayListUnmanaged(u8), best: *[]const u8) CompileError!void {
        switch (n.*) {
            .char => |c| {
                var t: [4]u8 = undefined;
                if (c >= invalid_base) {
                    t[0] = @intCast(c - invalid_base);
                    try run.append(a, t[0]);
                } else if (!o.utf8) {
                    try run.append(a, @intCast(c));
                } else {
                    const k = std.unicode.utf8Encode(@intCast(c), &t) catch return error.BadRange;
                    try run.appendSlice(a, t[0..k]);
                }
            },
            .cat => |l| for (l) |x| try gather(a, x, o, run, best),
            .group => |g| try gather(a, g.sub, o, run, best),
            .empty, .assert => {},
            .repeat => |r| {
                // At least one copy is there, but what is next to it is not known.
                try cut(a, run, best);
                if (r.min > 0) try gather(a, r.sub, o, run, best);
                try cut(a, run, best);
            },
            else => try cut(a, run, best),
        }
    }

    fn cut(a: std.mem.Allocator, run: *std.ArrayListUnmanaged(u8), best: *[]const u8) CompileError!void {
        if (run.items.len > best.len) best.* = try a.dupe(u8, run.items);
        run.clearRetainingCapacity();
    }

    /// Search `text` from `from` for the leftmost match and report its extent and
    /// that of its groups in `caps`: whole match first, null for groups that took
    /// no part. Text before `from` still counts for ^ and word edges.
    pub fn search(r: *Regex, text: []const u8, from: usize, caps: []?Span) bool {
        if (r.literal) |l| {
            const i = find(text, from, l) orelse return false;
            if (caps.len > 0) {
                @memset(caps, null);
                caps[0] = .{ .start = i, .end = i + l.len };
            }
            return true;
        }
        if (r.has_backref) return r.backtrack(text, from, caps, .anywhere);
        switch (r.dfa.find(r, text, from, caps.len == 0)) {
            .none => return false,
            .give_up => return r.simulate(text, from, caps, .anywhere),
            .found => |m| {
                if (caps.len == 0) return true;
                // Only the general matcher knows where the groups are.
                if (caps.len > 1 and r.groups > 0) return r.simulate(text, m.start, caps, .here);
                @memset(caps, null);
                caps[0] = m;
                return true;
            },
        }
    }

    /// Whether the pattern matches somewhere.
    pub fn matches(r: *Regex, text: []const u8) bool {
        return r.search(text, 0, &.{});
    }

    /// Whether a match begins exactly at `at`; its extent and that of its groups, as
    /// `search` gives them. The rest of the text may go on after it.
    pub fn matchAt(r: *Regex, text: []const u8, at: usize, caps: []?Span) bool {
        if (r.has_backref) return r.backtrack(text, at, caps, .here);
        return r.simulate(text, at, caps, .here);
    }

    /// Where some match in `text` ends, found without looking for its start: enough
    /// to tell which line it is in.
    pub fn firstEnd(r: *Regex, text: []const u8, from: usize) ?usize {
        if (r.literal) |l| return (find(text, from, l) orelse return null) + l.len;
        if (!r.has_backref) switch (r.dfa.find(r, text, from, true)) {
            .none => return null,
            .found => |m| return m.end,
            .give_up => {},
        };
        var one: [1]?Span = undefined;
        return if (r.search(text, from, &one)) one[0].?.end else null;
    }

    /// Whether the pattern matches the whole of `text`.
    pub fn matchesAll(r: *Regex, text: []const u8) bool {
        if (r.literal) |l| return std.mem.eql(u8, l, text);
        if (r.has_backref) return r.backtrack(text, 0, &.{}, .whole);
        return r.simulate(text, 0, &.{}, .whole);
    }

    fn holds(r: *const Regex, k: Assert, text: []const u8, i: usize) bool {
        switch (k) {
            .text_start => return i == 0,
            .text_end => return i == text.len,
            .line_start => return i == 0 or (r.o.newline and text[i - 1] == r.o.eol),
            .line_end => return i == text.len or (r.o.newline and text[i] == r.o.eol),
            else => {},
        }
        const before = i > 0 and r.wordBefore(text, i);
        const after = i < text.len and isWord(r.wordChar(text, i));
        return switch (k) {
            .no_word_before => !before,
            .no_word_after => !after,
            .word_edge => before != after,
            .not_word_edge => before == after,
            .word_start => !before and after,
            .word_end => before and !after,
            else => unreachable,
        };
    }

    fn wordChar(r: *const Regex, text: []const u8, i: usize) u32 {
        const c = decode(text, i, r.o.utf8).c;
        return if (!r.o.utf8 and c >= 128) ' ' else c;
    }

    pub fn wordBefore(r: *const Regex, text: []const u8, i: usize) bool {
        var b = i - 1;
        if (r.o.utf8) {
            while (b > 0 and i - b < 4 and text[b] & 0xc0 == 0x80) b -= 1;
            // Stray bytes are not part of a word.
            if (b + decode(text, b, true).len != i) return false;
        }
        return isWord(r.wordChar(text, b));
    }

    pub fn takes(r: *const Regex, in: Inst, c: u32) bool {
        return switch (in) {
            .char => |x| x == c or (r.o.icase and upper(x) == upper(c)),
            .any => c < invalid_base and !((r.o.newline or r.o.confined) and c == r.o.eol),
            .set => |s| c < invalid_base and !(r.o.confined and c == r.o.eol) and r.sets[s].has(c, r.o),
            else => false,
        };
    }

    // ── All paths at once ───────────────────────────────────────────────────

    fn prepare(r: *Regex, slots: usize) bool {
        const w = &r.work;
        const n = r.prog.len;
        if (w.mark.len == n and w.caps.len >= slots * (2 * n + 2)) return true;
        w.now.t = r.a.alloc(Thread, n) catch return false;
        w.next.t = r.a.alloc(Thread, n) catch return false;
        w.mark = r.a.alloc(u64, n) catch return false;
        @memset(w.mark, 0);
        w.step = 0;
        w.caps = r.a.alloc(usize, slots * (2 * n + 2)) catch return false;
        w.free = r.a.alloc(u32, 2 * n + 2) catch return false;
        return true;
    }

    const none = std.math.maxInt(usize);

    /// Where a match may lie: anywhere from the start position on, only beginning
    /// there, or only taking all of the text.
    const Where = enum { anywhere, here, whole };

    fn simulate(r: *Regex, text: []const u8, from: usize, caps: []?Span, where: Where) bool {
        const whole = where == .whole;
        // Extents cost time for every path, so only as many are kept as asked for.
        const slots: usize = @min(caps.len, r.groups + 1) * 2;
        if (!r.prepare(slots)) return false;
        const w = &r.work;
        w.now.n = 0;
        w.next.n = 0;
        for (w.free, 0..) |*f, i| f.* = @intCast(i);
        w.free_n = w.free.len;
        const best = w.free[w.free_n - 1];
        w.free_n -= 1;
        const cur = w.free[w.free_n - 1];
        w.free_n -= 1;
        var found = false;
        var i = from;
        while (true) {
            // Start a new path here unless a match has begun further left.
            if (!found and (where == .anywhere or i == from)) {
                if (w.now.n == 0) if (r.first) |*f| if (where == .anywhere) {
                    while (i < text.len and !f[text[i]]) i += 1;
                    if (i == text.len) break;
                };
                if (w.now.n == 0) w.step += 1;
                const c = w.caps[cur * slots ..][0..slots];
                @memset(c, none);
                r.add(&w.now, 0, cur, text, i, slots);
            }
            if (w.now.n == 0) {
                // No path could start here: try the next position.
                if (found or where != .anywhere or i >= text.len) break;
                i += decode(text, i, r.o.utf8).len;
                continue;
            }
            const ch: ?Char = if (i < text.len) decode(text, i, r.o.utf8) else null;
            w.step += 1;
            w.next.n = 0;
            for (w.now.t[0..w.now.n]) |t| {
                const in = r.prog[t.pc];
                if (in == .match) {
                    // A later position is a longer match; at one position the
                    // first path in order of preference counts.
                    if (!whole or i == text.len) {
                        if (caps.len == 0) return true;
                        const old = w.caps[best * slots ..][0..slots];
                        const new = w.caps[t.caps * slots ..][0..slots];
                        if (!found or new[0] < old[0] or (new[0] == old[0] and i > old[1])) @memcpy(old, new);
                        found = true;
                    }
                } else if (ch) |c| if (r.takes(in, c.c)) {
                    const src = w.caps[t.caps * slots ..][0..slots];
                    if (!found or slots == 0 or src[0] <= w.caps[best * slots]) {
                        @memcpy(w.caps[cur * slots ..][0..slots], src);
                        r.add(&w.next, t.pc + 1, cur, text, i + c.len, slots);
                    }
                };
                w.free[w.free_n] = t.caps;
                w.free_n += 1;
            }
            const x = w.now;
            w.now = w.next;
            w.next = x;
            i += if (ch) |c| c.len else break;
        }
        if (!found) return false;
        const b = w.caps[best * slots ..][0..slots];
        @memset(caps, null);
        for (caps[0 .. slots / 2], 0..) |*c, k| {
            if (b[k * 2] != none and b[k * 2 + 1] != none) c.* = .{ .start = b[k * 2], .end = b[k * 2 + 1] };
        }
        return true;
    }

    /// Follow instructions that take no character and add those that do, in order
    /// of preference. `cur` holds the extents so far and is left as it was.
    fn add(r: *Regex, l: *List, pc0: u32, cur: u32, text: []const u8, i: usize, slots: usize) void {
        const w = &r.work;
        const c = w.caps[cur * slots ..][0..slots];
        w.stack.clearRetainingCapacity();
        w.stack.append(r.a, .{ .visit = pc0 }) catch return;
        while (w.stack.pop()) |f| switch (f) {
            .restore => |x| c[x.slot] = x.old,
            .visit => |pc| {
                if (w.mark[pc] == w.step) continue;
                w.mark[pc] = w.step;
                switch (r.prog[pc]) {
                    .jump => |x| w.stack.append(r.a, .{ .visit = x }) catch return,
                    .split => |x| {
                        w.stack.append(r.a, .{ .visit = x.b }) catch return;
                        w.stack.append(r.a, .{ .visit = x.a }) catch return;
                    },
                    .save => |s| {
                        if (s < slots) {
                            w.stack.append(r.a, .{ .restore = .{ .slot = s, .old = c[s] } }) catch return;
                            c[s] = i;
                        }
                        w.stack.append(r.a, .{ .visit = pc + 1 }) catch return;
                    },
                    .assert => |k| if (r.holds(k, text, i)) {
                        w.stack.append(r.a, .{ .visit = pc + 1 }) catch return;
                    },
                    else => {
                        w.free_n -= 1;
                        const id = w.free[w.free_n];
                        @memcpy(w.caps[id * slots ..][0..slots], c);
                        l.t[l.n] = .{ .pc = pc, .caps = id };
                        l.n += 1;
                    },
                }
            },
        };
    }

    // ── One path at a time, for back-references ─────────────────────────────

    const max_steps = 20_000_000;

    const Try = struct {
        r: *Regex,
        text: []const u8,
        whole: bool,
        /// Any match will do; its extent does not matter.
        exists: bool,
        caps: []usize,
        best: []usize,
        found: bool = false,
        steps: usize = 0,

        fn run(t: *Try, start: usize) bool {
            const r = t.r;
            const back = &r.work.back;
            const trail = &r.work.trail;
            back.clearRetainingCapacity();
            trail.clearRetainingCapacity();
            @memset(t.caps, none);
            @memset(r.work.seen, none);
            back.append(r.a, .{ .pc = 0, .i = start, .trail = 0 }) catch return false;
            while (back.pop()) |b| {
                while (trail.items.len > b.trail) {
                    const x = trail.pop().?;
                    if (x.seen) r.work.seen[x.slot] = x.old else t.caps[x.slot] = x.old;
                }
                var pc = b.pc;
                var i = b.i;
                while (true) {
                    t.steps += 1;
                    if (t.steps > max_steps) return t.found;
                    switch (r.prog[pc]) {
                        .match => {
                            if (!t.whole or i == t.text.len) {
                                if (!t.found or i > t.best[1]) @memcpy(t.best, t.caps);
                                t.found = true;
                                if (t.exists or i == t.text.len) return true;
                            }
                            break;
                        },
                        .jump => |x| pc = x,
                        .split => |x| {
                            // Going round a loop without having moved gets nowhere.
                            if (r.work.seen[pc] == i) break;
                            trail.append(r.a, .{ .slot = pc, .old = r.work.seen[pc], .seen = true }) catch return false;
                            r.work.seen[pc] = i;
                            back.append(r.a, .{ .pc = x.b, .i = i, .trail = trail.items.len }) catch return false;
                            pc = x.a;
                        },
                        .save => |s| {
                            trail.append(r.a, .{ .slot = s, .old = t.caps[s], .seen = false }) catch return false;
                            t.caps[s] = i;
                            pc += 1;
                        },
                        .assert => |k| {
                            if (!r.holds(k, t.text, i)) break;
                            pc += 1;
                        },
                        .backref => |g| {
                            const s = t.caps[g * 2];
                            const e = t.caps[g * 2 + 1];
                            if (s == none or e == none) break;
                            const len = e - s;
                            if (i + len > t.text.len) break;
                            const same = if (r.o.icase) std.ascii.eqlIgnoreCase(t.text[s..e], t.text[i..][0..len]) else std.mem.eql(u8, t.text[s..e], t.text[i..][0..len]);
                            if (!same) break;
                            i += len;
                            pc += 1;
                        },
                        else => |in| {
                            if (i >= t.text.len) break;
                            const c = decode(t.text, i, r.o.utf8);
                            if (!r.takes(in, c.c)) break;
                            i += c.len;
                            pc += 1;
                        },
                    }
                }
            }
            return t.found;
        }
    };

    fn backtrack(r: *Regex, text: []const u8, from: usize, caps: []?Span, where: Where) bool {
        const whole = where == .whole;
        const w = &r.work;
        if (w.seen.len != r.prog.len) {
            w.seen = r.a.alloc(usize, r.prog.len) catch return false;
            w.groups = r.a.alloc(usize, (r.groups + 1) * 2) catch return false;
            w.best = r.a.alloc(usize, (r.groups + 1) * 2) catch return false;
        }
        var t: Try = .{ .r = r, .text = text, .whole = whole, .exists = caps.len == 0 and !whole, .caps = w.groups, .best = w.best };
        var i = from;
        while (true) {
            if (r.first) |*f| if (where == .anywhere) {
                while (i < text.len and !f[text[i]]) i += 1;
                if (i == text.len) return false;
            };
            if (t.run(i)) break;
            if (t.steps > max_steps) r.gave_up = true;
            if (where != .anywhere or i >= text.len or r.gave_up and t.steps > max_steps) return false;
            i += decode(text, i, r.o.utf8).len;
        }
        @memset(caps, null);
        for (caps[0..@min(caps.len, r.groups + 1)], 0..) |*c, k| {
            if (t.best[k * 2] != none and t.best[k * 2 + 1] != none) c.* = .{ .start = t.best[k * 2], .end = t.best[k * 2 + 1] };
        }
        return true;
    }
};

const Coder = struct {
    a: std.mem.Allocator,
    o: Options,
    prog: std.ArrayListUnmanaged(Inst) = .empty,

    fn emit(c: *Coder, i: Inst) CompileError!void {
        if (c.prog.items.len >= max_program) return error.TooBig;
        try c.prog.append(c.a, i);
    }

    fn pc(c: *Coder) u32 {
        return @intCast(c.prog.items.len);
    }

    fn gen(c: *Coder, n: *const Node) CompileError!void {
        switch (n.*) {
            .empty => {},
            .char => |x| try c.emit(.{ .char = x }),
            .any => try c.emit(.any),
            .set => |x| try c.emit(.{ .set = x }),
            .assert => |x| try c.emit(.{ .assert = x }),
            .backref => |x| try c.emit(.{ .backref = x }),
            .group => |g| {
                try c.emit(.{ .save = g.n * 2 });
                try c.gen(g.sub);
                try c.emit(.{ .save = g.n * 2 + 1 });
            },
            .cat => |l| for (l) |x| try c.gen(x),
            .alt => |x| {
                const s = c.pc();
                try c.emit(.match);
                try c.gen(x.a);
                const j = c.pc();
                try c.emit(.match);
                c.prog.items[s] = .{ .split = .{ .a = s + 1, .b = c.pc() } };
                try c.gen(x.b);
                c.prog.items[j] = .{ .jump = c.pc() };
            },
            .repeat => |x| {
                for (0..x.min) |_| try c.gen(x.sub);
                if (x.max == inf) {
                    const s = c.pc();
                    try c.emit(.match);
                    try c.gen(x.sub);
                    try c.emit(.{ .jump = s });
                    c.prog.items[s] = .{ .split = .{ .a = s + 1, .b = c.pc() } };
                } else {
                    var skips: std.ArrayListUnmanaged(u32) = .empty;
                    for (x.min..x.max) |_| {
                        try skips.append(c.a, c.pc());
                        try c.emit(.match);
                        try c.gen(x.sub);
                    }
                    for (skips.items) |s| c.prog.items[s] = .{ .split = .{ .a = s + 1, .b = c.pc() } };
                }
            },
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const T = struct { []const u8, []const u8, Options, ?[]const Span };

fn sp(comptime s: usize, comptime e: usize) Span {
    return .{ .start = s, .end = e };
}

test "matches and groups" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const e: Options = .{ .syntax = .extended };
    const b: Options = .{};
    const u: Options = .{ .syntax = .extended, .utf8 = true };
    // Expected extents are from POSIX.1-2017 9.2-9.4 and from GNU sed 4.9 replacing
    // the match and each group with markers.
    for ([_]T{
        .{ "abc", "xabcy", b, &.{sp(1, 4)} },
        .{ "a*", "baaa", b, &.{sp(0, 0)} },
        .{ "a|ab|abc", "abcd", e, &.{sp(0, 3)} },
        .{ "\\(a\\|ab\\)\\(c\\|bcd\\)", "abcd", b, &.{ sp(0, 4), sp(0, 1), sp(1, 4) } },
        .{ "(a+)(b*)", "xaabbb", e, &.{ sp(1, 6), sp(1, 3), sp(3, 6) } },
        .{ "x{2,3}", "xxxx", e, &.{sp(0, 3)} },
        .{ "x\\{2\\}", "axx", b, &.{sp(1, 3)} },
        .{ "a{,2}b", "aaab", e, &.{sp(1, 4)} },
        .{ "a{x", "a{x", e, &.{sp(0, 3)} },
        .{ "*a", "*a", b, &.{sp(0, 2)} },
        .{ "^*a", "*a", b, &.{sp(0, 2)} },
        .{ "a^b$c", "a^b$c", b, &.{sp(0, 5)} },
        .{ "^a", "ba", b, null },
        .{ "a$", "ab", b, null },
        .{ "[[:digit:]]+", "ab123c", e, &.{sp(2, 5)} },
        .{ "[]a]+", "x]a]", e, &.{sp(1, 4)} },
        .{ "[^]a]", "]ab", e, &.{sp(2, 3)} },
        .{ "[a-c]x", "bx", b, &.{sp(0, 2)} },
        .{ "\\bfoo\\b", "a foo.", b, &.{sp(2, 5)} },
        .{ "\\<o", "foo o", b, &.{sp(4, 5)} },
        .{ "\\w\\+", "-ab_1-", b, &.{sp(1, 5)} },
        .{ "\\S+\\s", "ab c", e, &.{sp(0, 3)} },
        .{ "(a*)*", "b", e, &.{ sp(0, 0), null_span } },
        .{ "(a|b)*c", "abbc", e, &.{ sp(0, 4), sp(2, 3) } },
        .{ "\\(ab\\)\\1", "xabab", b, &.{ sp(1, 5), sp(1, 3) } },
        .{ "(a)(b)\\2\\1", "abba", e, &.{ sp(0, 4), sp(0, 1), sp(1, 2) } },
        .{ "\\(a*\\)b\\1", "aabaa", b, &.{ sp(0, 5), sp(0, 2) } },
        .{ "\\(.*\\)\\1", "abcabc", b, &.{ sp(0, 6), sp(0, 3) } },
        .{ "h.l", "h\xc3\xa9l", u, &.{sp(0, 4)} },
        .{ "h.l", "h\xc3\xa9l", e, null },
        .{ "[\xc3\xa0-\xc3\xbf]", "\xc3\xa9", u, &.{sp(0, 2)} },
        .{ "x.", "x\xff", u, null },
        .{ "HELLO", "say hello", .{ .icase = true }, &.{sp(4, 9)} },
        .{ "\xc3\x89", "\xc3\xa9", .{ .icase = true, .utf8 = true }, &.{sp(0, 2)} },
        .{ "a|", "b", e, &.{sp(0, 0)} },
        .{ "()", "b", e, &.{ sp(0, 0), sp(0, 0) } },
        .{ "a.c", "a\nc", b, &.{sp(0, 3)} },
        .{ "^b$", "a\nb\nc", .{ .newline = true }, &.{sp(2, 3)} },
        .{ "a.c", "a\nc", .{ .newline = true }, null },
        .{ "^b$", "a\x00b", .{ .newline = true, .eol = 0 }, &.{sp(2, 3)} },
        .{ "a.c", "a\nc", .{ .newline = true, .eol = 0 }, &.{sp(0, 3)} },
        .{ "a{,2}b|()", "aab", .{ .syntax = .extended, .strict = true }, &.{sp(0, 3)} },
        .{ ".*/a+\\(b\\|c\\)", "x/aac", .{ .syntax = .emacs }, &.{ sp(0, 5), sp(4, 5) } },
    }) |t| {
        errdefer std.debug.print("pattern {s} text {s}\n", .{ t[0], t[1] });
        var r = try Regex.compile(arena.allocator(), t[0], t[2]);
        var caps: [4]?Span = undefined;
        const hit = r.search(t[1], 0, &caps);
        try std.testing.expectEqual(t[3] != null, hit);
        try std.testing.expectEqual(hit, r.matches(t[1]));
        if (t[3]) |want| for (want, 0..) |x, i| {
            if (std.meta.eql(x, null_span)) continue;
            try std.testing.expectEqual(x, caps[i].?);
        };
    }
}
const null_span: Span = .{ .start = 9999, .end = 9999 };

test "the fast matcher agrees with the general one" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const rnd = prng.random();
    const atoms = [_][]const u8{ "a", "b", "ab", ".", "[ab]", "[^a]", "\\b", "\\B", "\\<", "\\>", "^", "$", "(a|bc)", "(a*b)", "(^b|c$)", "\\w", "\\W", "\\`", "\\'", "c" };
    const repeats = [_][]const u8{ "", "", "", "*", "+", "?", "{2}", "{1,3}", "|" };
    var tried: usize = 0;
    while (tried < 3000) : (tried += 1) {
        var pat: std.ArrayListUnmanaged(u8) = .empty;
        for (0..rnd.intRangeAtMost(usize, 1, 5)) |_| {
            try pat.appendSlice(a, atoms[rnd.uintLessThan(usize, atoms.len)]);
            try pat.appendSlice(a, repeats[rnd.uintLessThan(usize, repeats.len)]);
        }
        const o: Options = .{ .syntax = .extended, .newline = rnd.boolean(), .icase = rnd.boolean(), .utf8 = rnd.boolean() };
        var r = try Regex.compile(a, pat.items, o);
        for (0..12) |_| {
            var text: [14]u8 = undefined;
            const t = text[0..rnd.uintAtMost(usize, text.len)];
            for (t) |*c| c.* = "aaabbbcAB \n-\xc3\xa9"[rnd.uintLessThan(usize, 14)];
            const from = rnd.uintAtMost(usize, t.len);
            // A search starts between characters.
            if (o.utf8 and from < t.len and t[from] >= 0x80) continue;
            errdefer std.debug.print("pattern {s} text {any} from {d} {any}\n", .{ pat.items, t, from, o });
            var one: [4]?Span = undefined;
            var two: [4]?Span = undefined;
            const hit = r.simulate(t, from, &one, .anywhere);
            try std.testing.expectEqual(hit, r.search(t, from, &two));
            if (hit) try std.testing.expectEqualSlices(?Span, &one, &two);
            try std.testing.expectEqual(hit, r.search(t, from, &.{}));
            const h1 = r.search(t, from, two[0..1]);
            try std.testing.expectEqual(hit, h1);
            if (hit) try std.testing.expectEqual(one[0].?, two[0].?);
        }
    }
}

test "searching many lines at once finds the first line that matches" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(11);
    const rnd = prng.random();
    const atoms = [_][]const u8{ "a", "b", "ab", ".", "[^a]", "\\b", "^", "$", "(a|bc)", "\\s", "\\W", "\\`", "\\'", "[[:space:]]", "\xc3\xa9", "[\xc3\xa0-\xc3\xbf]", "" };
    const repeats = [_][]const u8{ "", "", "", "*", "+", "?", "{2}", "|" };
    for (0..3000) |_| {
        var list: [3][]const u8 = undefined;
        const n = rnd.intRangeAtMost(usize, 1, 3);
        for (list[0..n]) |*p| {
            var b: std.ArrayListUnmanaged(u8) = .empty;
            for (0..rnd.intRangeAtMost(usize, 1, 3)) |_| {
                try b.appendSlice(a, atoms[rnd.uintLessThan(usize, atoms.len)]);
                if (b.items.len > 0) try b.appendSlice(a, repeats[rnd.uintLessThan(usize, repeats.len)]);
            }
            p.* = b.items;
        }
        var o: Options = .{ .syntax = .extended, .icase = rnd.boolean(), .utf8 = rnd.boolean(), .wrap = rnd.enumValue(Wrap) };
        if (rnd.uintLessThan(u8, 4) == 0) o.syntax = .fixed;
        var whole = o;
        whole.newline = true;
        whole.confined = true;
        var r = try Regex.compileAny(a, list[0..n], whole);
        var one = try Regex.compileAny(a, list[0..n], o);
        var each: [3]Regex = undefined;
        for (list[0..n], each[0..n]) |p, *e| e.* = try Regex.compile(a, p, o);
        for (0..6) |_| {
            var text: [24]u8 = undefined;
            const t = text[0..rnd.uintAtMost(usize, text.len)];
            var i: usize = 0;
            while (i < t.len) : (i += 1) {
                t[i] = "aabbc \n\n-\xc3\xff"[rnd.uintLessThan(usize, 11)];
                if (t[i] == 0xc3 and i + 1 < t.len) {
                    t[i + 1] = 0xa9;
                    i += 1;
                }
            }
            errdefer std.debug.print("patterns {any} text {any} {any}\n", .{ list[0..n], t, o });
            var want: ?usize = null;
            var at: usize = 0;
            var it = std.mem.splitScalar(u8, t, '\n');
            while (it.next()) |l| {
                var any = false;
                for (each[0..n]) |*e| any = any or e.simulate(l, 0, &.{}, .anywhere);
                try std.testing.expectEqual(any, one.matches(l));
                if (any and one.must != null) try std.testing.expect(std.mem.indexOf(u8, l, one.must.?) != null);
                if (any and want == null) want = at;
                at += l.len + 1;
            }
            const end = r.firstEnd(t, 0);
            try std.testing.expectEqual(want != null, end != null);
            if (end) |e| try std.testing.expectEqual(want.?, if (std.mem.lastIndexOfScalar(u8, t[0..e], '\n')) |k| k + 1 else 0);
        }
    }
}

test "patterns that are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.BadBracket, Regex.compile(a, "[a", .{}));
    try std.testing.expectError(error.BadParen, Regex.compile(a, "\\(a", .{}));
    try std.testing.expectError(error.BadParenClose, Regex.compile(a, "a\\)", .{}));
    try std.testing.expectError(error.BadParen, Regex.compile(a, "(a", .{ .syntax = .extended }));
    try std.testing.expectError(error.BadBackref, Regex.compile(a, "a\\1", .{}));
    try std.testing.expectError(error.BadBackref, Regex.compile(a, "\\(a\\)\\|b\\1", .{}));
    try std.testing.expectError(error.BadClass, Regex.compile(a, "[[:bogus:]]", .{}));
    try std.testing.expectError(error.BadRange, Regex.compile(a, "[z-a]", .{}));
    try std.testing.expectError(error.BadBrace, Regex.compile(a, "a\\{1", .{}));
    try std.testing.expectError(error.BadInterval, Regex.compile(a, "a\\{2,1\\}", .{}));
    try std.testing.expectError(error.TrailingBackslash, Regex.compile(a, "a\\", .{}));
    // GNU sed 4.9 -E refuses these, where grep -E takes them.
    const strict: Options = .{ .syntax = .extended, .strict = true };
    for ([_][]const u8{ "*a", "a|*b", "(+a)", "^*", "{" }) |s| try std.testing.expectError(error.BadRepeat, Regex.compile(a, s, strict));
    for ([_][]const u8{ "a{", "a{x", "a{1,2" }) |s| try std.testing.expectError(error.BadBrace, Regex.compile(a, s, strict));
    try std.testing.expectError(error.BadInterval, Regex.compile(a, "a{1x}", strict));
    try std.testing.expectError(error.BadParenClose, Regex.compile(a, "a)", strict));
    try std.testing.expectError(error.TooBig, Regex.compile(a, "((a{1000}){1000}){1000}", .{ .syntax = .extended }));
}

test "whole-text matches, and patterns that make other matchers explode" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try Regex.compile(a, "a|ab", .{ .syntax = .extended });
    try std.testing.expect(r.matchesAll("ab"));
    try std.testing.expect(!r.matchesAll("abc"));
    const long = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    var s = try Regex.compile(a, "(a*)*b", .{ .syntax = .extended });
    try std.testing.expect(!s.matches(long));
    var t = try Regex.compile(a, "(a|aa)+$", .{ .syntax = .extended });
    try std.testing.expect(t.matches(long));
}
