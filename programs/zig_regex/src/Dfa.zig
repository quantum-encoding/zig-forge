//! The automaton with one state at a time, made while it runs. A state is a set of
//! instructions, so each byte costs one look into a table once the states are there. They
//! are kept in a cache of limited size: when it is full it is emptied, and when that happens
//! so often that nothing is gained, the search is given up for the caller to do otherwise.
//!
//! A match shows one byte late, when it is known what comes after it.

const Dfa = @This();
const std = @import("std");
const Prog = @import("Prog.zig");
const parse = @import("parse.zig");
const unicode = @import("unicode.zig");
const Prefilter = @import("prefilter.zig").Prefilter;
const Skips = @import("Pike.zig").Skips;
const Allocator = std.mem.Allocator;
const Looks = Prog.Looks;

pub const Kind = enum {
    /// The first alternative that matches is preferred.
    first,
    longest,
    /// Everything that matches, wherever it begins.
    all,
};

// A state as the table has it: where its row begins, and what is special about it.
const unknown: u32 = 1 << 31;
const dead: u32 = 1 << 30;
const quit: u32 = 1 << 29;
const match_flag: u32 = 1 << 28;
/// Only the beginnings of matches are in it: the prefilter can go ahead.
const start_flag: u32 = 1 << 27;
const plain: u32 = 1 << 27;

/// Between threads of matches that begin at different places, in the longest kind.
const mark = std.math.maxInt(u32);

const State = struct {
    /// Its instructions in `data`, after the patterns that match. When `need` is empty they
    /// are those that wait for a byte. Otherwise what can be reached is known only with the
    /// next byte, and so is the order; then they are the ones to begin from.
    from: u32,
    patterns: u32,
    to: u32,
    /// What holds between the last byte and the next, as far as the last byte tells.
    have: Looks,
    need: Looks,
    after_word: bool,
    seeding: bool,
};

prog: *const Prog,
gpa: Allocator,
kind: Kind,
/// The text is read from its end.
backwards: bool,
limit: usize,
shift: u5,

table: std.ArrayList(u32) = .empty,
states: std.ArrayList(State) = .empty,
data: std.ArrayList(u32) = .empty,
/// Finds states by what they are: numbers of states, open addressing.
index: std.ArrayList(u32) = .empty,
/// States to begin in, by what comes before, whether matches may begin later, and pattern.
starts: []u32,

// Room to work in.
list: std.ArrayList(u32),
other: std.ArrayList(u32),
roots: std.ArrayList(u32),
found: std.ArrayList(u32),
stack: []u32,
seen: []u32,
turn: u32 = 0,

/// How often the cache was emptied, for tests and the curious.
clears: usize = 0,
/// States that were there when it was emptied last.
lost: usize = 0,
/// Mark the ways on which no match goes on that began before, for the prefilter and `Walk`.
marking: bool = false,
/// The last `step` was such a way.
fresh: bool = false,

pub const Failed = error{ OutOfMemory, GaveUp };

/// Bytes that `init` takes; the cache comes on top.
pub fn size(insts: usize, patterns: usize) usize {
    return 4 * (8 *| insts +| 10 *| patterns +| 16);
}

pub fn init(gpa: Allocator, prog: *const Prog, kind: Kind, backwards: bool, limit: usize) error{OutOfMemory}!Dfa {
    const n = prog.insts.len;
    const starts = try gpa.alloc(u32, 8 * (prog.starts.len + 1));
    errdefer gpa.free(starts);
    @memset(starts, unknown);
    const room = try gpa.alloc(u32, 2 * n + 1);
    errdefer gpa.free(room);
    @memset(room[n + 1 ..], 0);
    // An instruction is in a list once, and has a mark at most.
    var list: std.ArrayList(u32) = try .initCapacity(gpa, 2 * n + 1);
    errdefer list.deinit(gpa);
    var other: std.ArrayList(u32) = try .initCapacity(gpa, 2 * n + 1);
    errdefer other.deinit(gpa);
    var roots: std.ArrayList(u32) = try .initCapacity(gpa, 2 * n + 1);
    errdefer roots.deinit(gpa);
    return .{
        .prog = prog,
        .gpa = gpa,
        .kind = kind,
        .backwards = backwards,
        .limit = limit,
        .shift = std.math.log2_int_ceil(u16, prog.class_count + 1),
        .starts = starts,
        .list = list,
        .other = other,
        .roots = roots,
        .found = try .initCapacity(gpa, prog.starts.len),
        .stack = room[0 .. n + 1],
        .seen = room[n + 1 ..],
    };
}

