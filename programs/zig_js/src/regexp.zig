//! ECMA-262 regular expressions: a parser with the Annex B grammar outside /u, and a
//! backtracking matcher over an explicit, memory-accounted stack. Every matcher step is
//! charged to the runtime, so a catastrophic pattern hits the instruction limit.
const std = @import("std");
const unicode = @import("unicode.zig");
const string = @import("string.zig");
const lexer = @import("lexer.zig");
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("value.zig").Error;
const View = string.View;
const String = string.String;
const Allocator = std.mem.Allocator;

pub const Flags = struct {
    indices: bool = false,
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    /// Whole code points: `u` or `v`.
    unicode: bool = false,
    /// `v`: classes are sets, with strings in them.
    sets: bool = false,
    sticky: bool = false,

    /// Null for an unknown or repeated flag, and for `u` beside `v`.
    pub fn parse(s: View) ?Flags {
        var f: Flags = .{};
        for (0..s.len()) |i| {
            const p: *bool = switch (s.at(i)) {
                'd' => &f.indices,
                'g' => &f.global,
                'i' => &f.ignore_case,
                'm' => &f.multiline,
                's' => &f.dot_all,
                'u' => &f.unicode,
                'v' => &f.sets,
                'y' => &f.sticky,
                else => return null,
            };
            if (p.*) return null;
            p.* = true;
        }
        if (f.sets) {
            if (f.unicode) return null;
            f.unicode = true;
        }
        return f;
    }
};

pub const Diagnostic = struct { message: []const u8 = "" };

/// Sorted, disjoint, inclusive ranges.
pub const Set = struct {
    ranges: []const [2]u21,
    ascii: [4]u32,

    fn has(s: *const Set, c: u21) bool {
        if (c < 128) return s.ascii[c >> 5] >> @intCast(c & 31) & 1 != 0;
        var lo: usize = 0;
        var hi: usize = s.ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (c < s.ranges[mid][0]) hi = mid else if (c > s.ranges[mid][1]) lo = mid + 1 else return true;
        }
        return false;
    }
};

pub const Inst = union(enum) {
    char: u21,
    /// Line ends too, or not.
    any: bool,
    set: u32,
    /// The same, reading backward inside lookbehind.
    char_back: u21,
    any_back: bool,
    set_back: u32,
    /// Try `a`, then `b`.
    split: [2]u32,
    jmp: u32,
    save: u32,
    set_reg: struct { reg: u32, value: u32 },
    save_pos: u32,
    reset_caps: [2]u32,
    /// Counted loop head.
    loop: struct { reg: u32, min: u32, max: u32, greedy: bool, exit: u32 },
    /// Fail when an optional iteration consumed nothing.
    empty_check: struct { reg: u32, pos_reg: u32, min: u32 },
    /// Greedy run of a one-unit matcher (the next instruction).
    run: struct { min: u32, max: u32 },
    /// At any line, or only at the ends of the input.
    line_start: bool,
    line_end: bool,
    word_boundary: Boundary,
    backref: struct { group: u32, back: bool, icase: bool },
    look: struct { negate: bool, end: u32 },
    match,
};

pub const Boundary = struct { want: bool, icase: bool };

pub const Program = struct {
    refs: u32 = 1,
    insts: []Inst,
    sets: []Set,
    ranges: [][2]u21,
    /// Name of each capture group (0 is the whole match). Marked by whoever holds the program.
    group_names: []?*String,
    ncaps: u32,
    nregs: u32,
    flags: Flags,

    pub fn retain(p: *Program) void {
        p.refs += 1;
    }

    pub fn release(p: *Program, gpa: Allocator) void {
        p.refs -= 1;
        if (p.refs != 0) return;
        gpa.free(p.insts);
        gpa.free(p.sets);
        gpa.free(p.ranges);
        gpa.free(p.group_names);
        gpa.destroy(p);
    }

    pub fn hasNames(p: *const Program) bool {
        for (p.group_names) |n| if (n != null) return true;
        return false;
    }
};

const CompileError = Error || error{BadPattern};
const inf = std.math.maxInt(u32);

const Node = union(enum) {
    empty,
    char: u21,
    any: bool,
    set: u32,
    seq: []*Node,
    alt: []*Node,
    group: struct { index: u32, node: *Node },
    repeat: struct { node: *Node, min: u32, max: u32, greedy: bool, caps: [2]u32 },
    line_start: bool,
    line_end: bool,
    word_boundary: Boundary,
    backref: struct { group: u32, icase: bool },
    named_ref: struct { name: *String, icase: bool },
    look: struct { node: *Node, negate: bool, behind: bool },
};

const Ranges = std.ArrayList([2]u21);

