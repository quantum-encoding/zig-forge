//! POSIX extended regular expressions over a `Text`, one line at a time.
//!
//! The answer is the leftmost match and, of those, the longest, as POSIX says and grep and sed
//! give. Matching simulates all threads of the automaton at once, so time is linear in the
//! text whatever the pattern: there is no backtracking to blow up. A search is a state that
//! runs for as many bytes as it is told and can be continued, so a search of a huge file never
//! holds the editor up.
//!
//! Groups are needed only to replace. They are worked out afterwards, from the span matched,
//! by the POSIX rule: each part of the pattern, from the left, takes as much as it can.
//!
//! Syntax: literals, `.`, `[...]` with ranges and classes, `^`, `$`, `(...)`, `|`, `*`, `+`,
//! `?`, `{m,n}`, the GNU escapes `\w \W \s \S \b \B \< \>`, and `\d \D \t`. A backslash inside
//! `[...]` is an ordinary character, as POSIX has it. Not supported: back-references in the
//! pattern, equivalence classes, collating names longer than a character, matches across lines.
//! A byte that is not UTF-8 matches nothing, not even `.`.

const std = @import("std");
const utf8 = @import("utf8.zig");
const unicode = @import("unicode.zig");
const text_mod = @import("text.zig");

const Allocator = std.mem.Allocator;
const Text = text_mod.Text;
const Unit = utf8.Unit;

pub const max_pattern = 4096;
pub const max_groups = 9;
const max_nesting = 64;
const max_repeat = 1000;
const max_program = 20_000;
/// Longest match whose groups are worked out.
pub const max_capture_span = 1 << 16;

pub const CompileError = error{
    OutOfMemory,
    PatternTooLong,
    PatternTooComplex,
    NotUtf8,
    TrailingBackslash,
    UnmatchedParen,
    UnmatchedBracket,
    BadRange,
    BadClass,
    BadRepeat,
    NothingToRepeat,
    BackReference,
    Newline,
    UnknownEscape,
};

pub fn describe(e: CompileError) []const u8 {
    return switch (e) {
        error.OutOfMemory => "out of memory",
        error.PatternTooLong => "the pattern is too long",
        error.PatternTooComplex => "the pattern is too complex",
        error.NotUtf8 => "the pattern is not UTF-8",
        error.TrailingBackslash => "backslash at the end",
        error.UnmatchedParen => "unmatched ( or )",
        error.UnmatchedBracket => "unmatched [",
        error.BadRange => "range end before its start",
        error.BadClass => "unknown [:class:]",
        error.BadRepeat => "bad {m,n}",
        error.NothingToRepeat => "nothing to repeat before *, + or ?",
        error.BackReference => "back-references are not supported in a pattern",
        error.Newline => "a match stays within one line",
        error.UnknownEscape => "unknown escape",
    };
}

pub const Options = struct {
    ignore_case: bool = false,
    /// The pattern is plain text.
    literal: bool = false,
};

const Assert = enum { bol, eol, word, not_word, word_start, word_end };

const ClassBit = enum(u4) { alpha, digit, alnum, upper, lower, space, blank, punct, print, graph, cntrl, xdigit, word };

fn inClass(c: ClassBit, cp: u21) bool {
    return switch (c) {
        .alpha => unicode.isAlpha(cp),
        .digit => unicode.isDigit(cp),
        .alnum => unicode.isAlnum(cp),
        .upper => unicode.isUpper(cp),
        .lower => unicode.isLower(cp),
        .space => unicode.isSpace(cp),
        .blank => cp == ' ' or cp == '\t' or (cp >= 0x80 and unicode.isSpace(cp) and cp != 0x85 and cp != 0x2028 and cp != 0x2029),
        .punct => unicode.isPunct(cp),
        .print => cp >= 0x20 and !(cp >= 0x7F and cp < 0xA0),
        .graph => cp > 0x20 and !(cp >= 0x7F and cp < 0xA0) and !unicode.isSpace(cp),
        .cntrl => cp < 0x20 or (cp >= 0x7F and cp < 0xA0),
        .xdigit => cp < 0x80 and std.ascii.isHex(@intCast(cp)),
        .word => unicode.isWord(cp),
    };
}

const Range = struct { lo: u21, hi: u21 };

const Set = struct {
    ranges: []const Range,
    classes: u16,
    /// Classes whose complement is in the set (`\W`, `\S`, `\D`).
    not_classes: u16 = 0,
    negated: bool,
    fold: bool,
    ascii: u128 = 0,

    fn plain(s: *const Set, cp: u21) bool {
        for (s.ranges) |r| if (cp >= r.lo and cp <= r.hi) return true;
        inline for (std.enums.values(ClassBit)) |c| {
            const bit = @as(u16, 1) << @backingInt(c);
            if (s.classes & bit != 0 and inClass(c, cp)) return true;
            if (s.not_classes & bit != 0 and !inClass(c, cp)) return true;
        }
        return false;
    }

    fn slow(s: *const Set, cp: u21) bool {
        var in = s.plain(cp);
        if (!in and s.fold) {
            var buf: [8]u21 = undefined;
            for (unicode.caseVariants(cp, &buf)) |v| in = in or s.plain(v);
        }
        return in != s.negated;
    }

    fn has(s: *const Set, cp: u21) bool {
        if (cp < 128) return s.ascii >> @intCast(cp) & 1 != 0;
        return s.slow(cp);
    }
};

