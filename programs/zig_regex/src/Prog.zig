//! A pattern as an automaton over bytes, forwards or backwards, and what builds it.

const Prog = @This();
const std = @import("std");
const parse = @import("parse.zig");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;
const Node = parse.Node;
const Look = parse.Look;
const Class = parse.Class;

pub const Inst = union(enum) {
    fail,
    range: Trans,
    /// Part of `trans`: sorted, none overlaps another.
    sparse: struct { from: u32, to: u32 },
    /// The first is preferred.
    split: [2]u32,
    look: struct { look: Look, next: u32 },
    save: struct { slot: u32, next: u32 },
    /// The number of the pattern.
    match: u32,
};
pub const Trans = struct { lo: u8, hi: u8, next: u32 };
pub const Looks = std.EnumSet(Look);

insts: []const Inst,
trans: []const Trans,
/// Where each pattern begins.
starts: []const u32,
/// Where all of them begin, the first preferred.
start: u32,
looks: Looks,
/// Bytes that no instruction tells apart have the same class.
classes: [256]u8,
/// The class of the end of the text is one more than the last.
class_count: u16,

pub fn deinit(p: *Prog, gpa: Allocator) void {
    gpa.free(p.insts);
    gpa.free(p.trans);
    gpa.free(p.starts);
}

/// The transition of a sparse instruction for a byte.
pub inline fn follow(p: *const Prog, from: u32, to: u32, b: u8) ?u32 {
    const list = p.trans[from..to];
    if (list.len <= 8) {
        for (list) |t| {
            if (b < t.lo) return null;
            if (b <= t.hi) return t.next;
        }
        return null;
    }
    var lo: usize = 0;
    var hi = list.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (b < list[mid].lo) hi = mid else if (b > list[mid].hi) lo = mid + 1 else return list[mid].next;
    }
    return null;
}

pub const Options = struct {
    backwards: bool = false,
    bytes: bool = false,
    /// Whether an empty match may be inside a character.
    empty_in_char: bool = false,
};

const none = std.math.maxInt(u32);

const Frame = struct { node: *const Node, next: u32, step: u32 = 0, acc: u32 = none, loop: u32 = none };