const Parser = struct {
    rt: *Runtime,
    arena: Allocator,
    src: View,
    flags: Flags,
    diag: *Diagnostic,
    pos: usize = 0,
    /// Groups in the whole pattern, counted ahead for backreference decisions.
    total: u32 = 0,
    named: bool = false,
    names: std.ArrayList(?*String) = .empty,
    /// The alternatives that are open, each as its disjunction and its number in that.
    path: std.ArrayList([2]u32) = .empty,
    /// `path` at each named group, by group.
    paths: std.AutoHashMapUnmanaged(u32, []const [2]u32) = .empty,
    disjunctions: u32 = 0,
    sets: std.ArrayList([][2]u21) = .empty,

    fn bad(p: *Parser, msg: []const u8) CompileError {
        p.diag.message = msg;
        return error.BadPattern;
    }

    fn peek(p: *const Parser) ?u16 {
        return if (p.pos < p.src.len()) p.src.at(p.pos) else null;
    }
    fn is(p: *const Parser, c: u16) bool {
        return p.pos < p.src.len() and p.src.at(p.pos) == c;
    }
    fn isAt(p: *const Parser, off: usize, c: u16) bool {
        return p.pos + off < p.src.len() and p.src.at(p.pos + off) == c;
    }
    fn eat(p: *Parser, c: u16) bool {
        if (!p.is(c)) return false;
        p.pos += 1;
        return true;
    }

    fn mk(p: *Parser, n: Node) CompileError!*Node {
        const x = try p.arena.create(Node);
        x.* = n;
        return x;
    }

    /// Count groups and see whether any is named.
    fn scan(p: *Parser) void {
        var in_class = false;
        var i: usize = 0;
        while (i < p.src.len()) : (i += 1) switch (p.src.at(i)) {
            '\\' => i += 1,
            '[' => in_class = true,
            ']' => in_class = false,
            '(' => if (!in_class) {
                if (i + 1 < p.src.len() and p.src.at(i + 1) == '?') {
                    if (i + 3 < p.src.len() and p.src.at(i + 2) == '<' and p.src.at(i + 3) != '=' and p.src.at(i + 3) != '!') {
                        p.total += 1;
                        p.named = true;
                    }
                } else p.total += 1;
            },
            else => {},
        };
    }

    fn disjunction(p: *Parser) CompileError!*Node {
        try p.rt.checkStack();
        var alts: std.ArrayList(*Node) = .empty;
        const level = p.path.items.len;
        try p.path.append(p.arena, .{ p.disjunctions, 0 });
        defer p.path.shrinkRetainingCapacity(level);
        p.disjunctions += 1;
        while (true) : (p.path.items[level][1] += 1) {
            var items: std.ArrayList(*Node) = .empty;
            while (p.peek()) |c| {
                if (c == '|' or c == ')') break;
                try items.append(p.arena, try p.term());
            }
            try alts.append(p.arena, if (items.items.len == 1) items.items[0] else try p.mk(.{ .seq = items.items }));
            if (!p.eat('|')) break;
        }
        return if (alts.items.len == 1) alts.items[0] else p.mk(.{ .alt = alts.items });
    }

    fn term(p: *Parser) CompileError!*Node {
        const first: u32 = @intCast(p.names.items.len);
        const c = p.peek().?;
        var quantifiable = true;
        const node: *Node = switch (c) {
            '^' => blk: {
                p.pos += 1;
                quantifiable = false;
                break :blk try p.mk(.{ .line_start = p.flags.multiline });
            },
            '$' => blk: {
                p.pos += 1;
                quantifiable = false;
                break :blk try p.mk(.{ .line_end = p.flags.multiline });
            },
            '(' => try p.group(&quantifiable),
            '.' => blk: {
                p.pos += 1;
                break :blk try p.mk(.{ .any = p.flags.dot_all });
            },
            '[' => try p.class(),
            '\\' => try p.escape(&quantifiable),
            '*', '+', '?' => return p.bad("Nothing to repeat"),
            '{' => blk: {
                if (p.flags.unicode) return p.bad("Nothing to repeat");
                const save = p.pos;
                if (try p.braces() != null) return p.bad("Nothing to repeat");
                p.pos = save + 1;
                break :blk try p.mk(.{ .char = '{' });
            },
            ']', '}' => blk: {
                if (p.flags.unicode) return p.bad("Lone quantifier brackets");
                p.pos += 1;
                break :blk try p.mk(.{ .char = c });
            },
            else => try p.literal(p.nextChar()),
        };
        return p.quantifier(node, first, quantifiable);
    }

    /// One source character: a code point under /u, a unit otherwise.
    fn nextChar(p: *Parser) u21 {
        if (p.flags.unicode) {
            const c = p.src.codePoint(p.pos);
            p.pos += c.len;
            return c.cp;
        }
        p.pos += 1;
        return p.src.at(p.pos - 1);
    }

    fn literal(p: *Parser, c: u21) CompileError!*Node {
        if (p.flags.ignore_case and try p.hasCase(c)) {
            var r: Ranges = .empty;
            try r.append(p.arena, .{ c, c });
            const s = try p.finishSet(&r, false);
            if (s.len != 1 or s[0][0] != s[0][1]) return p.addSet(s);
        }
        return p.mk(.{ .char = c });
    }

    /// Whether `c` stands for more characters than itself under /i.
    fn hasCase(p: *Parser, c: u21) CompileError!bool {
        const pairs = try casePairs(p.rt, p.flags.unicode);
        try p.rt.tick(1 + pairs.len / 16);
        for (pairs) |x| if (x[0] == c or x[1] == c) return true;
        return false;
    }

    fn addSet(p: *Parser, s: [][2]u21) CompileError!*Node {
        try p.sets.append(p.arena, s);
        return p.mk(.{ .set = @intCast(p.sets.items.len - 1) });
    }

    fn number(p: *Parser) ?u32 {
        var n: u64 = 0;
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) {
            if (c < '0' or c > '9') break;
            n = @min(n * 10 + (c - '0'), inf);
        }
        return if (p.pos == start) null else @intCast(n);
    }

    /// `{n}`, `{n,}` or `{n,m}`; null (position unspecified) when it is not one.
    fn braces(p: *Parser) CompileError!?[2]u32 {
        if (!p.eat('{')) return null;
        const lo = p.number() orelse return null;
        var hi = lo;
        if (p.eat(',')) hi = p.number() orelse inf;
        if (!p.eat('}')) return null;
        if (hi < lo) return p.bad("numbers out of order in {} quantifier");
        return .{ lo, hi };
    }

    fn quantifier(p: *Parser, node: *Node, first: u32, quantifiable: bool) CompileError!*Node {
        const c = p.peek() orelse return node;
        var min: u32 = 0;
        var max: u32 = inf;
        switch (c) {
            '*' => p.pos += 1,
            '+' => {
                p.pos += 1;
                min = 1;
            },
            '?' => {
                p.pos += 1;
                max = 1;
            },
            '{' => {
                const save = p.pos;
                const b = (try p.braces()) orelse {
                    if (p.flags.unicode) return p.bad("Incomplete quantifier");
                    p.pos = save;
                    return node;
                };
                min = b[0];
                max = b[1];
            },
            else => return node,
        }
        if (!quantifiable) return p.bad("Nothing to repeat");
        const greedy = !p.eat('?');
        return p.mk(.{ .repeat = .{
            .node = node,
            .min = min,
            .max = max,
            .greedy = greedy,
            .caps = .{ first, @intCast(p.names.items.len) },
        } });
    }

    fn group(p: *Parser, quantifiable: *bool) CompileError!*Node {
        p.pos += 1;
        var node: *Node = undefined;
        if (p.eat('?')) {
            if (p.eat(':')) {
                node = try p.disjunction();
            } else if (p.is('=') or p.is('!')) {
                const negate = p.is('!');
                p.pos += 1;
                quantifiable.* = !p.flags.unicode;
                node = try p.mk(.{ .look = .{ .node = try p.disjunction(), .negate = negate, .behind = false } });
            } else if (p.is('<') and (p.isAt(1, '=') or p.isAt(1, '!'))) {
                const negate = p.isAt(1, '!');
                p.pos += 2;
                quantifiable.* = false;
                node = try p.mk(.{ .look = .{ .node = try p.disjunction(), .negate = negate, .behind = true } });
            } else if (p.eat('<')) {
                const name = (try p.groupName()) orelse return p.bad("Invalid capture group name");
                try p.rt.tick(p.names.items.len / 4 + p.path.items.len);
                for (p.names.items, 0..) |n, i| if (n == name) {
                    try p.rt.tick(p.path.items.len);
                    if (!exclusive(p.paths.get(@intCast(i)).?, p.path.items)) return p.bad("Duplicate capture group name");
                };
                try p.paths.put(p.arena, @intCast(p.names.items.len), try p.arena.dupe([2]u32, p.path.items));
                node = try p.capture(name);
            } else node = try p.modified();
        } else node = try p.capture(null);
        if (!p.eat(')')) return p.bad("Unterminated group");
        return node;
    }

    /// Whether two groups are in different alternatives of one disjunction, so that only one takes part.
    fn exclusive(a: []const [2]u32, b: []const [2]u32) bool {
        for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
            if (x[0] != y[0]) return false;
            if (x[1] != y[1]) return true;
        }
        return false;
    }

    /// `(?ims-ims:…)`, after the question mark.
    fn modified(p: *Parser) CompileError!*Node {
        const before = p.flags;
        defer p.flags = before;
        var seen: [3]bool = @splat(false);
        var on = true;
        var count: usize = 0;
        while (!p.eat(':')) {
            const c = p.peek() orelse return p.bad("Invalid group");
            p.pos += 1;
            if (c == '-' and on) {
                on = false;
                continue;
            }
            const at: usize = switch (c) {
                'i' => 0,
                'm' => 1,
                's' => 2,
                else => return p.bad("Invalid group"),
            };
            if (seen[at]) return p.bad("Invalid group");
            seen[at] = true;
            count += 1;
            switch (at) {
                0 => p.flags.ignore_case = on,
                1 => p.flags.multiline = on,
                else => p.flags.dot_all = on,
            }
        }
        if (count == 0) return p.bad("Invalid group");
        return p.disjunction();
    }

    fn capture(p: *Parser, name: ?*String) CompileError!*Node {
        const index: u32 = @intCast(p.names.items.len);
        try p.names.append(p.arena, name);
        return p.mk(.{ .group = .{ .index = index, .node = try p.disjunction() } });
    }

    /// The name after `<`, through `>`.
    fn groupName(p: *Parser) CompileError!?*String {
        var b: string.Builder = .init(p.rt);
        defer b.deinit();
        while (true) {
            if (p.pos >= p.src.len()) return null;
            if (p.is('>')) break;
            var c = p.src.codePoint(p.pos);
            p.pos += c.len;
            if (c.cp == '\\') {
                if (!p.eat('u')) return null;
                c.cp = p.unicodeEscape(true) orelse return null;
            }
            if (!(if (b.len() == 0) unicode.isIdStart(c.cp) else unicode.isIdContinue(c.cp))) return null;
            try b.codePoint(c.cp);
        }
        p.pos += 1;
        if (b.len() == 0) return null;
        return try p.rt.internString(try b.finish());
    }

    fn hex(p: *Parser, n: usize) ?u21 {
        var x: u21 = 0;
        if (p.pos + n > p.src.len()) return null;
        for (0..n) |i| x = x * 16 + (lexer.hexDigit(p.src.at(p.pos + i)) orelse return null);
        p.pos += n;
        return x;
    }

    /// After `\u`. With `full`, surrogate pairs combine and `{...}` is allowed.
    fn unicodeEscape(p: *Parser, full: bool) ?u21 {
        const save = p.pos;
        if (full and p.eat('{')) {
            var x: u32 = 0;
            var any = false;
            while (p.peek()) |c| {
                x = x * 16 + (lexer.hexDigit(c) orelse break);
                if (x > 0x10ffff) return null;
                any = true;
                p.pos += 1;
            }
            if (!any or !p.eat('}')) {
                p.pos = save;
                return null;
            }
            return @intCast(x);
        }
        const a = p.hex(4) orelse return null;
        if (full and a >= 0xd800 and a < 0xdc00 and p.is('\\') and p.isAt(1, 'u')) {
            const here = p.pos;
            p.pos += 2;
            if (p.hex(4)) |b| if (b >= 0xdc00 and b < 0xe000)
                return 0x10000 + ((a - 0xd800) << 10) + (b - 0xdc00);
            p.pos = here;
        }
        return a;
    }

    fn escape(p: *Parser, quantifiable: *bool) CompileError!*Node {
        const start = p.pos;
        p.pos += 1;
        const c = p.peek() orelse return p.bad("\\ at end of pattern");
        const u = p.flags.unicode;
        switch (c) {
            'b', 'B' => {
                p.pos += 1;
                quantifiable.* = false;
                return p.mk(.{ .word_boundary = .{ .want = c == 'b', .icase = p.flags.ignore_case } });
            },
            'k' => {
                p.pos += 1;
                if (!u and !p.named) return p.literal('k');
                if (!p.eat('<')) return p.bad("Invalid named reference");
                const name = (try p.groupName()) orelse return p.bad("Invalid named reference");
                return p.mk(.{ .named_ref = .{ .name = name, .icase = p.flags.ignore_case } });
            },
            '1'...'9' => {
                const n = p.number().?;
                if (n <= p.total) return p.mk(.{ .backref = .{ .group = n, .icase = p.flags.ignore_case } });
                if (u) return p.bad("Invalid escape");
                p.pos = start + 1;
            },
            else => {},
        }
        if (p.flags.sets) if (try p.setEscape()) |x| {
            var r = x;
            return p.setNode(&r);
        };
        var r: Ranges = .empty;
        if (try p.classEscape(&r)) return p.addSet(try p.finishSet(&r, false));
        return p.literal(try p.charEscape(false));
    }

    /// `\d \D \s \S \w \W \p \P` at the character after the backslash.
    fn classEscape(p: *Parser, out: *Ranges) CompileError!bool {
        const c = p.peek() orelse return p.bad("\\ at end of pattern");
        var r: Ranges = .empty;
        const a = p.arena;
        switch (c) {
            'd', 'D' => try r.append(a, .{ '0', '9' }),
            's', 'S' => for ([_][2]u21{ .{ 9, 13 }, .{ 32, 32 }, .{ 0xa0, 0xa0 }, .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200a }, .{ 0x2028, 0x2029 }, .{ 0x202f, 0x202f }, .{ 0x205f, 0x205f }, .{ 0x3000, 0x3000 }, .{ 0xfeff, 0xfeff } }) |x| try r.append(a, x),
            'w', 'W' => {
                for ([_][2]u21{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } }) |x| try r.append(a, x);
                // Under /iu two more characters fold to word characters.
                if (p.flags.unicode and p.flags.ignore_case) {
                    try r.append(a, .{ 0x17f, 0x17f });
                    try r.append(a, .{ 0x212a, 0x212a });
                }
            },
            'p', 'P' => {
                if (!p.flags.unicode) return false;
                p.pos += 1;
                if (!p.eat('{')) return p.bad("Invalid property name");
                const start = p.pos;
                var eq: ?usize = null;
                while (p.peek()) |x| : (p.pos += 1) {
                    if (x == '}') break;
                    if (x == '=' and eq == null) eq = p.pos;
                    if (x >= 0x80) return p.bad("Invalid property name");
                }
                const text = p.src.slice(start, p.pos);
                if (!p.eat('}')) return p.bad("Invalid property name");
                var buf: [96]u8 = undefined;
                if (text.len() > buf.len) return p.bad("Invalid property name");
                for (0..text.len()) |i| buf[i] = @intCast(text.at(i));
                const s = buf[0..text.len()];
                var it = (if (eq) |e|
                    unicode.property(s[0 .. e - start], s[e - start + 1 ..])
                else
                    unicode.property(s, null)) orelse return p.bad("Invalid property name");
                while (it.next()) |x| try r.append(a, x);
                p.pos -= 1;
            },
            else => return false,
        }
        p.pos += 1;
        if (p.flags.sets) {
            try p.foldAll(&r);
            if (c < 'a') try p.complement(&r);
        } else if (c < 'a') try invert(a, &r);
        try out.appendSlice(a, r.items);
        return true;
    }

    /// A single-character escape, after the backslash.
    fn charEscape(p: *Parser, in_class: bool) CompileError!u21 {
        const u = p.flags.unicode;
        if (p.pos >= p.src.len()) return p.bad("\\ at end of pattern");
        const save = p.pos;
        const c = p.nextChar();
        switch (c) {
            't' => return '\t',
            'n' => return '\n',
            'v' => return 11,
            'f' => return 12,
            'r' => return '\r',
            'b' => if (in_class) return 8,
            '-' => if (u and in_class) return '-',
            'c' => {
                if (p.peek()) |x| {
                    const letter = (x | 0x20) >= 'a' and (x | 0x20) <= 'z';
                    if (letter or (in_class and !u and (x == '_' or (x >= '0' and x <= '9')))) {
                        p.pos += 1;
                        return x & 31;
                    }
                }
                if (u) return p.bad("Invalid unicode escape");
                // `\c` alone is a backslash followed by `c`.
                p.pos = save;
                return '\\';
            },
            '0'...'7' => {
                const d = p.peek() orelse 0;
                if (c == '0' and !(d >= '0' and d <= '9')) return 0;
                if (u) return p.bad(if (in_class) "Invalid class escape" else "Invalid decimal escape");
                var x: u21 = c - '0';
                const more: usize = if (c <= '3') 2 else 1;
                for (0..more) |_| {
                    const e = p.peek() orelse break;
                    if (e < '0' or e > '7') break;
                    x = x * 8 + (e - '0');
                    p.pos += 1;
                }
                return x;
            },
            'x' => {
                if (p.hex(2)) |x| return x;
                if (u) return p.bad("Invalid escape");
                return 'x';
            },
            'u' => {
                if (p.unicodeEscape(u)) |x| return x;
                if (u) return p.bad("Invalid Unicode escape");
                return 'u';
            },
            else => {},
        }
        if (u) {
            const syntax = c < 0x80 and std.mem.indexOfScalar(u8, "^$\\.*+?()[]{}|/", @intCast(c)) != null;
            if (!syntax) return p.bad("Invalid escape");
        } else if (c == 'k' and p.named) return p.bad("Invalid escape");
        return c;
    }

    // ---- classes under /v ----------------------------------------------------------------------------

    /// What a class stands for. Under /i the ranges and strings are case-folded until `setNode`.
    const Class = struct {
        r: Ranges = .empty,
        /// None of them one character long. Keys are the bytes of `[]const u32`.
        strings: std.StringHashMapUnmanaged(void) = .empty,
        /// MayContainStrings of the grammar, whether or not it does.
        may: bool = false,
        /// Set when it was written as one character, which can begin or end a range.
        char: ?u21 = null,
    };

    fn addString(p: *Parser, k: *Class, s: []const u21) CompileError!void {
        try p.rt.tick(1 + s.len);
        if (s.len == 1) return k.r.append(p.arena, .{ s[0], s[0] });
        k.may = true;
        // Not `u21`, whose unused bits would count in the comparison.
        const own = try p.arena.alloc(u32, s.len);
        for (own, s) |*to, c| to.* = c;
        try k.strings.put(p.arena, std.mem.sliceAsBytes(own), {});
    }

    fn foldChar(p: *const Parser, c: u21) u21 {
        return if (p.flags.ignore_case) unicode.fold(c) else c;
    }

    /// MaybeSimpleCaseFolding.
    fn foldAll(p: *Parser, r: *Ranges) CompileError!void {
        try p.rt.tick(20 + r.items.len * 8);
        normalize(r);
        if (!p.flags.ignore_case) return;
        const pairs = try casePairs(p.rt, true);
        try p.rt.tick(pairs.len);
        var to: Ranges = .empty;
        for (pairs) |x| if (inRanges(r.items, x[0])) try to.append(p.arena, .{ x[1], x[1] });
        try p.onlyFolded(r);
        try r.appendSlice(p.arena, to.items);
        normalize(r);
    }

    /// Take out the characters that fold to others.
    fn onlyFolded(p: *Parser, r: *Ranges) CompileError!void {
        if (!p.flags.ignore_case) return;
        const pairs = try casePairs(p.rt, true);
        try p.rt.tick(pairs.len);
        var from: Ranges = .empty;
        for (pairs) |x| try from.append(p.arena, .{ x[0], x[0] });
        try invert(p.arena, &from);
        r.* = try p.meet(r.items, from.items);
    }

    /// CharacterComplement.
    fn complement(p: *Parser, r: *Ranges) CompileError!void {
        try invert(p.arena, r);
        try p.onlyFolded(r);
    }

    /// What two normalized lists have in common.
    fn meet(p: *Parser, a: []const [2]u21, b: []const [2]u21) CompileError!Ranges {
        try p.rt.tick(a.len + b.len);
        var out: Ranges = .empty;
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            const lo = @max(a[i][0], b[j][0]);
            const hi = @min(a[i][1], b[j][1]);
            if (lo <= hi) try out.append(p.arena, .{ lo, hi });
            if (a[i][1] < b[j][1]) i += 1 else j += 1;
        }
        return out;
    }

    /// A class escape after the backslash, `\p` of strings among them; null when there is none.
    fn setEscape(p: *Parser) CompileError!?Class {
        var k: Class = .{};
        if (p.is('p') and p.isAt(1, '{')) {
            var end = p.pos + 2;
            var name: [48]u8 = undefined;
            var n: usize = 0;
            while (end < p.src.len() and n < name.len and p.src.at(end) != '}' and p.src.at(end) < 0x80) : (end += 1) {
                name[n] = @intCast(p.src.at(end));
                n += 1;
            }
            if (end < p.src.len() and p.src.at(end) == '}') if (unicode.Sequences.of(name[0..n])) |found| {
                var it = found;
                while (it.next()) |s| {
                    var folded: [unicode.Sequences.longest]u21 = undefined;
                    for (s, folded[0..s.len]) |c, *to| to.* = p.foldChar(c);
                    try p.addString(&k, folded[0..s.len]);
                }
                k.may = true;
                p.pos = end + 1;
                normalize(&k.r);
                return k;
            };
        }
        return if (try p.classEscape(&k.r)) k else null;
    }

    fn setNode(p: *Parser, k: *Class) CompileError!*Node {
        const one = try p.addSet(try p.finishSet(&k.r, false));
        if (k.strings.count() == 0) return one;
        // The longest first, then single characters, then nothing.
        var list: std.ArrayList([]const u32) = .empty;
        var it = k.strings.keyIterator();
        while (it.next()) |s| try list.append(p.arena, if (s.len == 0) &.{} else @alignCast(std.mem.bytesAsSlice(u32, s.*)));
        try p.rt.tick(list.items.len * 8);
        std.sort.pdq([]const u32, list.items, {}, struct {
            fn lt(_: void, a: []const u32, b: []const u32) bool {
                return if (a.len != b.len) a.len > b.len else std.mem.order(u32, a, b) == .lt;
            }
        }.lt);
        var alts: std.ArrayList(*Node) = .empty;
        for (list.items) |s| {
            if (s.len == 0) break;
            const seq = try p.arena.alloc(*Node, s.len);
            for (seq, s) |*to, c| to.* = try p.literal(@intCast(c));
            try alts.append(p.arena, try p.mk(.{ .seq = seq }));
        }
        try alts.append(p.arena, one);
        if (k.strings.contains("")) try alts.append(p.arena, try p.mk(.empty));
        return p.mk(.{ .alt = alts.items });
    }

    /// A class from its `[` through its `]`.
    fn setClass(p: *Parser) CompileError!Class {
        try p.rt.checkStack();
        p.pos += 1;
        const negate = p.eat('^');
        var k: Class = .{};
        var n: usize = 0;
        var ranged = false;
        var op: enum { none, meet, less } = .none;
        while (!p.eat(']')) : (n += 1) {
            if (p.pos >= p.src.len()) return p.bad("Unterminated character class");
            const this: @TypeOf(op) = if (p.is('&') and p.isAt(1, '&')) .meet else if (p.is('-') and p.isAt(1, '-')) .less else .none;
            if (this != .none) {
                if (n == 0 or ranged or (if (op == .none) n != 1 else op != this)) return p.bad("Invalid set operation in character class");
                op = this;
                p.pos += 2;
                if (this == .meet and p.is('&')) return p.bad("Invalid character in character class");
                var x = try p.setOperand();
                normalize(&k.r);
                normalize(&x.r);
                try p.rt.tick(20 + (k.r.items.len + x.r.items.len) * 8 + k.strings.count());
                if (this == .less) try invert(p.arena, &x.r) else k.may = k.may and x.may;
                k.r = try p.meet(k.r.items, x.r.items);
                var kept: std.StringHashMapUnmanaged(void) = .empty;
                var it = k.strings.keyIterator();
                while (it.next()) |s| if (x.strings.contains(s.*) == (this == .meet)) try kept.put(p.arena, s.*, {});
                k.strings = kept;
                continue;
            }
            if (op != .none) return p.bad("Invalid set operation in character class");
            const x = try p.setOperand();
            if (p.is('-') and !p.isAt(1, '-')) {
                p.pos += 1;
                const a = x.char orelse return p.bad("Invalid character class");
                const b = (try p.setOperand()).char orelse return p.bad("Invalid character class");
                if (a > b) return p.bad("Range out of order in character class");
                var r: Ranges = .empty;
                try r.append(p.arena, .{ a, b });
                try p.foldAll(&r);
                try k.r.appendSlice(p.arena, r.items);
                ranged = true;
                continue;
            }
            try p.rt.tick(1 + x.r.items.len / 8 + x.strings.count());
            try k.r.appendSlice(p.arena, x.r.items);
            var it = x.strings.keyIterator();
            while (it.next()) |s| try k.strings.put(p.arena, s.*, {});
            k.may = k.may or x.may;
        }
        try p.rt.tick(20 + k.r.items.len * 8);
        normalize(&k.r);
        if (negate) {
            if (k.may) return p.bad("Negated character class may contain strings");
            try p.complement(&k.r);
        }
        return k;
    }

    fn setOperand(p: *Parser) CompileError!Class {
        if (p.is('[')) return p.setClass();
        if (p.is('\\')) {
            if (p.isAt(1, 'q') and p.isAt(2, '{')) {
                p.pos += 3;
                var k: Class = .{};
                var s: std.ArrayList(u21) = .empty;
                while (true) {
                    if (p.pos >= p.src.len()) return p.bad("Invalid escape");
                    if (p.is('|') or p.is('}')) {
                        try p.addString(&k, s.items);
                        s.clearRetainingCapacity();
                        p.pos += 1;
                        if (p.src.at(p.pos - 1) == '}') break;
                        continue;
                    }
                    try s.append(p.arena, p.foldChar(try p.setChar()));
                }
                normalize(&k.r);
                return k;
            }
            p.pos += 1;
            if (try p.setEscape()) |k| return k;
            p.pos -= 1;
        }
        const c = try p.setChar();
        var k: Class = .{ .char = c };
        const f = p.foldChar(c);
        try k.r.append(p.arena, .{ f, f });
        return k;
    }

    /// ClassSetCharacter.
    fn setChar(p: *Parser) CompileError!u21 {
        const c = p.peek() orelse return p.bad("Unterminated character class");
        if (c == '\\') {
            p.pos += 1;
            const e = p.peek() orelse return p.bad("\\ at end of pattern");
            if (e < 0x80 and std.mem.indexOfScalar(u8, "&-!#%,:;<=>@`~", @intCast(e)) != null) {
                p.pos += 1;
                return e;
            }
            return p.charEscape(true);
        }
        if (c < 0x80) {
            if (std.mem.indexOfScalar(u8, "()[]{}/-|", @intCast(c)) != null) return p.bad("Invalid character in character class");
            if (p.isAt(1, c) and std.mem.indexOfScalar(u8, "&!#$%*+,.:;<=>?@^`~", @intCast(c)) != null)
                return p.bad("Invalid set operation in character class");
        }
        return p.nextChar();
    }

    // ---- classes otherwise ---------------------------------------------------------------------------

    fn class(p: *Parser) CompileError!*Node {
        if (p.flags.sets) {
            var k = try p.setClass();
            return p.setNode(&k);
        }
        p.pos += 1;
        const negate = p.eat('^');
        var r: Ranges = .empty;
        while (true) {
            if (p.pos >= p.src.len()) return p.bad("Unterminated character class");
            if (p.eat(']')) break;
            const a = try p.classAtom(&r);
            if (!p.is('-') or p.isAt(1, ']') or p.pos + 1 >= p.src.len()) {
                if (a) |c| try r.append(p.arena, .{ c, c });
                continue;
            }
            p.pos += 1;
            const b = try p.classAtom(&r);
            if (a == null or b == null) {
                if (p.flags.unicode) return p.bad("Invalid character class");
                if (a) |c| try r.append(p.arena, .{ c, c });
                if (b) |c| try r.append(p.arena, .{ c, c });
                try r.append(p.arena, .{ '-', '-' });
                continue;
            }
            if (a.? > b.?) return p.bad("Range out of order in character class");
            try r.append(p.arena, .{ a.?, b.? });
        }
        return p.addSet(try p.finishSet(&r, negate));
    }

    /// One class member; null when it was a class escape already added to `r`.
    fn classAtom(p: *Parser, r: *Ranges) CompileError!?u21 {
        if (!p.is('\\')) return p.nextChar();
        p.pos += 1;
        if (try p.classEscape(r)) return null;
        return try p.charEscape(true);
    }

    fn finishSet(p: *Parser, r: *Ranges, negate: bool) CompileError![][2]u21 {
        // Sorting, and later the table for the first 128 characters.
        try p.rt.tick(200 + r.items.len * 8);
        normalize(r);
        if (p.flags.ignore_case) {
            const pairs = try casePairs(p.rt, p.flags.unicode);
            try p.rt.tick(pairs.len * 4);
            const s = r.items;
            var add: Ranges = .empty;
            var hit: std.AutoHashMapUnmanaged(u21, void) = .empty;
            for (pairs) |x| if (inRanges(s, x[0]) or inRanges(s, x[1])) try hit.put(p.arena, x[1], {});
            for (pairs) |x| if (hit.contains(x[1])) {
                try add.append(p.arena, .{ x[0], x[0] });
                try add.append(p.arena, .{ x[1], x[1] });
            };
            try r.appendSlice(p.arena, add.items);
            normalize(r);
        }
        if (negate) try invert(p.arena, r);
        return r.items;
    }
};

