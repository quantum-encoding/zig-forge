//! Line comparison of two texts held in memory. No operating system, no libc: the
//! caller supplies memory, a random seed and, for text beyond ASCII, what it knows
//! about characters.
//!
//! The method is the linear-space one of E. W. Myers, "An O(ND) Difference Algorithm
//! and Its Variations" (Algorithmica 1, 1986), section 4b, with the additions GNU diff
//! documents in its manual: lines without a counterpart are set aside first, the
//! search for a middle point is cut short once it costs too much, and changes are
//! slid to join their neighbours. The choices are the same as GNU's, so the output
//! is too, until `Options.work` runs out on hostile input.
//!
//! Time is O((N+M)D) for D changed lines, and `work` bounds what D can cost; memory is
//! O(N+M).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const render = @import("render.zig");

pub const Space = enum {
    exact,
    /// Tabs equal the spaces they stand for.
    tabs,
    trailing,
    tabs_and_trailing,
    /// Runs of white space are equal, and at the end of a line equal to nothing.
    amount,
    all,
};

/// What is known about characters. The defaults treat each byte as one, as the C
/// locale does.
pub const Chars = struct {
    utf8: bool = false,
    lower: *const fn (u21) u21 = asciiLower,
    space: *const fn (u21) bool = asciiSpace,
    /// Columns a character takes, -1 for one that cannot be shown.
    width: *const fn (u21) i8 = asciiWidth,

    pub fn asciiLower(c: u21) u21 {
        return if (c >= 'A' and c <= 'Z') c + 32 else c;
    }
    pub fn asciiSpace(c: u21) bool {
        return c == ' ' or (c >= 9 and c <= 13);
    }
    pub fn asciiWidth(c: u21) i8 {
        return if (c < 0x20 or c == 0x7f) -1 else 1;
    }
};

/// A line that may be passed over, such as one that matches a pattern.
pub const Matcher = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque, []const u8) bool,

    pub fn matches(m: Matcher, line: []const u8) bool {
        return m.call(m.ctx, line);
    }
};

pub const Options = struct {
    ignore_case: bool = false,
    space: Space = .exact,
    tab: u32 = 8,
    chars: Chars = .{},
    /// Pass over changes that only add or remove blank lines.
    ignore_blank: bool = false,
    /// Pass over changes in which every line matches.
    ignore_lines: ?Matcher = null,
    minimal: bool = false,
    /// Accept a long run of equal lines as part of the answer early.
    speed_large: bool = false,
    /// Lines of the common beginning and end that still take part, which gives
    /// changes there room to slide. GNU uses at least the number of context lines.
    horizon: usize = 0,
    /// Keeps chosen input from filling one chain of the line table. Never affects
    /// the result.
    seed: u64 = 0,
    /// Steps the search may take before it looks a quarter as far for each middle
    /// point, and again each time as many are used up. Up to the first time the result
    /// is the one GNU diff gives; the total grows only slowly with the size of the
    /// input, however it was chosen. Ignored with `minimal`.
    work: u64 = 1 << 29,
    /// Set to the number of steps the search took.
    steps: ?*u64 = null,
};

pub const Error = error{ OutOfMemory, TooManyLines };

pub const max_lines = std.math.maxInt(u32) / 4;

/// A text and where its lines start. Only the last line can lack a newline.
pub const Text = struct {
    bytes: []const u8,
    /// One more entry than there are lines.
    starts: []const usize,

    pub fn init(a: Allocator, bytes: []const u8) Error!Text {
        var n = countNewlines(bytes);
        if (bytes.len > 0 and bytes[bytes.len - 1] != '\n') n += 1;
        if (n > max_lines) return error.TooManyLines;
        const starts = try a.alloc(usize, n + 1);
        starts[0] = 0;
        var k: usize = 1;
        var it: NewlineIterator = .{ .s = bytes };
        while (it.next()) |i| {
            starts[k] = i + 1;
            k += 1;
        }
        if (k == n) starts[k] = bytes.len;
        return .{ .bytes = bytes, .starts = starts };
    }

    pub fn count(t: Text) usize {
        return t.starts.len - 1;
    }

    /// With its newline, if it has one.
    pub fn line(t: Text, i: usize) []const u8 {
        return t.bytes[t.starts[i]..t.starts[i + 1]];
    }

    pub fn unfinished(t: Text) bool {
        return t.bytes.len > 0 and t.bytes[t.bytes.len - 1] != '\n';
    }
};

