//! Regular expressions with Perl's syntax, as Oniguruma has it: a program for a
//! backtracking machine whose state is on the heap.

const std = @import("std");
const core = @import("core");
const lib = core.regex;
const gpa = @import("value.zig").gpa;

pub const Error = error{BadPattern};

pub const Flags = struct {
    icase: bool = false,
    /// White space and comments in the pattern mean nothing.
    extended: bool = false,
    /// "." also matches a newline.
    dot_all: bool = false,
    /// ^ and $ match only at the ends of the text.
    single: bool = true,
};

const Op = union(enum) {
    char: u21,
    any,
    any_nl,
    set: u32,
    /// Try the first, then the second.
    split: [2]u32,
    jump: u32,
    save: u32,
    /// Leave a loop whose last round matched nothing.
    progress: u32,
    begin,
    end,
    end_nl,
    line_begin,
    line_end,
    word: bool,
    last,
    back: u32,
    /// A part of its own up to `to`: look at it here or before, or commit to it.
    look: struct { to: u32, behind: bool, not: bool, min: u32, max: u32 },
    atomic: u32,
    match,
};

const Range = [2]u21;
const Set = struct { ranges: []const Range, not: bool = false, icase: bool = false };

pub const Regex = struct {
    ops: std.ArrayListUnmanaged(Op) = .empty,
    sets: std.ArrayListUnmanaged(Set) = .empty,
    /// Of each group from 1 on.
    names: std.ArrayListUnmanaged(?[]const u8) = .empty,
    slots: u32 = 0,
    arena: std.heap.ArenaAllocator,

    /// What is wrong with a pattern, after error.BadPattern.
    pub var why: []const u8 = "";

    pub fn compile(pattern: []const u8, flags: Flags) Error!*Regex {
        const r = gpa.create(Regex) catch core.oom();
        r.* = .{ .arena = .init(std.heap.page_allocator) };
        errdefer {
            r.arena.deinit();
            gpa.destroy(r);
        }
        var p: Parser = .{ .r = r, .a = r.arena.allocator(), .s = r.arena.allocator().dupe(u8, pattern) catch core.oom(), .f = flags };
        const root = try p.alternatives(0);
        if (p.i < p.s.len) return p.bad("unmatched close parenthesis");
        for (p.name_refs.items) |x| x.node.back = p.group(x.name) orelse return p.bad("undefined name reference");
        for (p.number_refs.items) |n| if (n > r.names.items.len) return p.bad("invalid backref number/name");
        r.slots = @intCast(2 * (r.names.items.len + 1));
        var c: Compiler = .{ .r = r, .a = p.a };
        try c.emit(root);
        c.op(.match);
        return r;
    }

    /// Find the first match at `from` or later. `caps` holds two places for each group
    /// and the whole; `none` stands for a group without a match.
    pub fn search(r: *Regex, text: []const u8, from: usize, caps: *[]usize) error{TooHard}!bool {
        var m: Machine = .{ .r = r, .t = text, .steps = 200_000_000 };
        defer m.deinit();
        m.caps = gpa.alloc(usize, r.slots) catch core.oom();
        var at = from;
        while (true) {
            @memset(m.caps, none);
            if (try m.run(0, at, null)) |end| {
                caps.* = gpa.alloc(usize, 2 * (r.names.items.len + 1)) catch core.oom();
                @memcpy(caps.*, m.caps[0..caps.len]);
                caps.*[0] = at;
                caps.*[1] = end;
                return true;
            }
            if (at >= text.len) return false;
            at += len(text[at..]);
        }
    }
};

pub const none = std.math.maxInt(usize);

fn len(s: []const u8) usize {
    return if (core.text.decode(s)) |c| c.len else 1;
}

// ── Reading a pattern ───────────────────────────────────────────────────────

const Node = union(enum) {
    empty,
    char: struct { c: u21, icase: bool },
    op: Op,
    set: struct { n: u32 },
    seq: []*Node,
    alt: []*Node,
    group: struct { n: u32, x: *Node },
    back: u32,
    look: struct { x: *Node, behind: bool, not: bool },
    atomic: *Node,
    repeat: struct { x: *Node, min: u32, max: ?u32, lazy: bool },
};