const NodeId = u32;
const no_max = std.math.maxInt(u32);

const Node = union(enum) {
    empty,
    char: u21,
    any,
    set: u32,
    assert: Assert,
    group: struct { child: NodeId, index: u32 },
    cat: []const NodeId,
    alt: []const NodeId,
    repeat: struct { child: NodeId, min: u32, max: u32 },
};

const Inst = union(enum) {
    char: u21,
    any,
    set: u32,
    assert: Assert,
    split: struct { a: u32, b: u32 },
    jump: u32,
    match,
};

pub const Regex = struct {
    arena: std.heap.ArenaAllocator.State,
    gpa: Allocator,
    nodes: []const Node,
    root: NodeId,
    sets: []const Set,
    prog: []const Inst,
    groups: u32,
    /// Bytes a match can start with; null when it can be empty or start anywhere.
    first: ?[256]bool,
    /// The only byte a match can start with, when there is just one.
    first_byte: ?u8,
    /// The whole pattern, when it is nothing but characters.
    needle: []const u8,

    pub fn compile(gpa: Allocator, pattern: []const u8, opts: Options) CompileError!Regex {
        if (pattern.len > max_pattern) return error.PatternTooLong;
        if (!std.unicode.utf8ValidateSlice(pattern)) return error.NotUtf8;
        if (std.mem.indexOfScalar(u8, pattern, '\n') != null) return error.Newline;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var p: Parser = .{ .a = a, .s = pattern, .opts = opts };
        const root = if (opts.literal) try p.literal() else blk: {
            const n = try p.alternation(0);
            if (p.at < p.s.len) return error.UnmatchedParen;
            break :blk n;
        };
        var c: Compiler = .{ .a = a, .nodes = p.nodes.items };
        try c.emit(root);
        try c.add(.match);
        var re: Regex = .{
            .arena = undefined,
            .gpa = gpa,
            .nodes = p.nodes.items,
            .root = root,
            .sets = p.sets.items,
            .prog = c.prog.items,
            .groups = p.group_count,
            .first = null,
            .first_byte = null,
            .needle = "",
        };
        try re.findFirst(a);
        re.needle = try plainText(a, re.nodes, root);
        re.arena = arena.state;
        return re;
    }

    pub fn deinit(re: *Regex) void {
        re.arena.promote(re.gpa).deinit();
        re.* = undefined;
    }

    fn plainText(a: Allocator, nodes: []const Node, root: NodeId) ![]const u8 {
        const items: []const NodeId = switch (nodes[root]) {
            .cat => |c| c,
            else => &.{root},
        };
        var out: std.ArrayListUnmanaged(u8) = .empty;
        for (items) |i| switch (nodes[i]) {
            .char => |cp| {
                var b: [4]u8 = undefined;
                try out.appendSlice(a, utf8.encode(cp, &b));
            },
            else => return "",
        };
        return out.items;
    }

    /// Which bytes a match can begin with, from what is reachable before any input is read.
    fn findFirst(re: *Regex, a: Allocator) !void {
        var first: [256]bool = @splat(false);
        const seen = try a.alloc(bool, re.prog.len);
        @memset(seen, false);
        var stack: std.ArrayListUnmanaged(u32) = .empty;
        try stack.append(a, 0);
        while (stack.pop()) |pc| {
            if (seen[pc]) continue;
            seen[pc] = true;
            switch (re.prog[pc]) {
                .match => return,
                .jump => |t| try stack.append(a, t),
                .split => |s| {
                    try stack.append(a, s.a);
                    try stack.append(a, s.b);
                },
                .assert => try stack.append(a, pc + 1),
                .any => @memset(&first, true),
                .char => |cp| {
                    var b: [4]u8 = undefined;
                    first[utf8.encode(cp, &b)[0]] = true;
                },
                .set => |i| {
                    for (0..128) |b| {
                        if (re.sets[i].has(@intCast(b))) first[b] = true;
                    }
                    @memset(first[128..], true);
                },
            }
        }
        re.first = first;
        var only: ?u8 = null;
        for (first, 0..) |f, b| {
            if (!f) continue;
            if (only != null) return;
            only = @intCast(b);
        }
        re.first_byte = only;
    }

    fn step(re: *const Regex, inst: Inst, u: Unit) bool {
        if (!u.valid) return false;
        return switch (inst) {
            .char => |cp| u.cp == cp,
            .any => true,
            .set => |i| re.sets[i].has(u.cp),
            else => false,
        };
    }
};

