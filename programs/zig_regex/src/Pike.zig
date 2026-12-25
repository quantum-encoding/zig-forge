//! Runs all threads of the automaton at once, each with the places of its groups. This is
//! the engine that can always answer: its memory is set aside beforehand, and its time is
//! at most the length of the text times that of the program.
//!
//! It can stop between two bytes and go on with another piece of the text.

const Pike = @This();
const std = @import("std");
const Prog = @import("Prog.zig");
const Prefilter = @import("prefilter.zig").Prefilter;
const Allocator = std.mem.Allocator;
const Text = Prog.Text;

pub const none = std.math.maxInt(usize);

const Threads = struct {
    dense: []u32,
    sparse: []u32,
    len: usize = 0,
    /// `width` places for each instruction.
    slots: []usize,

    fn add(t: *Threads, id: u32) bool {
        const i = t.sparse[id];
        if (i < t.len and t.dense[i] == id) return false;
        t.dense[t.len] = id;
        t.sparse[id] = @intCast(t.len);
        t.len += 1;
        return true;
    }
};

const Step = union(enum) { go: u32, restore: struct { slot: u32, old: usize } };

prog: *const Prog,
/// The memory behind both lists, which change places while running.
ids: []u32,
slots: []usize,
now: Threads,
next: Threads,
stack: []Step,
/// Places of the thread that is being followed.
places: []usize,
/// Those of the best match so far.
best: []usize,
/// Places for each instruction.
width: usize,

// The search that is going on.
wanted: usize = 2,
longest: bool = false,
anchored: bool = false,
earliest: bool = false,
start: u32 = 0,
matched: ?u32 = null,
/// Matches may still begin.
seeding: bool = false,

/// Bytes that `init` takes.
pub fn size(insts: usize, width: usize) usize {
    return insts *| (4 * 4 +| 2 *| @sizeOf(usize) *| width +| @sizeOf(Step)) +| 2 *| @sizeOf(usize) *| width;
}

pub fn init(gpa: Allocator, prog: *const Prog, width: usize) error{OutOfMemory}!Pike {
    const n = prog.insts.len;
    const ids = try gpa.alloc(u32, 4 * n);
    errdefer gpa.free(ids);
    @memset(ids, 0);
    const slots = try gpa.alloc(usize, 2 * n * width + 2 * width);
    errdefer gpa.free(slots);
    return .{
        .prog = prog,
        .ids = ids,
        .slots = slots,
        .now = .{ .dense = ids[0..n], .sparse = ids[n..][0..n], .slots = slots[0 .. n * width] },
        .next = .{ .dense = ids[2 * n ..][0..n], .sparse = ids[3 * n ..][0..n], .slots = slots[n * width ..][0 .. n * width] },
        .stack = try gpa.alloc(Step, n + 1),
        .places = slots[2 * n * width ..][0..width],
        .best = slots[2 * n * width + width ..][0..width],
        .width = width,
    };
}

pub fn deinit(p: *Pike, gpa: Allocator) void {
    gpa.free(p.ids);
    gpa.free(p.slots);
    gpa.free(p.stack);
}

pub const Options = struct {
    /// Places that are wanted: two for the match alone.
    wanted: usize = 2,
    longest: bool = false,
    anchored: bool = false,
    /// Any match will do, the first that is seen.
    earliest: bool = false,
    start: u32,
};

pub fn begin(p: *Pike, o: Options) void {
    p.now.len = 0;
    p.next.len = 0;
    p.wanted = @min(o.wanted, p.width);
    p.longest = o.longest;
    p.anchored = o.anchored;
    p.earliest = o.earliest;
    p.start = o.start;
    p.matched = null;
    p.seeding = true;
}