fn inRanges(s: []const [2]u21, c: u21) bool {
    var lo: usize = 0;
    var hi: usize = s.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (c < s[mid][0]) hi = mid else if (c > s[mid][1]) lo = mid + 1 else return true;
    }
    return false;
}

/// Every (c, Canonicalize(c)) with the two different, computed once per mode.
fn casePairs(rt: *Runtime, uni: bool) Error![]const [2]u21 {
    const slot = &rt.case_pairs[@intFromBool(uni)];
    if (slot.*) |s| return s;
    var list: std.ArrayList([2]u21) = .empty;
    errdefer list.deinit(rt.gpa);
    // No case mapping exists outside planes 0 and 1.
    for (0..if (uni) 0x20000 else 0x10000) |i| {
        const c: u21 = @intCast(i);
        const k = unicode.canonicalize(c, uni);
        if (k != c) try list.append(rt.gpa, .{ c, k });
    }
    slot.* = try list.toOwnedSlice(rt.gpa);
    return slot.*.?;
}

fn normalize(r: *Ranges) void {
    std.sort.pdq([2]u21, r.items, {}, struct {
        fn lt(_: void, a: [2]u21, b: [2]u21) bool {
            return a[0] < b[0];
        }
    }.lt);
    var w: usize = 0;
    for (r.items) |x| {
        if (w > 0 and x[0] <= @as(u32, r.items[w - 1][1]) + 1) {
            r.items[w - 1][1] = @max(r.items[w - 1][1], x[1]);
        } else {
            r.items[w] = x;
            w += 1;
        }
    }
    r.shrinkRetainingCapacity(w);
}

