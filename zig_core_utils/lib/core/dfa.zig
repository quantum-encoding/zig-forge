//! A deterministic matcher built while it runs, for `regex.zig`. It finds where a
//! match is, not where its groups are, at a few operations per byte.
//!
//! A state is the set of program positions still to be explored, together with what
//! the last byte was as far as the pattern's assertions care. Assertions depend on
//! the next byte too, so they are settled on the way out of a state: a transition
//! says both where to go and whether a match ended before the byte it takes.
//!
//! Text beyond ASCII in UTF-8 is left to the general matcher, as are patterns whose
//! states do not fit the memory given to them.

const std = @import("std");
const regex = @import("regex.zig");
const Regex = regex.Regex;

const max_states = 1024;
/// The end of the text as an input symbol.
const text_end = 256;
const symbols = 257;

const unknown: u32 = 0xffff_ffff;
const matched_bit: u32 = 0x8000_0000;
/// No position left: nothing can match any more.
const dead: u32 = 0;

const Before = packed struct(u8) {
    start: bool = false,
    eol: bool = false,
    word: bool = false,
    /// A new attempt begins at every position.
    search: bool = false,
    _: u4 = 0,
};

pub const Result = union(enum) { none, found: regex.Span, give_up };

pub const Dfa = struct {
    arena: std.heap.ArenaAllocator,
    next: std.ArrayListUnmanaged([symbols]u32) = .empty,
    keys: std.ArrayListUnmanaged([]const u32) = .empty,
    ids: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Which parts of `Before` the pattern can tell apart.
    cares: Before = .{ .search = true },
    seen: []u32 = &.{},
    stamp: u32 = 0,
    stack: []u32 = &.{},
    list: []u32 = &.{},
    /// Times the memory was full and everything was forgotten.
    resets: u32 = 0,
    /// Bytes matched since then.
    used: usize = 0,
    off: bool = false,

    pub fn init(a: std.mem.Allocator) Dfa {
        return .{ .arena = .init(a) };
    }

    fn prepare(d: *Dfa, r: *const Regex) error{OutOfMemory}!void {
        const n = r.prog.len;
        d.seen = try r.a.alloc(u32, n);
        @memset(d.seen, 0);
        d.stack = try r.a.alloc(u32, 2 * n + 2);
        d.list = try r.a.alloc(u32, n + 1);
        for (r.prog) |in| if (in == .assert) switch (in.assert) {
            .text_start => d.cares.start = true,
            .line_start => {
                d.cares.start = true;
                if (r.o.newline) d.cares.eol = true;
            },
            .text_end, .line_end => {},
            else => d.cares.word = true,
        };
        try d.clear(r);
    }

    fn clear(d: *Dfa, r: *const Regex) error{OutOfMemory}!void {
        d.next.clearRetainingCapacity();
        d.keys.clearRetainingCapacity();
        d.ids.clearRetainingCapacity();
        _ = d.arena.reset(.retain_capacity);
        d.used = 0;
        // State 0 is the dead one.
        try d.keys.append(r.a, &.{0});
        const row = try d.next.addOne(r.a);
        @memset(row, dead);
    }

    /// The number of the state with these positions, made if need be. `key[0]`
    /// holds the context, the rest are positions in ascending order.
    fn intern(d: *Dfa, r: *const Regex, key: []const u32) error{ OutOfMemory, Full }!u32 {
        if (key.len == 1 and !@as(Before, @bitCast(@as(u8, @truncate(key[0])))).search) return dead;
        var h = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(key));
        // Different keys with one hash get different numbers by probing.
        while (d.ids.get(h)) |id| : (h +%= 1) if (std.mem.eql(u32, d.keys.items[id], key)) return id;
        if (d.keys.items.len >= max_states) return error.Full;
        const id: u32 = @intCast(d.keys.items.len);
        try d.keys.append(r.a, try d.arena.allocator().dupe(u32, key));
        const row = try d.next.addOne(r.a);
        @memset(row, unknown);
        try d.ids.put(r.a, h, id);
        return id;
    }

    fn startState(d: *Dfa, r: *const Regex, text: []const u8, at: usize, search: bool) error{ OutOfMemory, Full }!u32 {
        var b: Before = .{ .search = search };
        if (at == 0) b.start = d.cares.start else {
            const c = text[at - 1];
            if (d.cares.eol) b.eol = c == r.o.eol;
            if (d.cares.word) b.word = regex.isWordByte(c);
        }
        return d.intern(r, &.{ @as(u8, @bitCast(b)), 0 });
    }

    fn holds(k: regex.Assert, b: Before, r: *const Regex, sym: usize) bool {
        const after = sym < 128 and regex.isWordByte(@intCast(sym));
        return switch (k) {
            .text_start => b.start,
            .line_start => b.start or b.eol,
            .text_end => sym == text_end,
            .line_end => sym == text_end or (r.o.newline and sym == r.o.eol),
            .word_edge => b.word != after,
            .not_word_edge => b.word == after,
            .word_start => !b.word and after,
            .word_end => b.word and !after,
        };
    }

    /// Work out the transition from state `id` on `sym`.
    fn step(d: *Dfa, r: *const Regex, id: u32, sym: usize) error{ OutOfMemory, Full }!u32 {
        const key = d.keys.items[id];
        const b: Before = @bitCast(@as(u8, @truncate(key[0])));
        d.stamp += 1;
        var depth: usize = 0;
        for (key[1..]) |pc| {
            d.stack[depth] = pc;
            depth += 1;
        }
        var n: usize = 1;
        var match = false;
        while (depth > 0) {
            depth -= 1;
            const pc = d.stack[depth];
            if (d.seen[pc] == d.stamp) continue;
            d.seen[pc] = d.stamp;
            // Each position is expanded once and adds at most two, so the stack,
            // twice the program's length and more, cannot overflow.
            switch (r.prog[pc]) {
                .match => match = true,
                .jump => |x| {
                    d.stack[depth] = x;
                    depth += 1;
                },
                .save => {
                    d.stack[depth] = pc + 1;
                    depth += 1;
                },
                .split => |x| {
                    d.stack[depth] = x.a;
                    d.stack[depth + 1] = x.b;
                    depth += 2;
                },
                .assert => |k| if (holds(k, b, r, sym)) {
                    d.stack[depth] = pc + 1;
                    depth += 1;
                },
                .backref => unreachable,
                else => |in| if (sym != text_end and r.takes(in, @intCast(sym))) {
                    d.list[n] = pc + 1;
                    n += 1;
                },
            }
        }
        var to: u32 = dead;
        if (sym != text_end) {
            const c: u8 = @intCast(sym);
            var after: Before = .{ .search = b.search };
            if (d.cares.eol) after.eol = c == r.o.eol;
            if (d.cares.word) after.word = regex.isWordByte(c);
            // Position 0 opens a new attempt; it is never the target of a byte.
            if (b.search) {
                d.list[n] = 0;
                n += 1;
            }
            d.list[0] = @as(u8, @bitCast(after));
            std.mem.sort(u32, d.list[1..n], {}, std.sort.asc(u32));
            to = try d.intern(r, d.list[0..n]);
        }
        const x = to | if (match) matched_bit else 0;
        d.next.items[id][sym] = x;
        return x;
    }

    /// Follow `text` from `at`. In search mode stops at the first end of a match,
    /// else runs as far as a match can go. Gives the last end seen.
    fn follow(d: *Dfa, r: *const Regex, text: []const u8, at: usize, search: bool, steps: *usize) error{ OutOfMemory, Full, Unfit }!?usize {
        var s = try d.startState(r, text, at, search);
        const idle = s;
        var end: ?usize = null;
        var i = at;
        defer steps.* += i - at;
        while (i < text.len) {
            // Where nothing has begun, go straight to a byte that can begin a match.
            if (search and s == idle) if (r.first) |*f| {
                while (!f[text[i]]) {
                    i += 1;
                    if (i == text.len) break;
                }
                if (i == text.len) return end;
                if (d.cares.word and i > at and r.o.utf8 and text[i - 1] >= 128) return error.Unfit;
                if (d.cares.word or d.cares.eol or d.cares.start) s = try d.startState(r, text, i, true);
            };
            const c = text[i];
            if (c >= 128 and r.o.utf8) return error.Unfit;
            var x = d.next.items[s][c];
            if (x == unknown) x = try d.step(r, s, c);
            if (x & matched_bit != 0) {
                end = i;
                if (search) return end;
            }
            s = x & ~matched_bit;
            if (s == dead) return end;
            i += 1;
        }
        var x = d.next.items[s][text_end];
        if (x == unknown) x = try d.step(r, s, text_end);
        if (x & matched_bit != 0) end = text.len;
        return end;
    }

    fn attempt(d: *Dfa, r: *const Regex, text: []const u8, from: usize, exists: bool) error{ OutOfMemory, Full, Unfit }!?regex.Span {
        if (d.list.len == 0) try d.prepare(r);
        // What stands before the start may be a character beyond ASCII.
        if (d.cares.word and from > 0 and r.o.utf8 and text[from - 1] >= 128) return error.Unfit;
        var steps: usize = 0;
        defer d.used += steps;
        const first_end = try d.follow(r, text, from, true, &steps) orelse return null;
        if (exists) return .{ .start = from, .end = first_end };
        // Some match ends there; the leftmost begins no later.
        const budget = 16 * (text.len - from) + 256;
        var i = from;
        while (i <= first_end) : (i += 1) {
            if (r.first) |*f| if (i < text.len and !f[text[i]]) continue;
            if (try d.follow(r, text, i, false, &steps)) |e| return .{ .start = i, .end = e };
            if (steps > budget) return error.Unfit;
        }
        return error.Unfit;
    }

    /// The leftmost longest match in `text` at or after `from`; with `exists`, only
    /// whether there is one.
    pub fn find(d: *Dfa, r: *const Regex, text: []const u8, from: usize, exists: bool) Result {
        if (d.off) return .give_up;
        for (0..2) |_| {
            const m = d.attempt(r, text, from, exists) catch |e| switch (e) {
                error.Unfit => return .give_up,
                error.OutOfMemory => {
                    d.off = true;
                    return .give_up;
                },
                error.Full => {
                    // Building states costs more than it saves unless they are used.
                    d.resets += 1;
                    if (d.resets > 8 and d.used < 64 * max_states) d.off = true;
                    d.clear(r) catch {
                        d.off = true;
                    };
                    if (d.off) return .give_up;
                    continue;
                },
            };
            return if (m) |x| .{ .found = x } else .none;
        }
        return .give_up;
    }
};