pub fn deinit(d: *Dfa) void {
    d.table.deinit(d.gpa);
    d.states.deinit(d.gpa);
    d.data.deinit(d.gpa);
    d.index.deinit(d.gpa);
    d.gpa.free(d.starts);
    d.list.deinit(d.gpa);
    d.other.deinit(d.gpa);
    d.roots.deinit(d.gpa);
    d.found.deinit(d.gpa);
    d.gpa.free(d.stack.ptr[0 .. d.stack.len + d.seen.len]);
}

/// Bytes in the cache.
fn used(d: *const Dfa) usize {
    return d.table.items.len * 4 + d.states.items.len * @sizeOf(State) + d.data.items.len * 4 + d.index.items.len * 4;
}

fn clear(d: *Dfa) void {
    d.lost = d.states.items.len;
    d.table.clearRetainingCapacity();
    d.states.clearRetainingCapacity();
    d.data.clearRetainingCapacity();
    @memset(d.index.items, unknown);
    @memset(d.starts, unknown);
    d.clears += 1;
}

fn nextTurn(d: *Dfa) void {
    d.turn +%= 1;
    if (d.turn == 0) {
        @memset(d.seen, 0);
        d.turn = 1;
    }
}

/// Begins at an instruction for the next state.
fn enterAt(d: *Dfa, id: u32, have: Looks, need: *Looks) error{OutOfMemory}!void {
    if (d.seen[id] != d.turn) try d.roots.append(d.gpa, id);
    try d.follow(id, have, need, &d.other);
}

/// Adds the instructions that wait for a byte to a list, the preferred first.
fn follow(d: *Dfa, from: u32, have: Looks, need: *Looks, out: *std.ArrayList(u32)) error{OutOfMemory}!void {
    d.stack[0] = from;
    var n: usize = 1;
    while (n > 0) {
        n -= 1;
        var id = d.stack[n];
        while (d.seen[id] != d.turn) {
            d.seen[id] = d.turn;
            switch (d.prog.insts[id]) {
                .fail => break,
                .range, .sparse, .match => {
                    try out.append(d.gpa, id);
                    break;
                },
                .split => |s| {
                    d.stack[n] = s[1];
                    n += 1;
                    id = s[0];
                },
                .look => |l| {
                    if (!have.contains(l.look)) {
                        need.insert(l.look);
                        break;
                    }
                    id = l.next;
                },
                .save => |s| id = s.next,
            }
        }
    }
}

/// Ends the threads that began at one place.
fn endGroup(d: *Dfa) error{OutOfMemory}!void {
    if (d.kind == .first) return;
    for ([_]*std.ArrayList(u32){ &d.other, &d.roots }) |out| {
        const from = if (std.mem.lastIndexOfScalar(u32, out.items, mark)) |i| i + 1 else 0;
        if (out.items.len == from) continue;
        // Among them the order means nothing.
        std.mem.sortUnstable(u32, out.items[from..], {}, std.sort.asc(u32));
        if (d.kind == .longest) try out.append(d.gpa, mark);
    }
}