fn invert(a: Allocator, r: *Ranges) error{OutOfMemory}!void {
    normalize(r);
    var out: Ranges = .empty;
    var next: u32 = 0;
    for (r.items) |x| {
        if (x[0] > next) try out.append(a, .{ @intCast(next), x[0] - 1 });
        next = @as(u32, x[1]) + 1;
    }
    if (next <= 0x10ffff) try out.append(a, .{ @intCast(next), 0x10ffff });
    r.* = out;
}

const Emitter = struct {
    p: *Parser,
    insts: std.ArrayList(Inst) = .empty,
    nregs: u32,

    fn add(e: *Emitter, i: Inst) CompileError!u32 {
        try e.p.rt.tick(1);
        try e.insts.append(e.p.arena, i);
        return @intCast(e.insts.items.len - 1);
    }

    fn here(e: *const Emitter) u32 {
        return @intCast(e.insts.items.len);
    }

    fn node(e: *Emitter, n: *Node, back: bool) CompileError!void {
        try e.p.rt.checkStack();
        switch (n.*) {
            .empty => {},
            .char => |c| _ = try e.add(if (back) .{ .char_back = c } else .{ .char = c }),
            .any => |all| _ = try e.add(if (back) .{ .any_back = all } else .{ .any = all }),
            .set => |s| _ = try e.add(if (back) .{ .set_back = s } else .{ .set = s }),
            .seq => |items| if (back) {
                var i = items.len;
                while (i > 0) {
                    i -= 1;
                    try e.node(items[i], true);
                }
            } else for (items) |x| try e.node(x, false),
            .alt => |alts| {
                var ends: std.ArrayList(u32) = .empty;
                for (alts, 0..) |x, i| {
                    if (i + 1 == alts.len) {
                        try e.node(x, back);
                        break;
                    }
                    const s = try e.add(.{ .split = .{ e.here() + 1, 0 } });
                    try e.node(x, back);
                    try ends.append(e.p.arena, try e.add(.{ .jmp = 0 }));
                    e.insts.items[s].split[1] = e.here();
                }
                for (ends.items) |j| e.insts.items[j].jmp = e.here();
            },
            .group => |g| {
                _ = try e.add(.{ .save = g.index * 2 + @intFromBool(back) });
                try e.node(g.node, back);
                _ = try e.add(.{ .save = g.index * 2 + @intFromBool(!back) });
            },
            .repeat => |r| {
                if (r.max == 0) return;
                const single = switch (r.node.*) {
                    .char, .any, .set => true,
                    else => false,
                };
                if (single and r.greedy and !back and !e.p.flags.unicode) {
                    _ = try e.add(.{ .run = .{ .min = r.min, .max = r.max } });
                    return e.node(r.node, false);
                }
                const count = e.nregs;
                const start = e.nregs + 1;
                e.nregs += 2;
                _ = try e.add(.{ .set_reg = .{ .reg = count, .value = 0 } });
                const head = try e.add(.{ .loop = .{ .reg = count, .min = r.min, .max = r.max, .greedy = r.greedy, .exit = 0 } });
                _ = try e.add(.{ .save_pos = start });
                if (r.caps[0] != r.caps[1]) _ = try e.add(.{ .reset_caps = r.caps });
                try e.node(r.node, back);
                _ = try e.add(.{ .empty_check = .{ .reg = count, .pos_reg = start, .min = r.min } });
                _ = try e.add(.{ .jmp = head });
                e.insts.items[head].loop.exit = e.here();
            },
            .line_start => |m| _ = try e.add(.{ .line_start = m }),
            .line_end => |m| _ = try e.add(.{ .line_end = m }),
            .word_boundary => |b| _ = try e.add(.{ .word_boundary = b }),
            .backref => |b| _ = try e.add(.{ .backref = .{ .group = b.group, .back = back, .icase = b.icase } }),
            .named_ref => |b| {
                try e.p.rt.tick(e.p.names.items.len / 4);
                // Of groups with one name one takes part, and the others match nothing.
                var any = false;
                for (e.p.names.items, 0..) |x, i| if (x == b.name) {
                    any = true;
                    _ = try e.add(.{ .backref = .{ .group = @intCast(i), .back = back, .icase = b.icase } });
                };
                if (!any) return e.p.bad("Invalid named capture referenced");
            },
            .look => |l| {
                const at = try e.add(.{ .look = .{ .negate = l.negate, .end = 0 } });
                try e.node(l.node, l.behind);
                _ = try e.add(.match);
                e.insts.items[at].look.end = e.here();
            },
        }
    }
};