const Block = @Vector(64, u8);

fn newlines(s: []const u8) u64 {
    const v: Block = s[0..64].*;
    return @bitCast(v == @as(Block, @splat('\n')));
}

fn countNewlines(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 64 <= s.len) : (i += 64) n += @popCount(newlines(s[i..]));
    for (s[i..]) |c| n += @intFromBool(c == '\n');
    return n;
}

const NewlineIterator = struct {
    s: []const u8,
    i: usize = 0,
    /// Newlines not yet given in the block before `i`.
    bits: u64 = 0,

    fn next(it: *NewlineIterator) ?usize {
        while (true) {
            if (it.bits != 0) {
                const k = @ctz(it.bits);
                it.bits &= it.bits - 1;
                return it.i - 64 + k;
            }
            if (it.i + 64 > it.s.len) break;
            it.bits = newlines(it.s[it.i..]);
            it.i += 64;
        }
        while (it.i < it.s.len) {
            it.i += 1;
            if (it.s[it.i - 1] == '\n') return it.i - 1;
        }
        return null;
    }
};

/// Lines `a .. a+deleted` of the first text became lines `b .. b+inserted` of the
/// second; counted from 0.
pub const Change = struct {
    a: usize,
    b: usize,
    deleted: usize,
    inserted: usize,
    /// Every line in it is one to pass over.
    ignore: bool = false,
};

/// The changes that turn `a` into `b`, in order. Everything allocated comes from
/// `gpa`; only the result remains. Without options that ignore something, applying
/// the changes to `a` gives exactly `b`.
pub fn compare(gpa: Allocator, a: Text, b: Text, o: Options) Error![]Change {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const texts = [2]Text{ a, b };
    const trim = Trim.find(a, b, o.horizon);
    var side: [2]Side = undefined;
    for (&side, trim.end) |*s, end| {
        const n = end - trim.start;
        s.* = .{ .class = try arena.alloc(u32, n), .marks = try arena.alloc(bool, n + 2) };
        @memset(s.marks, false);
    }
    const classes = try classify(arena, texts, trim, &side, o);
    try setAside(arena, &side, classes, o.minimal);

    const diagonals = side[0].kept.len + side[1].kept.len + 3;
    var search: Search = .{
        .x = side[0].kept,
        .y = side[1].kept,
        .side = &side,
        .forward = try arena.alloc(i32, diagonals),
        .backward = try arena.alloc(i32, diagonals),
        .zero = side[1].kept.len + 1,
        .limit = costLimit(diagonals),
        .speed_large = o.speed_large,
        .work = if (o.minimal) std.math.maxInt(u64) else @max(o.work, 1),
        .minimal = o.minimal,
    };
    try search.run(arena);
    if (o.steps) |n| n.* = search.total + search.taken;

    slide(&side[0], &side[1]);
    slide(&side[1], &side[0]);

    var list: std.ArrayListUnmanaged(Change) = .empty;
    errdefer list.deinit(gpa);
    var i: usize = 0;
    var j: usize = 0;
    const n = side[0].class.len;
    const m = side[1].class.len;
    while (i < n or j < m) {
        if (!side[0].changed(i) and !side[1].changed(j)) {
            i += 1;
            j += 1;
            continue;
        }
        const i_start = i;
        const j_start = j;
        while (side[0].changed(i)) i += 1;
        while (side[1].changed(j)) j += 1;
        var c: Change = .{ .a = trim.start + i_start, .b = trim.start + j_start, .deleted = i - i_start, .inserted = j - j_start };
        if (o.ignore_blank or o.ignore_lines != null) c.ignore = passOver(a, b, c, o);
        try list.append(gpa, c);
    }
    return list.toOwnedSlice(gpa);
}