const Parser = struct {
    r: *Regex,
    a: std.mem.Allocator,
    s: []const u8,
    i: usize = 0,
    f: Flags,
    name_refs: std.ArrayListUnmanaged(struct { node: *Node, name: []const u8 }) = .empty,
    number_refs: std.ArrayListUnmanaged(u32) = .empty,

    fn bad(_: *Parser, why: []const u8) Error {
        Regex.why = why;
        return error.BadPattern;
    }

    fn node(p: *Parser, n: Node) *Node {
        const x = p.a.create(Node) catch core.oom();
        x.* = n;
        return x;
    }

    fn at(p: *Parser, t: []const u8) bool {
        if (!std.mem.startsWith(u8, p.s[p.i..], t)) return false;
        p.i += t.len;
        return true;
    }

    fn char(p: *Parser) u21 {
        const c = core.text.decode(p.s[p.i..]) orelse core.text.Char{ .cp = 0xfffd, .len = 1 };
        p.i += c.len;
        return c.cp;
    }

    fn group(p: *Parser, name: []const u8) ?u32 {
        var i = p.r.names.items.len;
        while (i > 0) : (i -= 1) if (p.r.names.items[i - 1]) |n| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }

    fn alternatives(p: *Parser, depth: usize) Error!*Node {
        if (depth > 200) return p.bad("too deep nesting");
        const flags = p.f;
        defer p.f = flags;
        var list: std.ArrayListUnmanaged(*Node) = .empty;
        while (true) {
            list.append(p.a, try p.sequence(depth)) catch core.oom();
            if (!p.at("|")) break;
        }
        return if (list.items.len == 1) list.items[0] else p.node(.{ .alt = list.items });
    }

    fn sequence(p: *Parser, depth: usize) Error!*Node {
        var list: std.ArrayListUnmanaged(*Node) = .empty;
        while (p.i < p.s.len and p.s[p.i] != '|' and p.s[p.i] != ')') {
            if (p.f.extended) {
                if (std.ascii.isWhitespace(p.s[p.i])) {
                    p.i += 1;
                    continue;
                }
                if (p.s[p.i] == '#') {
                    while (p.i < p.s.len and p.s[p.i] != '\n') p.i += 1;
                    continue;
                }
            }
            var x = (try p.atom(depth)) orelse continue;
            while (try p.quantifier(x)) |y| x = y;
            list.append(p.a, x) catch core.oom();
        }
        return if (list.items.len == 1) list.items[0] else p.node(.{ .seq = list.items });
    }

    fn quantifier(p: *Parser, x: *Node) Error!?*Node {
        if (p.i == p.s.len) return null;
        var min: u32 = 0;
        var max: ?u32 = null;
        const start = p.i;
        switch (p.s[p.i]) {
            '*' => p.i += 1,
            '+' => {
                p.i += 1;
                min = 1;
            },
            '?' => {
                p.i += 1;
                max = 1;
            },
            '{' => {
                p.i += 1;
                const a = p.number();
                var b = a;
                if (p.at(",")) b = p.number() else if (a == null) {
                    p.i = start;
                    return null;
                }
                const comma = p.s[p.i - 1] == ',';
                if ((a == null and b == null) or !p.at("}")) {
                    p.i = start;
                    return null;
                }
                min = a orelse 0;
                max = if (comma) null else b;
                if (min > 100000 or (max orelse 0) > 100000) return p.bad("too big number for repeat range");
                if (max) |m| if (m < min) return p.bad("upper is smaller than lower in repeat");
                const lazy = p.at("?");
                return p.node(.{ .repeat = .{ .x = x, .min = min, .max = max, .lazy = lazy } });
            },
            else => return null,
        }
        const lazy = p.at("?");
        const y = p.node(.{ .repeat = .{ .x = x, .min = min, .max = max, .lazy = lazy } });
        return if (!lazy and p.at("+")) p.node(.{ .atomic = y }) else y;
    }

    fn number(p: *Parser) ?u32 {
        const from = p.i;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        if (p.i == from) return null;
        return std.fmt.parseInt(u32, p.s[from..p.i], 10) catch std.math.maxInt(u32);
    }

    fn atom(p: *Parser, depth: usize) Error!?*Node {
        const c = p.char();
        switch (c) {
            '.' => return p.node(.{ .op = if (p.f.dot_all) .any_nl else .any }),
            '^' => return p.node(.{ .op = if (p.f.single) .begin else .line_begin }),
            '$' => return p.node(.{ .op = if (p.f.single) .end_nl else .line_end }),
            '[' => return p.setNode(try p.class(0)),
            '(' => return p.parens(depth),
            '*', '+', '?' => return p.bad("target of repeat operator is not specified"),
            '\\' => return try p.escape(),
            else => return p.node(.{ .char = .{ .c = c, .icase = p.f.icase } }),
        }
    }

    fn setNode(p: *Parser, s: Set) *Node {
        p.r.sets.append(p.a, .{ .ranges = s.ranges, .not = s.not, .icase = p.f.icase }) catch core.oom();
        return p.node(.{ .set = .{ .n = @intCast(p.r.sets.items.len - 1) } });
    }

    fn parens(p: *Parser, depth: usize) Error!?*Node {
        const missing = "end pattern with unmatched parenthesis";
        if (!p.at("?")) return try p.capture(null, depth);
        var look: ?struct { bool, bool } = null;
        if (p.at("#")) {
            p.i = 1 + (std.mem.indexOfScalarPos(u8, p.s, p.i, ')') orelse return p.bad("end pattern in group"));
            return null;
        } else if (p.at("=")) {
            look = .{ false, false };
        } else if (p.at("!")) {
            look = .{ false, true };
        } else if (p.at("<=")) {
            look = .{ true, false };
        } else if (p.at("<!")) {
            look = .{ true, true };
        } else if (p.at(">")) {
            const x = try p.alternatives(depth + 1);
            if (!p.at(")")) return p.bad(missing);
            return p.node(.{ .atomic = x });
        } else if (p.at("<") or p.at("P<") or p.at("'")) {
            const close: u8 = if (p.s[p.i - 1] == '\'') '\'' else '>';
            const end = std.mem.indexOfScalarPos(u8, p.s, p.i, close) orelse return p.bad("invalid group name <>");
            const name = p.s[p.i..end];
            if (name.len == 0) return p.bad("group name is empty");
            for (name, 0..) |x, k| if (x < 0x80 and !std.ascii.isAlphanumeric(x) and x != '_' or (k == 0 and std.ascii.isDigit(x)))
                return p.bad(std.fmt.allocPrint(core.arena, "invalid group name <{s}>", .{name}) catch core.oom());
            p.i = end + 1;
            return try p.capture(name, depth);
        } else {
            // Options, for the rest of this group or for the one that follows here.
            const before = p.f;
            var on = true;
            while (p.i < p.s.len) {
                const c = p.s[p.i];
                p.i += 1;
                switch (c) {
                    '-' => on = false,
                    'i' => p.f.icase = on,
                    'x' => p.f.extended = on,
                    's' => p.f.dot_all = on,
                    'm' => p.f.single = !on,
                    ')' => return null,
                    ':' => {
                        const x = try p.alternatives(depth + 1);
                        p.f = before;
                        if (!p.at(")")) return p.bad(missing);
                        return x;
                    },
                    else => return p.bad("undefined group option"),
                }
            }
            return p.bad("end pattern in group");
        }
        const x = try p.alternatives(depth + 1);
        if (!p.at(")")) return p.bad(missing);
        return p.node(.{ .look = .{ .x = x, .behind = look.?[0], .not = look.?[1] } });
    }

    fn capture(p: *Parser, name: ?[]const u8, depth: usize) Error!*Node {
        p.r.names.append(p.a, name) catch core.oom();
        const n: u32 = @intCast(p.r.names.items.len);
        const x = try p.alternatives(depth + 1);
        if (!p.at(")")) return p.bad("end pattern with unmatched parenthesis");
        return p.node(.{ .group = .{ .n = n, .x = x } });
    }

    fn escape(p: *Parser) Error!*Node {
        if (p.i == p.s.len) return p.bad("end pattern at escape");
        const c = p.s[p.i];
        const op: ?Op = switch (c) {
            'A' => .begin,
            'z' => .end,
            'Z' => .end_nl,
            'G' => .last,
            'b' => .{ .word = true },
            'B' => .{ .word = false },
            else => null,
        };
        if (op) |o| {
            p.i += 1;
            return p.node(.{ .op = o });
        }
        if (try p.classEscape()) |s| return p.setNode(s);
        switch (c) {
            '1'...'9' => {
                const from = p.i;
                const n = p.number().?;
                if (n <= 9 or n <= p.r.names.items.len) {
                    p.number_refs.append(p.a, n) catch core.oom();
                    return p.node(.{ .back = n });
                }
                p.i = from;
            },
            'k' => {
                p.i += 1;
                const close: u8 = if (p.at("<")) '>' else if (p.at("'")) '\'' else return p.bad("invalid backref number/name");
                const end = std.mem.indexOfScalarPos(u8, p.s, p.i, close) orelse return p.bad("invalid backref number/name");
                const name = p.s[p.i..end];
                p.i = end + 1;
                const x = p.node(.{ .back = 0 });
                if (std.fmt.parseInt(u32, name, 10)) |n| {
                    x.back = n;
                    p.number_refs.append(p.a, n) catch core.oom();
                } else |_| p.name_refs.append(p.a, .{ .node = x, .name = name }) catch core.oom();
                return x;
            },
            'R' => {
                p.i += 1;
                const pair = p.a.dupe(*Node, &.{
                    p.node(.{ .char = .{ .c = '\r', .icase = false } }), p.node(.{ .char = .{ .c = '\n', .icase = false } }),
                }) catch core.oom();
                p.r.sets.append(p.a, .{ .ranges = &.{ .{ 10, 13 }, .{ 0x85, 0x85 }, .{ 0x2028, 0x2029 } } }) catch core.oom();
                const one = p.node(.{ .set = .{ .n = @intCast(p.r.sets.items.len - 1) } });
                const either = p.a.dupe(*Node, &.{ p.node(.{ .seq = pair }), one }) catch core.oom();
                return p.node(.{ .atomic = p.node(.{ .alt = either }) });
            },
            else => {},
        }
        return p.node(.{ .char = .{ .c = try p.charEscape(), .icase = p.f.icase } });
    }

    /// The character that the escape after a backslash means.
    fn charEscape(p: *Parser) Error!u21 {
        if (p.i == p.s.len) return p.bad("end pattern at escape");
        const c = p.char();
        switch (c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'f' => return 12,
            'v' => return 11,
            'a' => return 7,
            'e' => return 27,
            '0'...'7' => {
                var n: u21 = c - '0';
                for (0..2) |_| if (p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '7') {
                    n = n * 8 + p.s[p.i] - '0';
                    p.i += 1;
                };
                return n;
            },
            'x', 'u' => {
                const braces = c == 'x' and p.at("{");
                const most: usize = if (braces) 8 else if (c == 'x') 2 else 4;
                var n: u32 = 0;
                var k: usize = 0;
                while (k < most and p.i < p.s.len) : (k += 1) {
                    const d = std.fmt.charToDigit(p.s[p.i], 16) catch break;
                    n = n *| 16 +| d;
                    p.i += 1;
                }
                if (braces and !p.at("}")) return p.bad("invalid code point value");
                if (n > 0x10ffff) return p.bad("too big wide-char value");
                return @intCast(n);
            },
            else => return c,
        }
    }

    /// \d and the like, when that is what follows a backslash.
    fn classEscape(p: *Parser) Error!?Set {
        const c = p.s[p.i];
        const ranges: []const Range = switch (c) {
            'd', 'D' => &digit,
            'w', 'W' => &word,
            's', 'S' => &space,
            'h', 'H' => &xdigit,
            'p', 'P' => {
                if (p.i + 1 >= p.s.len or p.s[p.i + 1] != '{') return null;
                const end = std.mem.indexOfScalarPos(u8, p.s, p.i, '}') orelse return p.bad("invalid character property name {p}");
                var name = p.s[p.i + 2 .. end];
                var not = c == 'P';
                if (std.mem.startsWith(u8, name, "^")) {
                    name = name[1..];
                    not = !not;
                }
                p.i = end + 1;
                return .{ .ranges = named(name) orelse return p.bad("invalid character property name"), .not = not };
            },
            else => return null,
        };
        p.i += 1;
        return .{ .ranges = ranges, .not = c < 'a' };
    }

    /// What follows "[".
    fn class(p: *Parser, depth: usize) Error!Set {
        const early = "premature end of char-class";
        if (depth > 50) return p.bad("too deep nesting");
        const not = p.at("^");
        var all: std.ArrayListUnmanaged(Range) = .empty;
        var first = true;
        while (true) : (first = false) {
            if (p.i == p.s.len) return p.bad(early);
            if (p.at("]")) {
                if (!first) break;
                all.append(p.a, .{ ']', ']' }) catch core.oom();
                continue;
            }
            if (p.at("&&")) {
                // What is before and what is after.
                const rest = try p.classRest(depth);
                return .{ .ranges = p.both(p.sorted(all.items), rest), .not = not };
            }
            if (p.at("[:")) {
                const from = p.i;
                const no = p.at("^");
                if (std.mem.indexOfPos(u8, p.s, p.i, ":]")) |end| if (named(p.s[p.i..end])) |x| {
                    p.i = end + 2;
                    all.appendSlice(p.a, if (no) p.inverse(x) else x) catch core.oom();
                    continue;
                };
                p.i = from - 1;
            } else if (p.at("[")) {
                const inner = try p.class(depth + 1);
                all.appendSlice(p.a, if (inner.not) p.inverse(inner.ranges) else inner.ranges) catch core.oom();
                continue;
            }
            if (p.s[p.i] == '\\') {
                p.i += 1;
                if (p.i == p.s.len) return p.bad("end pattern at escape");
                if (try p.classEscape()) |x| {
                    all.appendSlice(p.a, if (x.not) p.inverse(x.ranges) else x.ranges) catch core.oom();
                    continue;
                }
                p.i -= 1;
            }
            const lo = try p.member();
            var hi = lo;
            if (p.i + 1 < p.s.len and p.s[p.i] == '-' and p.s[p.i + 1] != ']') {
                const back = p.i;
                p.i += 1;
                if (p.s[p.i] == '[' or (p.s[p.i] == '\\' and p.i + 1 < p.s.len and std.mem.indexOfScalar(u8, "dDwWsShHpP", p.s[p.i + 1]) != null)) {
                    p.i = back;
                } else hi = try p.member();
            }
            if (hi < lo) return p.bad("empty range in char class");
            all.append(p.a, .{ lo, hi }) catch core.oom();
        }
        return .{ .ranges = all.items, .not = not };
    }

    /// The part of a class after "&&", up to and with the "]".
    fn classRest(p: *Parser, depth: usize) Error![]const Range {
        const x = try p.class(depth + 1);
        return if (x.not) p.inverse(x.ranges) else p.sorted(x.ranges);
    }

    fn member(p: *Parser) Error!u21 {
        if (p.at("\\")) return if (p.at("b")) 8 else p.charEscape();
        return p.char();
    }

    fn sorted(p: *Parser, x: []const Range) []const Range {
        const y = p.a.dupe(Range, x) catch core.oom();
        std.mem.sort(Range, y, {}, struct {
            fn less(_: void, a: Range, b: Range) bool {
                return a[0] < b[0];
            }
        }.less);
        return y;
    }

    fn inverse(p: *Parser, x: []const Range) []const Range {
        var out: std.ArrayListUnmanaged(Range) = .empty;
        var next: u21 = 0;
        for (p.sorted(x)) |r| {
            if (r[0] > next) out.append(p.a, .{ next, r[0] - 1 }) catch core.oom();
            if (r[1] >= next) next = @min(r[1], 0x10ffff) + 1;
        }
        if (next <= 0x10ffff) out.append(p.a, .{ next, 0x10ffff }) catch core.oom();
        return out.items;
    }

    fn both(p: *Parser, x: []const Range, y: []const Range) []const Range {
        var out: std.ArrayListUnmanaged(Range) = .empty;
        for (x) |a| for (y) |b| {
            const lo = @max(a[0], b[0]);
            const hi = @min(a[1], b[1]);
            if (lo <= hi) out.append(p.a, .{ lo, hi }) catch core.oom();
        };
        return out.items;
    }
};