fn holds(a: Assert, prev: ?Unit, next: ?Unit) bool {
    const wp = if (prev) |u| u.valid and unicode.isWord(u.cp) else false;
    const wn = if (next) |u| u.valid and unicode.isWord(u.cp) else false;
    return switch (a) {
        .bol => prev == null,
        .eol => next == null,
        .word => wp != wn,
        .not_word => wp == wn,
        .word_start => !wp and wn,
        .word_end => wp and !wn,
    };
}

const Parser = struct {
    a: Allocator,
    s: []const u8,
    at: usize = 0,
    opts: Options,
    nodes: std.ArrayListUnmanaged(Node) = .empty,
    sets: std.ArrayListUnmanaged(Set) = .empty,
    group_count: u32 = 0,

    fn node(p: *Parser, n: Node) CompileError!NodeId {
        try p.nodes.append(p.a, n);
        return @intCast(p.nodes.items.len - 1);
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.at < p.s.len) p.s[p.at] else null;
    }

    fn nextChar(p: *Parser) u21 {
        const u = utf8.decode(p.s[p.at..]);
        p.at += u.len;
        return u.cp;
    }

    fn char(p: *Parser, cp: u21) CompileError!NodeId {
        if (p.opts.ignore_case) {
            var buf: [8]u21 = undefined;
            const vs = unicode.caseVariants(cp, &buf);
            if (vs.len > 0) {
                const rs = try p.a.alloc(Range, vs.len + 1);
                rs[0] = .{ .lo = cp, .hi = cp };
                for (vs, rs[1..]) |v, *r| r.* = .{ .lo = v, .hi = v };
                return p.set(.{ .ranges = rs, .classes = 0, .negated = false, .fold = false });
            }
        }
        return p.node(.{ .char = cp });
    }

    fn set(p: *Parser, s: Set) CompileError!NodeId {
        var full = s;
        for (0..128) |b| {
            if (full.slow(@intCast(b))) full.ascii |= @as(u128, 1) << @intCast(b);
        }
        try p.sets.append(p.a, full);
        return p.node(.{ .set = @intCast(p.sets.items.len - 1) });
    }

    fn class(p: *Parser, c: ClassBit, not: bool) CompileError!NodeId {
        const bit = @as(u16, 1) << @backingInt(c);
        return p.set(.{ .ranges = &.{}, .classes = bit, .negated = not, .fold = false });
    }

    fn literal(p: *Parser) CompileError!NodeId {
        var items: std.ArrayListUnmanaged(NodeId) = .empty;
        while (p.at < p.s.len) try items.append(p.a, try p.char(p.nextChar()));
        return p.node(.{ .cat = items.items });
    }

    fn alternation(p: *Parser, depth: usize) CompileError!NodeId {
        if (depth > max_nesting) return error.PatternTooComplex;
        var items: std.ArrayListUnmanaged(NodeId) = .empty;
        try items.append(p.a, try p.sequence(depth));
        while (p.peek() == '|') {
            p.at += 1;
            try items.append(p.a, try p.sequence(depth));
        }
        return if (items.items.len == 1) items.items[0] else p.node(.{ .alt = items.items });
    }

    fn sequence(p: *Parser, depth: usize) CompileError!NodeId {
        var items: std.ArrayListUnmanaged(NodeId) = .empty;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            var n = try p.atom(depth);
            var stacked: usize = 0;
            while (p.peek()) |op| {
                const rep: struct { min: u32, max: u32 } = switch (op) {
                    '*' => .{ .min = 0, .max = no_max },
                    '+' => .{ .min = 1, .max = no_max },
                    '?' => .{ .min = 0, .max = 1 },
                    '{' => {
                        const r = try p.interval() orelse break;
                        stacked += 1;
                        if (stacked > max_nesting) return error.PatternTooComplex;
                        n = try p.node(.{ .repeat = .{ .child = n, .min = r[0], .max = r[1] } });
                        continue;
                    },
                    else => break,
                };
                p.at += 1;
                stacked += 1;
                if (stacked > max_nesting) return error.PatternTooComplex;
                n = try p.node(.{ .repeat = .{ .child = n, .min = rep.min, .max = rep.max } });
            }
            try items.append(p.a, n);
        }
        return switch (items.items.len) {
            0 => p.node(.empty),
            1 => items.items[0],
            else => p.node(.{ .cat = items.items }),
        };
    }

    /// `{m}`, `{m,}`, `{,n}` or `{m,n}` here, or null when the brace is an ordinary character.
    fn interval(p: *Parser) CompileError!?[2]u32 {
        var i = p.at + 1;
        const lo = p.number(&i);
        var hi = lo;
        if (i < p.s.len and p.s[i] == ',') {
            i += 1;
            hi = p.number(&i) orelse no_max;
            if (lo == null and hi.? == no_max) return null;
        } else if (lo == null) return null;
        if (i >= p.s.len or p.s[i] != '}') return null;
        const min = lo orelse 0;
        const max = hi.?;
        if (min > max or min > max_repeat or (max > max_repeat and max != no_max)) return error.BadRepeat;
        p.at = i + 1;
        return .{ min, max };
    }

    fn number(p: *const Parser, i: *usize) ?u32 {
        const start = i.*;
        var v: u32 = 0;
        while (i.* < p.s.len and std.ascii.isDigit(p.s[i.*])) : (i.* += 1) {
            v = @min(v * 10 + (p.s[i.*] - '0'), max_repeat + 1);
        }
        return if (i.* == start) null else v;
    }

    fn atom(p: *Parser, depth: usize) CompileError!NodeId {
        const c = p.nextChar();
        switch (c) {
            '(' => {
                p.group_count += 1;
                const index = p.group_count;
                const child = try p.alternation(depth + 1);
                if (p.peek() != ')') return error.UnmatchedParen;
                p.at += 1;
                return p.node(.{ .group = .{ .child = child, .index = index } });
            },
            '.' => return p.node(.any),
            '^' => return p.node(.{ .assert = .bol }),
            '$' => return p.node(.{ .assert = .eol }),
            '[' => return p.bracket(),
            '*', '+', '?' => return error.NothingToRepeat,
            '{' => {
                p.at -= 1;
                const is_interval = try p.interval() != null;
                if (is_interval) return error.NothingToRepeat;
                p.at += 1;
                return p.char('{');
            },
            '\\' => {
                if (p.at >= p.s.len) return error.TrailingBackslash;
                const e = p.nextChar();
                return switch (e) {
                    'w' => p.class(.word, false),
                    'W' => p.class(.word, true),
                    's' => p.class(.space, false),
                    'S' => p.class(.space, true),
                    'd' => p.class(.digit, false),
                    'D' => p.class(.digit, true),
                    'b' => p.node(.{ .assert = .word }),
                    'B' => p.node(.{ .assert = .not_word }),
                    '<' => p.node(.{ .assert = .word_start }),
                    '>' => p.node(.{ .assert = .word_end }),
                    't' => p.node(.{ .char = '\t' }),
                    'n' => error.Newline,
                    '1'...'9' => error.BackReference,
                    else => if (e < 0x80 and std.ascii.isPunctuation(@intCast(e)) and e != '`' and e != '\'')
                        p.char(e)
                    else
                        error.UnknownEscape,
                };
            },
            else => return p.char(c),
        }
    }

    /// After `[`.
    fn bracket(p: *Parser) CompileError!NodeId {
        var ranges: std.ArrayListUnmanaged(Range) = .empty;
        var classes: u16 = 0;
        const negated = p.peek() == '^';
        if (negated) p.at += 1;
        var first = true;
        while (true) : (first = false) {
            const c = p.peek() orelse return error.UnmatchedBracket;
            if (c == ']' and !first) {
                p.at += 1;
                break;
            }
            if (c == '[' and p.at + 1 < p.s.len and p.s[p.at + 1] == ':') {
                const end = std.mem.indexOfPos(u8, p.s, p.at + 2, ":]") orelse return error.UnmatchedBracket;
                const name = p.s[p.at + 2 .. end];
                const bit = std.meta.stringToEnum(ClassBit, name) orelse return error.BadClass;
                if (bit == .word) return error.BadClass;
                classes |= @as(u16, 1) << @backingInt(bit);
                p.at = end + 2;
                continue;
            }
            const lo = try p.bracketChar();
            var hi = lo;
            if (p.peek() == '-' and p.at + 1 < p.s.len and p.s[p.at + 1] != ']') {
                p.at += 1;
                hi = try p.bracketChar();
                if (hi < lo) return error.BadRange;
            }
            try ranges.append(p.a, .{ .lo = lo, .hi = hi });
        }
        return p.set(.{ .ranges = ranges.items, .classes = classes, .negated = negated, .fold = p.opts.ignore_case });
    }

    fn bracketChar(p: *Parser) CompileError!u21 {
        if (p.at >= p.s.len) return error.UnmatchedBracket;
        if (p.s[p.at] == '[' and p.at + 1 < p.s.len and (p.s[p.at + 1] == '.' or p.s[p.at + 1] == '=')) {
            const mark = p.s[p.at + 1];
            p.at += 2;
            if (p.at >= p.s.len) return error.UnmatchedBracket;
            const cp = p.nextChar();
            if (p.at + 1 >= p.s.len or p.s[p.at] != mark or p.s[p.at + 1] != ']') return error.BadClass;
            p.at += 2;
            return cp;
        }
        return p.nextChar();
    }
};

