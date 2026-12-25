//! A compiled pattern, or several, and the searches with it. A `Regex` does not change once
//! it is made, so threads may share it; each needs a `Scratch` of its own.

const Regex = @This();
const std = @import("std");
const parse = @import("parse.zig");
const Prog = @import("Prog.zig");
const Pike = @import("Pike.zig");
const Dfa = @import("Dfa.zig");
const OnePass = @import("OnePass.zig");
const prefilter = @import("prefilter.zig");
const unicode = @import("unicode.zig");
const Limited = @import("limit.zig").Limited;
const Allocator = std.mem.Allocator;
const none = Pike.none;

pub const Error = parse.Error;
pub const Syntax = parse.Syntax;

pub const Limits = struct {
    /// Bytes in all patterns together.
    pattern: usize = 1 << 16,
    /// Groups in groups.
    nesting: u32 = 999,
    /// The most that `{n}` may say, and the product of those that are nested.
    repeat: u32 = 1000,
    groups: u32 = 10_000,
    /// Bytes that compiling may take, and with it the program that comes out.
    memory: usize = 16 << 20,
    /// Steps of compiling, which bounds its time.
    work: u64 = 1 << 26,
    /// Bytes that a `Scratch` may take, its caches not counted.
    scratch: usize = 64 << 20,
    /// Bytes for states in each of the two or three caches of a `Scratch`. 0: do without.
    cache: usize = 2 << 20,
};

pub const Options = struct {
    syntax: Syntax = .re2,
    /// As the flags i, m, s and U in a pattern.
    case_insensitive: bool = false,
    multi_line: bool = false,
    dot_newline: bool = false,
    swap_greed: bool = false,
    /// Of the matches that begin first, the longest, and not the one that the pattern prefers.
    longest: bool = false,
    /// `\d \s \w \b` go by Unicode and not by ASCII.
    unicode_perl: bool = false,
    /// Text and pattern are bytes and not UTF-8. Case is that of ASCII.
    bytes: bool = false,
    /// Empty matches may be between the bytes of a character, as in RE2.
    empty_in_char: bool = false,
    /// The pattern is only text.
    literal: bool = false,
    limits: Limits = .{},
};

pub const Span = struct { start: usize, end: usize };

pub const Match = struct {
    start: usize,
    end: usize,
    /// Which of several patterns.
    pattern: u32 = 0,

    pub fn of(m: Match, text: []const u8) []const u8 {
        return text[m.start..m.end];
    }
};

pub const Input = struct {
    /// Matches begin here or later, and what is before is seen by `^` and `\b`.
    from: usize = 0,
    /// Matches end here or before; null is the end of the text.
    to: ?usize = null,
    /// Matches begin at `from` only.
    anchored: bool = false,
};

const Pattern = struct { groups: u32, names: []const parse.Tree.Name };

gpa: Allocator,
arena: std.heap.ArenaAllocator.State,
options: Options,
patterns: []const Pattern,
forward: *const Prog,
backward: *const Prog,
one_pass: ?OnePass,
filter: ?prefilter.Prefilter,
/// Places of groups that one thread has.
width: usize,
/// Every pattern is held to the start of the text.
from_start: bool,

pub fn compile(gpa: Allocator, pattern: []const u8, options: Options) Error!Regex {
    return compileSet(gpa, &.{pattern}, options, null);
}

/// Several patterns at once, one at least; earlier ones are preferred. `culprit` tells
/// which of them an error is about, if it is about one.
pub fn compileSet(gpa: Allocator, patterns: []const []const u8, options: Options, culprit: ?*?usize) Error!Regex {
    if (culprit) |c| c.* = null;
    var limited: Limited = .{ .inner = gpa, .left = options.limits.memory };
    return compileLimited(gpa, limited.allocator(), patterns, options, culprit) catch |e|
        if (e == error.OutOfMemory and limited.hit) error.PatternTooBig else e;
}