/// Where a search begins at `at`.
fn startAt(d: *Dfa, b: []const u8, at: usize, anchored: bool, pattern: ?u32) Failed!u32 {
    const before: ?u8 = if (d.backwards) (if (at < b.len) b[at] else null) else (if (at > 0) b[at - 1] else null);
    const wordy = d.prog.looks.contains(.unicode_word_edge) or d.prog.looks.contains(.not_unicode_word_edge);
    if (wordy) if (before) |x| if (x >= 0x80) return error.GaveUp;
    const which: usize = if (before) |x| (if (x == '\n') 1 else if (unicode.isWordByte(x)) 2 else 3) else 0;
    const slot = &d.starts[(if (pattern) |p| @as(usize, p) + 1 else 0) * 8 + which * 2 + @intFromBool(anchored)];
    if (slot.* != unknown) return slot.*;
    var have: Looks = .empty;
    if (which == 0) have.insert(.text_start);
    if (which <= 1) have.insert(.line_start);
    var need: Looks = .empty;
    d.nextTurn();
    d.other.clearRetainingCapacity();
    d.roots.clearRetainingCapacity();
    d.found.clearRetainingCapacity();
    try d.enterAt(if (pattern) |p| d.prog.starts[p] else d.prog.start, have, &need);
    try d.endGroup();
    // Adding may empty the cache, and all of `starts` with it.
    const s = try d.add(have, need, which == 2, !anchored);
    slot.* = if (!anchored and s & ~start_flag < plain) s | start_flag else s;
    return slot.*;
}

/// The state for what is in `other` or `roots`, and in `found`.
fn add(d: *Dfa, have_: Looks, need: Looks, after_word_: bool, seeding: bool) Failed!u32 {
    const items = if (need.count() == 0) d.other.items else d.roots.items;
    if (items.len == 0 and d.found.items.len == 0 and !seeding) return dead;
    // What nobody asks for would only make more states.
    const have = if (need.count() == 0) Looks.empty else have_;
    const after_word = need.count() > 0 and after_word_;
    var h: std.hash.Wyhash = .init(@as(u64, have.bits.mask) << 2 | @as(u64, @intFromBool(after_word)) << 1 | @intFromBool(seeding));
    h.update(std.mem.sliceAsBytes(d.found.items));
    h.update(std.mem.asBytes(&d.found.items.len));
    h.update(std.mem.sliceAsBytes(items));
    const hash = h.final();
    if (d.index.items.len > 0) {
        var i = hash & (d.index.items.len - 1);
        while (d.index.items[i] != unknown) : (i = (i + 1) & (d.index.items.len - 1)) {
            const s = d.states.items[d.index.items[i]];
            if (s.have.bits.mask == have.bits.mask and s.need.bits.mask == need.bits.mask and s.after_word == after_word and s.seeding == seeding and
                std.mem.eql(u32, d.data.items[s.from..s.patterns], d.found.items) and
                std.mem.eql(u32, d.data.items[s.patterns..s.to], items)) return d.idOf(d.index.items[i], s);
        }
    }
    const row = @as(usize, 1) << d.shift;
    const more = row * 4 + @sizeOf(State) + (items.len + d.found.items.len) * 4;
    if (d.used() + more > d.limit or d.table.items.len + row >= plain) {
        if (d.states.items.len == 0) return error.GaveUp;
        d.clear();
        // The index stays, and may be all that there is room for.
        if (d.used() + more > d.limit) return error.GaveUp;
    }
    if ((d.states.items.len + 1) * 2 > d.index.items.len) try d.grow();
    // All room first, so that nothing is half done.
    try d.table.ensureUnusedCapacity(d.gpa, row);
    try d.states.ensureUnusedCapacity(d.gpa, 1);
    try d.data.ensureUnusedCapacity(d.gpa, items.len + d.found.items.len);
    const number: u32 = @intCast(d.states.items.len);
    const from: u32 = @intCast(d.data.items.len);
    try d.table.appendNTimes(d.gpa, unknown, row);
    try d.data.appendSlice(d.gpa, d.found.items);
    const patterns: u32 = @intCast(d.data.items.len);
    try d.data.appendSlice(d.gpa, items);
    const s: State = .{ .from = from, .patterns = patterns, .to = @intCast(d.data.items.len), .have = have, .need = need, .after_word = after_word, .seeding = seeding };
    try d.states.append(d.gpa, s);
    d.enter(number, hash);
    return d.idOf(number, s);
}