fn passOver(a: Text, b: Text, c: Change, o: Options) bool {
    for (c.a..c.a + c.deleted) |i| if (!trivial(a.line(i), o)) return false;
    for (c.b..c.b + c.inserted) |i| if (!trivial(b.line(i), o)) return false;
    return true;
}

fn trivial(with_newline: []const u8, o: Options) bool {
    const line = std.mem.cutSuffix(u8, with_newline, "\n") orelse with_newline;
    if (o.ignore_blank) {
        const blanks = switch (o.space) {
            .exact, .tabs => false,
            else => true,
        };
        var i: usize = 0;
        while (blanks and i < line.len) {
            const c = decode(line, i, o.chars.utf8);
            if (c.bad or !o.chars.space(c.c)) break;
            i += c.len;
        }
        if (i == line.len) return true;
    }
    return if (o.ignore_lines) |m| m.matches(line) else false;
}

/// The lines that take part: from `start` in both texts, up to `end` in each.
const Trim = struct {
    start: usize,
    end: [2]usize,

    fn find(a: Text, b: Text, horizon: usize) Trim {
        const same = std.mem.findDiff(u8, a.bytes, b.bytes) orelse a.bytes.len;
        // Whole lines in the common beginning, less the horizon.
        var start = lineAt(a, same);
        start -|= horizon;
        var end = [2]usize{ a.count(), b.count() };
        if (a.unfinished() == b.unfinished()) {
            const from = @min(a.bytes.len - a.starts[start], b.bytes.len - b.starts[start]);
            const tail = commonEnd(a.bytes[a.bytes.len - from ..], b.bytes[b.bytes.len - from ..]);
            // The first line that lies in the common end as a whole, in both texts.
            const p = a.bytes.len - tail;
            const q = b.bytes.len - tail;
            var i = lineAt(a, p);
            const whole = a.starts[i] == p and b.starts[lineAt(b, q)] == q;
            if (!whole) i += 1;
            i = @min(i +| horizon, a.count());
            const lines = a.count() - i;
            end = .{ i, b.count() - @min(lines, b.count() - start) };
        }
        return .{ .start = start, .end = end };
    }

    /// The line that holds the byte at `pos`; the number of lines at the end.
    fn lineAt(t: Text, pos: usize) usize {
        if (pos >= t.bytes.len and !t.unfinished()) return t.count();
        var lo: usize = 0;
        var hi = t.count();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (t.starts[mid + 1] <= pos) lo = mid + 1 else hi = mid;
        }
        return @min(lo, t.count() -| @intFromBool(t.unfinished()));
    }

    fn commonEnd(a: []const u8, b: []const u8) usize {
        std.debug.assert(a.len == b.len);
        var i = a.len;
        while (i >= 64) : (i -= 64) {
            const x: Block = a[i - 64 ..][0..64].*;
            const y: Block = b[i - 64 ..][0..64].*;
            if (@reduce(.Or, x != y)) break;
        }
        while (i > 0 and a[i - 1] == b[i - 1]) i -= 1;
        return a.len - i;
    }
};

const Side = struct {
    /// Lines with the same number are equal under the options.
    class: []u32,
    /// Whether each line changed, with an entry that stays false before the first
    /// line and after the last.
    marks: []bool,
    /// The classes of the lines that take part in the search, and which lines they are.
    kept: []u32 = &.{},
    real: []u32 = &.{},

    inline fn changed(s: *const Side, i: usize) bool {
        return s.marks[i + 1];
    }
    inline fn mark(s: *Side, i: usize, v: bool) void {
        s.marks[i + 1] = v;
    }
};

// ── Equal lines ─────────────────────────────────────────────────────────────

