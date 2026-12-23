//! Regular expressions with Perl's syntax and rules, for grep -P: the first way to
//! match counts, not the longest. Look-around, back-references, lazy and possessive
//! repetition need trying one way after another, so time can grow without bound; a
//! limit on steps and depth ends such a search, and `gave_up` says so.

const std = @import("std");
const regex = @import("regex.zig");
const Span = regex.Span;

pub const Options = struct { icase: bool = false, utf8: bool = false, wrap: regex.Wrap = .none };

/// What is wrong with a pattern, in words.
pub var problem: []const u8 = "";

const Set = struct {
    const Item = union(enum) { range: [2]u32, class: struct { c: u8, not: bool } };
    items: []const Item,
    not: bool,
};

const Assert = enum { start, end, end_or_newline, line_start, line_end, edge, not_edge };

const Node = struct {
    /// What comes after; null ends the pattern, or the part being tried.
    next: ?*Node = null,
    icase: bool = false,
    kind: union(enum) {
        char: u32,
        any: struct { newline: bool },
        set: *const Set,
        /// Any of these, each of which goes on to `next`.
        alt: []const ?*Node,
        save: u32,
        /// Repeats of one character, tried without recursion.
        many: struct { of: *Node, min: u32, max: u32, lazy: bool },
        /// Begins a loop; `loop` is where each round ends up.
        enter: *Node,
        loop: struct { body: ?*Node, id: u32, min: u32, max: u32, lazy: bool },
        look: struct { body: ?*Node, not: bool },
        behind: struct { body: ?*Node, not: bool, min: u32, max: u32 },
        atomic: ?*Node,
        /// The end of a part that is tried on its own.
        done,
        backref: u32,
        assert: Assert,
        /// \K: the match begins here.
        keep,
        nothing,
    },
};

const Bad = error{ Bad, OutOfMemory };
const inf = std.math.maxInt(u32);

const Flags = struct { i: bool = false, s: bool = false, m: bool = false, x: bool = false };