const Compiler = struct {
    a: Allocator,
    nodes: []const Node,
    prog: std.ArrayListUnmanaged(Inst) = .empty,

    fn add(c: *Compiler, i: Inst) CompileError!void {
        if (c.prog.items.len >= max_program) return error.PatternTooComplex;
        try c.prog.append(c.a, i);
    }

    fn here(c: *const Compiler) u32 {
        return @intCast(c.prog.items.len);
    }

    fn emit(c: *Compiler, id: NodeId) CompileError!void {
        switch (c.nodes[id]) {
            .empty => {},
            .char => |cp| try c.add(.{ .char = cp }),
            .any => try c.add(.any),
            .set => |s| try c.add(.{ .set = s }),
            .assert => |k| try c.add(.{ .assert = k }),
            .group => |g| try c.emit(g.child),
            .cat => |items| for (items) |i| try c.emit(i),
            .alt => |items| {
                var ends: std.ArrayListUnmanaged(u32) = .empty;
                for (items, 0..) |i, n| {
                    if (n + 1 == items.len) {
                        try c.emit(i);
                        break;
                    }
                    const s = c.here();
                    try c.add(.{ .split = .{ .a = s + 1, .b = 0 } });
                    try c.emit(i);
                    try ends.append(c.a, c.here());
                    try c.add(.{ .jump = 0 });
                    c.prog.items[s].split.b = c.here();
                }
                for (ends.items) |e| c.prog.items[e] = .{ .jump = c.here() };
            },
            .repeat => |r| {
                // `(((x{9}){9}){9}){9}` must stop at the size limit, not after doing the work.
                for (0..r.min) |_| {
                    const before = c.here();
                    try c.emit(r.child);
                    if (c.here() == before) break;
                }
                if (r.max == no_max) {
                    const s = c.here();
                    try c.add(.{ .split = .{ .a = s + 1, .b = 0 } });
                    try c.emit(r.child);
                    try c.add(.{ .jump = s });
                    c.prog.items[s].split.b = c.here();
                } else {
                    var splits: std.ArrayListUnmanaged(u32) = .empty;
                    for (r.min..r.max) |_| {
                        const s = c.here();
                        try c.add(.{ .split = .{ .a = s + 1, .b = 0 } });
                        try splits.append(c.a, s);
                        try c.emit(r.child);
                        if (c.here() == s + 1) break;
                    }
                    for (splits.items) |s| c.prog.items[s].split.b = c.here();
                }
            },
        }
    }
};