pub const Compiler = struct {
    gpa: Allocator,
    options: Options,
    insts: std.ArrayList(Inst) = .empty,
    trans: std.ArrayList(Trans) = .empty,
    stack: std.ArrayList(Frame) = .empty,
    templates: std.AutoHashMapUnmanaged(*const Class, Template) = .empty,
    looks: Looks = .empty,
    /// Bit b: b and b + 1 differ.
    edges: std.StaticBitSet(256) = .empty,
    /// Steps that may still be made.
    work: *u64,

    pub fn init(gpa: Allocator, work: *u64, options: Options) Compiler {
        return .{ .gpa = gpa, .options = options, .work = work };
    }

    pub fn deinit(c: *Compiler) void {
        c.insts.deinit(c.gpa);
        c.trans.deinit(c.gpa);
        c.stack.deinit(c.gpa);
        var it = c.templates.valueIterator();
        while (it.next()) |t| t.deinit(c.gpa);
        c.templates.deinit(c.gpa);
    }

    pub fn compile(c: *Compiler, patterns: []const Node) parse.Error!Prog {
        const starts = try c.gpa.alloc(u32, patterns.len);
        errdefer c.gpa.free(starts);
        for (patterns, starts, 0..) |*root, *s, i| {
            s.* = try c.emit(root, try c.add(.{ .match = @intCast(i) }));
            // No match that is not empty begins inside a character.
            if (!c.options.bytes and !c.options.empty_in_char and !c.options.backwards and root.min_len == 0)
                s.* = try c.addLook(.char_edge, s.*);
        }
        var start = starts[starts.len - 1];
        var i = starts.len - 1;
        while (i > 0) {
            i -= 1;
            start = try c.add(.{ .split = .{ starts[i], start } });
        }
        var p: Prog = .{
            .insts = undefined,
            .trans = undefined,
            .starts = starts,
            .start = start,
            .looks = c.looks,
            .classes = undefined,
            .class_count = undefined,
        };
        c.classes(&p);
        p.insts = try c.insts.toOwnedSlice(c.gpa);
        errdefer c.gpa.free(p.insts);
        p.trans = try c.trans.toOwnedSlice(c.gpa);
        return p;
    }

    fn classes(c: *Compiler, p: *Prog) void {
        const E = struct {
            fn range(set: *std.StaticBitSet(256), lo: u8, hi: u8) void {
                if (lo > 0) set.set(lo - 1);
                set.set(hi);
            }
        };
        for (c.insts.items) |in| if (in == .range) E.range(&c.edges, in.range.lo, in.range.hi);
        for (c.trans.items) |t| E.range(&c.edges, t.lo, t.hi);
        if (c.looks.contains(.line_start) or c.looks.contains(.line_end)) E.range(&c.edges, '\n', '\n');
        if (c.looks.contains(.char_edge)) E.range(&c.edges, 0x80, 0xbf);
        inline for (.{ .word_edge, .not_word_edge, .unicode_word_edge, .not_unicode_word_edge }) |l| if (c.looks.contains(l)) {
            E.range(&c.edges, '0', '9');
            E.range(&c.edges, 'A', 'Z');
            E.range(&c.edges, 'a', 'z');
            E.range(&c.edges, '_', '_');
            E.range(&c.edges, 0x80, 0xff);
        };
        var n: u8 = 0;
        for (&p.classes, 0..) |*k, b| {
            k.* = n;
            if (b < 255 and c.edges.isSet(b)) n += 1;
        }
        p.class_count = @as(u16, n) + 1;
    }

    fn spend(c: *Compiler, n: usize) parse.Error!void {
        if (c.work.* < n) return error.PatternTooBig;
        c.work.* -= n;
    }

    fn add(c: *Compiler, in: Inst) parse.Error!u32 {
        if (c.insts.items.len >= 1 << 24) return error.PatternTooBig;
        try c.insts.append(c.gpa, in);
        return @intCast(c.insts.items.len - 1);
    }

    fn addLook(c: *Compiler, l: Look, next: u32) parse.Error!u32 {
        c.looks.insert(l);
        return c.add(.{ .look = .{ .look = l, .next = next } });
    }

    fn fork(first: u32, second: u32, greedy: bool) Inst {
        return .{ .split = if (greedy) .{ first, second } else .{ second, first } };
    }

    /// Adds what matches a node and goes on at `then`; returns where it begins. The code of
    /// what comes last is made first, so every place to go to is known.
    fn emit(c: *Compiler, root: *const Node, then: u32) parse.Error!u32 {
        c.stack.clearRetainingCapacity();
        try c.stack.append(c.gpa, .{ .node = root, .next = then });
        var ret: u32 = none;
        while (c.stack.items.len > 0) {
            try c.spend(1);
            const f = &c.stack.items[c.stack.items.len - 1];
            // Set when a part has to be made first.
            const sub: ?struct { *const Node, u32 } = switch (f.node.kind) {
                .empty => blk: {
                    ret = f.next;
                    break :blk null;
                },
                .fail => blk: {
                    ret = try c.add(.fail);
                    break :blk null;
                },
                .literal => |l| blk: {
                    try c.spend(l.len);
                    ret = f.next;
                    for (0..l.len) |i| {
                        const b = l[if (c.options.backwards) i else l.len - 1 - i];
                        ret = try c.add(.{ .range = .{ .lo = b, .hi = b, .next = ret } });
                    }
                    break :blk null;
                },
                .any_byte => blk: {
                    ret = try c.add(.{ .range = .{ .lo = 0, .hi = 0xff, .next = f.next } });
                    break :blk null;
                },
                .class => |class| blk: {
                    ret = try c.emitClass(class, f.next);
                    break :blk null;
                },
                .look => |l| blk: {
                    ret = try c.addLook(if (c.options.backwards) l.mirrored() else l, f.next);
                    break :blk null;
                },
                .group => |g| blk: {
                    if (f.step == 0) {
                        f.step = 1;
                        break :blk .{ g.sub, if (c.options.backwards) f.next else try c.add(.{ .save = .{ .slot = 2 * g.index + 1, .next = f.next } }) };
                    }
                    if (!c.options.backwards) ret = try c.add(.{ .save = .{ .slot = 2 * g.index, .next = ret } });
                    break :blk null;
                },
                .concat => |all| blk: {
                    const k = f.step;
                    if (k == all.len) break :blk null;
                    f.step += 1;
                    break :blk .{ &all[if (c.options.backwards) k else all.len - 1 - k], if (k == 0) f.next else ret };
                },
                .alternate => |all| blk: {
                    const k = f.step;
                    if (k > 1) ret = try c.add(.{ .split = .{ ret, f.acc } });
                    f.acc = ret;
                    if (k == all.len) break :blk null;
                    f.step += 1;
                    break :blk .{ &all[all.len - 1 - k], f.next };
                },
                .repeat => |r| blk: {
                    const k = f.step;
                    f.step += 1;
                    // First the end: a loop, or what may be left out.
                    const tail = if (r.max) |m| m - r.min else 1;
                    if (r.max == null) {
                        if (k == 0) {
                            f.loop = try c.add(.fail);
                            break :blk .{ r.sub, f.loop };
                        }
                        if (k == 1) {
                            c.insts.items[f.loop] = fork(ret, f.next, r.greedy);
                            if (r.min == 0) {
                                // An empty turn ends the loop, so x* is (x+)? when x may be empty.
                                ret = if (r.sub.min_len == 0) try c.add(fork(ret, f.next, r.greedy)) else f.loop;
                                break :blk null;
                            }
                        }
                    } else {
                        if (k == 0) ret = f.next;
                        if (k > 0 and k <= tail) ret = try c.add(fork(ret, f.next, r.greedy));
                        if (k < tail) break :blk .{ r.sub, ret };
                    }
                    const copies = if (r.max == null) r.min - 1 else r.min;
                    if (k - tail < copies) break :blk .{ r.sub, ret };
                    break :blk null;
                },
            };
            if (sub) |s| {
                try c.stack.append(c.gpa, .{ .node = s[0], .next = s[1] });
            } else _ = c.stack.pop();
        }
        return ret;
    }

    fn emitClass(c: *Compiler, class: *const Class, next: u32) parse.Error!u32 {
        const got = try c.templates.getOrPut(c.gpa, class);
        if (!got.found_existing) {
            got.value_ptr.* = .{};
            var b: Builder = .{ .c = c, .t = got.value_ptr };
            defer b.seqs.deinit(c.gpa);
            defer b.known.deinit(c.gpa);
            try b.build(class.ranges);
        }
        const t = got.value_ptr;
        try c.spend(t.trans.items.len);
        const base: u32 = @intCast(c.insts.items.len);
        for (t.states.items) |s| {
            const from: u32 = @intCast(c.trans.items.len);
            const list = t.trans.items[s[0]..s[1]];
            if (list.len == 1) {
                var one = list[0];
                one.next = if (one.next == none) next else base + one.next;
                _ = try c.add(.{ .range = one });
                continue;
            }
            for (list) |x| {
                var one = x;
                one.next = if (one.next == none) next else base + one.next;
                try c.trans.append(c.gpa, one);
            }
            _ = try c.add(.{ .sparse = .{ .from = from, .to = @intCast(c.trans.items.len) } });
        }
        return @intCast(c.insts.items.len - 1);
    }
};