const digit = [_]Range{.{ '0', '9' }};
const xdigit = [_]Range{ .{ '0', '9' }, .{ 'A', 'F' }, .{ 'a', 'f' } };
const space = [_]Range{ .{ 9, 13 }, .{ ' ', ' ' }, .{ 0x85, 0x85 }, .{ 0xa0, 0xa0 }, .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200a }, .{ 0x2028, 0x2029 }, .{ 0x202f, 0x202f }, .{ 0x205f, 0x205f }, .{ 0x3000, 0x3000 } };
// Beyond ASCII these three ask the shared tables; see `Machine.inSet`.
const word = [_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' }, special(.word) };
const alpha = [_]Range{ .{ 'A', 'Z' }, .{ 'a', 'z' }, special(.word) };
const alnum = [_]Range{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ 'a', 'z' }, special(.word) };
const upper = [_]Range{ .{ 'A', 'Z' }, special(.upper) };
const lower = [_]Range{ .{ 'a', 'z' }, special(.lower) };

/// Ranges past the last character that stand for a question to the shared tables.
const Special = enum(u21) { word = 0x110000, upper, lower };
fn special(s: Special) Range {
    return .{ @intFromEnum(s), @intFromEnum(s) };
}

fn named(name: []const u8) ?[]const Range {
    const table = .{
        .{ "alpha", &alpha },     .{ "l", &alpha },          .{ "letter", &alpha },    .{ "alphabetic", &alpha }, .{ "digit", &digit },
        .{ "nd", &digit },        .{ "n", &digit },          .{ "alnum", &alnum },     .{ "upper", &upper },      .{ "lu", &upper },
        .{ "uppercase", &upper }, .{ "lower", &lower },      .{ "ll", &lower },        .{ "lowercase", &lower },  .{ "space", &space },
        .{ "whitespace", &space }, .{ "z", &space },         .{ "zs", &space },        .{ "xdigit", &xdigit },    .{ "word", &word },
        .{ "punct", &punct },     .{ "p", &punct },          .{ "blank", &blank },     .{ "cntrl", &cntrl },      .{ "cc", &cntrl },
        .{ "print", &print },     .{ "graph", &graph },      .{ "ascii", &ascii },     .{ "any", &any },          .{ "s", &symbol },
    };
    inline for (table) |t| if (std.ascii.eqlIgnoreCase(name, t[0])) return t[1];
    return null;
}
const punct = [_]Range{ .{ '!', '#' }, .{ '%', '*' }, .{ ',', '/' }, .{ ':', ';' }, .{ '?', '@' }, .{ '[', ']' }, .{ '_', '_' }, .{ '{', '{' }, .{ '}', '}' }, .{ 0xa1, 0xa1 }, .{ 0xa7, 0xa7 }, .{ 0xab, 0xab }, .{ 0xb6, 0xb7 }, .{ 0xbb, 0xbb }, .{ 0xbf, 0xbf }, .{ 0x2010, 0x2027 }, .{ 0x2030, 0x205e }, .{ 0x3001, 0x3003 }, .{ 0x3008, 0x3011 } };
const symbol = [_]Range{ .{ '$', '$' }, .{ '+', '+' }, .{ '<', '>' }, .{ '^', '^' }, .{ '`', '`' }, .{ '|', '|' }, .{ '~', '~' }, .{ 0x20a0, 0x20c0 }, .{ 0x2190, 0x23ff }, .{ 0x2500, 0x27bf }, .{ 0x1f000, 0x1faff } };
const blank = [_]Range{ .{ 9, 9 }, .{ ' ', ' ' }, .{ 0xa0, 0xa0 }, .{ 0x2000, 0x200a }, .{ 0x3000, 0x3000 } };
const cntrl = [_]Range{ .{ 0, 31 }, .{ 127, 159 } };
const print = [_]Range{ .{ 32, 126 }, .{ 0xa0, 0x10ffff } };
const graph = [_]Range{ .{ 33, 126 }, .{ 0xa1, 0x10ffff } };
const ascii = [_]Range{.{ 0, 127 }};
const any = [_]Range{.{ 0, 0x10ffff }};