fn idOf(d: *const Dfa, number: u32, s: State) u32 {
    return number << d.shift | if (s.patterns > s.from) match_flag else 0;
}

fn enter(d: *Dfa, number: u32, hash: u64) void {
    var i = hash & (d.index.items.len - 1);
    while (d.index.items[i] != unknown) i = (i + 1) & (d.index.items.len - 1);
    d.index.items[i] = number;
}

fn grow(d: *Dfa) Failed!void {
    const n = @max(64, d.index.items.len * 2);
    try d.index.ensureTotalCapacity(d.gpa, n);
    d.index.items.len = n;
    @memset(d.index.items, unknown);
    for (d.states.items, 0..) |s, number| {
        var h: std.hash.Wyhash = .init(@as(u64, s.have.bits.mask) << 2 | @as(u64, @intFromBool(s.after_word)) << 1 | @intFromBool(s.seeding));
        h.update(std.mem.sliceAsBytes(d.data.items[s.from..s.patterns]));
        h.update(std.mem.asBytes(&@as(usize, s.patterns - s.from)));
        h.update(std.mem.sliceAsBytes(d.data.items[s.patterns..s.to]));
        d.enter(@intCast(number), h.final());
    }
}

/// Makes the state after `from` for a byte, or for the end of the text.
fn step(d: *Dfa, from: u32, b: ?u8) Failed!u32 {
    const prog = d.prog;
    const s = d.states.items[from >> d.shift];
    d.fresh = false;
    if (b) |x| if (x >= 0x80 and (prog.looks.contains(.unicode_word_edge) or prog.looks.contains(.not_unicode_word_edge))) return quit;
    // What the byte says about the place before it.
    var have = s.have;
    if (s.need.count() > 0) {
        const word = if (b) |x| unicode.isWordByte(x) else false;
        if (b == null) have.insert(.text_end);
        if (b == null or b == '\n') have.insert(.line_end);
        if (b == null or b.? & 0xc0 != 0x80) have.insert(.char_edge);
        if (word != s.after_word) {
            have.insert(.word_edge);
            have.insert(.unicode_word_edge);
        } else {
            have.insert(.not_word_edge);
            have.insert(.not_unicode_word_edge);
        }
    }
    var need: Looks = .empty;
    d.list.clearRetainingCapacity();
    const old = d.data.items[s.patterns..s.to];
    if (s.need.count() > 0) {
        d.nextTurn();
        for (old) |id| if (id == mark) try d.list.append(d.gpa, mark) else try d.follow(id, have, &need, &d.list);
    } else try d.list.appendSlice(d.gpa, old);

    var after: Looks = .empty;
    if (b == '\n') after.insert(.line_start);
    need = .empty;
    d.nextTurn();
    d.other.clearRetainingCapacity();
    d.roots.clearRetainingCapacity();
    d.found.clearRetainingCapacity();
    for (d.list.items) |id| {
        if (id == mark) {
            try d.endGroup();
            if (d.found.items.len > 0) break;
            continue;
        }
        const next = switch (prog.insts[id]) {
            .range => |r| if (b) |x| (if (r.lo <= x and x <= r.hi) r.next else continue) else continue,
            .sparse => |x| prog.follow(x.from, x.to, b orelse continue) orelse continue,
            .match => |pattern| {
                if (d.kind != .longest or d.found.items.len == 0) {
                    try d.found.append(d.gpa, pattern);
                } else d.found.items[0] = @min(d.found.items[0], pattern);
                if (d.kind == .first) break;
                continue;
            },
            else => continue,
        };
        try d.enterAt(next, after, &need);
    }
    try d.endGroup();
    var seeding = s.seeding;
    if (d.found.items.len > 0 and d.kind != .all) seeding = false;
    d.fresh = seeding and d.roots.items.len == 0;
    if (seeding and b != null) {
        try d.enterAt(prog.start, after, &need);
        try d.endGroup();
    }
    std.mem.sortUnstable(u32, d.found.items, {}, std.sort.asc(u32));
    return d.add(after, need, if (b) |x| unicode.isWordByte(x) else false, seeding);
}