/// A class as an automaton that can be copied: each state is a part of `trans`, and the last
/// state is the first one to enter. `none` as a place to go to is the end.
const Template = struct {
    states: std.ArrayList([2]u32) = .empty,
    trans: std.ArrayList(Trans) = .empty,

    fn deinit(t: *Template, gpa: Allocator) void {
        t.states.deinit(gpa);
        t.trans.deinit(gpa);
    }
};

/// Characters whose bytes are, one by one, in these ranges.
const Seq = struct { len: u8, lo: [4]u8, hi: [4]u8 };

const Builder = struct {
    c: *Compiler,
    t: *Template,
    seqs: std.ArrayList(Seq) = .empty,
    known: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Do without `backwards`, for a test that compares both.
    plain: bool = false,
    /// The states before each set of the five bytes that begin the longest characters.
    leads: [32]u32 = @splat(none),

    fn build(b: *Builder, ranges: []const parse.Range) parse.Error!void {
        const gpa = b.c.gpa;
        for (ranges) |r| if (b.c.options.bytes) {
            try b.seqs.append(gpa, .{ .len = 1, .lo = @splat(@intCast(r.lo)), .hi = @splat(@intCast(r.hi)) });
        } else try b.utf8(r.lo, r.hi);
        if (b.seqs.items.len == 0) { // Surrogates only, which no text has.
            try b.t.trans.append(gpa, .{ .lo = 1, .hi = 0, .next = none });
            try b.t.states.append(gpa, .{ 0, 1 });
            return;
        }
        if (b.c.options.backwards and b.seqs.items.len > 64 and !b.plain) return b.backwards(ranges);
        if (b.c.options.backwards) for (b.seqs.items) |*s| {
            std.mem.reverse(u8, s.lo[0..s.len]);
            std.mem.reverse(u8, s.hi[0..s.len]);
        };
        const all = try gpa.alloc(u32, b.seqs.items.len);
        defer gpa.free(all);
        for (all, 0..) |*x, i| x.* = @intCast(i);
        const first = try b.state(all, 0);
        std.debug.assert(first == b.t.states.items.len - 1);
    }

    /// The state for sequences of which `depth` bytes are read. Goes no deeper than four.
    fn state(b: *Builder, list: []const u32, depth: u8) parse.Error!u32 {
        const gpa = b.c.gpa;
        const seqs = b.seqs.items;
        var cut: std.StaticBitSet(257) = .empty;
        for (list) |i| {
            cut.set(seqs[i].lo[depth]);
            cut.set(@as(usize, seqs[i].hi[depth]) + 1);
        }
        var out: std.ArrayList(Trans) = .empty;
        defer out.deinit(gpa);
        var now: std.ArrayList(u32) = .empty;
        defer now.deinit(gpa);
        var before: std.ArrayList(u32) = .empty;
        defer before.deinit(gpa);
        var it = cut.iterator(.{});
        var lo = it.next().?;
        while (it.next()) |end| : (lo = end) {
            try b.c.spend(list.len);
            now.clearRetainingCapacity();
            for (list) |i| if (seqs[i].lo[depth] <= lo and lo <= seqs[i].hi[depth]) try now.append(gpa, i);
            if (now.items.len == 0) continue;
            const last: ?*Trans = if (out.items.len > 0) &out.items[out.items.len - 1] else null;
            const touches = last != null and @as(usize, last.?.hi) + 1 == lo;
            if (touches and std.mem.eql(u32, now.items, before.items)) {
                last.?.hi = @intCast(end - 1);
                continue;
            }
            const next = if (seqs[now.items[0]].len == depth + 1) none else try b.state(now.items, depth + 1);
            if (touches and last.?.next == next) {
                last.?.hi = @intCast(end - 1);
            } else try out.append(gpa, .{ .lo = @intCast(lo), .hi = @intCast(end - 1), .next = next });
            std.mem.swap(std.ArrayList(u32), &now, &before);
        }
        return b.keep(out.items, depth > 0);
    }

    /// The state with these transitions: an old one if there is one and `share` allows it.
    fn keep(b: *Builder, out: []const Trans, share: bool) parse.Error!u32 {
        const gpa = b.c.gpa;
        var h: std.hash.Wyhash = .init(0);
        for (out) |x| h.update(std.mem.asBytes(&[3]u32{ x.lo, x.hi, x.next }));
        const got = try b.known.getOrPut(gpa, h.final());
        if (got.found_existing and share) {
            const s = b.t.states.items[got.value_ptr.*];
            const same = b.t.trans.items[s[0]..s[1]];
            if (same.len == out.len) {
                for (same, out) |x, y| {
                    if (x.lo != y.lo or x.hi != y.hi or x.next != y.next) break;
                } else return got.value_ptr.*;
            }
        }
        const from: u32 = @intCast(b.t.trans.items.len);
        try b.t.trans.appendSlice(gpa, out);
        try b.t.states.append(gpa, .{ from, @intCast(b.t.trans.items.len) });
        got.value_ptr.* = @intCast(b.t.states.items.len - 1);
        return got.value_ptr.*;
    }

    /// The same for a class of many ranges, where looking at every sequence for every byte
    /// takes long. A set of numbers is a list of words of 64 bits; turning 64 words like a
    /// matrix gives, for each value of the last six bits, the set of what is before them.
    fn backwards(b: *Builder, ranges: []const parse.Range) parse.Error!void {
        const gpa = b.c.gpa;
        const blocks = (unicode.max_char + 1) >> 6;
        const middles = blocks >> 6;
        try b.c.spend(blocks * 8);
        const words = try gpa.alloc(u64, blocks);
        defer gpa.free(words);
        @memset(words, 0);
        for (ranges) |r| {
            var x = r.lo >> 6;
            while (x <= r.hi >> 6) : (x += 1) {
                const lo: u6 = if (x == r.lo >> 6) @intCast(r.lo & 63) else 0;
                const hi: u6 = if (x == r.hi >> 6) @intCast(r.hi & 63) else 63;
                words[x] |= @as(u64, std.math.maxInt(u64)) << lo & @as(u64, std.math.maxInt(u64)) >> (63 - hi);
            }
        }
        @memset(words[0xd800 >> 6 .. 0xe000 >> 6], 0);
        var out: Row = undefined;
        out.n = 0;
        for (0..0x80) |c| if (words[c >> 6] >> @intCast(c & 63) & 1 == 1) out.add(c, none);
        @memset(words[0..2], 0);
        for (0..middles) |y| turn(words[y * 64 ..][0..64]);
        // Now word y * 64 + v has bit i when character (y * 64 + i) * 64 + v is in the class.
        for (0..64) |v| {
            var set: [middles]u64 = undefined;
            for (&set, 0..) |*w, y| w.* = words[y * 64 + v];
            const next = try b.afterOne(&set) orelse continue;
            out.add(0x80 + v, next);
        }
        _ = try b.keep(out.list[0..out.n], false);
    }

    /// One byte that continues a character is read; `set` has what the other bits may be.
    fn afterOne(b: *Builder, set: *const [272]u64) parse.Error!?u32 {
        var out: Row = undefined;
        out.n = 0;
        var m: [5][64]u64 = @splat(@splat(0));
        for (set, 0..) |w, y| m[y >> 6][y & 63] = w;
        // Two bytes in all: eleven bits.
        const two: u32 = @truncate(set[0]);
        m[0][0] &= ~@as(u64, 0xffffffff);
        for (&m) |*x| turn(x);
        var before: [5]u64 = @splat(0);
        var same: ?u32 = null;
        for (0..64) |v| {
            const now = [5]u64{ m[0][v], m[1][v], m[2][v], m[3][v], m[4][v] };
            // Neighbours are alike more often than not.
            if (!std.mem.eql(u64, &now, &before)) same = try b.afterTwo(now);
            before = now;
            const next = same orelse continue;
            out.add(0x80 + v, next);
        }
        for (0..32) |x| if (two >> @intCast(x) & 1 == 1) out.add(0xc0 + x, none);
        return if (out.n == 0) null else try b.keep(out.list[0..out.n], true);
    }

    fn afterTwo(b: *Builder, set: [5]u64) parse.Error!?u32 {
        var out: Row = undefined;
        out.n = 0;
        for (0..64) |v| {
            var leads: u5 = 0;
            for (set, 0..) |w, z| if (w >> @intCast(v) & 1 == 1 and (z > 0 or v >= 16)) {
                leads |= @as(u5, 1) << @intCast(z);
            };
            if (leads == 0) continue;
            if (b.leads[leads] == none) {
                var last: Row = undefined;
                last.n = 0;
                for (0..5) |z| if (leads >> @intCast(z) & 1 == 1) last.add(0xf0 + z, none);
                b.leads[leads] = try b.keep(last.list[0..last.n], true);
            }
            out.add(0x80 + v, b.leads[leads]);
        }
        for (0..16) |y| if (set[0] >> @intCast(y) & 1 == 1) out.add(0xe0 + y, none);
        return if (out.n == 0) null else try b.keep(out.list[0..out.n], true);
    }

    const Row = struct {
        list: [256]Trans,
        n: usize,

        fn add(r: *Row, byte: usize, next: u32) void {
            const c: u8 = @intCast(byte);
            if (r.n > 0 and r.list[r.n - 1].next == next and r.list[r.n - 1].hi + 1 == c) {
                r.list[r.n - 1].hi = c;
                return;
            }
            r.list[r.n] = .{ .lo = c, .hi = c, .next = next };
            r.n += 1;
        }
    };

    /// Makes bit i of word k what was bit k of word i.
    fn turn(m: *[64]u64) void {
        var j: u32 = 32;
        var mask: u64 = 0xffffffff;
        while (j != 0) {
            var k: usize = 0;
            while (k < 64) : (k = (k + j + 1) & ~@as(usize, j)) {
                const t = (m[k] >> @intCast(j) ^ m[k + j]) & mask;
                m[k] ^= t << @intCast(j);
                m[k + j] ^= t;
            }
            j >>= 1;
            mask ^= mask << @intCast(j);
        }
    }

    /// Cuts a range of characters until each piece is one range at every byte.
    fn utf8(b: *Builder, from: u32, to: u32) parse.Error!void {
        var stack: [32][2]u32 = undefined;
        stack[0] = .{ from, to };
        var n: usize = 1;
        next: while (n > 0) {
            n -= 1;
            const lo = stack[n][0];
            var hi = stack[n][1];
            if (lo <= 0xdfff and hi >= 0xd800) {
                if (hi > 0xdfff) {
                    stack[n] = .{ 0xe000, hi };
                    n += 1;
                }
                if (lo >= 0xd800) continue;
                hi = 0xd7ff;
            }
            again: while (true) {
                for ([_]u32{ 0x7f, 0x7ff, 0xffff }) |most| if (lo <= most and most < hi) {
                    stack[n] = .{ most + 1, hi };
                    n += 1;
                    hi = most;
                    continue :again;
                };
                if (hi < 0x80) break;
                for ([_]u32{ 0x3f, 0xfff, 0x3ffff }) |m| if (lo & ~m != hi & ~m) {
                    if (lo & m != 0) {
                        stack[n] = .{ (lo | m) + 1, hi };
                        n += 1;
                        hi = lo | m;
                        continue :again;
                    }
                    if (hi & m != m) {
                        stack[n] = .{ hi & ~m, hi };
                        n += 1;
                        hi = (hi & ~m) - 1;
                        continue :again;
                    }
                };
                break;
            }
            var s: Seq = .{ .len = undefined, .lo = undefined, .hi = undefined };
            s.len = unicode.encode(lo, &s.lo);
            _ = unicode.encode(hi, &s.hi);
            try b.seqs.append(b.c.gpa, s);
            continue :next;
        }
    }
};