/// Give every line a class. Returns how often each class occurs in each text.
fn classify(arena: Allocator, texts: [2]Text, trim: Trim, side: *[2]Side, o: Options) Error![2][]u32 {
    const total = side[0].class.len + side[1].class.len;
    const bits = std.math.log2_int_ceil(usize, @max(total, 8)) + 1;
    const table = try arena.alloc(u32, @as(usize, 1) << @intCast(bits));
    const empty = std.math.maxInt(u32);
    @memset(table, empty);
    const Known = struct { hash: u64, text: []const u8 };
    var known: std.ArrayListUnmanaged(Known) = .empty;
    try known.ensureTotalCapacity(arena, @min(total, 1024));
    var counts: [2]std.ArrayListUnmanaged(u32) = .{ .empty, .empty };
    var canon: Canon = .{ .o = o, .exact = !o.ignore_case and o.space == .exact };

    for (texts, side, 0..) |t, *s, f| {
        for (s.class, trim.start..) |*class, i| {
            const text = try canon.line(arena, t.line(i));
            const hash = std.hash.Wyhash.hash(o.seed, text);
            var slot: usize = @truncate(hash);
            while (true) : (slot +%= 1) {
                slot &= table.len - 1;
                const c = table[slot];
                if (c == empty) {
                    class.* = @intCast(known.items.len);
                    table[slot] = class.*;
                    try known.append(arena, .{ .hash = hash, .text = if (canon.exact) text else try arena.dupe(u8, text) });
                    for (&counts) |*n| try n.append(arena, 0);
                    break;
                }
                const k = known.items[c];
                if (k.hash == hash and std.mem.eql(u8, k.text, text)) {
                    class.* = c;
                    break;
                }
            }
            counts[f].items[class.*] += 1;
        }
    }
    return .{ counts[0].items, counts[1].items };
}

pub const Decoded = struct { c: u21, len: u3, bad: bool = false };

/// The character at `i`. A byte that is not part of a valid one stands for itself
/// and is marked bad.
pub fn decode(s: []const u8, i: usize, utf8: bool) Decoded {
    const b = s[i];
    if (b < 0x80) return .{ .c = b, .len = 1 };
    const wrong: Decoded = .{ .c = b, .len = 1, .bad = true };
    if (!utf8) return wrong;
    const n = std.unicode.utf8ByteSequenceLength(b) catch return wrong;
    if (n > s.len - i) return wrong;
    const c = std.unicode.utf8Decode(s[i..][0..n]) catch return wrong;
    return .{ .c = c, .len = n };
}

/// Rewrites lines so that those that count as equal become the same bytes.
const Canon = struct {
    o: Options,
    exact: bool,
    room: []u8 = &.{},

    /// Valid until the next call.
    fn line(k: *Canon, a: Allocator, text: []const u8) Error![]const u8 {
        if (k.exact) return text;
        // One byte of a run of blanks can become a space and a count of up to 10 bytes,
        // and a character's other case can be one byte longer.
        const need = text.len * 11 + 16;
        if (k.room.len < need) k.room = try a.alloc(u8, @max(need * 2, 1 << 12));
        return k.room[0..k.write(k.room, text)];
    }

    fn write(k: *const Canon, out: []u8, with_newline: []const u8) usize {
        const o = k.o;
        const cut = std.mem.cutSuffix(u8, with_newline, "\n");
        const s = cut orelse with_newline;
        var n: usize = 0;
        // Length up to the last character that is not white space.
        var solid: usize = 0;
        var column: i64 = 0;
        var i: usize = 0;
        while (i < s.len) {
            const c = decode(s, i, o.chars.utf8);
            const blank = !c.bad and o.chars.space(c.c);
            switch (o.space) {
                .exact => {},
                .trailing => {},
                .tabs, .tabs_and_trailing => if (c.c == ' ' or c.c == '\t') {
                    const from = column;
                    while (i < s.len) : (i += 1) switch (s[i]) {
                        ' ' => column += 1,
                        '\t' => column += o.tab - @mod(column, o.tab),
                        else => break,
                    };
                    out[n] = ' ';
                    n += 1;
                    var left: u64 = @intCast(column - from);
                    while (true) {
                        out[n] = @as(u8, @intCast(left & 0x7f)) | 0x80;
                        n += 1;
                        left >>= 7;
                        if (left == 0) break;
                    }
                    out[n - 1] &= 0x7f;
                    continue;
                } else {
                    switch (c.c) {
                        8 => column -= @intFromBool(column > 0),
                        '\r' => column = 0,
                        0, 7, 11, 12 => {},
                        else => column += if (c.bad) 1 else o.chars.width(c.c),
                    }
                },
                .amount => if (blank) {
                    while (i < s.len) {
                        const d = decode(s, i, o.chars.utf8);
                        if (d.bad or !o.chars.space(d.c)) break;
                        i += d.len;
                    }
                    out[n] = ' ';
                    n += 1;
                    continue;
                },
                .all => if (blank) {
                    i += c.len;
                    continue;
                },
            }
            if (c.bad or !o.ignore_case) {
                @memcpy(out[n..][0..c.len], s[i..][0..c.len]);
                n += c.len;
            } else {
                const l = o.chars.lower(c.c);
                n += std.unicode.utf8Encode(l, out[n..]) catch blk: {
                    @memcpy(out[n..][0..c.len], s[i..][0..c.len]);
                    break :blk c.len;
                };
            }
            i += c.len;
            if (!blank) solid = n;
        }
        switch (o.space) {
            .exact, .tabs => {
                // A last line without a newline differs from one that has it.
                if (cut != null) {
                    out[n] = '\n';
                    n += 1;
                }
                return n;
            },
            .all => return n,
            else => return solid,
        }
    }
};

