//! Patterns: RE2's syntax, or POSIX extended syntax, to a tree.
//!
//! No function here calls itself, so nesting costs memory and no stack. What a pattern may
//! cost is limited by its length and by the allocator that it is given.

const std = @import("std");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    /// Over one of the limits.
    PatternTooBig,
    NestingTooDeep,
    NotUtf8,
    MissingParen,
    UnexpectedParen,
    MissingBracket,
    BadEscape,
    BadClassName,
    BadClassRange,
    BadGroupName,
    BadFlag,
    BadRepeatSize,
    RepeatOfRepeat,
    NothingToRepeat,
    TrailingBackslash,
};

pub const Syntax = enum { re2, posix };

pub const Look = enum(u4) {
    text_start,
    text_end,
    line_start,
    line_end,
    word_edge,
    not_word_edge,
    unicode_word_edge,
    not_unicode_word_edge,
    /// Not before a byte that continues a character.
    char_edge,

    /// What it is when the text is read backwards.
    pub fn mirrored(l: Look) Look {
        return switch (l) {
            .text_start => .text_end,
            .text_end => .text_start,
            .line_start => .line_end,
            .line_end => .line_start,
            else => l,
        };
    }
};

pub const Range = struct { lo: u32, hi: u32 };
/// Sorted ranges that neither overlap nor touch.
pub const Class = struct { ranges: []const Range };

pub const Node = struct {
    kind: Kind,
    /// Bytes in the shortest match, at most.
    min_len: u32 = 0,
    /// Cannot match but at the start of the text.
    from_start: bool = false,
    has_look: bool = false,

    pub const Kind = union(enum) {
        empty,
        /// Matches nothing at all.
        fail,
        /// Whole characters, one at least.
        literal: []const u8,
        /// Characters, or bytes in a pattern over bytes.
        class: *const Class,
        any_byte,
        look: Look,
        group: struct { index: u32, sub: *const Node },
        concat: []const Node,
        alternate: []const Node,
        repeat: Repeat,
    };
    pub const Repeat = struct { sub: *const Node, min: u32, max: ?u32, greedy: bool };
};

pub const Flags = packed struct {
    case_insensitive: bool = false,
    multi_line: bool = false,
    dot_newline: bool = false,
    swap_greed: bool = false,
};

pub const Settings = struct {
    syntax: Syntax = .re2,
    flags: Flags = .{},
    /// `\d \s \w \b` as Unicode has them.
    unicode_perl: bool = false,
    /// The text is bytes, not UTF-8.
    bytes: bool = false,
    /// The pattern has no operators.
    literal: bool = false,
    max_nesting: u32,
    max_repeat: u32,
    max_groups: u32,
};

pub const Tree = struct {
    root: Node,
    /// Groups, that of the whole match included.
    groups: u32,
    names: []const Name,
    pub const Name = struct { index: u32, name: []const u8 };
};