fn compileLimited(gpa: Allocator, limited: Allocator, patterns: []const []const u8, options: Options, culprit: ?*?usize) Error!Regex {
    if (patterns.len == 0) return error.PatternTooBig;
    var total: usize = 0;
    for (patterns) |p| total +|= p.len;
    if (total > options.limits.pattern or patterns.len > 1 << 20) return error.PatternTooBig;

    var trees: std.heap.ArenaAllocator = .init(limited);
    defer trees.deinit();
    const roots = try trees.allocator().alloc(parse.Node, patterns.len);

    // What stays is freed with `gpa`, which is what `limited` hands on to.
    var arena: std.heap.ArenaAllocator = .init(limited);
    errdefer arena.deinit();
    const kept = try arena.allocator().alloc(Pattern, patterns.len);
    var work = options.limits.work;
    var width: usize = 2;
    var from_start = true;
    for (patterns, roots, kept, 0..) |src, *root, *k, i| {
        if (culprit) |c| c.* = i;
        var p: parse.Parser = .init(trees.allocator(), limited, src, .{
            .syntax = options.syntax,
            .flags = .{
                .case_insensitive = options.case_insensitive,
                .multi_line = options.multi_line,
                .dot_newline = options.dot_newline,
                .swap_greed = options.swap_greed,
            },
            .unicode_perl = options.unicode_perl,
            .bytes = options.bytes,
            .literal = options.literal,
            .max_nesting = options.limits.nesting,
            .max_repeat = options.limits.repeat,
            .max_groups = options.limits.groups,
        }, &work);
        defer p.deinit();
        const tree = try p.parse();
        root.* = tree.root;
        const names = try arena.allocator().alloc(parse.Tree.Name, tree.names.len);
        for (names, tree.names) |*n, t| n.* = .{ .index = t.index, .name = try arena.allocator().dupe(u8, t.name) };
        k.* = .{ .groups = tree.groups, .names = names };
        width = @max(width, 2 * @as(usize, tree.groups));
        from_start = from_start and tree.root.from_start;
    }
    if (culprit) |c| c.* = null;

    const progs = try arena.allocator().alloc(Prog, 2);
    for (progs, 0..) |*prog, i| {
        errdefer if (i == 1) progs[0].deinit(gpa);
        var c: Prog.Compiler = .init(limited, &work, .{
            .backwards = i == 1,
            .bytes = options.bytes,
            .empty_in_char = options.empty_in_char,
        });
        defer c.deinit();
        prog.* = try c.compile(roots);
    }
    errdefer for (progs) |*p| p.deinit(gpa);
    if (Pike.size(progs[0].insts.len, width) +| 3 *| Dfa.size(@max(progs[0].insts.len, progs[1].insts.len), patterns.len) > options.limits.scratch)
        return error.PatternTooBig;

    var one_pass = try OnePass.init(limited, &progs[0]);
    errdefer if (one_pass) |*o| o.deinit(gpa);
    const filter = if (from_start) null else try prefilter.init(limited, roots, options.bytes);
    return .{
        .gpa = gpa,
        .arena = arena.state,
        .options = options,
        .patterns = kept,
        .forward = &progs[0],
        .backward = &progs[1],
        .one_pass = one_pass,
        .filter = filter,
        .width = width,
        .from_start = from_start,
    };
}

pub fn deinit(re: *Regex) void {
    if (re.filter) |*f| f.deinit(re.gpa);
    if (re.one_pass) |*o| o.deinit(re.gpa);
    for ([_]*const Prog{ re.forward, re.backward }) |p| {
        var copy = p.*;
        copy.deinit(re.gpa);
    }
    re.arena.promote(re.gpa).deinit();
    re.* = undefined;
}

/// Groups of a pattern; the whole match is group 0 and counts.
pub fn groupCount(re: *const Regex, pattern: usize) usize {
    return re.patterns[pattern].groups;
}

pub fn groupIndex(re: *const Regex, pattern: usize, name: []const u8) ?usize {
    for (re.patterns[pattern].names) |n| if (std.mem.eql(u8, n.name, name)) return n.index;
    return null;
}

pub fn groupName(re: *const Regex, pattern: usize, index: usize) ?[]const u8 {
    for (re.patterns[pattern].names) |n| if (n.index == index) return n.name;
    return null;
}

/// What a search writes to: the threads and the states made so far.
pub const Scratch = struct {
    gpa: Allocator,
    pike: Pike,
    /// Forwards, backwards, and for `matchSet`.
    dfa: ?[3]Dfa,
    places: []usize,

    pub fn init(gpa: Allocator, re: *const Regex) error{OutOfMemory}!Scratch {
        var pike: Pike = try .init(gpa, re.forward, re.width);
        errdefer pike.deinit(gpa);
        const places = try gpa.alloc(usize, re.width);
        errdefer gpa.free(places);
        const cache = re.options.limits.cache;
        if (cache == 0) return .{ .gpa = gpa, .pike = pike, .dfa = null, .places = places };
        var a: Dfa = try .init(gpa, re.forward, if (re.options.longest) .longest else .first, false, cache);
        errdefer a.deinit();
        a.marking = re.filter != null;
        var b: Dfa = try .init(gpa, re.backward, .all, true, cache);
        errdefer b.deinit();
        return .{ .gpa = gpa, .pike = pike, .places = places, .dfa = .{ a, b, try .init(gpa, re.forward, .all, false, cache) } };
    }

    pub fn deinit(s: *Scratch) void {
        s.pike.deinit(s.gpa);
        s.gpa.free(s.places);
        if (s.dfa) |*d| for (d) |*x| x.deinit();
        s.* = undefined;
    }
};