/// The text, or the piece of it that is there.
pub const Text = struct {
    b: []const u8,
    /// `b` begins, or ends, where the text does.
    first: bool = true,
    last: bool = true,

    pub fn holds(t: Text, l: Look, at: usize) bool {
        const b = t.b;
        return switch (l) {
            .text_start => at == 0 and t.first,
            .text_end => at == b.len and t.last,
            .line_start => if (at == 0) t.first else b[at - 1] == '\n',
            .line_end => if (at == b.len) t.last else b[at] == '\n',
            .word_edge => t.edge(at),
            .not_word_edge => !t.edge(at),
            .unicode_word_edge => t.unicodeWord(at, true) != t.unicodeWord(at, false),
            .not_unicode_word_edge => t.unicodeWord(at, true) == t.unicodeWord(at, false) and !t.broken(at),
            .char_edge => at == b.len or b[at] & 0xc0 != 0x80,
        };
    }

    fn edge(t: Text, at: usize) bool {
        const before = at > 0 and unicode.isWordByte(t.b[at - 1]);
        const after = at < t.b.len and unicode.isWordByte(t.b[at]);
        return before != after;
    }

    fn unicodeWord(t: Text, at: usize, before: bool) bool {
        const c = if (before) (if (at > 0) unicode.decodeBefore(t.b, at) else null) else (if (at < t.b.len) unicode.decode(t.b, at).c else null);
        return unicode.isWord(c orelse return false);
    }

    /// Something that is no character lies before or after.
    fn broken(t: Text, at: usize) bool {
        return (at > 0 and unicode.decodeBefore(t.b, at) == null) or (at < t.b.len and unicode.decode(t.b, at).c == null);
    }
};

