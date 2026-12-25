//! UAX #9, the Unicode Bidirectional Algorithm: embedding levels, line reordering, mirroring.
//!
//! `resolve` runs P2-P3, X1-X10, W1-W7, N0-N2, I1-I2 and the paragraph half of L1 over one
//! paragraph; `finishLine` and `visualOrder`/`Runs` do the per-line half (L1, L2). Every pass is
//! linear in the text, whatever the nesting: the directional stack holds 125 levels plus two
//! (BD2, X1) and the bracket stack 63 entries (BD16), and what overflows them is counted, not
//! stored. Memory is a fixed multiple of the text length, allocated once and freed on return.
const std = @import("std");
const ucd = @import("ucd/bidi.zig");

pub const Class = ucd.BidiClass;
/// BD2.
pub const max_depth = 125;

/// `classOf` for any u32; a value past U+10FFFF is L like any unassigned code point.
pub fn classOf(cp: u32) Class {
    return ucd.bidi_class.get(cp);
}

/// Bidi_Mirroring_Glyph, or null (L4).
pub fn mirror(cp: u32) ?u32 {
    const i = std.sort.binarySearch([2]u32, &ucd.mirror, cp, struct {
        fn order(k: u32, e: [2]u32) std.math.Order {
            return std.math.order(k, e[0]);
        }
    }.order) orelse return null;
    return ucd.mirror[i][1];
}

fn bracket(cp: u32) ?ucd.Bracket {
    const i = std.sort.binarySearch(ucd.Bracket, &ucd.brackets, cp, struct {
        fn order(k: u32, e: ucd.Bracket) std.math.Order {
            return std.math.order(k, e.cp);
        }
    }.order) orelse return null;
    var b = ucd.brackets[i];
    // BD16 compares under canonical equivalence; the only pair it changes.
    b.cp = canonicalBracket(b.cp);
    b.pair = canonicalBracket(b.pair);
    return b;
}

fn canonicalBracket(cp: u32) u32 {
    return switch (cp) {
        0x2329 => 0x3008,
        0x232A => 0x3009,
        else => cp,
    };
}

/// Paragraph direction: a level given by a higher protocol (HL1), or found by P2-P3.
pub const Direction = enum { ltr, rtl, auto_ltr, auto_rtl };

/// X9 removes these; their entries in `levels` repeat the character before (UAX #9 §5.2).
pub fn isRemoved(c: Class) bool {
    return switch (c) {
        .lre, .lro, .rle, .rlo, .pdf, .bn => true,
        else => false,
    };
}

fn isIsolateInitiator(c: Class) bool {
    return c == .lri or c == .rli or c == .fsi;
}

fn isNi(c: Class) bool {
    return switch (c) {
        .b, .s, .ws, .on, .lri, .rli, .fsi, .pdi => true,
        else => false,
    };
}

const none = std.math.maxInt(u32);

/// End (exclusive) of the paragraph starting at `start` (P1): after its separator; CR LF is one.
pub fn paragraphEnd(cps: []const u32, start: usize) usize {
    var i = start;
    while (i < cps.len) : (i += 1) {
        if (classOf(cps[i]) != .b) continue;
        if (cps[i] == 0x0D and i + 1 < cps.len and cps[i + 1] == 0x0A) return i + 2;
        return i + 1;
    }
    return cps.len;
}

pub const Error = error{ OutOfMemory, TooLong, LengthMismatch };

/// Resolve one paragraph's levels into `levels` (same length as `cps`). Returns the paragraph
/// level. A paragraph separator before the end is taken as a neutral at the paragraph level
/// that closes every embedding (X8), so feeding several paragraphs is safe, but P1 says to
/// split first: `paragraphEnd`.
pub fn resolve(gpa: std.mem.Allocator, cps: []const u32, direction: Direction, levels: []u8) Error!u8 {
    const classes = try gpa.alloc(Class, cps.len);
    defer gpa.free(classes);
    for (classes, cps) |*c, cp| c.* = classOf(cp);
    return resolveClasses(gpa, classes, cps, direction, levels);
}