pub fn isMatch(re: *const Regex, s: *Scratch, text: []const u8) bool {
    if (re.filter) |*f| if (f.exact) return f.find(text, 0) != null;
    if (s.dfa) |*d| {
        if (d[0].forward(text, 0, text.len, re.from_start, true, re.filterPtr())) |end| return end != null else |_| {}
    }
    s.pike.begin(.{ .start = re.forward.start, .anchored = re.from_start, .earliest = true, .longest = re.options.longest });
    _ = s.pike.run(.{ .b = text }, 0, 0, text.len, true, re.filterPtr());
    return s.pike.matched != null;
}

fn filterPtr(re: *const Regex) ?*const prefilter.Prefilter {
    return if (re.filter) |*f| f else null;
}

/// The first match.
pub fn find(re: *const Regex, s: *Scratch, text: []const u8, in: Input) ?Match {
    return re.search(s, text, in, 2);
}

/// The first match and its groups, as many as fit: group 0 is the match, and a group that
/// took no part is null.
pub fn captures(re: *const Regex, s: *Scratch, text: []const u8, in: Input, groups: []?Span) ?Match {
    const m = re.search(s, text, in, @min(re.width, @max(2, 2 *| groups.len))) orelse return null;
    re.fill(s.places, m.pattern, groups);
    return m;
}

fn fill(re: *const Regex, places: []const usize, pattern: u32, groups: []?Span) void {
    const count = re.patterns[pattern].groups;
    for (groups, 0..) |*g, i| {
        g.* = null;
        if (i < count and places[2 * i] != none and places[2 * i + 1] != none) g.* = .{ .start = places[2 * i], .end = places[2 * i + 1] };
    }
}

fn search(re: *const Regex, s: *Scratch, text: []const u8, in: Input, wanted: usize) ?Match {
    const to = @min(in.to orelse text.len, text.len);
    const from = in.from;
    if (from > to) return null;
    const anchored = in.anchored or re.from_start;
    const places = s.places[0..wanted];
    const whole: Prog.Text = .{ .b = text };
    if (re.filter) |*f| if (f.exact) {
        const at = if (!anchored) f.find(text[0..to], from) orelse return null else if (std.mem.startsWith(u8, text[from..to], f.bytes)) from else return null;
        return found(places, at, at + f.bytes.len, 0);
    };
    if (anchored) if (re.one_pass) |*o| if (o.run(re.forward, whole, from, to, re.options.longest, places))
        return found(places, places[0], places[1], 0)
    else
        return null;
    narrow: {
        const d = if (s.dfa) |*d| d else break :narrow;
        const end = (d[0].forward(text, from, to, anchored, false, re.filterPtr()) catch break :narrow) orelse return null;
        const start = if (anchored) from else (d[1].backward(text, from, end.at, end.pattern) catch break :narrow) orelse break :narrow;
        if (wanted == 2) return found(places, start, end.at, end.pattern);
        if (re.one_pass) |*o| if (o.run(re.forward, whole, start, end.at, re.options.longest, places)) return found(places, start, end.at, 0);
        return re.simulate(s, whole, start, end.at, true, re.forward.starts[end.pattern], wanted);
    }
    return re.simulate(s, whole, from, to, anchored, re.forward.start, wanted);
}

fn found(places: []usize, start: usize, end: usize, pattern: u32) Match {
    places[0] = start;
    places[1] = end;
    return .{ .start = start, .end = end, .pattern = pattern };
}

fn simulate(re: *const Regex, s: *Scratch, text: Prog.Text, from: usize, to: usize, anchored: bool, start: u32, wanted: usize) ?Match {
    s.pike.begin(.{ .start = start, .anchored = anchored, .longest = re.options.longest, .wanted = wanted });
    _ = s.pike.run(text, 0, from, to, true, re.filterPtr());
    const pattern = s.pike.matched orelse return null;
    @memcpy(s.places[0..wanted], s.pike.best[0..wanted]);
    return .{ .start = s.places[0], .end = s.places[1], .pattern = pattern };
}