/// A piece of a pattern: its first node and the places that lead on from it.
const Piece = struct {
    first: ?*Node = null,
    last: ?*Node = null,
    /// How many characters it can take.
    min: u32 = 0,
    max: u32 = 0,
};

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,
    f: Flags,
    utf8: bool,
    groups: u32 = 0,
    loops: u32 = 0,
    depth: u32 = 0,
    names: std.ArrayListUnmanaged(struct { name: []const u8, n: u32 }) = .empty,
    highest_ref: u32 = 0,

    fn bad(_: *Parser, why: []const u8) Bad {
        problem = why;
        return error.Bad;
    }

    fn node(p: *Parser, k: @FieldType(Node, "kind")) Bad!*Node {
        const n = try p.a.create(Node);
        n.* = .{ .kind = k, .icase = p.f.i };
        return n;
    }

    fn one(p: *Parser, k: @FieldType(Node, "kind"), takes: u32) Bad!Piece {
        const n = try p.node(k);
        return .{ .first = n, .last = n, .min = takes, .max = takes };
    }

    fn at(p: *Parser, t: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], t);
    }
    fn take(p: *Parser, t: []const u8) bool {
        if (!p.at(t)) return false;
        p.i += t.len;
        return true;
    }

    fn join(a: Piece, b: Piece) Piece {
        if (a.first == null) return .{ .first = b.first, .last = b.last, .min = a.min + b.min, .max = a.max +| b.max };
        if (b.first == null) return .{ .first = a.first, .last = a.last, .min = a.min + b.min, .max = a.max +| b.max };
        a.last.?.next = b.first;
        return .{ .first = a.first, .last = b.last, .min = a.min +| b.min, .max = a.max +| b.max };
    }

    /// Alternatives up to a closing parenthesis or the end. Flags set inside end here.
    fn alternation(p: *Parser) Bad!Piece {
        p.depth += 1;
        if (p.depth > 250) return p.bad("parentheses are too deeply nested");
        defer p.depth -= 1;
        const flags = p.f;
        defer p.f = flags;
        var parts: std.ArrayListUnmanaged(Piece) = .empty;
        try parts.append(p.a, try p.sequence());
        while (p.take("|")) try parts.append(p.a, try p.sequence());
        if (parts.items.len == 1) return parts.items[0];
        // All meet again in a node that does nothing.
        const meet = try p.node(.nothing);
        const list = try p.a.alloc(?*Node, parts.items.len);
        var r: Piece = .{ .min = inf, .last = meet };
        for (parts.items, list) |x, *l| {
            l.* = x.first orelse meet;
            if (x.last) |y| y.next = meet;
            r.min = @min(r.min, x.min);
            r.max = @max(r.max, x.max);
        }
        r.first = try p.node(.{ .alt = list });
        return r;
    }

    fn sequence(p: *Parser) Bad!Piece {
        var r: Piece = .{};
        while (p.i < p.s.len and p.s[p.i] != '|' and p.s[p.i] != ')') {
            if (p.f.x) {
                if (std.ascii.isWhitespace(p.s[p.i])) {
                    p.i += 1;
                    continue;
                }
                if (p.s[p.i] == '#') {
                    while (p.i < p.s.len and p.s[p.i] != '\n') p.i += 1;
                    continue;
                }
            }
            if (p.take("\\E")) continue;
            if (p.take("\\Q")) {
                const e = std.mem.indexOfPos(u8, p.s, p.i, "\\E") orelse p.s.len;
                while (p.i < e) {
                    const c = regex.decode(p.s, p.i, p.utf8);
                    p.i += c.len;
                    var x = try p.one(.{ .char = c.c }, 1);
                    // What repeats after \E is the last character before it.
                    if (p.i == e and p.take("\\E")) x = try p.repeated(x);
                    r = join(r, x);
                }
                continue;
            }
            const x = try p.atom() orelse continue;
            r = join(r, try p.repeated(x));
        }
        return r;
    }

    fn number(p: *Parser) ?u32 {
        const b = p.i;
        var v: u32 = 0;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (p.i += 1) v = v *| 10 +| (p.s[p.i] - '0');
        return if (p.i > b) v else null;
    }

    fn repeated(p: *Parser, x: Piece) Bad!Piece {
        var min: u32 = 0;
        var max: u32 = inf;
        if (p.take("*")) {} else if (p.take("+")) min = 1 else if (p.take("?")) max = 1 else if (p.at("{")) {
            const save = p.i;
            p.i += 1;
            const lo = p.number();
            const comma = p.take(",");
            const hi = if (comma) p.number() else lo;
            // Without a number a brace is itself.
            if (!p.take("}") or (lo == null and hi == null)) {
                p.i = save;
                return x;
            }
            min = lo orelse 0;
            max = hi orelse inf;
            if (min > max) return p.bad("numbers out of order in {} quantifier");
            if (min > 65535 or (max != inf and max > 65535)) return p.bad("number too big in {} quantifier");
        } else return x;
        const lazy = p.take("?");
        const possessive = !lazy and p.take("+");
        const first = x.first orelse return x;
        const r: Piece = .{ .min = x.min *| min, .max = if (max == inf and x.max > 0) inf else x.max *| max };
        var out = r;
        const single = first == x.last and first.next == null and switch (first.kind) {
            .char, .any, .set => true,
            else => false,
        };
        if (single) {
            const n = try p.node(.{ .many = .{ .of = first, .min = min, .max = max, .lazy = lazy } });
            out.first = n;
            out.last = n;
        } else {
            const l = try p.node(.{ .loop = .{ .body = first, .id = p.loops, .min = min, .max = max, .lazy = lazy } });
            p.loops += 1;
            x.last.?.next = l;
            out.first = try p.node(.{ .enter = l });
            out.last = l;
        }
        if (possessive) return p.alone(out);
        return p.repeated(out);
    }

    /// Once matched, never tried another way.
    fn alone(p: *Parser, x: Piece) Bad!Piece {
        const d = try p.node(.done);
        if (x.last) |l| l.next = d;
        const n = try p.node(.{ .atomic = x.first orelse d });
        return .{ .first = n, .last = n, .min = x.min, .max = x.max };
    }

    fn atom(p: *Parser) Bad!?Piece {
        const c = regex.decode(p.s, p.i, p.utf8);
        p.i += c.len;
        switch (c.c) {
            '(' => return p.group(),
            '[' => return try p.one(.{ .set = try p.bracket() }, 1),
            '.' => return try p.one(.{ .any = .{ .newline = p.f.s } }, 1),
            '^' => return try p.one(.{ .assert = if (p.f.m) .line_start else .start }, 0),
            '$' => return try p.one(.{ .assert = if (p.f.m) .line_end else .end_or_newline }, 0),
            '*', '+', '?' => return p.bad("quantifier does not follow a repeatable item"),
            '\\' => return try p.escape(),
            else => return try p.one(.{ .char = c.c }, 1),
        }
    }

    fn group(p: *Parser) Bad!?Piece {
        if (p.at("(*") or p.at("*")) return p.bad("(*VERB) is not supported");
        if (!p.take("?")) {
            p.groups += 1;
            return try p.capture(p.groups);
        }
        if (p.take("#")) {
            p.i = (std.mem.indexOfScalarPos(u8, p.s, p.i, ')') orelse return p.bad("missing ) after (?# comment")) + 1;
            return null;
        }
        const end = [_]struct { []const u8, enum { plain, ahead, not_ahead, behind, not_behind, atomic } }{
            .{ ":", .plain }, .{ "=", .ahead }, .{ "!", .not_ahead }, .{ "<=", .behind }, .{ "<!", .not_behind }, .{ ">", .atomic },
        };
        for (end) |e| if (p.take(e[0])) {
            const x = try p.alternation();
            if (!p.take(")")) return p.bad("missing closing parenthesis");
            switch (e[1]) {
                .plain => return x,
                .atomic => return try p.alone(x),
                .ahead, .not_ahead => {
                    const d = try p.node(.done);
                    if (x.last) |l| l.next = d;
                    return try p.one(.{ .look = .{ .body = x.first orelse d, .not = e[1] == .not_ahead } }, 0);
                },
                .behind, .not_behind => {
                    if (x.max > 255) return p.bad("lookbehind assertion is too long");
                    const d = try p.node(.done);
                    if (x.last) |l| l.next = d;
                    return try p.one(.{ .behind = .{ .body = x.first orelse d, .not = e[1] == .not_behind, .min = x.min, .max = x.max } }, 0);
                },
            }
        };
        if (p.take("P<") or p.take("<") or p.take("'")) {
            const b = p.i;
            while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
            const name = p.s[b..p.i];
            if (name.len == 0 or std.ascii.isDigit(name[0]) or !(p.take(">") or p.take("'"))) return p.bad("syntax error in subpattern name");
            p.groups += 1;
            try p.names.append(p.a, .{ .name = name, .n = p.groups });
            return try p.capture(p.groups);
        }
        // Flags, for the rest of the group or for one of their own.
        var on = true;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            p.i += 1;
            switch (c) {
                '-' => on = false,
                'i' => p.f.i = on,
                's' => p.f.s = on,
                'm' => p.f.m = on,
                'x' => p.f.x = on,
                ')' => return null,
                ':' => {
                    // These hold only inside.
                    const inner = p.f;
                    const x = try p.alternation();
                    _ = inner;
                    if (!p.take(")")) return p.bad("missing closing parenthesis");
                    return x;
                },
                else => return p.bad("unrecognized character after (? or (?-"),
            }
        }
        return p.bad("missing closing parenthesis");
    }

    fn capture(p: *Parser, n: u32) Bad!Piece {
        const x = try p.alternation();
        if (!p.take(")")) return p.bad("missing closing parenthesis");
        return join(join(try p.one(.{ .save = n * 2 }, 0), x), try p.one(.{ .save = n * 2 + 1 }, 0));
    }

    fn reference(p: *Parser, n: u32) Bad!Piece {
        p.highest_ref = @max(p.highest_ref, n);
        var r = try p.one(.{ .backref = n }, 0);
        r.max = inf;
        return r;
    }

    fn named(p: *Parser, close: []const u8) Bad!Piece {
        const e = std.mem.indexOfPos(u8, p.s, p.i, close) orelse return p.bad("syntax error in subpattern name");
        const name = p.s[p.i..e];
        p.i = e + close.len;
        for (p.names.items) |x| if (std.mem.eql(u8, x.name, name)) return p.reference(x.n);
        return p.bad("reference to non-existent subpattern");
    }

    fn escape(p: *Parser) Bad!Piece {
        if (p.i >= p.s.len) return p.bad("\\ at end of pattern");
        const c = p.s[p.i];
        switch (c) {
            'd', 'D', 'w', 'W', 's', 'S', 'h', 'H', 'v', 'V', 'N' => {
                p.i += 1;
                if (c == 'N') return p.one(.{ .any = .{ .newline = false } }, 1);
                return p.one(.{ .set = try p.class(c) }, 1);
            },
            'R' => {
                p.i += 1;
                const items = try p.a.dupe(Set.Item, &.{.{ .class = .{ .c = 'v', .not = false } }});
                const s = try p.a.create(Set);
                s.* = .{ .items = items, .not = false };
                return p.one(.{ .set = s }, 1);
            },
            'b', 'B', 'A', 'z', 'Z', 'G' => {
                p.i += 1;
                return p.one(.{ .assert = switch (c) {
                    'b' => .edge,
                    'B' => .not_edge,
                    'z' => .end,
                    'Z' => .end_or_newline,
                    else => .start,
                } }, 0);
            },
            'K' => {
                p.i += 1;
                return p.one(.keep, 0);
            },
            '1'...'9' => {
                const save = p.i;
                const n = p.number().?;
                if (n < 10 or n <= p.groups) return p.reference(n);
                p.i = save;
            },
            'k' => {
                p.i += 1;
                if (p.take("<")) return p.named(">");
                if (p.take("{")) return p.named("}");
                if (p.take("'")) return p.named("'");
                return p.bad("\\k is not followed by a name");
            },
            'g' => {
                p.i += 1;
                const brace = p.take("{");
                const back = p.take("-");
                const save = p.i;
                if (p.number()) |n| {
                    if (brace and !p.take("}")) return p.bad("a numbered reference must not be zero");
                    const m = if (back) (if (n > p.groups) 0 else p.groups + 1 - n) else n;
                    if (m == 0) return p.bad("a numbered reference must not be zero");
                    return p.reference(m);
                }
                p.i = save;
                if (brace) return p.named("}");
                return p.bad("\\g is not followed by a name or number");
            },
            'p', 'P', 'X', 'C' => return p.bad("Unicode properties (\\p, \\P, \\X) are not supported"),
            else => {},
        }
        return p.one(.{ .char = try p.character() }, 1);
    }

    /// The character that an escape stands for; `i` is after the backslash.
    fn character(p: *Parser) Bad!u32 {
        const c = regex.decode(p.s, p.i, p.utf8);
        p.i += c.len;
        switch (c.c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 12,
            'a' => return 7,
            'e' => return 27,
            'c' => {
                if (p.i >= p.s.len) return p.bad("\\c at end of pattern");
                p.i += 1;
                return std.ascii.toUpper(p.s[p.i - 1]) ^ 0x40;
            },
            'x' => {
                const brace = p.take("{");
                var v: u32 = 0;
                var n: usize = 0;
                while (p.i < p.s.len and (brace or n < 2) and std.ascii.isHex(p.s[p.i])) : (n += 1) {
                    v = v *| 16 +| (std.fmt.charToDigit(p.s[p.i], 16) catch unreachable);
                    p.i += 1;
                }
                if (brace and !p.take("}")) return p.bad("non-hex character in \\x{} (closing brace missing?)");
                if (v > 0x10ffff or (!p.utf8 and v > 255)) return p.bad("character code point value in \\x{} or \\o{} is too large");
                return v;
            },
            '0'...'7' => {
                var v = c.c - '0';
                var n: usize = 1;
                while (n < 3 and p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '7') : (n += 1) {
                    v = v * 8 + (p.s[p.i] - '0');
                    p.i += 1;
                }
                return v;
            },
            else => {
                if (c.c < 128 and std.ascii.isAlphanumeric(@intCast(c.c))) return p.bad("unrecognized character follows \\");
                return c.c;
            },
        }
    }

    fn class(p: *Parser, c: u8) Bad!*const Set {
        const s = try p.a.create(Set);
        s.* = .{ .items = try p.a.dupe(Set.Item, &.{.{ .class = .{ .c = std.ascii.toLower(c), .not = std.ascii.isUpper(c) } }}), .not = false };
        return s;
    }

    fn bracket(p: *Parser) Bad!*const Set {
        var items: std.ArrayListUnmanaged(Set.Item) = .empty;
        const not = p.take("^");
        var first = true;
        while (true) : (first = false) {
            if (p.i >= p.s.len) return p.bad("missing terminating ] for character class");
            if (p.s[p.i] == ']' and !first) break;
            if (p.at("[:")) if (std.mem.indexOfPos(u8, p.s, p.i + 2, ":]")) |e| {
                var name = p.s[p.i + 2 .. e];
                const n = std.mem.startsWith(u8, name, "^");
                if (n) name = name[1..];
                const names = [_]struct { []const u8, u8 }{ .{ "alpha", 'A' }, .{ "digit", 'd' }, .{ "alnum", 'B' }, .{ "upper", 'U' }, .{ "lower", 'L' }, .{ "space", 's' }, .{ "blank", 'h' }, .{ "punct", 'P' }, .{ "print", 'R' }, .{ "graph", 'G' }, .{ "cntrl", 'C' }, .{ "xdigit", 'X' }, .{ "word", 'w' }, .{ "ascii", 'Q' } };
                const k = for (names) |x| {
                    if (std.mem.eql(u8, x[0], name)) break x[1];
                } else return p.bad("unknown POSIX class name");
                try items.append(p.a, .{ .class = .{ .c = k, .not = n } });
                p.i = e + 2;
                continue;
            };
            const lo = try p.member(&items) orelse continue;
            if (p.at("-") and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
                const save = p.i;
                p.i += 1;
                const count = items.items.len;
                const hi = try p.member(&items) orelse {
                    // "a-\d" is three things.
                    _ = count;
                    try items.append(p.a, .{ .range = .{ lo, lo } });
                    try items.append(p.a, .{ .range = .{ '-', '-' } });
                    continue;
                };
                _ = save;
                if (hi < lo) return p.bad("range out of order in character class");
                try items.append(p.a, .{ .range = .{ lo, hi } });
            } else try items.append(p.a, .{ .range = .{ lo, lo } });
        }
        p.i += 1;
        const s = try p.a.create(Set);
        s.* = .{ .items = items.items, .not = not };
        return s;
    }

    /// One character in brackets, or null after adding a class such as \d.
    fn member(p: *Parser, items: *std.ArrayListUnmanaged(Set.Item)) Bad!?u32 {
        const c = regex.decode(p.s, p.i, p.utf8);
        p.i += c.len;
        if (c.c != '\\') return c.c;
        if (p.i >= p.s.len) return p.bad("\\ at end of pattern");
        const e = p.s[p.i];
        if (std.mem.indexOfScalar(u8, "dDwWsShHvV", e) != null) {
            p.i += 1;
            try items.append(p.a, .{ .class = .{ .c = std.ascii.toLower(e), .not = std.ascii.isUpper(e) } });
            return null;
        }
        if (e == 'b') {
            p.i += 1;
            return 8;
        }
        return try p.character();
    }
};