/// `resolve` from Bidi_Class values. `cps` supplies the brackets of N0; without it no
/// character is a bracket.
pub fn resolveClasses(
    gpa: std.mem.Allocator,
    classes: []const Class,
    cps: ?[]const u32,
    direction: Direction,
    levels: []u8,
) Error!u8 {
    if (levels.len != classes.len) return error.LengthMismatch;
    if (cps) |c| if (c.len != classes.len) return error.LengthMismatch;
    if (classes.len >= none) return error.TooLong;

    // BD9: matching.[i] is the PDI of the isolate initiator at i, and the initiator of a PDI.
    const matching = try gpa.alloc(u32, classes.len);
    defer gpa.free(matching);
    matchIsolates(classes, matching);

    const para: u8 = switch (direction) {
        .ltr => 0,
        .rtl => 1,
        .auto_ltr => firstStrong(classes, matching, 0, false) orelse 0,
        .auto_rtl => firstStrong(classes, matching, 0, false) orelse 1,
    };
    if (classes.len == 0) return para;

    // Working classes: overridden by X4-X6, then rewritten by the W, N and I rules.
    const work = try gpa.dupe(Class, classes);
    defer gpa.free(work);
    explicitLevels(classes, matching, para, work, levels);
    try resolveSequences(gpa, classes, cps, matching, para, work, levels);

    // X9's removed characters take the level before them, so runs stay whole.
    var prev = para;
    for (classes, levels) |c, *l| {
        if (isRemoved(c)) l.* = prev else prev = l.*;
    }
    finishLine(classes, para, levels);
    return para;
}

fn matchIsolates(classes: []const Class, matching: []u32) void {
    // The open initiators form a list threaded through `matching` itself, so nesting of any
    // depth costs nothing extra: matching[i] of an open initiator is the one enclosing it.
    @memset(matching, none);
    var open: u32 = none;
    for (classes, 0..) |c, i| {
        if (isIsolateInitiator(c)) {
            matching[i] = open;
            open = @intCast(i);
        } else if (c == .pdi and open != none) {
            const outer = matching[open];
            matching[open] = @intCast(i);
            matching[i] = open;
            open = outer;
        } else if (c == .b) {
            while (open != none) {
                const outer = matching[open];
                matching[open] = none;
                open = outer;
            }
        }
    }
    while (open != none) {
        const outer = matching[open];
        matching[open] = none;
        open = outer;
    }
}

/// P2-P3 from `start`; with `isolate`, stops at the PDI matching the initiator before `start`.
fn firstStrong(classes: []const Class, matching: []const u32, start: usize, isolate: bool) ?u8 {
    var i = start;
    while (i < classes.len) : (i += 1) {
        switch (classes[i]) {
            .l => return 0,
            .r, .al => return 1,
            .lri, .rli, .fsi => {
                if (matching[i] == none) {
                    // Unmatched: skip to the end of the paragraph.
                    while (i < classes.len and classes[i] != .b) i += 1;
                    return null;
                }
                i = matching[i];
            },
            // Matched initiators inside were jumped over, so this PDI is ours or closes nothing.
            .pdi => if (isolate and matching[i] != none) return null,
            .b => return null,
            else => {},
        }
    }
    return null;
}

const Status = struct { level: u8, override: ?Class, isolate: bool };

/// X1-X8: levels, and the overrides applied to `work`.
fn explicitLevels(classes: []const Class, matching: []const u32, para: u8, work: []Class, levels: []u8) void {
    var stack: [max_depth + 2]Status = undefined;
    stack[0] = .{ .level = para, .override = null, .isolate = false };
    var top: usize = 0;
    var overflow_isolates: usize = 0;
    var overflow_embeddings: usize = 0;
    var valid_isolates: usize = 0;

    for (classes, 0..) |c, i| {
        const cur = stack[top];
        switch (c) {
            .rle, .lre, .rlo, .lro => {
                levels[i] = cur.level;
                const level = nextLevel(cur.level, c == .rle or c == .rlo);
                if (level <= max_depth and overflow_isolates == 0 and overflow_embeddings == 0) {
                    top += 1;
                    stack[top] = .{ .level = level, .override = switch (c) {
                        .rlo => .r,
                        .lro => .l,
                        else => null,
                    }, .isolate = false };
                } else if (overflow_isolates == 0) overflow_embeddings += 1;
            },
            .rli, .lri, .fsi => {
                levels[i] = cur.level;
                if (cur.override) |o| work[i] = o;
                const rtl = switch (c) {
                    .rli => true,
                    .lri => false,
                    else => (firstStrong(classes, matching, i + 1, true) orelse 0) == 1,
                };
                const level = nextLevel(cur.level, rtl);
                if (level <= max_depth and overflow_isolates == 0 and overflow_embeddings == 0) {
                    valid_isolates += 1;
                    top += 1;
                    stack[top] = .{ .level = level, .override = null, .isolate = true };
                } else overflow_isolates += 1;
            },
            .pdi => {
                if (overflow_isolates > 0) {
                    overflow_isolates -= 1;
                } else if (valid_isolates > 0) {
                    overflow_embeddings = 0;
                    while (!stack[top].isolate) top -= 1;
                    top -= 1;
                    valid_isolates -= 1;
                }
                levels[i] = stack[top].level;
                if (stack[top].override) |o| work[i] = o;
            },
            .pdf => {
                levels[i] = cur.level;
                if (overflow_isolates > 0) {
                    // Inside an isolate that was never entered.
                } else if (overflow_embeddings > 0) {
                    overflow_embeddings -= 1;
                } else if (!cur.isolate and top >= 1) top -= 1;
            },
            .b => {
                levels[i] = para;
                top = 0;
                overflow_isolates = 0;
                overflow_embeddings = 0;
                valid_isolates = 0;
            },
            .bn => levels[i] = cur.level,
            else => {
                levels[i] = cur.level;
                if (cur.override) |o| work[i] = o;
            },
        }
    }
}