/// Sets `hits[i]` for each pattern that matches anywhere in the text, and clears the others.
pub fn matchSet(re: *const Regex, s: *Scratch, text: []const u8, hits: []bool) void {
    std.debug.assert(hits.len == re.patterns.len);
    @memset(hits, false);
    if (s.dfa) |*d| if (d[2].every(text, re.from_start, hits)) return else |_| {};
    for (hits, re.forward.starts) |*h, start| {
        if (h.*) continue;
        s.pike.begin(.{ .start = start, .anchored = re.from_start, .earliest = true });
        _ = s.pike.run(.{ .b = text }, 0, 0, text.len, true, null);
        h.* = s.pike.matched != null;
    }
}

/// Matches one after the other. None overlaps another, and an empty one is not right after
/// the one before.
pub const Iterator = struct {
    re: *const Regex,
    s: *Scratch,
    text: []const u8,
    in: Input = .{},
    last: ?usize = null,

    pub fn next(it: *Iterator) ?Match {
        return it.nextCaptures(&.{});
    }

    pub fn nextCaptures(it: *Iterator, groups: []?Span) ?Match {
        while (true) {
            const m = it.re.captures(it.s, it.text, it.in, groups) orelse return null;
            it.in.from = m.end;
            if (m.start == m.end and it.last == m.end) {
                it.in.from += 1;
                continue;
            }
            it.last = m.end;
            return m;
        }
    }
};

pub fn iterator(re: *const Regex, s: *Scratch, text: []const u8) Iterator {
    return .{ .re = re, .s = s, .text = text };
}

/// Writes the text with every match replaced. In `with`, `\0` to `\9` are groups and `\\` is
/// a backslash; any other use of a backslash is an error, and is found before writing.
pub fn replaceAll(re: *const Regex, s: *Scratch, text: []const u8, with: []const u8, out: *std.Io.Writer) (std.Io.Writer.Error || error{BadReplacement})!void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, with, i, '\\')) |at| : (i = at + 2)
        if (at + 1 == with.len or (with[at + 1] != '\\' and !std.ascii.isDigit(with[at + 1]))) return error.BadReplacement;
    var it = re.iterator(s, text);
    var groups: [10]?Span = undefined;
    var done: usize = 0;
    while (it.nextCaptures(&groups)) |m| {
        try out.writeAll(text[done..m.start]);
        done = m.end;
        i = 0;
        while (i < with.len) : (i += 1) {
            if (with[i] != '\\') {
                try out.writeByte(with[i]);
                continue;
            }
            i += 1;
            if (with[i] == '\\') try out.writeByte('\\') else if (groups[with[i] - '0']) |g| try out.writeAll(text[g.start..g.end]);
        }
    }
    try out.writeAll(text[done..]);
}

/// Writes a pattern that matches just this text.
pub fn quote(text: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (text) |c| {
        if (c < 0x80 and !unicode.isWordByte(c)) {
            if (c == 0) {
                try out.writeAll("\\x00");
                continue;
            }
            try out.writeByte('\\');
        }
        try out.writeByte(c);
    }
}