// ── The program ─────────────────────────────────────────────────────────────

const Compiler = struct {
    r: *Regex,
    a: std.mem.Allocator,

    fn op(c: *Compiler, o: Op) void {
        c.r.ops.append(c.a, o) catch core.oom();
    }

    fn here(c: *Compiler) u32 {
        return @intCast(c.r.ops.items.len);
    }

    fn slot(c: *Compiler) u32 {
        c.r.slots += 1;
        return c.r.slots - 1;
    }

    fn emit(c: *Compiler, n: *const Node) Error!void {
        const ops = &c.r.ops;
        if (ops.items.len > 500_000) {
            Regex.why = "too big pattern";
            return error.BadPattern;
        }
        switch (n.*) {
            .empty => {},
            .char => |x| {
                if (x.icase) {
                    c.r.sets.append(c.a, .{ .ranges = c.a.dupe(Range, &.{.{ x.c, x.c }}) catch core.oom(), .icase = true }) catch core.oom();
                    c.op(.{ .set = @intCast(c.r.sets.items.len - 1) });
                } else c.op(.{ .char = x.c });
            },
            .op => |x| c.op(x),
            .set => |x| c.op(.{ .set = x.n }),
            .seq => |list| for (list) |x| try c.emit(x),
            .alt => |list| {
                var ends: std.ArrayListUnmanaged(u32) = .empty;
                for (list, 0..) |x, i| {
                    if (i + 1 == list.len) {
                        try c.emit(x);
                        break;
                    }
                    const s = c.here();
                    c.op(.{ .split = .{ s + 1, 0 } });
                    try c.emit(x);
                    ends.append(c.a, c.here()) catch core.oom();
                    c.op(.{ .jump = 0 });
                    ops.items[s].split[1] = c.here();
                }
                for (ends.items) |e| ops.items[e].jump = c.here();
            },
            .group => |g| {
                c.op(.{ .save = 2 * g.n });
                try c.emit(g.x);
                c.op(.{ .save = 2 * g.n + 1 });
            },
            .back => |g| c.op(.{ .back = g }),
            .atomic => |x| {
                const s = c.here();
                c.op(.{ .atomic = 0 });
                try c.emit(x);
                c.op(.match);
                ops.items[s].atomic = c.here();
            },
            .look => |l| {
                const w = width(l.x);
                if (l.behind and w[1] == null) {
                    Regex.why = "invalid pattern in look-behind";
                    return error.BadPattern;
                }
                const s = c.here();
                c.op(.match);
                try c.emit(l.x);
                c.op(.match);
                ops.items[s] = .{ .look = .{ .to = c.here(), .behind = l.behind, .not = l.not, .min = w[0], .max = w[1] orelse 0 } };
            },
            .repeat => |q| {
                for (0..q.min) |_| try c.emit(q.x);
                if (q.max) |max| {
                    var skips: std.ArrayListUnmanaged(u32) = .empty;
                    for (q.min..max) |_| {
                        skips.append(c.a, c.here()) catch core.oom();
                        c.op(.{ .split = .{ 0, 0 } });
                        try c.emit(q.x);
                    }
                    for (skips.items) |s| c.fork(s, s + 1, c.here(), q.lazy);
                    return;
                }
                const s = c.here();
                c.op(.{ .split = .{ 0, 0 } });
                const check = width(q.x)[0] == 0;
                const mark = if (check) c.slot() else 0;
                if (check) c.op(.{ .save = mark });
                try c.emit(q.x);
                if (check) c.op(.{ .progress = mark });
                c.op(.{ .jump = s });
                c.fork(s, s + 1, c.here(), q.lazy);
            },
        }
    }

    fn fork(c: *Compiler, at: u32, in: u32, past: u32, lazy: bool) void {
        c.r.ops.items[at] = .{ .split = if (lazy) .{ past, in } else .{ in, past } };
    }
};