fn nextLevel(level: u8, rtl: bool) u8 {
    return if (rtl) (level + 1) | 1 else (level + 2) & ~@as(u8, 1);
}

fn dirOf(level: u8) Class {
    return if (level & 1 == 1) .r else .l;
}

/// `level` is kept here because I1-I2 rewrite `levels` while later sequences still need the
/// explicit level of their neighbours (X10).
const LevelRun = struct { start: u32, end: u32, next: u32, continues: bool, level: u8 };

/// X10: build the isolating run sequences and run W, N and I over each.
fn resolveSequences(
    gpa: std.mem.Allocator,
    classes: []const Class,
    cps: ?[]const u32,
    matching: []const u32,
    para: u8,
    work: []Class,
    levels: []u8,
) Error!void {
    // `order` lists the characters X9 kept; everything below indexes into it.
    const order = try gpa.alloc(u32, classes.len);
    defer gpa.free(order);
    var n: usize = 0;
    var run_count: usize = 0;
    for (classes, 0..) |c, i| {
        if (isRemoved(c)) continue;
        if (n == 0 or levels[order[n - 1]] != levels[i]) run_count += 1;
        order[n] = @intCast(i);
        n += 1;
    }
    const kept = order[0..n];
    const runs = try gpa.alloc(LevelRun, run_count);
    defer gpa.free(runs);
    // run_at: the level run that starts at a text index, for linking an initiator to its PDI.
    const run_at = try gpa.alloc(u32, classes.len);
    defer gpa.free(run_at);
    @memset(run_at, none);
    var r: usize = 0;
    for (kept, 0..) |ti, k| {
        if (k == 0 or levels[kept[k - 1]] != levels[ti]) {
            runs[r] = .{ .start = @intCast(k), .end = @intCast(k), .next = none, .continues = false, .level = levels[ti] };
            run_at[ti] = @intCast(r);
            r += 1;
        }
        runs[r - 1].end = @intCast(k + 1);
    }
    for (runs, 0..) |*run, ri| {
        const last = kept[run.end - 1];
        if (!isIsolateInitiator(classes[last]) or matching[last] == none) continue;
        const next = run_at[matching[last]];
        if (next == none or next <= ri) continue;
        run.next = next;
        runs[next].continues = true;
    }

    const seq = try gpa.alloc(u32, n);
    defer gpa.free(seq);
    // At most one pair per two characters.
    const pairs = try gpa.alloc(Pair, if (cps != null) n / 2 else 0);
    defer gpa.free(pairs);
    for (runs, 0..) |first, first_index| {
        if (first.continues) continue;
        var len: usize = 0;
        var run = first;
        var run_index = first_index;
        while (true) {
            @memcpy(seq[len..][0 .. run.end - run.start], kept[run.start..run.end]);
            len += run.end - run.start;
            if (run.next == none) break;
            run_index = run.next;
            run = runs[run_index];
        }
        const s = seq[0..len];
        const level = first.level;
        const before = if (first_index == 0) para else runs[first_index - 1].level;
        const last = s[len - 1];
        const after = if (run_index + 1 == runs.len or (isIsolateInitiator(classes[last]) and matching[last] == none))
            para
        else
            runs[run_index + 1].level;
        const q: Sequence = .{
            .index = s,
            .work = work,
            .level = level,
            .sos = dirOf(@max(level, before)),
            .eos = dirOf(@max(level, after)),
        };
        q.weak();
        if (cps) |c| q.brackets(classes, c, pairs);
        q.neutral();
        // I1-I2.
        const odd = level & 1;
        for (s) |i| levels[i] = level + switch (work[i]) {
            .r => 1 - odd,
            .an, .en => 2 - odd,
            else => odd,
        };
    }
}