pub const Match = struct {
    start: u64,
    end: u64,

    pub fn eql(a: Match, b: Match) bool {
        return a.start == b.start and a.end == b.end;
    }
};

/// A search in progress. Keeps its place between calls to `run`; the text must not change
/// meanwhile.
pub const Search = struct {
    re: *const Regex,
    gpa: Allocator,
    /// Threads at the current position, ordered by where they started.
    now: List,
    next: List,
    stack: []u32,
    pos: u64,
    prev: ?Unit = null,
    best: ?Match = null,
    started: bool = false,

    const Thread = struct { pc: u32, start: u64 };
    const List = struct {
        items: []Thread,
        len: usize = 0,
        /// `mark[pc] == gen` when pc was already added at this position.
        mark: []u32,
        gen: u32 = 0,

        fn clear(l: *List) void {
            l.len = 0;
            l.gen +%= 1;
            if (l.gen == 0) {
                @memset(l.mark, 0);
                l.gen = 1;
            }
        }
    };

    pub const Outcome = union(enum) {
        found: Match,
        /// The end of the text was reached.
        none,
        /// The budget ran out; call `run` again.
        paused,
    };

    pub fn init(gpa: Allocator, re: *const Regex, from: u64) !Search {
        const n = re.prog.len;
        const threads = try gpa.alloc(Thread, 2 * n);
        errdefer gpa.free(threads);
        const marks = try gpa.alloc(u32, 2 * n);
        errdefer gpa.free(marks);
        @memset(marks, 0);
        const stack = try gpa.alloc(u32, 2 * n + 2);
        var s: Search = .{
            .re = re,
            .gpa = gpa,
            .now = .{ .items = threads[0..n], .mark = marks[0..n] },
            .next = .{ .items = threads[n..], .mark = marks[n..] },
            .stack = stack,
            .pos = from,
        };
        s.now.clear();
        s.next.clear();
        return s;
    }

    pub fn deinit(s: *Search) void {
        const n = s.re.prog.len;
        // `now` and `next` trade places; the allocation starts at the lower one.
        const lo = if (@intFromPtr(s.now.items.ptr) < @intFromPtr(s.next.items.ptr)) &s.now else &s.next;
        s.gpa.free(lo.items.ptr[0 .. 2 * n]);
        s.gpa.free(lo.mark.ptr[0 .. 2 * n]);
        s.gpa.free(s.stack);
        s.* = undefined;
    }

    /// Start again from `from`.
    pub fn restart(s: *Search, from: u64) void {
        s.pos = from;
        s.best = null;
        s.started = false;
        s.now.clear();
        s.next.clear();
    }

    /// Follow everything that needs no input from `pc`, for a thread that started at `start`.
    fn addThread(s: *Search, l: *List, pc0: u32, start: u64, prev: ?Unit, following: ?Unit) void {
        var n: usize = 1;
        s.stack[0] = pc0;
        while (n > 0) {
            n -= 1;
            const pc = s.stack[n];
            if (l.mark[pc] == l.gen) continue;
            l.mark[pc] = l.gen;
            switch (s.re.prog[pc]) {
                .jump => |t| {
                    s.stack[n] = t;
                    n += 1;
                },
                .split => |sp| {
                    s.stack[n] = sp.b;
                    s.stack[n + 1] = sp.a;
                    n += 2;
                },
                .assert => |a| if (holds(a, prev, following)) {
                    s.stack[n] = pc + 1;
                    n += 1;
                },
                .match => {
                    // `run` lets no thread that began after the best match get here, so this one
                    // began at the same place and is longer, or is the first.
                    s.best = .{ .start = start, .end = s.pos };
                },
                else => {
                    l.items[l.len] = .{ .pc = pc, .start = start };
                    l.len += 1;
                },
            }
        }
    }

    /// The unit at `r`, or null at the end of the line's text.
    fn lineUnit(r: *text_mod.Reader) ?Unit {
        const u = r.peek() orelse return null;
        if (u.is('\n')) return null;
        if (u.is('\r')) {
            var ahead = r.*;
            _ = ahead.next();
            if (ahead.peek()) |v| {
                if (v.is('\n')) return null;
            }
        }
        return u;
    }

    /// Search on for about `budget` bytes. Matches begin before `limit`, or anywhere when that
    /// is the end of the text.
    pub fn run(s: *Search, t: *const Text, budget: u64, limit: u64) Outcome {
        if (s.pos > t.len()) return .none;
        var r = t.reader(s.pos);
        const stop = s.pos +| budget;
        if (!s.started) {
            s.started = true;
            s.prev = null;
            var back = r;
            if (back.prev()) |u| {
                if (!u.is('\n')) s.prev = u;
            }
        }
        while (true) {
            if (s.now.len == 0) {
                if (s.best) |m| return .{ .found = m };
                if (s.pos >= limit and limit < t.len()) return .none;
                s.skip(&r);
            }
            if (s.pos >= stop) return .paused;
            const u = lineUnit(&r);
            // A new thread starts here unless an earlier start already matched.
            if (s.best == null and (s.pos < limit or limit >= t.len())) {
                s.addThread(&s.now, 0, s.pos, s.prev, u);
            }
            if (u) |unit| {
                r.off += unit.len;
                s.pos = r.off;
                const following = lineUnit(&r);
                s.next.clear();
                for (s.now.items[0..s.now.len]) |th| {
                    if (s.best) |b| {
                        if (th.start > b.start) break;
                    }
                    if (s.re.step(s.re.prog[th.pc], unit)) s.addThread(&s.next, th.pc + 1, th.start, unit, following);
                }
                std.mem.swap(List, &s.now, &s.next);
                s.prev = unit;
                continue;
            }
            // The end of a line: nothing goes on past it.
            s.now.clear();
            if (s.best) |m| return .{ .found = m };
            const end = r.next() orelse return .none;
            if (end.is('\r')) _ = r.next();
            s.pos = r.off;
            s.prev = null;
        }
    }

    /// With no thread alive, go straight to the next byte that can begin a match or end the
    /// line.
    fn skip(s: *Search, r: *text_mod.Reader) void {
        const first = s.re.first orelse return;
        const from = r.off;
        const most = 1 << 16;
        while (r.off - from < most) {
            const sl = r.slice();
            if (sl.len == 0) break;
            const needle = s.re.needle;
            const n = if (needle.len > 1 and sl.len >= needle.len) blk: {
                // Nothing before where the needle is; at the end of the slice it may go on in
                // the next.
                break :blk std.mem.indexOf(u8, sl, needle) orelse sl.len - (needle.len - 1);
            } else if (s.re.first_byte) |b| blk: {
                // Line ends need no stop when only one byte can begin a match.
                break :blk std.mem.indexOfScalar(u8, sl, b) orelse sl.len;
            } else blk: {
                for (sl, 0..) |b, i| {
                    if (first[b] or b == '\n') break :blk i;
                }
                break :blk sl.len;
            };
            r.off += n;
            if (n < sl.len) break;
        }
        if (r.off == from) return;
        s.pos = r.off;
        var back = r.*;
        const u = back.prev().?;
        s.prev = if (u.is('\n')) null else u;
    }
};