fn inClass(k: u8, c: u32) bool {
    // As in PCRE without its Unicode option, classes hold ASCII characters only.
    if (c >= 128) return false;
    const A = std.ascii;
    const b: u8 = @intCast(c);
    return switch (k) {
        'd' => A.isDigit(b),
        'w' => regex.isWord(c),
        's' => A.isWhitespace(b),
        'h' => b == ' ' or b == '\t',
        'v' => b >= 10 and b <= 13,
        'A' => A.isAlphabetic(b),
        'B' => A.isAlphanumeric(b),
        'U' => A.isUpper(b),
        'L' => A.isLower(b),
        'P' => A.isPrint(b) and b != ' ' and !A.isAlphanumeric(b),
        'R' => A.isPrint(b),
        'G' => A.isPrint(b) and b != ' ',
        'C' => A.isControl(b),
        'X' => A.isHex(b),
        else => true,
    };
}

pub const Perl = struct {
    first: ?*Node,
    groups: u32,
    utf8: bool,
    /// Set when a search ended without an answer.
    gave_up: bool = false,

    // The state of one attempt.
    text: []const u8 = "",
    caps: []usize,
    counts: []Count,
    kept: ?usize = null,
    end: usize = 0,
    steps: usize = 0,
    base: usize = 0,

    const Count = struct { n: u32 = 0, at: usize = none };
    const none = std.math.maxInt(usize);
    const max_steps = 20_000_000;
    const max_stack = 5 << 20;

    /// Compile a pattern, or leave the reason in `problem`.
    pub fn compile(a: std.mem.Allocator, pattern: []const u8, o: Options) error{ Bad, OutOfMemory }!Perl {
        // The wrapping is written in the language itself.
        const s = switch (o.wrap) {
            .none => pattern,
            .word => try std.mem.concat(a, u8, &.{ "(?<!\\w)(?:", pattern, ")(?!\\w)" }),
            .line => try std.mem.concat(a, u8, &.{ "^(?:", pattern, ")$" }),
        };
        var p: Parser = .{ .a = a, .s = s, .f = .{ .i = o.icase }, .utf8 = o.utf8 };
        const x = try p.alternation();
        if (p.i < p.s.len) return p.bad("unmatched closing parenthesis");
        if (p.highest_ref > p.groups) return p.bad("reference to non-existent subpattern");
        return .{
            .first = x.first,
            .groups = p.groups,
            .utf8 = o.utf8,
            .caps = try a.alloc(usize, (p.groups + 1) * 2),
            .counts = try a.alloc(Count, p.loops),
        };
    }

    /// The first match at or after `from`.
    pub fn search(r: *Perl, text: []const u8, from: usize) ?Span {
        r.text = text;
        r.steps = 0;
        r.base = @frameAddress();
        var i = from;
        while (i <= text.len) {
            @memset(r.caps, none);
            @memset(r.counts, .{});
            r.kept = null;
            if (r.go(r.first, i)) {
                const start = r.kept orelse i;
                return .{ .start = @min(start, r.end), .end = r.end };
            }
            if (r.gave_up or i == text.len) return null;
            i += regex.decode(text, i, r.utf8).len;
        }
        return null;
    }

    fn takes(n: *const Node, c: u32) bool {
        switch (n.kind) {
            .char => |x| return x == c or (n.icase and regex.upper(x) == regex.upper(c)),
            .any => |x| return c < regex.invalid_base and (x.newline or c != '\n'),
            .set => |s| {
                if (c >= regex.invalid_base) return false;
                const forms = [3]u32{ c, if (n.icase) regex.upper(c) else c, if (n.icase) regex.lowerOf(c) else c };
                for (s.items) |item| switch (item) {
                    .range => |x| for (forms) |f| if (f >= x[0] and f <= x[1]) return !s.not,
                    .class => |x| {
                        const k = if (n.icase and (x.c == 'U' or x.c == 'L')) 'A' else x.c;
                        if (inClass(k, c) != x.not) return !s.not;
                    },
                };
                return s.not;
            },
            else => unreachable,
        }
    }

    fn wordAt(r: *Perl, i: usize) bool {
        if (i >= r.text.len) return false;
        const c = regex.decode(r.text, i, r.utf8).c;
        return c < 128 and regex.isWord(c);
    }

    fn back(r: *Perl, i: usize) ?usize {
        if (i == 0) return null;
        var b = i - 1;
        if (r.utf8) {
            while (b > 0 and i - b < 4 and r.text[b] & 0xc0 == 0x80) b -= 1;
            if (b + regex.decode(r.text, b, true).len != i) b = i - 1;
        }
        return b;
    }

    fn holds(r: *Perl, k: Assert, i: usize) bool {
        const t = r.text;
        return switch (k) {
            .start => i == 0,
            .end => i == t.len,
            .end_or_newline => i == t.len or (i + 1 == t.len and t[i] == '\n'),
            .line_start => i == 0 or t[i - 1] == '\n',
            .line_end => i == t.len or t[i] == '\n',
            .edge, .not_edge => ((if (r.back(i)) |b| r.wordAt(b) else false) != r.wordAt(i)) == (k == .edge),
        };
    }

    /// Match from `n0` on at `at`. On success `end` is where the pattern, or the part
    /// being tried, ended.
    fn go(r: *Perl, n0: ?*Node, at: usize) bool {
        var next = n0;
        var i = at;
        while (true) {
            r.steps += 1;
            if (r.steps > max_steps or r.base -% @frameAddress() > max_stack) r.gave_up = true;
            if (r.gave_up) return false;
            const n = next orelse {
                r.end = i;
                return true;
            };
            switch (n.kind) {
                .char, .any, .set => {
                    if (i >= r.text.len) return false;
                    const c = regex.decode(r.text, i, r.utf8);
                    if (!takes(n, c.c)) return false;
                    i += c.len;
                    next = n.next;
                },
                .nothing => next = n.next,
                .done => {
                    r.end = i;
                    return true;
                },
                .assert => |k| {
                    if (!r.holds(k, i)) return false;
                    next = n.next;
                },
                .keep => {
                    const old = r.kept;
                    r.kept = i;
                    if (r.go(n.next, i)) return true;
                    r.kept = old;
                    return false;
                },
                .save => |k| {
                    const old = r.caps[k];
                    r.caps[k] = i;
                    if (r.go(n.next, i)) return true;
                    r.caps[k] = old;
                    return false;
                },
                .alt => |list| {
                    for (list[0 .. list.len - 1]) |x| if (r.go(x, i)) return true;
                    if (r.gave_up) return false;
                    next = list[list.len - 1];
                },
                .many => |m| {
                    var count: u32 = 0;
                    var k = i;
                    while (count < m.min) : (count += 1) k += r.step(m.of, k) orelse return false;
                    if (m.lazy) {
                        while (true) {
                            if (r.go(n.next, k)) return true;
                            if (r.gave_up or count == m.max) return false;
                            count += 1;
                            k += r.step(m.of, k) orelse return false;
                        }
                    }
                    const least = k;
                    while (count < m.max) : (count += 1) k += r.step(m.of, k) orelse break;
                    r.steps += k - least;
                    // What must come next is looked for before trying.
                    const must: ?u8 = if (n.next) |x| (if (x.kind == .char and !x.icase and x.kind.char < 128) @intCast(x.kind.char) else null) else null;
                    while (true) {
                        if (must == null or (k < r.text.len and r.text[k] == must.?)) if (r.go(n.next, k)) return true;
                        if (r.gave_up or k <= least) return false;
                        k = r.back(k).?;
                    }
                },
                .enter => |l| {
                    const c = &r.counts[l.kind.loop.id];
                    const old = c.*;
                    c.* = .{};
                    if (r.go(l, i)) return true;
                    c.* = old;
                    return false;
                },
                .loop => |l| {
                    const c = &r.counts[l.id];
                    const old = c.*;
                    // A round that took nothing ends the loop.
                    const more = old.n < l.max and !(old.at == i and old.n >= l.min);
                    if (l.lazy and old.n >= l.min) {
                        if (r.go(n.next, i)) return true;
                        c.* = old;
                    }
                    if (more) {
                        c.* = .{ .n = old.n + 1, .at = i };
                        if (r.go(l.body, i)) return true;
                        c.* = old;
                    }
                    if (l.lazy or old.n < l.min or r.gave_up) return false;
                    next = n.next;
                },
                .look => |l| {
                    const start = r.kept;
                    const hit = r.go(l.body, i);
                    if (hit == l.not) {
                        r.kept = start;
                        return false;
                    }
                    next = n.next;
                },
                .behind => |l| {
                    var k: usize = i;
                    var count: u32 = 0;
                    var hit = false;
                    while (true) {
                        if (count >= l.min) {
                            // The text is cut here, so that the part ends where it should.
                            const all = r.text;
                            r.text = all[0..i];
                            hit = r.endsAt(l.body, k, i);
                            r.text = all;
                            if (hit) break;
                        }
                        if (count == l.max or r.gave_up) break;
                        k = r.back(k) orelse break;
                        count += 1;
                    }
                    if (hit == l.not) return false;
                    next = n.next;
                },
                .atomic => |body| {
                    if (!r.go(body, i)) return false;
                    i = r.end;
                    next = n.next;
                },
                .backref => |g| {
                    const s = r.caps[g * 2];
                    const e = r.caps[g * 2 + 1];
                    if (s == none or e == none or e < s) return false;
                    const t = r.text[s..e];
                    if (i + t.len > r.text.len) return false;
                    const u = r.text[i..][0..t.len];
                    if (!(if (n.icase) std.ascii.eqlIgnoreCase(t, u) else std.mem.eql(u8, t, u))) return false;
                    i += t.len;
                    next = n.next;
                },
            }
        }
    }

    fn step(r: *Perl, of: *const Node, i: usize) ?usize {
        if (i >= r.text.len) return null;
        const c = regex.decode(r.text, i, r.utf8);
        return if (takes(of, c.c)) c.len else null;
    }

    /// Whether the part can match from `from` to exactly `to`, the end of the text.
    fn endsAt(r: *Perl, body: ?*Node, from: usize, to: usize) bool {
        return r.go(body, from) and r.end == to;
    }
};