/// Reads `text` from `from` to `to`, and says where it stopped: at `to`, or before when
/// nothing after it can matter. `base` is added to places. Unless `final`, `text` has to go
/// on for four bytes after `to`, or be the end of the text.
pub fn run(p: *Pike, text: Text, base: usize, from: usize, to: usize, final: bool, filter: ?*const Prefilter) usize {
    var at = from;
    var skips: Skips = .{};
    while (true) {
        if (p.now.len == 0) {
            if (!p.seeding) return at;
            if (filter) |f| if (!p.anchored and at < to and skips.useful()) {
                // Only a string that lies before `to` can be part of a match, if this is the end.
                const seen = if (final) text.b[0..to] else text.b;
                const got = f.find(seen, at);
                if (got == null and final) return to;
                const found = @min(to, if (final) got.? else f.sure(seen, at, got));
                skips.note(found - at);
                at = found;
            };
        }
        if (at == to and !final) return at;
        if (p.seeding) {
            @memset(p.places[0..p.wanted], none);
            p.places[0] = base + at;
            p.follow(&p.now, p.start, text, base, at);
            if (p.anchored) p.seeding = false;
        }
        const b: ?u8 = if (at < to) text.b[at] else null;
        for (p.now.dense[0..p.now.len]) |id| {
            const slots = p.now.slots[id * p.width ..][0..p.wanted];
            const next = switch (p.prog.insts[id]) {
                .range => |r| if (b) |x| (if (r.lo <= x and x <= r.hi) r.next else continue) else continue,
                .sparse => |s| p.prog.follow(s.from, s.to, b orelse continue) orelse continue,
                .match => |pattern| {
                    if (p.longest) if (p.matched != null) {
                        if (slots[0] > p.best[0]) break;
                        if (slots[0] == p.best[0] and p.best[1] >= base + at) continue;
                    };
                    @memcpy(p.best[0..p.wanted], slots);
                    p.best[1] = base + at;
                    p.matched = pattern;
                    p.seeding = false;
                    if (p.earliest) return at;
                    if (p.longest) continue;
                    break;
                },
                else => continue,
            };
            if (p.longest and p.matched != null and slots[0] > p.best[0]) break;
            @memcpy(p.places[0..p.wanted], slots);
            p.follow(&p.next, next, text, base, at + 1);
        }
        std.mem.swap(Threads, &p.now, &p.next);
        p.next.len = 0;
        if (b == null) {
            p.now.len = 0;
            return at;
        }
        at += 1;
    }
}

/// Nothing that comes can change the answer.
pub fn done(p: *const Pike) bool {
    return p.now.len == 0 and !p.seeding;
}

/// Adds all that can be reached without reading a byte, the preferred first.
fn follow(p: *Pike, list: *Threads, from: u32, text: Text, base: usize, at: usize) void {
    p.stack[0] = .{ .go = from };
    var n: usize = 1;
    while (n > 0) {
        n -= 1;
        var id = switch (p.stack[n]) {
            .go => |id| id,
            .restore => |r| {
                p.places[r.slot] = r.old;
                continue;
            },
        };
        while (list.add(id)) switch (p.prog.insts[id]) {
            .fail => break,
            .range, .sparse, .match => {
                @memcpy(list.slots[id * p.width ..][0..p.wanted], p.places[0..p.wanted]);
                break;
            },
            .split => |s| {
                p.stack[n] = .{ .go = s[1] };
                n += 1;
                id = s[0];
            },
            .look => |l| {
                if (!text.holds(l.look, at)) break;
                id = l.next;
            },
            .save => |s| {
                if (s.slot < p.wanted) {
                    p.stack[n] = .{ .restore = .{ .slot = s.slot, .old = p.places[s.slot] } };
                    n += 1;
                    p.places[s.slot] = base + at;
                }
                id = s.next;
            },
        };
    }
}

/// Whether looking for strings first is still worth it in this search.
pub const Skips = struct {
    calls: usize = 0,
    bytes: usize = 0,

    pub fn note(s: *Skips, n: usize) void {
        s.calls += 1;
        s.bytes += n;
    }

    pub fn useful(s: Skips) bool {
        return s.calls < 40 or s.bytes / s.calls >= 16;
    }
};