// ---- groups ----

pub const Captures = struct {
    /// Group n is `spans[n]`, relative to the start of the match; group 0 is all of it.
    spans: [max_groups + 1]?[2]u32 = @splat(null),
};

pub const CaptureError = error{ OutOfMemory, TooComplex };

const BitSet = std.DynamicBitSetUnmanaged;

/// Works out which part of a match each group took. `span` is the matched text; `prev` and
/// `following` are the characters around it on its line.
pub const Resolver = struct {
    re: *const Regex,
    a: Allocator,
    span: []const u8,
    prev: ?Unit,
    following: ?Unit,
    out: Captures = .{},
    /// Steps and bytes of working memory, together.
    budget: u64 = 16 << 20,

    fn spend(r: *Resolver, n: u64) CaptureError!void {
        if (r.budget < n) return error.TooComplex;
        r.budget -= n;
    }

    fn unitAt(r: *const Resolver, i: usize) ?Unit {
        return if (i < r.span.len) utf8.decode(r.span[i..]) else r.following;
    }

    fn unitBefore(r: *const Resolver, i: usize) ?Unit {
        return if (i > 0) utf8.decodeLast(r.span[0..i]) else r.prev;
    }

    fn new(r: *Resolver) CaptureError!BitSet {
        try r.spend(r.span.len / 8 + 8);
        return BitSet.initEmpty(r.a, r.span.len + 1);
    }

    fn single(r: *Resolver, i: usize) CaptureError!BitSet {
        var b = try r.new();
        b.set(i);
        return b;
    }

    /// Where `id` can end, starting from any position in `from`; or, `back`, where it can
    /// start to end at any position in `from`.
    fn reach(r: *Resolver, id: NodeId, from: BitSet, back: bool) CaptureError!BitSet {
        switch (r.re.nodes[id]) {
            .empty => return from,
            .char, .any, .set => {
                var out = try r.new();
                var it = from.iterator(.{});
                while (it.next()) |i| {
                    try r.spend(1);
                    if (back) {
                        if (i == 0) continue;
                        const u = utf8.decodeLast(r.span[0..i]);
                        if (r.takes(id, u)) out.set(i - u.len);
                    } else {
                        if (i == r.span.len) continue;
                        const u = utf8.decode(r.span[i..]);
                        if (r.takes(id, u)) out.set(i + u.len);
                    }
                }
                return out;
            },
            .assert => |a| {
                var out = try r.new();
                var it = from.iterator(.{});
                while (it.next()) |i| {
                    try r.spend(1);
                    if (holds(a, r.unitBefore(i), r.unitAt(i))) out.set(i);
                }
                return out;
            },
            .group => |g| return r.reach(g.child, from, back),
            .cat => |items| {
                var s = from;
                if (back) {
                    var i = items.len;
                    while (i > 0) {
                        i -= 1;
                        s = try r.reach(items[i], s, true);
                    }
                } else for (items) |i| {
                    s = try r.reach(i, s, false);
                }
                return s;
            },
            .alt => |items| {
                var out = try r.new();
                for (items) |i| out.setUnion(try r.reach(i, from, back));
                return out;
            },
            .repeat => |rep| return r.reachRepeat(rep.child, rep.min, rep.max, from, back),
        }
    }

    fn reachRepeat(r: *Resolver, child: NodeId, min: u32, max: u32, from: BitSet, back: bool) CaptureError!BitSet {
        var s = from;
        for (0..min) |_| s = try r.reach(child, s, back);
        var all = try s.clone(r.a);
        var n = min;
        while (n < max) : (n += 1) {
            var more = try r.reach(child, s, back);
            // Only what is new can lead anywhere new.
            var fresh = try more.clone(r.a);
            fresh.toggleSet(all);
            fresh.setIntersection(more);
            more = fresh;
            try r.spend(r.span.len / 16 + 8);
            if (more.findFirstSet() == null) break;
            all.setUnion(more);
            s = more;
        }
        return all;
    }

    fn takes(r: *const Resolver, id: NodeId, u: Unit) bool {
        if (!u.valid) return false;
        return switch (r.re.nodes[id]) {
            .char => |cp| u.cp == cp,
            .any => true,
            .set => |s| r.re.sets[s].has(u.cp),
            else => false,
        };
    }

    /// `id` matches exactly from `i` to `j`; record what its groups took.
    fn assign(r: *Resolver, id: NodeId, i: usize, j: usize) CaptureError!void {
        switch (r.re.nodes[id]) {
            .group => |g| {
                if (g.index <= max_groups) r.out.spans[g.index] = .{ @intCast(i), @intCast(j) };
                try r.assign(g.child, i, j);
            },
            .alt => |items| for (items) |k| {
                if ((try r.reach(k, try r.single(i), false)).isSet(j)) return r.assign(k, i, j);
            },
            .cat => |items| {
                // after[k]: where items k.. can start and still end at j.
                const after = try r.a.alloc(BitSet, items.len + 1);
                after[items.len] = try r.single(j);
                var k = items.len;
                while (k > 0) {
                    k -= 1;
                    after[k] = try r.reach(items[k], after[k + 1], true);
                }
                var at = i;
                for (items, 1..) |item, n| {
                    var ends = try r.reach(item, try r.single(at), false);
                    ends.setIntersection(after[n]);
                    const end = lastSet(ends) orelse return;
                    try r.assign(item, at, end);
                    at = end;
                }
            },
            .repeat => |rep| {
                if (!hasGroup(r.re, rep.child)) return;
                var at = i;
                var done: u32 = 0;
                const target = try r.single(j);
                // Past the minimum an unbounded repeat asks the same question every time.
                var steady: ?BitSet = null;
                while (done < rep.max and (at < j or done < rep.min)) : (done += 1) {
                    const min = rep.min -| (done + 1);
                    const max = if (rep.max == no_max) no_max else rep.max - done - 1;
                    const rest = steady orelse try r.reachRepeat(rep.child, min, max, target, true);
                    if (min == 0 and max == no_max) steady = rest;
                    var ends = try r.reach(rep.child, try r.single(at), false);
                    ends.setIntersection(rest);
                    const end = lastSet(ends) orelse return;
                    if (end == at and done >= rep.min) return;
                    try r.assign(rep.child, at, end);
                    at = end;
                }
            },
            else => {},
        }
    }
};