test "classes backwards, both ways" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "L", "N", "C", "Greek", "scx=Han", "Alphabetic", "gc=So" }) |name| {
        var ranges: std.ArrayList(parse.Range) = .empty;
        defer ranges.deinit(gpa);
        var it = unicode.property(name).?;
        while (it.next()) |r| try ranges.append(gpa, .{ .lo = r[0], .hi = r[1] });
        var templates: [2]Template = .{ .{}, .{} };
        defer for (&templates) |*t| t.deinit(gpa);
        for (&templates, 0..) |*t, i| {
            var work: u64 = 1 << 40;
            var c: Compiler = .init(gpa, &work, .{ .backwards = true });
            defer c.deinit();
            var b: Builder = .{ .c = &c, .t = t, .plain = i == 1 };
            defer b.seqs.deinit(gpa);
            defer b.known.deinit(gpa);
            try b.build(ranges.items);
        }
        // Both are the smallest automaton there is, so with the same language as many states.
        try std.testing.expectEqual(templates[1].states.items.len, templates[0].states.items.len);
        try std.testing.expectEqual(templates[1].trans.items.len, templates[0].trans.items.len);
        var at: usize = 0;
        for (0..unicode.max_char + 1) |ch| {
            const c: u32 = @intCast(ch);
            while (at < ranges.items.len and ranges.items[at].hi < c) at += 1;
            const in = at < ranges.items.len and ranges.items[at].lo <= c and (c < 0xd800 or c > 0xdfff);
            var u: [4]u8 = undefined;
            const n = unicode.encode(c, &u);
            for (&templates) |*t| {
                var state: ?u32 = @intCast(t.states.items.len - 1);
                var k: usize = n;
                while (k > 0) {
                    k -= 1;
                    const s = if (state != null and state != none) t.states.items[state.?] else break;
                    state = for (t.trans.items[s[0]..s[1]]) |x| {
                        if (x.lo <= u[k] and u[k] <= x.hi) break x.next;
                    } else null;
                }
                try std.testing.expectEqual(in, state == none and k == 0);
            }
        }
    }
}