/// Searches a text that comes in pieces, and finds what `Iterator` finds in all of it. Text
/// is kept from where a match may have begun, up to `most` bytes; when that is not enough,
/// only what comes after a match that may still become longer.
pub const Stream = struct {
    re: *const Regex,
    gpa: Allocator,
    s: Scratch,
    text: std.ArrayList(u8) = .empty,
    /// Where `text` begins, in all that was given.
    base: usize = 0,
    /// Where the search is, in `text`.
    at: usize = 0,
    running: enum { no, dfa, pike } = .no,
    walk: Dfa.Walk = undefined,
    ended: bool = false,
    last: ?usize = null,
    most: usize,
    wanted: usize,

    /// Bytes around a place that decide what holds there.
    const around = 4;

    pub const Settings = struct {
        /// Fill in groups; without, only the match itself.
        groups: bool = false,
        /// Most bytes to keep.
        most: usize = 1 << 20,
    };

    pub fn init(gpa: Allocator, re: *const Regex, o: Settings) error{OutOfMemory}!Stream {
        var s: Scratch = try .init(gpa, re);
        if (s.dfa) |*d| d[0].marking = true;
        return .{ .re = re, .gpa = gpa, .s = s, .most = o.most, .wanted = if (o.groups) re.width else 2 };
    }

    pub fn deinit(st: *Stream) void {
        st.s.deinit();
        st.text.deinit(st.gpa);
        st.* = undefined;
    }

    /// Gives the next piece. Take all that `next` has before giving another.
    pub fn push(st: *Stream, piece: []const u8) error{OutOfMemory}!void {
        std.debug.assert(!st.ended);
        try st.text.appendSlice(st.gpa, piece);
    }

    /// Says that the text is over; `next` then has the rest.
    pub fn finish(st: *Stream) void {
        st.ended = true;
    }

    /// The next match, with places counted from the beginning of all text; null when that
    /// takes more text, or when all is done after `finish`.
    pub fn next(st: *Stream, groups: []?Span) error{TooMuchToKeep}!?Match {
        while (true) {
            const m = try st.one() orelse return null;
            st.at = m.end - st.base;
            if (m.start == m.end and st.last == m.end) {
                st.at += 1;
                continue;
            }
            st.last = m.end;
            const n = @min(groups.len, st.wanted / 2);
            st.re.fill(st.s.places, m.pattern, groups[0..n]);
            @memset(groups[n..], null);
            return m;
        }
    }

    fn one(st: *Stream) error{TooMuchToKeep}!?Match {
        const re = st.re;
        if (st.running == .no) {
            if (st.at > st.text.items.len) return null;
            if (re.from_start and st.base + st.at > 0) {
                st.drop(st.text.items.len);
                st.at = st.text.items.len;
                return null;
            }
            st.startPike(st.at);
            if (st.s.dfa) |*d| if (d[0].walk(st.text.items, st.at, re.from_start)) |w| {
                st.walk = w;
                st.running = .dfa;
            } else |_| {};
        }
        if (st.running == .dfa) st.walked() catch |e| switch (e) {
            error.More => return null,
            // From where nothing had begun, by threads.
            error.GaveUp, error.OutOfMemory => st.startPike(st.walk.clean),
        };
        if (st.running == .no) return st.answer();
        const b = st.text.items;
        const pike = &st.s.pike;
        const to = if (st.ended) b.len else b.len -| around;
        if (st.at > to or (!st.ended and st.at == to)) return null;
        st.at = pike.run(.{ .b = b, .first = st.base == 0, .last = st.ended }, st.base, st.at, to, st.ended, re.filterPtr());
        if (!st.ended and !pike.done()) {
            const keep = if (pike.matched != null) pike.best[1] - st.base else st.at;
            if (st.at - keep > st.most) return error.TooMuchToKeep;
            st.drop(keep);
            return null;
        }
        st.running = .no;
        const pattern = pike.matched orelse return st.over();
        @memcpy(st.s.places[0..st.wanted], pike.best[0..st.wanted]);
        return .{ .start = pike.best[0], .end = pike.best[1], .pattern = pattern };
    }

    fn startPike(st: *Stream, at: usize) void {
        st.at = at;
        st.running = .pike;
        st.s.pike.begin(.{ .start = st.re.forward.start, .anchored = st.re.from_start, .longest = st.re.options.longest, .wanted = st.wanted });
    }

    fn walked(st: *Stream) (Dfa.Failed || error{More})!void {
        const w = &st.walk;
        const d = &(st.s.dfa.?)[0];
        if (try d.read(w, st.text.items, st.ended, st.re.filterPtr())) {
            st.running = .no;
            return;
        }
        if (w.at - w.clean > st.most) return error.GaveUp;
        st.drop(w.clean);
        return error.More;
    }

    /// The match that the walk has found the end of.
    fn answer(st: *Stream) ?Match {
        const w = st.walk;
        const re = st.re;
        const b = st.text.items;
        const last = w.last orelse return st.over();
        const text: Prog.Text = .{ .b = b, .first = st.base == 0, .last = st.ended };
        // A place where nothing had begun is after `last` only when nothing came of it.
        const from = @min(w.clean, last.at);
        const start = (st.s.dfa.?)[1].backward(b, from, last.at, last.pattern) catch null;
        var m: ?Match = null;
        if (st.wanted > 2 or start == null) {
            const pattern = re.forward.starts[last.pattern];
            m = re.simulate(&st.s, text, start orelse from, last.at, start != null, pattern, st.wanted);
        }
        const x = m orelse found(st.s.places, start orelse last.at, last.at, last.pattern);
        for (st.s.places[0..st.wanted]) |*p| if (p.* != none) {
            p.* += st.base;
        };
        return .{ .start = x.start + st.base, .end = x.end + st.base, .pattern = last.pattern };
    }

    /// Nothing more will be found.
    fn over(st: *Stream) ?Match {
        st.at = st.text.items.len + 1;
        return null;
    }

    /// Forgets the text before a place, but for what has to be seen from there.
    fn drop(st: *Stream, before: usize) void {
        const n = before -| around;
        if (n == 0) return;
        const left = st.text.items.len - n;
        std.mem.copyForwards(u8, st.text.items[0..left], st.text.items[n..]);
        st.text.shrinkRetainingCapacity(left);
        st.base += n;
        st.at -|= n;
        if (st.running == .dfa) st.walk.moved(n);
    }
};