const Pair = struct { open: u32, close: u32 };

const Sequence = struct {
    index: []const u32,
    work: []Class,
    level: u8,
    sos: Class,
    eos: Class,

    fn weak(q: Sequence) void {
        const w = q.work;
        // W1-W3 and W7's bookkeeping need only what came before.
        var prev = q.sos;
        var strong = q.sos;
        for (q.index) |i| {
            const c = w[i];
            if (c == .nsm) {
                w[i] = if (isIsolateInitiator(prev) or prev == .pdi) .on else prev;
            }
            prev = w[i];
        }
        for (q.index) |i| switch (w[i]) {
            .l, .r => strong = w[i],
            .al => {
                strong = .al;
                w[i] = .r;
            },
            .en => if (strong == .al) {
                w[i] = .an;
            },
            else => {},
        };
        // W4: one separator between two numbers of a kind.
        const s = q.index;
        if (s.len > 2) for (1..s.len - 1) |k| {
            const c = w[s[k]];
            if (c != .es and c != .cs) continue;
            const a = w[s[k - 1]];
            if (a != w[s[k + 1]]) continue;
            if (a == .en or (a == .an and c == .cs)) w[s[k]] = a;
        };
        // W5: terminators beside European numbers; W6: what is left.
        var k: usize = 0;
        while (k < s.len) {
            if (w[s[k]] != .et) {
                k += 1;
                continue;
            }
            var e = k;
            while (e < s.len and w[s[e]] == .et) e += 1;
            const en = (k > 0 and w[s[k - 1]] == .en) or (e < s.len and w[s[e]] == .en);
            for (s[k..e]) |i| w[i] = if (en) .en else .on;
            k = e;
        }
        // W6 for ES and CS, W7.
        strong = q.sos;
        for (s) |i| switch (w[i]) {
            .es, .cs => w[i] = .on,
            .l, .r => strong = w[i],
            .en => if (strong == .l) {
                w[i] = .l;
            },
            else => {},
        };
    }

    /// Strong direction for N0-N2: numbers count as R.
    fn strongOf(c: Class) ?Class {
        return switch (c) {
            .l => .l,
            .r, .en, .an, .al => .r,
            else => null,
        };
    }

    /// N0.
    fn brackets(q: Sequence, classes: []const Class, cps: []const u32, pairs: []Pair) void {
        const w = q.work;
        const s = q.index;
        var stack: [63]struct { pair: u32, at: u32 } = undefined;
        var depth: usize = 0;
        var n: usize = 0;
        scan: for (s, 0..) |i, k| {
            // Only characters still ON are brackets (an override makes them strong).
            if (w[i] != .on) continue;
            const b = bracket(cps[i]) orelse continue;
            if (b.open) {
                // BD16: out of stack stops the search, and no pair of this sequence counts.
                if (depth == stack.len) {
                    n = 0;
                    break :scan;
                }
                stack[depth] = .{ .pair = b.pair, .at = @intCast(k) };
                depth += 1;
            } else {
                var d = depth;
                while (d > 0) {
                    d -= 1;
                    if (stack[d].pair != b.cp) continue;
                    pairs[n] = .{ .open = stack[d].at, .close = @intCast(k) };
                    n += 1;
                    depth = d;
                    break;
                }
            }
        }
        if (n == 0) return;
        const found = pairs[0..n];
        std.mem.sortUnstable(Pair, found, {}, struct {
            fn less(_: void, a: Pair, b: Pair) bool {
                return a.open < b.open;
            }
        }.less);

        // Pairs nest, so one walk serves them all: `before` tracks the strong context up to
        // each opening bracket, and the inside of a pair is scanned only as far as its first
        // match for the embedding direction.
        const embedding = dirOf(q.level);
        var at: usize = 0;
        var before = q.sos;
        for (found) |p| {
            while (at < p.open) : (at += 1) {
                if (strongOf(w[s[at]])) |d| before = d;
            }
            var opposite = false;
            var same = false;
            for (s[p.open + 1 .. p.close]) |i| {
                const d = strongOf(w[i]) orelse continue;
                if (d == embedding) {
                    same = true;
                    break;
                }
                opposite = true;
            }
            const to: Class = if (same)
                embedding
            else if (opposite)
                (if (before != embedding) before else embedding)
            else
                continue;
            for ([2]u32{ p.open, p.close }) |b| {
                w[s[b]] = to;
                // Marks after a bracket follow it (N0's note on W1).
                for (s[b + 1 ..]) |i| {
                    if (classes[i] != .nsm) break;
                    w[i] = to;
                }
            }
        }
    }

    /// N1-N2.
    fn neutral(q: Sequence) void {
        const w = q.work;
        const s = q.index;
        var before = q.sos;
        var k: usize = 0;
        while (k < s.len) {
            if (!isNi(w[s[k]])) {
                before = strongOf(w[s[k]]) orelse before;
                k += 1;
                continue;
            }
            var e = k;
            while (e < s.len and isNi(w[s[e]])) e += 1;
            const after = if (e == s.len) q.eos else strongOf(w[s[e]]) orelse q.eos;
            const to = if (before == after) before else dirOf(q.level);
            for (s[k..e]) |i| w[i] = to;
            k = e;
        }
    }
};

