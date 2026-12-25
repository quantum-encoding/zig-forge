//! Finds the places in a text where the hunks of a patch belong, and makes the changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const patch = @import("patch.zig");
const Text = @import("zdiff").Text;
const Hunk = patch.Hunk;

pub const Options = struct {
    /// Take runs of blanks as equal, and blanks at the end of a line as nothing.
    loose_blanks: bool = false,
    /// Lines looked at before searching is given up for the whole file.
    work: u64 = 1 << 28,
};

pub const Error = error{ OutOfMemory, TooMuchWork };

pub const Place = struct {
    /// The line of the old text where the hunk begins, counted from 1.
    line: usize,
    /// How far that is from where it was expected, together with earlier hunks.
    offset: i64,
};

pub const Applier = struct {
    a: Allocator,
    text: Text,
    o: Options,
    /// Lines of the old text that are settled: written or deleted.
    settled: usize = 0,
    /// How far the last hunk was from its line number.
    offset: i64 = 0,
    /// Lines added so far less those deleted.
    growth: i64 = 0,
    out: std.ArrayListUnmanaged([]const u8) = .empty,
    left: u64,
    /// Where lines with a hash occur, made when a hunk is not where it should be.
    index: ?Index = null,

    const Index = struct {
        /// Hash of each line, and the lines ordered by hash, then by number.
        hashes: []u64,
        order: []u32,
    };

    pub fn init(a: Allocator, text: Text, o: Options) Applier {
        return .{ .a = a, .text = text, .o = o, .left = o.work };
    }

    /// The old side of a hunk.
    fn wanted(p: *Applier, h: Hunk) Error![]const []const u8 {
        const w = try p.a.alloc([]const u8, h.old_count);
        var n: usize = 0;
        for (h.lines) |l| if (l.op != .add) {
            w[n] = l.text;
            n += 1;
        };
        std.debug.assert(n == w.len);
        return w;
    }

    /// Where the hunk fits if up to `fuzz` lines of context are ignored at each end.
    /// A hunk with less context on one side was made at the start or the end of the
    /// file, and belongs there.
    pub fn find(p: *Applier, h: Hunk, fuzz: usize) Error!?Place {
        const w = try p.wanted(h);
        const n: i64 = @intCast(p.text.count());
        const size: i64 = @intCast(w.len);
        const guess = @as(i64, @intCast(h.old)) + p.offset;
        if (size == 0) return p.at(h, @min(@max(guess, @as(i64, @intCast(p.settled)) + 1), n + 1));
        const around = h.context();
        const most: i64 = @intCast(@max(around[0], around[1]));
        // More than all context cannot be ignored.
        const f: i64 = @min(@as(i64, @intCast(@min(fuzz, w.len))), most);
        const skip_front = f + @as(i64, @intCast(around[0])) - most;
        const skip_back = f + @as(i64, @intCast(around[1])) - most;
        const front: usize = @intCast(@max(skip_front, 0));
        const back: usize = @intCast(@max(skip_back, 0));
        const lowest: i64 = @as(i64, @intCast(p.settled)) + 1;

        if (skip_front < 0 and h.old <= 1) {
            if (skip_back < 0 and size != n) return null;
            if (lowest > @as(i64, @intCast(around[0])) + 1) return null;
            return if (try p.fits(w, 1, front, back)) p.at(h, 1) else null;
        }
        if (skip_back < 0) {
            const last = n - size + 1;
            if (last < 1 or last < lowest) return null;
            return if (try p.fits(w, last, front, back)) p.at(h, last) else null;
        }
        const top = @max(1, lowest);
        const highest = n - (size - @as(i64, @intCast(back))) + 1;
        if (guess >= top and guess <= highest and try p.fits(w, guess, front, back)) return p.at(h, guess);
        const best = try p.nearest(w, guess, top, highest, front, back) orelse return null;
        return p.at(h, best);
    }

    fn at(_: *const Applier, h: Hunk, line: i64) Place {
        return .{ .line = @intCast(line), .offset = line - @as(i64, @intCast(h.old)) };
    }

    /// The fitting place closest to `guess`; of two as close, the later one.
    fn nearest(p: *Applier, w: []const []const u8, guess: i64, top: i64, highest: i64, front: usize, back: usize) Error!?i64 {
        const middle = w[front .. w.len - back];
        if (middle.len == 0) {
            // Nothing is left to compare: any place fits.
            return if (top > highest) null else std.math.clamp(guess, top, highest);
        }
        const x = try p.makeIndex();
        // Only places where the rarest line of the hunk stands can fit.
        var rare: []const u32 = undefined;
        var which: usize = 0;
        for (middle, 0..) |l, i| {
            const here = p.occurrences(x, hashLine(l, p.o.loose_blanks));
            if (here.len == 0) return null;
            if (i == 0 or here.len < rare.len) {
                rare = here;
                which = i;
            }
        }
        const shift: i64 = @intCast(front + which);
        const goal = guess + shift - 1;
        var up = std.sort.lowerBound(u32, rare, goal, struct {
            fn order(g: i64, v: u32) std.math.Order {
                return std.math.order(g, @as(i64, v));
            }
        }.order);
        var down = up;
        while (up < rare.len or down > 0) {
            const over: i64 = if (up < rare.len) @as(i64, rare[up]) - goal else std.math.maxInt(i64);
            const under: i64 = if (down > 0) goal - @as(i64, rare[down - 1]) else std.math.maxInt(i64);
            const line = 1 + guess - 1 + (if (over <= under) over else -under);
            if (over <= under) up += 1 else down -= 1;
            if (line < top or line > highest) continue;
            if (try p.fits(w, line, front, back)) return line;
        }
        return null;
    }

    fn occurrences(_: *const Applier, x: Index, h: u64) []const u32 {
        const C = struct {
            h: u64,
            hashes: []const u64,
            fn order(c: @This(), i: u32) std.math.Order {
                return std.math.order(c.h, c.hashes[i]);
            }
        };
        const r = std.sort.equalRange(u32, x.order, C{ .h = h, .hashes = x.hashes }, C.order);
        return x.order[r[0]..r[1]];
    }

    fn makeIndex(p: *Applier) Error!Index {
        if (p.index) |x| return x;
        const n = p.text.count();
        const x: Index = .{ .hashes = try p.a.alloc(u64, n), .order = try p.a.alloc(u32, n) };
        for (x.hashes, x.order, 0..) |*h, *o, i| {
            h.* = hashLine(p.text.line(i), p.o.loose_blanks);
            o.* = @intCast(i);
        }
        std.sort.pdq(u32, x.order, x.hashes, struct {
            fn less(hashes: []const u64, a: u32, b: u32) bool {
                return if (hashes[a] == hashes[b]) a < b else hashes[a] < hashes[b];
            }
        }.less);
        p.index = x;
        return x;
    }

    fn fits(p: *Applier, w: []const []const u8, line: i64, front: usize, back: usize) Error!bool {
        const first: usize = @intCast(line - 1);
        for (w[front .. w.len - back], front..) |want, i| {
            if (p.left == 0) return error.TooMuchWork;
            p.left -= 1;
            if (first + i >= p.text.count()) return false;
            const have = p.text.line(first + i);
            if (!(if (p.o.loose_blanks) alike(have, want) else std.mem.eql(u8, have, want))) return false;
        }
        return true;
    }

    /// Make the changes of a hunk at a place that `find` gave.
    pub fn change(p: *Applier, h: Hunk, place: Place) Error!void {
        // The line of the old text that the next line of the hunk stands for.
        var line = place.line - 1;
        for (h.lines) |l| switch (l.op) {
            .keep => line += 1,
            .delete => {
                try p.copyUpTo(line);
                line += 1;
                p.settled = line;
            },
            .add => {
                try p.copyUpTo(line);
                try p.append(l.text);
            },
        };
        p.offset = place.offset;
        p.growth += @as(i64, @intCast(h.new_count)) - @as(i64, @intCast(h.old_count));
    }

    /// A line without a newline can only be the last one: it gets one if more follows.
    fn append(p: *Applier, s: []const u8) Error!void {
        if (p.out.getLastOrNull()) |last| if (last.len > 0 and last[last.len - 1] != '\n') try p.out.append(p.a, "\n");
        try p.out.append(p.a, s);
    }

    fn copyUpTo(p: *Applier, line: usize) Error!void {
        const end = @min(line, p.text.count());
        if (p.settled >= end) return;
        try p.append(p.text.bytes[p.text.starts[p.settled]..p.text.starts[end]]);
        p.settled = end;
    }

    /// The new text, with what is left of the old one.
    pub fn finish(p: *Applier) Error![]const u8 {
        try p.copyUpTo(p.text.count());
        return std.mem.concat(p.a, u8, p.out.items);
    }
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Equal when each run of blanks counts as one, and one at the end as none.
fn alike(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const x = step(a, &i);
        const y = step(b, &j);
        if (x != y) return false;
        if (x == null) return true;
    }
}

/// The next character with blanks folded, null at the end.
fn step(s: []const u8, i: *usize) ?u8 {
    if (i.* < s.len and isBlank(s[i.*])) {
        while (i.* < s.len and isBlank(s[i.*])) i.* += 1;
        if (i.* < s.len and s[i.*] != '\n') return ' ';
    }
    if (i.* == s.len or s[i.*] == '\n') {
        i.* = s.len;
        return null;
    }
    i.* += 1;
    return s[i.* - 1];
}

fn hashLine(s: []const u8, loose: bool) u64 {
    if (!loose) return std.hash.Wyhash.hash(0, s);
    var h: std.hash.Wyhash = .init(0);
    var i: usize = 0;
    while (step(s, &i)) |c| h.update(&.{c});
    return h.final();
}