test "Perl's rules" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const T = struct { []const u8, []const u8, ?struct { usize, usize } };
    // Expected extents are those of perl 5.40 ($-[0] and $+[0]), and for \Q, which is no
    // part of its patterns, of GNU grep -P with PCRE2 10.46.
    for ([_]T{
        .{ "a|ab", "ab", .{ 0, 1 } },
        .{ "foo(?=\\.)", "foobar foo.bar", .{ 7, 10 } },
        .{ "foo(?!b)", "foobar foo.bar", .{ 7, 10 } },
        .{ "(?<=\\$)\\d+", "a 12 $34", .{ 6, 8 } },
        .{ "(?<!\\d)\\d{2}(?!\\d)", "123 45", .{ 4, 6 } },
        .{ "<.+?>", "<a><b>", .{ 0, 3 } },
        .{ "<.+>", "<a><b>", .{ 0, 6 } },
        .{ "a++b", "aaab", .{ 0, 4 } },
        .{ "a++a", "aaa", null },
        .{ "(?>a+)a", "aaa", null },
        .{ "(\\w)\\1", "hello", .{ 2, 4 } },
        .{ "(?<x>[ab])\\k<x>", "abba", .{ 1, 3 } },
        .{ "(a)|b\\1", "b", null },
        .{ "foo\\Kbar", "foobar", .{ 3, 6 } },
        .{ "\\Qa.b\\E+", "xa.bb", .{ 1, 5 } },
        .{ "(?i)HELLO", "say hello", .{ 4, 9 } },
        .{ "(?i:A)b", "ab aB", .{ 0, 2 } },
        .{ "(?x) a b # c", "ab", .{ 0, 2 } },
        .{ "(ab|cd)*e", "ababcde", .{ 0, 7 } },
        .{ "(a|b)*?c", "abac", .{ 0, 4 } },
        .{ "(a*)*b", "aaab", .{ 0, 4 } },
        .{ "(a*)+", "b", .{ 0, 0 } },
        .{ "(?:ab){2,3}", "abababab", .{ 0, 6 } },
        .{ "[^\\W\\d]+", "12ab_3", .{ 2, 5 } },
        .{ "[\\d-x]+", "a1-x", .{ 1, 4 } },
        .{ "\\bfoo\\b", "afoo foo", .{ 5, 8 } },
        .{ "^\\s*$", "   ", .{ 0, 3 } },
        .{ "(?<=ab|c)d", "abd", .{ 2, 3 } },
        .{ "x{,2}", "x{,2}", .{ 0, 1 } },
        .{ "x{,}", "x{,}", .{ 0, 4 } },
        .{ "\\x41\\x{42}\\t", "AB\t", .{ 0, 3 } },
        .{ "(\\d+)-(?:\\1)", "12-12", .{ 0, 5 } },
        .{ "(?=.*\\d)(?=.*[a-z]).{4,}", "ab12", .{ 0, 4 } },
        .{ "", "abc", .{ 0, 0 } },
        .{ "a(?=(b+))\\1c", "abbc", .{ 0, 4 } },
        // A group keeps what it matched in an earlier round, as in PCRE; perl forgets it.
        .{ "((a)|(b))+\\2", "aba", .{ 0, 3 } },
    }) |t| {
        errdefer std.debug.print("pattern {s} text {s}\n", .{ t[0], t[1] });
        var r = try Perl.compile(arena.allocator(), t[0], .{});
        const m = r.search(t[1], 0);
        try std.testing.expectEqual(t[2] != null, m != null);
        if (t[2]) |w| try std.testing.expectEqual(Span{ .start = w[0], .end = w[1] }, m.?);
    }
    for ([_][]const u8{ "(", ")", "a**b**c)", "*a", "[a", "\\", "(?<=a+)b", "\\2(a)", "[b-a]", "a{3,1}", "(?z)", "\\k<n>" }) |s|
        try std.testing.expectError(error.Bad, Perl.compile(arena.allocator(), s, .{}));
    // This would take longer than the universe is old.
    var r = try Perl.compile(arena.allocator(), "(a+)+$", .{});
    try std.testing.expectEqual(null, r.search("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", 0));
    try std.testing.expect(r.gave_up);
}