/// The fewest and most characters a part can match; null for any number.
fn width(n: *const Node) struct { u32, ?u32 } {
    switch (n.*) {
        .op => |x| return if (x == .any or x == .any_nl) .{ 1, 1 } else .{ 0, 0 },
        .empty, .look => return .{ 0, 0 },
        .char, .set => return .{ 1, 1 },
        .back => return .{ 0, null },
        .group => |g| return width(g.x),
        .atomic => |x| return width(x),
        .seq => |list| {
            var min: u32 = 0;
            var max: ?u32 = 0;
            for (list) |x| {
                const w = width(x);
                min +|= w[0];
                max = if (max != null and w[1] != null) max.? +| w[1].? else null;
            }
            return .{ min, max };
        },
        .alt => |list| {
            var min: u32 = std.math.maxInt(u32);
            var max: ?u32 = 0;
            for (list) |x| {
                const w = width(x);
                min = @min(min, w[0]);
                max = if (max != null and w[1] != null) @max(max.?, w[1].?) else null;
            }
            return .{ min, max };
        },
        .repeat => |q| {
            const w = width(q.x);
            return .{ w[0] *| q.min, if (w[1] == 0) 0 else if (q.max != null and w[1] != null) w[1].? *| q.max.? else null };
        },
    }
}