fn lastSet(b: BitSet) ?usize {
    var it = b.iterator(.{ .direction = .reverse });
    return it.next();
}

fn hasGroup(re: *const Regex, id: NodeId) bool {
    return switch (re.nodes[id]) {
        .group => true,
        .cat, .alt => |items| for (items) |i| {
            if (hasGroup(re, i)) break true;
        } else false,
        .repeat => |r| hasGroup(re, r.child),
        else => false,
    };
}

/// The groups of match `m` of `re` in `t`.
pub fn captures(gpa: Allocator, re: *const Regex, t: *const Text, m: Match) CaptureError!Captures {
    var out: Captures = .{};
    const n = m.end - m.start;
    if (n > max_capture_span) return error.TooComplex;
    out.spans[0] = .{ 0, @intCast(n) };
    if (re.groups == 0) return out;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const span = try a.alloc(u8, @intCast(n));
    _ = t.copy(m.start, span);
    var r: Resolver = .{ .re = re, .a = a, .span = span, .prev = null, .following = null };
    var before = t.reader(m.start);
    if (before.prev()) |u| {
        if (!u.is('\n')) r.prev = u;
    }
    var after = t.reader(m.end);
    r.following = Search.lineUnit(&after);
    try r.assign(re.root, 0, span.len);
    r.out.spans[0] = out.spans[0];
    return r.out;
}