/// Compile `pattern`. The caller owns one reference to the program.
pub fn compile(rt: *Runtime, pattern: View, flags: Flags, diag: *Diagnostic) CompileError!*Program {
    var arena_state = std.heap.ArenaAllocator.init(rt.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try rt.tick(pattern.len());
    var p: Parser = .{ .rt = rt, .arena = arena, .src = pattern, .flags = flags, .diag = diag };
    p.scan();
    try p.names.append(arena, null);
    const root = try p.disjunction();
    if (p.pos < pattern.len()) return p.bad("Unmatched ')'");
    const ncaps: u32 = @intCast(p.names.items.len);
    var e: Emitter = .{ .p = &p, .nregs = ncaps * 2 };
    _ = try e.add(.{ .save = 0 });
    try e.node(root, false);
    _ = try e.add(.{ .save = 1 });
    _ = try e.add(.match);

    const gpa = rt.gpa;
    var total: usize = 0;
    for (p.sets.items) |s| total += s.len;
    const insts = try gpa.dupe(Inst, e.insts.items);
    errdefer gpa.free(insts);
    const ranges = try gpa.alloc([2]u21, total);
    errdefer gpa.free(ranges);
    const sets = try gpa.alloc(Set, p.sets.items.len);
    errdefer gpa.free(sets);
    const names = try gpa.dupe(?*String, p.names.items);
    errdefer gpa.free(names);
    var at: usize = 0;
    for (sets, p.sets.items) |*d, s| {
        @memcpy(ranges[at..][0..s.len], s);
        d.* = .{ .ranges = ranges[at..][0..s.len], .ascii = @splat(0) };
        at += s.len;
        for (0..128) |c| if (inRanges(s, @intCast(c))) {
            d.ascii[c >> 5] |= @as(u32, 1) << @intCast(c & 31);
        };
    }
    const prog = try gpa.create(Program);
    prog.* = .{ .insts = insts, .sets = sets, .ranges = ranges, .group_names = names, .ncaps = ncaps, .nregs = e.nregs, .flags = flags };
    return prog;
}

// Matching --------------------------------------------------------------------------------

const unset = std.math.maxInt(u32);

const Entry = union(enum) {
    /// Resume at `pc` with position `pos`.
    choice: struct { pc: u32, pos: u32 },
    /// A greedy run that can still give back units down to `min`.
    run: struct { pc: u32, pos: u32, min: u32 },
    restore: struct { reg: u32, old: u32 },
};

const Matcher = struct {
    rt: *Runtime,
    prog: *const Program,
    input: View,
    regs: []u32,
    stack: std.ArrayList(Entry) = .empty,

    inline fn push(m: *Matcher, e: Entry) Error!void {
        if (m.stack.items.len == m.stack.capacity) try m.stack.ensureUnusedCapacity(m.rt.gpa, 1);
        // zig-lens-ignore: ASSUME-CAPACITY reserved on the line above
        m.stack.appendAssumeCapacity(e);
    }

    fn setReg(m: *Matcher, reg: u32, value: u32) Error!void {
        try m.push(.{ .restore = .{ .reg = reg, .old = m.regs[reg] } });
        m.regs[reg] = value;
    }

    fn forward(m: *const Matcher, pos: u32) ?struct { c: u21, next: u32 } {
        if (pos >= m.input.len()) return null;
        if (m.prog.flags.unicode) {
            const c = m.input.codePoint(pos);
            return .{ .c = c.cp, .next = pos + c.len };
        }
        return .{ .c = m.input.at(pos), .next = pos + 1 };
    }

    fn backward(m: *const Matcher, pos: u32) ?struct { c: u21, next: u32 } {
        if (pos == 0) return null;
        const b = m.input.at(pos - 1);
        if (m.prog.flags.unicode and b >= 0xdc00 and b < 0xe000 and pos >= 2) {
            const c = m.input.codePoint(pos - 2);
            if (c.len == 2) return .{ .c = c.cp, .next = pos - 2 };
        }
        return .{ .c = b, .next = pos - 1 };
    }

    fn isWord(m: *const Matcher, pos: u32, icase: bool) bool {
        if (pos >= m.input.len()) return false;
        const c = m.input.at(pos);
        if (c < 128) return unicode.isIdContinue(c) and c != '$';
        return m.prog.flags.unicode and icase and (c == 0x17f or c == 0x212a);
    }

    fn accepts(m: *const Matcher, i: Inst, c: u21) bool {
        return switch (i) {
            .char, .char_back => |x| x == c,
            .any, .any_back => |all| all or !unicode.isLineTerminator(c),
            .set, .set_back => |s| m.prog.sets[s].has(c),
            else => unreachable,
        };
    }

    /// Undo to the last choice above `floor` and return where to resume.
    fn backtrack(m: *Matcher, floor: usize) ?struct { pc: u32, pos: u32 } {
        while (m.stack.items.len > floor) {
            const e = &m.stack.items[m.stack.items.len - 1];
            switch (e.*) {
                .restore => |r| m.regs[r.reg] = r.old,
                .choice => |c| {
                    m.stack.items.len -= 1;
                    return .{ .pc = c.pc, .pos = c.pos };
                },
                .run => |*r| {
                    r.pos -= 1;
                    const at = r.pos;
                    const pc = r.pc;
                    if (r.pos == r.min) m.stack.items.len -= 1;
                    return .{ .pc = pc, .pos = at };
                },
            }
            m.stack.items.len -= 1;
        }
        return null;
    }

    fn backrefEnd(m: *Matcher, group: u32, back: bool, icase: bool, pos: u32) Error!?u32 {
        const a = m.regs[group * 2];
        const b = m.regs[group * 2 + 1];
        if (a == unset or b == unset) return pos;
        const n = b - a;
        try m.rt.tick(n / 8);
        if (back) {
            if (n > pos) return null;
        } else if (n > m.input.len() - pos) return null;
        const at = if (back) pos - n else pos;
        const uni = m.prog.flags.unicode;
        var i: u32 = 0;
        while (i < n) {
            if (icase and uni) {
                const x = m.input.codePoint(a + i);
                const y = m.input.codePoint(at + i);
                if (x.len != y.len or unicode.fold(x.cp) != unicode.fold(y.cp)) return null;
                i += x.len;
                continue;
            }
            const x = m.input.at(a + i);
            const y = m.input.at(at + i);
            if (x != y and !(icase and unicode.canonicalize(x, false) == unicode.canonicalize(y, false))) return null;
            i += 1;
        }
        return if (back) at else pos + n;
    }

    /// Run from `pc`; the end position on a match. Undo records stay on the stack.
    fn run(m: *Matcher, start_pc: u32, start: u32) Error!?u32 {
        try m.rt.checkStack();
        const floor = m.stack.items.len;
        const insts = m.prog.insts;
        var pc = start_pc;
        var pos = start;
        while (true) {
            try m.rt.tick(1);
            const ok = switch (insts[pc]) {
                .char, .any, .set => blk: {
                    const c = m.forward(pos) orelse break :blk false;
                    if (!m.accepts(insts[pc], c.c)) break :blk false;
                    pos = c.next;
                    pc += 1;
                    break :blk true;
                },
                .char_back, .any_back, .set_back => blk: {
                    const c = m.backward(pos) orelse break :blk false;
                    if (!m.accepts(insts[pc], c.c)) break :blk false;
                    pos = c.next;
                    pc += 1;
                    break :blk true;
                },
                .split => |s| blk: {
                    try m.push(.{ .choice = .{ .pc = s[1], .pos = pos } });
                    pc = s[0];
                    break :blk true;
                },
                .jmp => |t| blk: {
                    pc = t;
                    break :blk true;
                },
                .save, .save_pos => |r| blk: {
                    try m.setReg(r, pos);
                    pc += 1;
                    break :blk true;
                },
                .set_reg => |r| blk: {
                    try m.setReg(r.reg, r.value);
                    pc += 1;
                    break :blk true;
                },
                .reset_caps => |r| blk: {
                    for (r[0] * 2..r[1] * 2) |i| if (m.regs[i] != unset) try m.setReg(@intCast(i), unset);
                    try m.rt.tick(r[1] - r[0]);
                    pc += 1;
                    break :blk true;
                },
                .loop => |l| blk: {
                    const n = m.regs[l.reg];
                    if (n >= l.max) {
                        pc = l.exit;
                        break :blk true;
                    }
                    if (n >= l.min) {
                        if (!l.greedy) {
                            // Leave first; the body resumes past the count below.
                            try m.push(.{ .choice = .{ .pc = pc | lazy_body, .pos = pos } });
                            pc = l.exit;
                            break :blk true;
                        }
                        try m.push(.{ .choice = .{ .pc = l.exit, .pos = pos } });
                    }
                    try m.setReg(l.reg, n + 1);
                    pc += 1;
                    break :blk true;
                },
                .empty_check => |c| blk: {
                    if (pos == m.regs[c.pos_reg] and m.regs[c.reg] > c.min) break :blk false;
                    pc += 1;
                    break :blk true;
                },
                .run => |r| blk: {
                    const one = insts[pc + 1];
                    var n: u32 = 0;
                    const room: u32 = @intCast(m.input.len() - pos);
                    const limit = @min(r.max, room);
                    while (n < limit and m.accepts(one, m.input.at(pos + n))) n += 1;
                    try m.rt.tick(n / 4);
                    if (n < r.min) break :blk false;
                    if (n > r.min) try m.push(.{ .run = .{ .pc = pc + 2, .pos = pos + n, .min = pos + r.min } });
                    pos += n;
                    pc += 2;
                    break :blk true;
                },
                .line_start => |lines| blk: {
                    if (pos != 0 and !(lines and unicode.isLineTerminator(m.input.at(pos - 1)))) break :blk false;
                    pc += 1;
                    break :blk true;
                },
                .line_end => |lines| blk: {
                    if (pos != m.input.len() and !(lines and unicode.isLineTerminator(m.input.at(pos)))) break :blk false;
                    pc += 1;
                    break :blk true;
                },
                .word_boundary => |b| blk: {
                    const a = pos > 0 and m.isWord(pos - 1, b.icase);
                    if ((a != m.isWord(pos, b.icase)) != b.want) break :blk false;
                    pc += 1;
                    break :blk true;
                },
                .backref => |b| blk: {
                    pos = (try m.backrefEnd(b.group, b.back, b.icase, pos)) orelse break :blk false;
                    pc += 1;
                    break :blk true;
                },
                .look => |l| blk: {
                    const mark = m.stack.items.len;
                    const found = try m.run(pc + 1, pos) != null;
                    if (found and !l.negate) {
                        // Keep the undo records but not the choices: lookaround is atomic.
                        var w = mark;
                        for (m.stack.items[mark..]) |e| if (e == .restore) {
                            m.stack.items[w] = e;
                            w += 1;
                        };
                        m.stack.shrinkRetainingCapacity(w);
                    } else if (found) m.undo(mark);
                    if (found == l.negate) break :blk false;
                    pc = l.end;
                    break :blk true;
                },
                .match => return pos,
            };
            if (ok) continue;
            const r = m.backtrack(floor) orelse return null;
            pos = r.pos;
            pc = r.pc & ~lazy_body;
            if (r.pc & lazy_body != 0) {
                const l = insts[pc].loop;
                try m.setReg(l.reg, m.regs[l.reg] + 1);
                pc += 1;
            }
        }
    }

    fn undo(m: *Matcher, floor: usize) void {
        while (m.stack.items.len > floor) {
            const e = m.stack.pop().?;
            if (e == .restore) m.regs[e.restore.reg] = e.restore.old;
        }
    }
};

/// Marks a choice that enters the body of a lazy loop at its head instruction.
const lazy_body: u32 = 1 << 31;

/// Capture offsets, two per group; `std.math.maxInt(u32)` where a group did not take part.
/// Tries `start` and, unless sticky, every later position. The caller frees the result.
pub fn exec(rt: *Runtime, prog: *const Program, input: View, start: usize, sticky: bool) Error!?[]u32 {
    var s: Search = try .init(rt, prog, input);
    defer s.deinit();
    return try rt.gpa.dupe(u32, (try s.next(start, sticky)) orelse return null);
}

/// One program run over one input again and again, reusing its working memory.
pub const Search = struct {
    m: Matcher,

    pub fn init(rt: *Runtime, prog: *const Program, input: View) Error!Search {
        return .{ .m = .{ .rt = rt, .prog = prog, .input = input, .regs = try rt.gpa.alloc(u32, prog.nregs) } };
    }

    pub fn deinit(s: *Search) void {
        s.m.stack.deinit(s.m.rt.gpa);
        s.m.rt.gpa.free(s.m.regs);
    }

    /// Start and end of every group of the first match from `start` on, valid until the next call.
    pub fn next(s: *Search, start: usize, sticky: bool) Error!?[]const u32 {
        const m = &s.m;
        const prog = m.prog;
        const input = m.input;
        const regs = m.regs;
        var at: usize = start;
        // Under /u a start inside a surrogate pair means the pair.
        if (prog.flags.unicode and at > 0 and at < input.len() and input.codePoint(at - 1).len == 2) at -= 1;
        while (at <= input.len()) {
            try m.rt.tick(regs.len / 8);
            @memset(regs, unset);
            m.stack.clearRetainingCapacity();
            if (try m.run(0, @intCast(at)) != null) {
                for (0..prog.ncaps) |i| if (regs[i * 2 + 1] == unset) {
                    regs[i * 2] = unset;
                };
                return regs[0 .. prog.ncaps * 2];
            }
            if (sticky) break;
            at += if (prog.flags.unicode and at < input.len()) input.codePoint(at).len else 1;
        }
        return null;
    }
};