const Machine = struct {
    r: *const Regex,
    t: []const u8,
    caps: []usize = &.{},
    trail: std.ArrayListUnmanaged(Undo) = .empty,
    /// Patterns can need more time than there is. This many steps are enough for all
    /// sensible ones.
    steps: usize,

    const Undo = union(enum) {
        go: struct { pc: u32, i: usize },
        slot: struct { n: u32, old: usize },
    };

    fn deinit(m: *Machine) void {
        m.trail.deinit(gpa);
        gpa.free(m.caps);
    }

    fn set(m: *Machine, n: u32, v: usize) void {
        m.trail.append(gpa, .{ .slot = .{ .n = n, .old = m.caps[n] } }) catch core.oom();
        m.caps[n] = v;
    }

    /// Where a match from `pc` at `from` ends, if there is one that ends at `must`.
    fn run(m: *Machine, start: u32, from: usize, must: ?usize) error{TooHard}!?usize {
        const base = m.trail.items.len;
        var pc = start;
        var i = from;
        const ops = m.r.ops.items;
        const t = m.t;
        while (true) {
            if (m.steps == 0) return error.TooHard;
            m.steps -= 1;
            const ok = switch (ops[pc]) {
                .char => |c| blk: {
                    if (i == t.len) break :blk false;
                    if (c < 0x80) {
                        if (t[i] != c) break :blk false;
                        i += 1;
                        break :blk true;
                    }
                    const x = m.charAt(i);
                    i += x.len;
                    break :blk x.cp == c;
                },
                .any, .any_nl => blk: {
                    if (i == t.len or (ops[pc] == .any and t[i] == '\n')) break :blk false;
                    i += len(t[i..]);
                    break :blk true;
                },
                .set => |n| blk: {
                    if (i == t.len) break :blk false;
                    const x = m.charAt(i);
                    i += x.len;
                    break :blk inSet(m.r.sets.items[n], x.cp);
                },
                .split => |s| {
                    m.trail.append(gpa, .{ .go = .{ .pc = s[1], .i = i } }) catch core.oom();
                    pc = s[0];
                    continue;
                },
                .jump => |to| {
                    pc = to;
                    continue;
                },
                .save => |n| blk: {
                    m.set(n, i);
                    break :blk true;
                },
                .progress => |n| m.caps[n] != i,
                .begin => i == 0,
                .end => i == t.len,
                .end_nl => i == t.len or (i + 1 == t.len and t[i] == '\n'),
                .line_begin => i == 0 or (t[i - 1] == '\n' and i < t.len),
                .line_end => i == t.len or t[i] == '\n',
                .word => |w| m.boundary(i) == w,
                .last => i == from,
                .back => |g| blk: {
                    const a = m.caps[2 * g];
                    const b = m.caps[2 * g + 1];
                    if (a == none or b == none or !std.mem.startsWith(u8, t[i..], t[a..b])) break :blk false;
                    i += b - a;
                    break :blk true;
                },
                .atomic => |to| blk: {
                    i = (try m.run(pc + 1, i, null)) orelse break :blk false;
                    pc = to;
                    continue;
                },
                .look => |l| blk: {
                    var found = false;
                    if (!l.behind) {
                        found = (try m.run(pc + 1, i, null)) != null;
                    } else {
                        var at = i;
                        var n: usize = 0;
                        while (!found) : (n += 1) {
                            if (n >= l.min) found = (try m.run(pc + 1, at, i)) != null;
                            if (n == l.max or at == 0) break;
                            at -= 1;
                            while (at > 0 and t[at] & 0xc0 == 0x80) at -= 1;
                        }
                    }
                    if (found == l.not) break :blk false;
                    pc = l.to;
                    continue;
                },
                .match => {
                    if (must == null or must.? == i) {
                        // What is left to try is given up, but captures must still be
                        // undone if something before this fails.
                        var n = base;
                        for (m.trail.items[base..]) |u| if (u == .slot) {
                            m.trail.items[n] = u;
                            n += 1;
                        };
                        m.trail.items.len = n;
                        return i;
                    }
                    if (!m.back(base, &pc, &i)) return null;
                    continue;
                },
            };
            if (ok) {
                pc += 1;
            } else if (!m.back(base, &pc, &i)) return null;
        }
    }

    fn back(m: *Machine, base: usize, pc: *u32, i: *usize) bool {
        while (m.trail.items.len > base) switch (m.trail.pop().?) {
            .slot => |s| m.caps[s.n] = s.old,
            .go => |g| {
                pc.* = g.pc;
                i.* = g.i;
                return true;
            },
        };
        return false;
    }

    fn charAt(m: *Machine, i: usize) core.text.Char {
        if (m.t[i] < 0x80) return .{ .cp = m.t[i], .len = 1 };
        return core.text.decode(m.t[i..]) orelse .{ .cp = 0xfffd, .len = 1 };
    }

    fn boundary(m: *Machine, i: usize) bool {
        var before = false;
        if (i > 0) {
            var k = i - 1;
            while (k > 0 and m.t[k] & 0xc0 == 0x80) k -= 1;
            before = lib.isWord(m.charAt(k).cp);
        }
        return before != (i < m.t.len and lib.isWord(m.charAt(i).cp));
    }
};

fn inSet(s: Set, c: u21) bool {
    if (inRanges(s.ranges, c)) return !s.not;
    if (s.icase and (inRanges(s.ranges, @intCast(lib.upper(c))) or inRanges(s.ranges, @intCast(lib.lowerOf(c))))) return !s.not;
    return s.not;
}

fn inRanges(ranges: []const Range, c: u21) bool {
    for (ranges) |r| {
        if (c >= r[0] and c <= r[1]) return true;
        if (r[0] > 0x10ffff and c >= 0x80) switch (@as(Special, @enumFromInt(r[0]))) {
            .word => if (lib.isWord(c)) return true,
            .upper => if (lib.lowerOf(c) != c) return true,
            .lower => if (lib.upper(c) != c) return true,
        };
    }
    return false;
}