// ---- replacement text ----

/// What to put in place of a match: text, `&` or `\0` for the match, `\1` to `\9` for groups,
/// `\n` for the file's line ending, `\t`, and a backslash before anything else to mean itself.
pub const Template = struct {
    parts: []const Part,

    const Part = union(enum) { text: []const u8, group: u8, newline };

    pub const Error = error{ OutOfMemory, TrailingBackslash, NoSuchGroup, UnknownEscape };

    /// Parts point into `arena` memory and `s`.
    pub fn parse(arena: Allocator, s: []const u8, literal: bool, groups: u32) Error!Template {
        var parts: std.ArrayListUnmanaged(Part) = .empty;
        if (literal) {
            try parts.append(arena, .{ .text = s });
            return .{ .parts = parts.items };
        }
        var from: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            if (s[i] != '\\' and s[i] != '&') {
                i += 1;
                continue;
            }
            if (i > from) try parts.append(arena, .{ .text = s[from..i] });
            if (s[i] == '&') {
                try parts.append(arena, .{ .group = 0 });
                i += 1;
            } else {
                if (i + 1 >= s.len) return error.TrailingBackslash;
                const c = s[i + 1];
                switch (c) {
                    '0'...'9' => {
                        if (c - '0' > groups) return error.NoSuchGroup;
                        try parts.append(arena, .{ .group = c - '0' });
                    },
                    'n' => try parts.append(arena, .newline),
                    't' => try parts.append(arena, .{ .text = "\t" }),
                    else => {
                        if (std.ascii.isAlphabetic(c)) return error.UnknownEscape;
                        try parts.append(arena, .{ .text = s[i + 1 ..][0..1] });
                    },
                }
                i += 2;
            }
            from = i;
        }
        if (from < s.len) try parts.append(arena, .{ .text = s[from..] });
        return .{ .parts = parts.items };
    }

    pub fn needsGroups(t: Template) bool {
        for (t.parts) |p| if (p == .group and p.group > 0) return true;
        return false;
    }

    pub fn write(
        tpl: Template,
        gpa: Allocator,
        out: *std.ArrayListUnmanaged(u8),
        t: *const Text,
        m: Match,
        caps: *const Captures,
        newline: []const u8,
    ) error{OutOfMemory}!void {
        for (tpl.parts) |p| switch (p) {
            .text => |s| try out.appendSlice(gpa, s),
            .newline => try out.appendSlice(gpa, newline),
            .group => |g| {
                const span: [2]u64 = if (g == 0) .{ 0, m.end - m.start } else if (caps.spans[g]) |c| .{ c[0], c[1] } else continue;
                const n: usize = std.math.cast(usize, span[1] - span[0]) orelse return error.OutOfMemory;
                const dst = try out.addManyAsSlice(gpa, n);
                _ = t.copy(m.start + span[0], dst);
            },
        };
    }
};