// ── Lines without a counterpart ─────────────────────────────────────────────

const Verdict = enum(u8) { keep, drop, maybe };

/// Mark lines that occur in one text only as changed and leave them out of the
/// search. Lines that occur very often in the other text go too when they stand among
/// such lines, since they match almost anywhere and only confuse the result.
fn setAside(arena: Allocator, side: *[2]Side, counts: [2][]u32, minimal: bool) Error!void {
    for (side, 0..) |*s, f| {
        const n = s.class.len;
        const verdicts = try arena.alloc(Verdict, n);
        var many: usize = 5;
        var t = n / 64;
        while (t >> 2 > 0) : (t >>= 2) many *= 2;
        for (s.class, verdicts) |c, *v| {
            const matches = counts[1 - f][c];
            v.* = if (matches == 0) .drop else if (matches > many) .maybe else .keep;
        }
        settle(verdicts);
        var kept: usize = 0;
        for (verdicts) |v| kept += @intFromBool(minimal or v == .keep);
        s.kept = try arena.alloc(u32, kept);
        s.real = try arena.alloc(u32, kept);
        var k: usize = 0;
        for (verdicts, s.class, 0..) |v, c, i| {
            if (minimal or v == .keep) {
                s.kept[k] = c;
                s.real[k] = @intCast(i);
                k += 1;
            } else s.mark(i, true);
        }
    }
}

/// Decide the lines marked `maybe`: they are dropped only inside a run of dropped
/// lines that begins and ends with certain ones and consists mostly of them.
fn settle(v: []Verdict) void {
    var i: usize = 0;
    while (i < v.len) : (i += 1) {
        if (v[i] == .maybe) v[i] = .keep;
        if (v[i] == .keep) continue;
        var end = i;
        var unsure: usize = 0;
        while (end < v.len and v[end] != .keep) : (end += 1) unsure += @intFromBool(v[end] == .maybe);
        while (v[end - 1] == .maybe) {
            end -= 1;
            v[end] = .keep;
            unsure -= 1;
        }
        const run = v[i..end];
        if (unsure * 4 > run.len) {
            for (run) |*x| if (x.* == .maybe) {
                x.* = .keep;
            };
        } else {
            // Groups of about half the square root of the run's length are too many.
            var least: usize = 1;
            var t = run.len >> 4;
            while (t > 0) : (t >>= 2) least <<= 1;
            least += 1;
            var j: usize = 0;
            while (j < run.len) {
                var k = j;
                while (k < run.len and run[k] == .maybe) k += 1;
                if (k - j >= least) @memset(run[j..k], .keep);
                j = k + 1;
            }
            thin(run, false);
            thin(run, true);
        }
        i = end - 1;
    }
}