/// L1 for one line: separators, and white space before them or at the line's end, go back to
/// the paragraph level. `classes` and `levels` are the line's slices.
pub fn finishLine(classes: []const Class, para: u8, levels: []u8) void {
    var trailing = true;
    var i = classes.len;
    while (i > 0) {
        i -= 1;
        switch (classes[i]) {
            .b, .s => {
                levels[i] = para;
                trailing = true;
            },
            .ws, .fsi, .lri, .rli, .pdi => if (trailing) {
                levels[i] = para;
            },
            .lre, .lro, .rle, .rlo, .pdf, .bn => if (trailing) {
                levels[i] = para;
            },
            else => trailing = false,
        }
    }
}

/// A stretch of one level on one line, in logical indices; `rtl` runs are read end to start.
pub const Run = struct {
    start: usize,
    end: usize,
    level: u8,

    pub fn rtl(r: Run) bool {
        return r.level & 1 == 1;
    }
};

/// L2 over runs: the line's level runs in visual order, left to right. Caller frees.
pub fn visualRuns(gpa: std.mem.Allocator, levels: []const u8) error{OutOfMemory}![]Run {
    var n: usize = 0;
    for (levels, 0..) |l, i| {
        if (i == 0 or levels[i - 1] != l) n += 1;
    }
    const runs = try gpa.alloc(Run, n);
    n = 0;
    for (levels, 0..) |l, i| {
        if (i == 0 or levels[i - 1] != l) {
            runs[n] = .{ .start = i, .end = i, .level = l };
            n += 1;
        }
        runs[n - 1].end = i + 1;
    }
    reorder(Run, runs, struct {
        fn level(r: Run) u8 {
            return r.level;
        }
    }.level);
    return runs;
}

/// L2 over characters: `order[v]` is the logical index shown at visual position v.
pub fn visualOrder(levels: []const u8, order: []u32) void {
    std.debug.assert(levels.len == order.len);
    // Reversing an array of (level, index) in place; the index is what the caller wants, and
    // its level is read back through `levels`.
    for (order, 0..) |*o, i| o.* = @intCast(i);
    var highest: u8 = 0;
    var lowest_odd: u8 = 255;
    for (levels) |l| {
        highest = @max(highest, l);
        if (l & 1 == 1) lowest_odd = @min(lowest_odd, l);
    }
    var level = highest;
    while (level >= lowest_odd and level > 0) : (level -= 1) {
        var i: usize = 0;
        while (i < order.len) {
            if (levels[order[i]] < level) {
                i += 1;
                continue;
            }
            var e = i;
            while (e < order.len and levels[order[e]] >= level) e += 1;
            std.mem.reverse(u32, order[i..e]);
            i = e;
        }
    }
}

/// L2 over any items with a level.
pub fn reorder(comptime T: type, items: []T, comptime levelOf: fn (T) u8) void {
    var highest: u8 = 0;
    var lowest_odd: u8 = 255;
    for (items) |it| {
        const l = levelOf(it);
        highest = @max(highest, l);
        if (l & 1 == 1) lowest_odd = @min(lowest_odd, l);
    }
    var level = highest;
    while (level >= lowest_odd and level > 0) : (level -= 1) {
        var i: usize = 0;
        while (i < items.len) {
            if (levelOf(items[i]) < level) {
                i += 1;
                continue;
            }
            var e = i;
            while (e < items.len and levelOf(items[e]) >= level) e += 1;
            std.mem.reverse(T, items[i..e]);
            i = e;
        }
    }
}