/// Follows the way out of a state that is not in the table yet, and puts it there.
fn make(d: *Dfa, s: u32, b: ?u8, class: usize) Failed!u32 {
    const clears = d.clears;
    var next = try d.step(s, b);
    // The state alone cannot tell: in .* a match that began long ago is like one that begins.
    if (d.marking and d.fresh) next |= start_flag;
    if (d.clears == clears) d.table.items[s + class] = next;
    return next;
}

/// Too little was read since the cache was emptied to be worth the states.
const Pace = struct {
    clears: usize,
    at: usize,

    fn slow(p: *Pace, d: *const Dfa, at: usize) bool {
        if (d.clears == p.clears) return false;
        const bytes = if (at > p.at) at - p.at else p.at - at;
        p.* = .{ .clears = d.clears, .at = at };
        return bytes < 10 * d.lost;
    }
};

pub const End = struct { at: usize, pattern: u32 };

/// Where the match ends that begins first, at `from` or after it when not anchored.
pub fn forward(d: *Dfa, b: []const u8, from: usize, to: usize, anchored: bool, earliest: bool, filter: ?*const Prefilter) Failed!?End {
    std.debug.assert(!d.backwards and from <= to and to <= b.len);
    var pace: Pace = .{ .clears = d.clears, .at = from };
    var skips: Skips = .{};
    var last: ?End = null;
    var i = from;
    var s = try d.startAt(b, i, anchored, null);
    if (s == dead) return null;
    const classes = &d.prog.classes;
    while (true) {
        if (s & start_flag != 0) {
            if (filter) |f| if (skips.useful()) {
                const at = f.find(b[0..to], i) orelse return last;
                skips.note(at - i);
                if (at > i) {
                    i = at;
                    s = try d.startAt(b, i, anchored, null);
                }
            };
            s &= ~start_flag;
        }
        // The usual case, by itself.
        const table = d.table.items;
        while (i < to) {
            const next = table[s + classes[b[i]]];
            if (next >= plain) break;
            s = next;
            i += 1;
        }
        const byte: ?u8 = if (i < b.len) b[i] else null;
        const class: usize = if (byte) |x| classes[x] else d.prog.class_count;
        var next = d.table.items[s + class];
        if (next == unknown) {
            next = try d.make(s, byte, class);
            if (pace.slow(d, i)) return error.GaveUp;
        }
        if (next == dead) return last;
        if (next == quit) return error.GaveUp;
        if (next & match_flag != 0) {
            const at = d.states.items[(next & ~(match_flag | start_flag)) >> d.shift];
            last = .{ .at = i, .pattern = d.data.items[at.from] };
            if (earliest) return last;
        }
        if (i == to) return last;
        i += 1;
        s = next & ~match_flag;
    }
}

/// What `forward` does, for a text that comes in pieces.
pub const Walk = struct {
    s: u32,
    /// Bytes read. This and the other places have to follow when text is taken away.
    at: usize,
    /// No match begins before this place.
    clean: usize,
    last: ?End = null,
    anchored: bool,
    pace: Pace,
    skips: Skips = .{},

    pub fn moved(w: *Walk, n: usize) void {
        w.at -= n;
        w.clean -= n;
        w.pace.at -|= n;
        if (w.last) |*l| l.at -= n;
    }
};

pub fn walk(d: *Dfa, b: []const u8, from: usize, anchored: bool) Failed!Walk {
    std.debug.assert(d.marking);
    const s = try d.startAt(b, from, anchored, null);
    return .{ .s = s, .at = from, .clean = from, .anchored = anchored, .pace = .{ .clears = d.clears, .at = from } };
}