/// From one end of a run, keep the unsure lines until three certain ones stand
/// together or a certain one comes after the first eight.
fn thin(run: []Verdict, backwards: bool) void {
    var certain: usize = 0;
    for (0..run.len) |j| {
        const x = &run[if (backwards) run.len - 1 - j else j];
        if (j >= 8 and x.* == .drop) return;
        switch (x.*) {
            .maybe => {
                certain = 0;
                x.* = .keep;
            },
            .keep => certain = 0,
            .drop => certain += 1,
        }
        if (certain == 3) return;
    }
}

// ── The search ──────────────────────────────────────────────────────────────

/// Edit steps after which a search for the middle settles for the best point so far:
/// about the square root of the size, but no less than GNU's 4096.
fn costLimit(diagonals: usize) usize {
    var limit: usize = 1;
    var d = diagonals;
    while (d != 0) : (d >>= 2) limit <<= 1;
    return @max(4096, limit);
}

const Search = struct {
    x: []const u32,
    y: []const u32,
    side: *[2]Side,
    /// The furthest x reached on each diagonal x - y, from both ends.
    forward: []i32,
    backward: []i32,
    /// Index of diagonal 0 in those.
    zero: usize,
    limit: usize,
    speed_large: bool,
    minimal: bool,
    /// Steps after which `limit` drops, how many were taken, and whether it has.
    work: u64,
    taken: u64 = 0,
    total: u64 = 0,
    tired: bool = false,

    /// Equal lines in a row that make a stretch worth keeping.
    const long = 20;
    /// The limit does not drop below this.
    const least = 16;

    const Box = struct { x0: i32, x1: i32, y0: i32, y1: i32, minimal: bool };
    const Middle = struct { x: i32, y: i32, low_minimal: bool, high_minimal: bool };

    fn run(s: *Search, arena: Allocator) Error!void {
        // What is left to do is kept in a list, not on the stack: hostile input must
        // not decide how deep the program calls itself.
        var todo: std.ArrayListUnmanaged(Box) = .empty;
        try todo.append(arena, .{ .x0 = 0, .x1 = @intCast(s.x.len), .y0 = 0, .y1 = @intCast(s.y.len), .minimal = s.minimal });
        while (todo.pop()) |whole| {
            var b = whole;
            while (b.x0 < b.x1 and b.y0 < b.y1 and s.equal(b.x0, b.y0)) {
                b.x0 += 1;
                b.y0 += 1;
            }
            while (b.x0 < b.x1 and b.y0 < b.y1 and s.equal(b.x1 - 1, b.y1 - 1)) {
                b.x1 -= 1;
                b.y1 -= 1;
            }
            if (b.x0 == b.x1) {
                for (@intCast(b.y0)..@intCast(b.y1)) |i| s.side[1].mark(s.side[1].real[i], true);
            } else if (b.y0 == b.y1) {
                for (@intCast(b.x0)..@intCast(b.x1)) |i| s.side[0].mark(s.side[0].real[i], true);
            } else {
                const m = s.middle(b);
                try todo.append(arena, .{ .x0 = b.x0, .x1 = m.x, .y0 = b.y0, .y1 = m.y, .minimal = m.low_minimal });
                try todo.append(arena, .{ .x0 = m.x, .x1 = b.x1, .y0 = m.y, .y1 = b.y1, .minimal = m.high_minimal });
            }
        }
    }

    inline fn equal(s: *const Search, x: i32, y: i32) bool {
        return s.x[@intCast(x)] == s.y[@intCast(y)];
    }

    /// A point that a shortest path through the box crosses, or a good guess at one.
    fn middle(s: *Search, b: Box) Middle {
        // The one hot loop. Its indices do not depend on what the lines say, only on the
        // box: x stays in x0..x1 and x - d in y0..y1 where a line is looked at, and
        // diagonals stay one step around the box at most. These hold the arrays to it.
        std.debug.assert(b.x0 >= 0 and b.x0 <= b.x1 and b.x1 <= s.x.len);
        std.debug.assert(b.y0 >= 0 and b.y0 <= b.y1 and b.y1 <= s.y.len);
        std.debug.assert(s.zero > s.y.len and s.forward.len == s.zero + s.x.len + 2 and s.backward.len == s.forward.len);
        @setRuntimeSafety(false);
        const fd = s.forward.ptr + s.zero;
        const bd = s.backward.ptr + s.zero;
        const at = struct {
            inline fn f(p: [*]i32, d: i32) *i32 {
                return &(p + @as(usize, @bitCast(@as(isize, d))))[0];
            }
        }.f;
        const lowest = b.x0 - b.y1;
        const highest = b.x1 - b.y0;
        const f_mid = b.x0 - b.y0;
        const b_mid = b.x1 - b.y1;
        var f_min = f_mid;
        var f_max = f_mid;
        var b_min = b_mid;
        var b_max = b_mid;
        const odd = (f_mid - b_mid) & 1 != 0;
        at(fd, f_mid).* = b.x0;
        at(bd, b_mid).* = b.x1;
        var cost: usize = 1;
        while (true) : (cost += 1) {
            var long_run = false;
            var steps: u64 = 0;

            if (f_min > lowest) {
                f_min -= 1;
                at(fd, f_min - 1).* = -1;
            } else f_min += 1;
            if (f_max < highest) {
                f_max += 1;
                at(fd, f_max + 1).* = -1;
            } else f_max -= 1;
            var d = f_max;
            while (d >= f_min) : (d -= 2) {
                const lo = at(fd, d - 1).*;
                const hi = at(fd, d + 1).*;
                const from = if (lo < hi) hi else lo + 1;
                var x = from;
                while (x < b.x1 and x - d < b.y1 and s.equal(x, x - d)) x += 1;
                if (x - from > long) long_run = true;
                steps += @intCast(x - from);
                at(fd, d).* = x;
                if (odd and b_min <= d and d <= b_max and at(bd, d).* <= x)
                    return .{ .x = x, .y = x - d, .low_minimal = true, .high_minimal = true };
            }

            if (b_min > lowest) {
                b_min -= 1;
                at(bd, b_min - 1).* = std.math.maxInt(i32);
            } else b_min += 1;
            if (b_max < highest) {
                b_max += 1;
                at(bd, b_max + 1).* = std.math.maxInt(i32);
            } else b_max -= 1;
            d = b_max;
            while (d >= b_min) : (d -= 2) {
                const lo = at(bd, d - 1).*;
                const hi = at(bd, d + 1).*;
                const from = if (lo < hi) lo else hi - 1;
                var x = from;
                while (b.x0 < x and b.y0 < x - d and s.equal(x - 1, x - d - 1)) x -= 1;
                if (from - x > long) long_run = true;
                steps += @intCast(from - x);
                at(bd, d).* = x;
                if (!odd and f_min <= d and d <= f_max and x <= at(fd, d).*)
                    return .{ .x = x, .y = x - d, .low_minimal = true, .high_minimal = true };
            }

            steps += @intCast(@max(f_max - f_min, 0) + @max(b_max - b_min, 0) + 2);
            s.taken += steps;
            if (s.taken >= s.work) {
                s.total += s.taken;
                s.taken = 0;
                s.tired = true;
                s.limit = @max(s.limit / 4, least);
            }
            if (b.minimal and !s.tired) continue;
            if (s.speed_large and cost > 200 and long_run) {
                if (s.goodStretch(b, fd, f_min, f_max, f_mid, cost, .forward)) |m| return m;
                if (s.goodStretch(b, bd, b_min, b_max, b_mid, cost, .backward)) |m| return m;
            }
            if (cost < s.limit) continue;

            // Too expensive: take the point that got furthest from its end.
            var f_best: i64 = -1;
            var f_x: i32 = 0;
            d = f_max;
            while (d >= f_min) : (d -= 2) {
                var x = @min(at(fd, d).*, b.x1);
                if (x - d > b.y1) x = b.y1 + d;
                if (f_best < @as(i64, x) + x - d) {
                    f_best = @as(i64, x) + x - d;
                    f_x = x;
                }
            }
            var b_best: i64 = std.math.maxInt(i64);
            var b_x: i32 = 0;
            d = b_max;
            while (d >= b_min) : (d -= 2) {
                var x = @max(at(bd, d).*, b.x0);
                if (x - d < b.y0) x = b.y0 + d;
                if (@as(i64, x) + x - d < b_best) {
                    b_best = @as(i64, x) + x - d;
                    b_x = x;
                }
            }
            if ((@as(i64, b.x1) + b.y1) - b_best < f_best - (@as(i64, b.x0) + b.y0))
                return .{ .x = f_x, .y = @intCast(f_best - f_x), .low_minimal = true, .high_minimal = false };
            return .{ .x = b_x, .y = @intCast(b_best - b_x), .low_minimal = false, .high_minimal = true };
        }
    }

    /// The point with the most progress for its cost, if one stands out and ends in a
    /// long stretch of equal lines.
    fn goodStretch(s: *const Search, b: Box, reached: [*]i32, min: i32, max: i32, mid: i32, cost: usize, comptime way: enum { forward, backward }) ?Middle {
        var best: i64 = 0;
        var found: Middle = undefined;
        var d = max;
        while (d >= min) : (d -= 2) {
            const off: i64 = d - mid;
            const x = (reached + @as(usize, @bitCast(@as(isize, d))))[0];
            const y = x - d;
            const gain = switch (way) {
                .forward => (@as(i64, x) - b.x0) * 2 - off,
                .backward => (@as(i64, b.x1) - x) * 2 + off,
            };
            if (gain <= 12 * (@as(i64, @intCast(cost)) + @as(i64, @intCast(@abs(off)))) or gain <= best) continue;
            const inside = switch (way) {
                .forward => b.x0 + long <= x and x < b.x1 and b.y0 + long <= y and y < b.y1,
                .backward => b.x0 < x and x <= b.x1 - long and b.y0 < y and y <= b.y1 - long,
            };
            if (!inside) continue;
            var k: i32 = 0;
            while (k < long and switch (way) {
                .forward => s.equal(x - 1 - k, y - 1 - k),
                .backward => s.equal(x + k, y + k),
            }) k += 1;
            if (k < long) continue;
            best = gain;
            found = .{ .x = x, .y = y, .low_minimal = way == .forward, .high_minimal = way == .backward };
        }
        return if (best > 0) found else null;
    }
};