/// Builds a set of characters.
pub const Set = struct {
    list: std.ArrayList(Range) = .empty,
    gpa: Allocator,
    max: u32,
    /// Steps that compiling may still take.
    work: *u64,

    pub fn add(s: *Set, lo: u32, hi_: u32) Error!void {
        if (s.work.* == 0) return error.PatternTooBig;
        s.work.* -= 1;
        const hi = @min(hi_, s.max);
        if (lo > hi) return;
        // Ranges often come in order.
        if (s.list.items.len > 0) {
            const last = &s.list.items[s.list.items.len - 1];
            if (lo >= last.lo and lo <= last.hi +| 1) {
                last.hi = @max(last.hi, hi);
                return;
            }
        }
        try s.list.append(s.gpa, .{ .lo = lo, .hi = hi });
    }

    fn addFolded(s: *Set, lo: u32, hi: u32, fold: bool) Error!void {
        try s.add(lo, hi);
        if (!fold) return;
        if (s.max < 0x100) { // Bytes: only ASCII has case.
            for ([2]u8{ 'A', 'a' }) |a| {
                const from = @max(lo, a);
                const to = @min(hi, a + 25);
                if (from <= to) try s.add(from ^ 0x20, to ^ 0x20);
            }
            return;
        }
        var f = unicode.folds(lo, hi);
        while (f.next()) |c| try s.add(c, c);
    }

    pub fn tidy(s: *Set) void {
        const r = s.list.items;
        std.mem.sortUnstable(Range, r, {}, struct {
            fn less(_: void, a: Range, b: Range) bool {
                return a.lo < b.lo;
            }
        }.less);
        var n: usize = 0;
        for (r) |x| {
            if (n > 0 and x.lo <= r[n - 1].hi +| 1) {
                r[n - 1].hi = @max(r[n - 1].hi, x.hi);
            } else {
                r[n] = x;
                n += 1;
            }
        }
        s.list.shrinkRetainingCapacity(n);
    }

    /// Of a tidy set.
    fn addAllBut(s: *Set, other: []const Range) Error!void {
        var from: u32 = 0;
        for (other) |r| {
            if (r.lo > from) try s.add(from, r.lo - 1);
            from = r.hi + 1;
        }
        try s.add(from, s.max);
    }
};

const Frame = struct {
    items: usize,
    branches: usize,
    /// Flags after the group.
    flags: Flags,
    /// Of a group that captures.
    index: ?u32,
};