/// Reads `b` to its end; `final` when it is that of the text. True when `last` is the answer,
/// false when more text can change it.
pub fn read(d: *Dfa, w: *Walk, b: []const u8, final: bool, filter: ?*const Prefilter) Failed!bool {
    if (w.s == dead) return true;
    const classes = &d.prog.classes;
    var s = w.s;
    var i = w.at;
    while (true) {
        if (s & start_flag != 0) {
            w.clean = i;
            if (filter) |f| if (w.skips.useful()) {
                const got = f.find(b, i);
                if (got == null and final) return true;
                const at = if (final) got.? else f.sure(b, i, got);
                w.skips.note(at - i);
                if (at > i) {
                    i = at;
                    w.clean = i;
                    s = try d.startAt(b, i, w.anchored, null);
                }
            };
            s &= ~start_flag;
        }
        const table = d.table.items;
        while (i < b.len) {
            const next = table[s + classes[b[i]]];
            if (next >= plain) break;
            s = next;
            i += 1;
        }
        if (i == b.len and !final) {
            w.s = s;
            w.at = i;
            return false;
        }
        const byte: ?u8 = if (i < b.len) b[i] else null;
        const class: usize = if (byte) |x| classes[x] else d.prog.class_count;
        var next = d.table.items[s + class];
        if (next == unknown) {
            next = try d.make(s, byte, class);
            if (w.pace.slow(d, i)) return error.GaveUp;
        }
        if (next == dead) return true;
        if (next == quit) return error.GaveUp;
        if (next & match_flag != 0) {
            const at = d.states.items[(next & ~(match_flag | start_flag)) >> d.shift];
            w.last = .{ .at = i, .pattern = d.data.items[at.from] };
        }
        if (byte == null) return true;
        i += 1;
        s = next & ~match_flag;
    }
}

/// Where the longest match of a pattern begins that ends at `end`, not before `from`.
pub fn backward(d: *Dfa, b: []const u8, from: usize, end: usize, pattern: u32) Failed!?usize {
    std.debug.assert(d.backwards and from <= end and end <= b.len);
    var pace: Pace = .{ .clears = d.clears, .at = end };
    var last: ?usize = null;
    var i = end;
    var s = try d.startAt(b, i, true, pattern);
    if (s == dead) return null;
    const classes = &d.prog.classes;
    while (true) {
        const table = d.table.items;
        while (i > from) {
            const next = table[s + classes[b[i - 1]]];
            if (next >= plain) break;
            s = next;
            i -= 1;
        }
        const byte: ?u8 = if (i > 0) b[i - 1] else null;
        const class: usize = if (byte) |x| classes[x] else d.prog.class_count;
        var next = d.table.items[s + class];
        if (next == unknown) {
            next = try d.make(s, byte, class);
            if (pace.slow(d, i)) return error.GaveUp;
        }
        if (next == dead) return last;
        if (next == quit) return error.GaveUp;
        if (next & match_flag != 0) last = i;
        if (i == from) return last;
        i -= 1;
        s = next & ~match_flag;
    }
}

/// Notes all patterns that match anywhere.
pub fn every(d: *Dfa, b: []const u8, anchored: bool, hits: []bool) Failed!void {
    std.debug.assert(d.kind == .all and !d.backwards);
    var pace: Pace = .{ .clears = d.clears, .at = 0 };
    var left = hits.len;
    var i: usize = 0;
    var s = try d.startAt(b, 0, anchored, null) & ~start_flag;
    if (s == dead) return;
    const classes = &d.prog.classes;
    while (true) {
        const byte: ?u8 = if (i < b.len) b[i] else null;
        const class: usize = if (byte) |x| classes[x] else d.prog.class_count;
        var next = d.table.items[s + class];
        if (next == unknown) {
            next = try d.make(s, byte, class);
            if (pace.slow(d, i)) return error.GaveUp;
        }
        if (next == dead) return;
        if (next == quit) return error.GaveUp;
        if (next & match_flag != 0) {
            const at = d.states.items[(next & ~match_flag) >> d.shift];
            for (d.data.items[at.from..at.patterns]) |p| if (!hits[p]) {
                hits[p] = true;
                left -= 1;
            };
            if (left == 0) return;
        }
        if (i == b.len) return;
        i += 1;
        s = next & ~match_flag;
    }
}