// ── Tidying ─────────────────────────────────────────────────────────────────

/// Slide each run of changed lines in `s` over equal lines: to join other runs, to
/// end level with a change in the other text, or else as far down as it goes.
fn slide(s: *Side, other: *const Side) void {
    const n = s.class.len;
    const class = s.class;
    // Indices into the marks, which begin one before the first line.
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < n and !s.changed(i)) {
            while (other.changed(j)) j += 1;
            j += 1;
            i += 1;
        }
        if (i == n) return;
        var start = i;
        while (s.changed(i)) i += 1;
        while (other.changed(j)) j += 1;

        var level: usize = undefined;
        while (true) {
            const length = i - start;
            // Up, as long as the line above equals the last one of the run.
            while (start > 0 and class[start - 1] == class[i - 1]) {
                start -= 1;
                s.mark(start, true);
                i -= 1;
                s.mark(i, false);
                while (start > 0 and s.changed(start - 1)) start -= 1;
                j -= 1;
                while (other.marks[j + 1]) j -= 1;
            }
            // `j` is where the run ends in the other text; is there a change just above?
            level = if (other.marks[j]) i else n;
            // Down, as long as the first line equals the one below.
            while (i < n and class[start] == class[i]) {
                s.mark(start, false);
                start += 1;
                s.mark(i, true);
                i += 1;
                while (s.changed(i)) i += 1;
                j += 1;
                while (other.changed(j)) {
                    j += 1;
                    level = i;
                }
            }
            if (length == i - start) break;
        }
        // Back up to the last place where it was level with a change.
        while (level < i) {
            start -= 1;
            s.mark(start, true);
            i -= 1;
            s.mark(i, false);
            j -= 1;
            while (other.marks[j + 1]) j -= 1;
        }
    }
}

test {
    _ = render;
    _ = @import("tests.zig");
}