pub const Parser = struct {
    /// The tree lives here.
    arena: Allocator,
    /// For what is thrown away.
    gpa: Allocator,
    src: []const u8,
    at: usize = 0,
    set: Settings,
    work: *u64,
    flags: Flags,
    /// What `\pN` and its like were, without and with case.
    known: [2]std.StringHashMapUnmanaged(Node) = .{ .empty, .empty },
    frames: std.ArrayList(Frame) = .empty,
    items: std.ArrayList(Node) = .empty,
    branches: std.ArrayList(Node) = .empty,
    names: std.ArrayList(Tree.Name) = .empty,
    /// For each item how much is repeated by counts around and in it.
    counts: std.ArrayList(u32) = .empty,
    branch_counts: std.ArrayList(u32) = .empty,
    groups: u32 = 1,
    /// No ":]" is left, so it need not be looked for again.
    no_name_end: bool = false,
    /// The item before is a repetition, right before `at`.
    repeated_at: ?usize = null,
    classes: std.HashMapUnmanaged(*const Class, void, ClassHash, 80) = .empty,

    const ClassHash = struct {
        pub fn hash(_: ClassHash, c: *const Class) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(c.ranges));
        }
        pub fn eql(_: ClassHash, a: *const Class, b: *const Class) bool {
            return std.mem.eql(u8, std.mem.sliceAsBytes(a.ranges), std.mem.sliceAsBytes(b.ranges));
        }
    };

    pub fn init(arena: Allocator, gpa: Allocator, src: []const u8, set: Settings, work: *u64) Parser {
        return .{ .work = work, .arena = arena, .gpa = gpa, .src = src, .set = set, .flags = set.flags };
    }

    pub fn deinit(p: *Parser) void {
        p.frames.deinit(p.gpa);
        p.items.deinit(p.gpa);
        p.branches.deinit(p.gpa);
        p.counts.deinit(p.gpa);
        p.branch_counts.deinit(p.gpa);
        p.names.deinit(p.gpa);
        p.classes.deinit(p.gpa);
        for (&p.known) |*k| k.deinit(p.gpa);
    }

    pub fn parse(p: *Parser) Error!Tree {
        if (!p.set.bytes and !std.unicode.utf8ValidateSlice(p.src)) return error.NotUtf8;
        try p.frames.append(p.gpa, .{ .items = 0, .branches = 0, .flags = p.flags, .index = null });
        while (p.at < p.src.len) try p.one();
        if (p.frames.items.len > 1) return error.MissingParen;
        const root = try p.close(p.frames.items[0]);
        return .{
            .root = root.node,
            .groups = p.groups,
            .names = try p.arena.dupe(Tree.Name, p.names.items),
        };
    }

    fn one(p: *Parser) Error!void {
        if (p.set.literal) return p.char(p.take());
        const c = p.src[p.at];
        switch (c) {
            '(' => {
                p.at += 1;
                try p.open();
            },
            ')' => {
                p.at += 1;
                if (p.frames.items.len == 1) return error.UnexpectedParen;
                const f = p.frames.items[p.frames.items.len - 1];
                const inner = try p.close(f);
                _ = p.frames.pop();
                p.flags = f.flags;
                var node = inner.node;
                if (f.index) |index| {
                    const sub = try p.arena.create(Node);
                    sub.* = node;
                    node.kind = .{ .group = .{ .index = index, .sub = sub } };
                }
                try p.push(node, inner.count);
            },
            '|' => {
                p.at += 1;
                try p.branch(p.frames.items[p.frames.items.len - 1]);
            },
            '*', '+', '?' => {
                p.at += 1;
                try p.repeat(if (c == '+') 1 else 0, if (c == '?') 1 else null, p.at - 1, false);
            },
            '{' => {
                const from = p.at;
                const r = try p.bounds() orelse {
                    p.at = from + 1;
                    return p.char('{');
                };
                try p.repeat(r[0], r[1], from, true);
            },
            '.' => {
                p.at += 1;
                var s = p.newSet();
                defer s.list.deinit(p.gpa);
                if (p.flags.dot_newline) {
                    try s.add(0, s.max);
                } else {
                    try s.add(0, '\n' - 1);
                    try s.add('\n' + 1, s.max);
                }
                try p.pushSet(&s);
            },
            '^' => {
                p.at += 1;
                try p.look(if (p.flags.multi_line) .line_start else .text_start);
            },
            '$' => {
                p.at += 1;
                try p.look(if (p.flags.multi_line) .line_end else .text_end);
            },
            '[' => {
                p.at += 1;
                try p.bracket();
            },
            '\\' => try p.escape(),
            else => try p.char(p.take()),
        }
    }

    /// The next character. The pattern is valid UTF-8, or bytes.
    fn take(p: *Parser) u32 {
        if (p.set.bytes) {
            p.at += 1;
            return p.src[p.at - 1];
        }
        const d = unicode.decode(p.src, p.at);
        p.at += d.len;
        return d.c orelse unreachable;
    }

    fn newSet(p: *Parser) Set {
        return .{ .gpa = p.gpa, .work = p.work, .max = if (p.set.bytes) 0xff else unicode.max_char };
    }

    fn push(p: *Parser, node: Node, count: u32) Error!void {
        try p.items.append(p.gpa, node);
        errdefer _ = p.items.pop();
        try p.counts.append(p.gpa, count);
    }

    fn look(p: *Parser, l: Look) Error!void {
        try p.push(.{ .kind = .{ .look = l }, .has_look = true, .from_start = l == .text_start }, 1);
    }

    fn char(p: *Parser, c: u32) Error!void {
        if (p.flags.case_insensitive) {
            var s = p.newSet();
            defer s.list.deinit(p.gpa);
            try s.addFolded(c, c, true);
            return p.pushSet(&s);
        }
        try p.pushChar(c);
    }

    fn pushChar(p: *Parser, c: u32) Error!void {
        var b: [4]u8 = undefined;
        var n: usize = 1;
        if (p.set.bytes) b[0] = @intCast(c) else {
            if (c >= 0xd800 and c <= 0xdfff) return p.push(.{ .kind = .fail }, 1);
            n = unicode.encode(c, &b);
        }
        try p.push(.{ .kind = .{ .literal = try p.arena.dupe(u8, b[0..n]) }, .min_len = @intCast(n) }, 1);
    }

    fn pushSet(p: *Parser, s: *Set) Error!void {
        s.tidy();
        const r = s.list.items;
        if (r.len == 0) return p.push(.{ .kind = .fail }, 1);
        if (r.len == 1 and r[0].lo == r[0].hi) return p.pushChar(r[0].lo);
        try p.push(try p.classNode(r), 1);
    }

    fn classNode(p: *Parser, r: []const Range) Error!Node {
        const probe: Class = .{ .ranges = r };
        const got = try p.classes.getOrPut(p.gpa, &probe);
        if (!got.found_existing) {
            errdefer _ = p.classes.remove(&probe);
            const class = try p.arena.create(Class);
            class.* = .{ .ranges = try p.arena.dupe(Range, r) };
            got.key_ptr.* = class;
        }
        const lo = r[0].lo;
        const min: u32 = if (p.set.bytes or lo < 0x80) 1 else if (lo < 0x800) 2 else if (lo < 0x10000) 3 else 4;
        return .{ .kind = .{ .class = got.key_ptr.* }, .min_len = min };
    }

    // Groups --------------------------------------------------------------------------------

    fn open(p: *Parser) Error!void {
        if (p.frames.items.len > p.set.max_nesting) return error.NestingTooDeep;
        const before = p.flags;
        var index: ?u32 = null;
        if (p.set.syntax == .re2 and p.at < p.src.len and p.src[p.at] == '?') {
            p.at += 1;
            const rest = p.src[p.at..];
            const skip: usize = if (std.mem.startsWith(u8, rest, "P<")) 2 else if (std.mem.startsWith(u8, rest, "<")) 1 else 0;
            if (skip > 0) {
                const end = std.mem.indexOfScalarPos(u8, rest, skip, '>') orelse return error.BadGroupName;
                const name = rest[skip..end];
                if (name.len == 0) return error.BadGroupName;
                for (name) |c| if (!unicode.isWordByte(c)) return error.BadGroupName;
                for (p.names.items) |n| if (std.mem.eql(u8, n.name, name)) return error.BadGroupName;
                p.at += end + 1;
                index = try p.newGroup();
                try p.names.append(p.gpa, .{ .index = index.?, .name = try p.arena.dupe(u8, name) });
            } else if (!try p.setFlags()) return;
        } else index = try p.newGroup();
        try p.frames.append(p.gpa, .{
            .items = p.items.items.len,
            .branches = p.branches.items.len,
            .flags = before,
            .index = index,
        });
    }

    fn newGroup(p: *Parser) Error!u32 {
        if (p.groups > p.set.max_groups) return error.PatternTooBig;
        p.groups += 1;
        return p.groups - 1;
    }

    /// `(?flags)` or `(?flags:`; says whether a group begins.
    fn setFlags(p: *Parser) Error!bool {
        var f = p.flags;
        var on = true;
        var some = true;
        while (p.at < p.src.len) {
            const c = p.src[p.at];
            p.at += 1;
            switch (c) {
                'i' => f.case_insensitive = on,
                'm' => f.multi_line = on,
                's' => f.dot_newline = on,
                'U' => f.swap_greed = on,
                '-' => {
                    if (!on) return error.BadFlag;
                    on = false;
                    some = false;
                    continue;
                },
                ':', ')' => {
                    if (!some) return error.BadFlag;
                    p.flags = f;
                    return c == ':';
                },
                else => return error.BadFlag,
            }
            some = true;
        }
        return error.MissingParen;
    }

    /// What was read since the group or the last `|` becomes one branch.
    fn branch(p: *Parser, f: Frame) Error!void {
        const items = p.items.items[f.items..];
        var count: u32 = 1;
        for (p.counts.items[f.items..]) |c| count = @max(count, c);
        const node = try p.concat(items);
        p.items.shrinkRetainingCapacity(f.items);
        p.counts.shrinkRetainingCapacity(f.items);
        // Characters next to each other are one class: a|b|c.
        if (p.branches.items.len > f.branches) {
            const last = &p.branches.items[p.branches.items.len - 1];
            if (p.isChar(last.*) and p.isChar(node)) {
                var s = p.newSet();
                defer s.list.deinit(p.gpa);
                try p.addChar(&s, last.*);
                try p.addChar(&s, node);
                s.tidy();
                const r = s.list.items;
                if (r.len > 1 or r[0].lo != r[0].hi) last.* = try p.classNode(r);
                return;
            }
        }
        try p.branches.append(p.gpa, node);
        errdefer _ = p.branches.pop();
        try p.branch_counts.append(p.gpa, count);
    }

    fn isChar(p: *Parser, n: Node) bool {
        return switch (n.kind) {
            .class => |c| c.ranges.len <= 256,
            .literal => |l| if (p.set.bytes) l.len == 1 else unicode.decode(l, 0).len == l.len,
            else => false,
        };
    }

    fn addChar(p: *Parser, s: *Set, n: Node) Error!void {
        switch (n.kind) {
            .class => |c| for (c.ranges) |r| try s.add(r.lo, r.hi),
            .literal => |l| {
                const c = if (p.set.bytes) l[0] else unicode.decode(l, 0).c orelse unreachable;
                try s.add(c, c);
            },
            else => unreachable,
        }
    }

    fn concat(p: *Parser, items: []const Node) Error!Node {
        if (items.len == 0) return .{ .kind = .empty };
        if (items.len == 1) return items[0];
        var all: Node = .{ .kind = undefined };
        var n: usize = 0;
        var i: usize = 0;
        while (i < items.len) : (n += 1) i = runOf(items, i);
        const out = try p.arena.alloc(Node, n);
        i = 0;
        for (out) |*o| {
            const end = runOf(items, i);
            if (end - i == 1) o.* = items[i] else {
                var len: usize = 0;
                for (items[i..end]) |x| len += x.kind.literal.len;
                const bytes = try p.arena.alloc(u8, len);
                len = 0;
                for (items[i..end]) |x| {
                    @memcpy(bytes[len..][0..x.kind.literal.len], x.kind.literal);
                    len += x.kind.literal.len;
                }
                o.* = .{ .kind = .{ .literal = bytes }, .min_len = @intCast(len) };
            }
            i = end;
        }
        for (out, 0..) |x, k| {
            if (x.kind == .fail) return .{ .kind = .fail };
            // What comes before may be empty, but not be anything else.
            if (x.from_start and (k == 0 or all.min_len == 0)) all.from_start = true;
            all.min_len +|= x.min_len;
            all.has_look = all.has_look or x.has_look;
        }
        if (out.len == 1) return out[0];
        all.kind = .{ .concat = out };
        return all;
    }

    /// Where the literals that begin at `i` end; one past `i` when there are none.
    fn runOf(items: []const Node, i: usize) usize {
        var end = i;
        while (end < items.len and items[end].kind == .literal) end += 1;
        return @max(end, i + 1);
    }

    const Closed = struct { node: Node, count: u32 };

    fn close(p: *Parser, f: Frame) Error!Closed {
        try p.branch(f);
        const all = p.branches.items[f.branches..];
        var count: u32 = 1;
        for (p.branch_counts.items[p.branch_counts.items.len - all.len ..]) |c| count = @max(count, c);
        var node = all[0];
        if (all.len > 1) {
            node = .{ .kind = .{ .alternate = try p.arena.dupe(Node, all) }, .min_len = std.math.maxInt(u32), .from_start = true };
            for (all) |b| {
                node.min_len = @min(node.min_len, b.min_len);
                node.from_start = node.from_start and b.from_start;
                node.has_look = node.has_look or b.has_look;
            }
        }
        p.branches.shrinkRetainingCapacity(f.branches);
        p.branch_counts.shrinkRetainingCapacity(f.branches);
        return .{ .node = node, .count = count };
    }

    // Repetition ----------------------------------------------------------------------------

    fn repeat(p: *Parser, min: u32, max: ?u32, from: usize, counted: bool) Error!void {
        const f = p.frames.items[p.frames.items.len - 1];
        if (p.items.items.len == f.items) return error.NothingToRepeat;
        var greedy = !p.flags.swap_greed;
        if (p.set.syntax == .re2) {
            if (p.at < p.src.len and p.src[p.at] == '?') {
                p.at += 1;
                greedy = !greedy;
            }
            if (p.repeated_at == from) return error.RepeatOfRepeat;
        }
        p.repeated_at = p.at;
        const last = &p.items.items[p.items.items.len - 1];
        if (counted) {
            const count = &p.counts.items[p.counts.items.len - 1];
            count.* = count.* *| @max(1, max orelse min);
            if (count.* > p.set.max_repeat) return error.BadRepeatSize;
        }
        switch (last.kind) {
            .empty => return,
            .fail => {
                if (min == 0) last.* = .{ .kind = .empty };
                return;
            },
            // As in a**: nothing new, and no deeper.
            .repeat => |r| if (!counted and r.min == min and r.max == max and r.greedy == greedy) return,
            else => {},
        }
        const sub = try p.arena.create(Node);
        sub.* = last.*;
        last.* = .{
            .kind = .{ .repeat = .{ .sub = sub, .min = min, .max = max, .greedy = greedy } },
            .min_len = sub.min_len *| min,
            .from_start = sub.from_start and min > 0,
            .has_look = sub.has_look,
        };
    }

    /// `{n}`, `{n,}` or `{n,m}`; null when it is none of them and a brace is only a brace.
    fn bounds(p: *Parser) Error!?struct { u32, ?u32 } {
        p.at += 1;
        const min = p.number() orelse return null;
        var max: ?u32 = min;
        if (p.at < p.src.len and p.src[p.at] == ',') {
            p.at += 1;
            if (p.at < p.src.len and p.src[p.at] == '}') max = null else max = p.number() orelse return null;
        }
        if (p.at >= p.src.len or p.src[p.at] != '}') return null;
        p.at += 1;
        if (min > p.set.max_repeat) return error.BadRepeatSize;
        if (max) |m| if (m > p.set.max_repeat or m < min) return error.BadRepeatSize;
        return .{ min, max };
    }

    fn number(p: *Parser) ?u32 {
        const from = p.at;
        var n: u32 = 0;
        while (p.at < p.src.len and std.ascii.isDigit(p.src[p.at])) : (p.at += 1)
            n = n *| 10 +| (p.src[p.at] - '0');
        const digits = p.src[from..p.at];
        if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
        return n;
    }

    // Escapes and classes -------------------------------------------------------------------

    fn escape(p: *Parser) Error!void {
        if (p.at + 1 >= p.src.len) return error.TrailingBackslash;
        const c = p.src[p.at + 1];
        if (p.set.syntax == .re2) {
            const l: ?Look = switch (c) {
                'A' => .text_start,
                'z' => .text_end,
                'b' => if (p.unicodePerl()) .unicode_word_edge else .word_edge,
                'B' => if (p.unicodePerl()) .not_unicode_word_edge else .not_word_edge,
                else => null,
            };
            if (l) |x| {
                p.at += 2;
                return p.look(x);
            }
            switch (c) {
                'C' => {
                    p.at += 2;
                    return p.push(.{ .kind = .any_byte, .min_len = 1 }, 1);
                },
                'Q' => {
                    p.at += 2;
                    while (p.at < p.src.len) {
                        if (std.mem.startsWith(u8, p.src[p.at..], "\\E")) {
                            p.at += 2;
                            break;
                        }
                        try p.char(p.take());
                    }
                    return;
                },
                else => {},
            }
            const from = p.at;
            const known = &p.known[@intFromBool(p.flags.case_insensitive)];
            const end = p.namedEnd();
            if (known.get(p.src[from..end])) |node| {
                p.at = end;
                return p.push(node, 1);
            }
            var s = p.newSet();
            defer s.list.deinit(p.gpa);
            if (try p.namedClass(&s)) {
                try p.pushSet(&s);
                return known.put(p.gpa, p.src[from..p.at], p.items.items[p.items.items.len - 1]);
            }
        }
        try p.char(try p.escapedChar());
    }

    /// Where the escape at `at` ends, if it names a class.
    fn namedEnd(p: *const Parser) usize {
        var end = p.at + 2;
        if ((p.src[p.at + 1] | 0x20) != 'p' or end >= p.src.len) return end;
        if (p.src[end] == '{') return if (std.mem.indexOfScalarPos(u8, p.src, end, '}')) |i| i + 1 else end;
        end += if (p.set.bytes) 1 else unicode.decode(p.src, end).len;
        return end;
    }

    fn unicodePerl(p: *const Parser) bool {
        return p.set.unicode_perl and !p.set.bytes;
    }

    /// `\d`, `\pN`, `\p{Name}` and their like at `at`.
    fn namedClass(p: *Parser, s: *Set) Error!bool {
        if (p.at + 1 >= p.src.len) return false;
        const c = p.src[p.at + 1];
        var inner = p.newSet();
        defer inner.list.deinit(p.gpa);
        var negated = std.ascii.isUpper(c);
        const fold = p.flags.case_insensitive;
        switch (c) {
            'd', 'D', 's', 'S', 'w', 'W' => {
                p.at += 2;
                const kind = std.ascii.toLower(c);
                if (p.unicodePerl()) {
                    var r = unicode.perl(kind);
                    while (r.next()) |x| try inner.addFolded(x[0], x[1], fold);
                } else {
                    const text: []const u8 = switch (kind) {
                        'd' => "09",
                        's' => "\t\n\x0c\r  ",
                        else => "09AZ__az",
                    };
                    var i: usize = 0;
                    while (i < text.len) : (i += 2) try inner.addFolded(text[i], text[i + 1], fold);
                }
            },
            'p', 'P' => {
                p.at += 2;
                if (p.at >= p.src.len) return error.BadClassName;
                var name: []const u8 = undefined;
                if (p.src[p.at] == '{') {
                    const end = std.mem.indexOfScalarPos(u8, p.src, p.at, '}') orelse return error.BadClassName;
                    name = p.src[p.at + 1 .. end];
                    p.at = end + 1;
                    if (name.len > 0 and name[0] == '^') {
                        name = name[1..];
                        negated = !negated;
                    }
                } else {
                    const from = p.at;
                    _ = p.take();
                    name = p.src[from..p.at];
                }
                var r = unicode.property(name) orelse return error.BadClassName;
                while (r.next()) |x| try inner.addFolded(x[0], x[1], fold);
            },
            else => return false,
        }
        inner.tidy();
        if (negated) try s.addAllBut(inner.list.items) else for (inner.list.items) |r| try s.add(r.lo, r.hi);
        return true;
    }

    /// An escape that stands for one character; `at` is at the backslash.
    fn escapedChar(p: *Parser) Error!u32 {
        p.at += 1;
        if (p.at >= p.src.len) return error.TrailingBackslash;
        const c = p.src[p.at];
        p.at += 1;
        switch (c) {
            '0'...'7' => {
                // \1 alone would be a back-reference.
                if (c != '0' and (p.at >= p.src.len or p.src[p.at] < '0' or p.src[p.at] > '7')) return error.BadEscape;
                var v: u32 = c - '0';
                var n: usize = 0;
                while (n < 2 and p.at < p.src.len and p.src[p.at] >= '0' and p.src[p.at] <= '7') : (n += 1) {
                    v = v * 8 + (p.src[p.at] - '0');
                    p.at += 1;
                }
                if (p.set.bytes and v > 0xff) return error.BadEscape;
                return v;
            },
            'x' => {
                if (p.at >= p.src.len) return error.BadEscape;
                var end = p.at + 2;
                var from = p.at;
                if (p.src[p.at] == '{') {
                    from += 1;
                    end = std.mem.indexOfScalarPos(u8, p.src, p.at, '}') orelse return error.BadEscape;
                }
                if (end > p.src.len or end == from) return error.BadEscape;
                var v: u32 = 0;
                for (p.src[from..end]) |h| {
                    v = v * 16 + (std.fmt.charToDigit(h, 16) catch return error.BadEscape);
                    if (v > @as(u32, if (p.set.bytes) 0xff else unicode.max_char)) return error.BadEscape;
                }
                p.at = end + @intFromBool(from != p.at);
                return v;
            },
            'a' => return 7,
            'f' => return 12,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'v' => return 11,
            else => {
                if (c >= 0x80 or std.ascii.isAlphanumeric(c)) return error.BadEscape;
                return c;
            },
        }
    }

    fn bracket(p: *Parser) Error!void {
        var s = p.newSet();
        defer s.list.deinit(p.gpa);
        const negated = p.at < p.src.len and p.src[p.at] == '^';
        if (negated) p.at += 1;
        const fold = p.flags.case_insensitive;
        var first = true;
        while (true) : (first = false) {
            if (p.at >= p.src.len) return error.MissingBracket;
            const c = p.src[p.at];
            if (c == ']' and !first) break;
            // POSIX has a hyphen first or last.
            if (c == '-' and p.set.syntax == .posix and !first and p.at + 1 < p.src.len and p.src[p.at + 1] != ']')
                return error.BadClassRange;
            if (c == '[' and !p.no_name_end and p.at + 1 < p.src.len and p.src[p.at + 1] == ':') {
                if (std.mem.indexOfPos(u8, p.src, p.at + 2, ":]")) |end| {
                    try p.posixClass(&s, p.src[p.at + 2 .. end]);
                    p.at = end + 2;
                    continue;
                }
                p.no_name_end = true;
            }
            if (c == '\\' and p.set.syntax == .re2 and try p.namedClass(&s)) continue;
            const lo = try p.classChar();
            var hi = lo;
            if (p.at + 1 < p.src.len and p.src[p.at] == '-' and p.src[p.at + 1] != ']') {
                p.at += 1;
                hi = try p.classChar();
                if (hi < lo) return error.BadClassRange;
            }
            try s.addFolded(lo, hi, fold);
        }
        p.at += 1;
        if (!negated) return p.pushSet(&s);
        s.tidy();
        var other = p.newSet();
        defer other.list.deinit(p.gpa);
        try other.addAllBut(s.list.items);
        try p.pushSet(&other);
    }

    fn classChar(p: *Parser) Error!u32 {
        if (p.at >= p.src.len) return error.MissingBracket;
        return if (p.src[p.at] == '\\') p.escapedChar() else p.take();
    }

    fn posixClass(p: *Parser, s: *Set, full: []const u8) Error!void {
        const negated = full.len > 0 and full[0] == '^';
        const name = full[@intFromBool(negated)..];
        const Named = struct { []const u8, []const u8 };
        const known = [_]Named{
            .{ "alnum", "09AZaz" },   .{ "alpha", "AZaz" },             .{ "ascii", "\x00\x7f" },
            .{ "blank", "\t\t  " },   .{ "cntrl", "\x00\x1f\x7f\x7f" }, .{ "digit", "09" },
            .{ "graph", "!~" },       .{ "lower", "az" },               .{ "print", " ~" },
            .{ "punct", "!/:@[`{~" }, .{ "space", "\t\r  " },           .{ "upper", "AZ" },
            .{ "word", "09AZ__az" },  .{ "xdigit", "09AFaf" },
        };
        const text = for (known) |k| {
            if (std.mem.eql(u8, k[0], name)) break k[1];
        } else return error.BadClassName;
        var inner = p.newSet();
        defer inner.list.deinit(p.gpa);
        var i: usize = 0;
        while (i < text.len) : (i += 2) try inner.addFolded(text[i], text[i + 1], p.flags.case_insensitive);
        inner.tidy();
        if (negated) try s.addAllBut(inner.list.items) else for (inner.list.items) |r| try s.add(r.lo, r.hi);
    }
};
