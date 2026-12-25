//! Random patterns, some of them damaged, on random texts:
//! fuzz SECONDS SEED, fuzz COUNT SEED count, fuzz COUNT SEED emit, or fuzz 0 SEED one.
//!
//! Every engine has to give the same matches and groups, a stream in pieces the same as an
//! iterator, a set the same as its patterns alone. Text and memory lie before pages that may
//! not be touched. With "emit" the cases and answers are written for compare_re2.py.

const std = @import("std");
const check = @import("check");
const guard = @import("guard");
const regex = check.regex;
const Span = regex.Span;

const Random = std.Random;

const atoms = [_][]const u8{
    "a",      "b",           "c",            "ab", "abc", "x",   " ",   "\\n", "\\d",    "\\w",    "\\s", "\\W",         "\\D", "\\S",    ".",       "[ab]",   "[^a]",                "[a-c]",
    "[^\\w]", "[[:alpha:]]", "[[:^digit:]]",
    "é",
    "☃",
    "[é☃]",
    "[^é]",
    "\\pL",   "\\PL",        "\\p{Greek}",
    "δ",
    "𝛿",
    "[𝛿-𝛿x]",
    "0",      "_",           "^",            "$",  "\\b", "\\B", "\\A", "\\z", "(?m:^)", "(?m:$)", "",    "\\x{10ffff}", "k",   "(?i:k)", "(?i:ab)", "(?s:.)", "[\\x{80}-\\x{ffff}]", "abcab",
    "foo",    "bar",         "[0-9a-f]",
};
const pieces = [_][]const u8{ "a", "b", "c", "ab", "abc", " ", "\n", "0", "9", "_", "é", "☃", "δ", "𝛿", "K", "k", "\u{212a}", "x", "foo", "bar", "abcab", "aaaa", "\u{10ffff}" };

fn atom(r: Random, out: *std.ArrayList(u8), a: std.mem.Allocator, depth: usize) !void {
    if (depth > 0 and r.uintLessThan(u8, 10) < 4) {
        try out.appendSlice(a, ([_][]const u8{ "(", "(?:", "(", "(?i:", "(?U:", "(?ms:" })[r.uintLessThan(usize, 6)]);
        try alternation(r, out, a, depth - 1);
        return out.append(a, ')');
    }
    // Large classes take most of the time.
    var i = r.uintLessThan(usize, atoms.len);
    if (std.mem.indexOf(u8, atoms[i], "\\p") != null and r.uintLessThan(u8, 4) != 0) i = 0;
    try out.appendSlice(a, atoms[i]);
}

fn alternation(r: Random, out: *std.ArrayList(u8), a: std.mem.Allocator, depth: usize) error{OutOfMemory}!void {
    for (0..1 + r.uintLessThan(usize, 3)) |i| {
        if (i > 0) try out.append(a, '|');
        for (0..r.uintLessThan(usize, 5)) |_| {
            const from = out.items.len;
            try atom(r, out, a, depth);
            if (out.items.len == from or r.uintLessThan(u8, 10) >= 4) continue;
            try out.appendSlice(a, ([_][]const u8{ "*", "+", "?", "*?", "+?", "??", "{2}", "{0,2}", "{1,3}?", "{2,}", "{0}", "{,3}" })[r.uintLessThan(usize, 12)]);
        }
    }
}

fn damage(r: Random, bytes: []u8) void {
    if (bytes.len == 0) return;
    for (0..1 + r.uintLessThan(usize, 3)) |_| {
        const i = r.uintLessThan(usize, bytes.len);
        bytes[i] = if (r.boolean()) r.int(u8) else "()[]{}*+?|\\^$-:,0123456789pPQEx"[r.uintLessThan(usize, 31)];
    }
}

/// What is asked of the engines, besides patterns, text and options.
const Question = struct { from: usize, to: usize, anchored: bool, pieces: usize };

fn compare(gpa: std.mem.Allocator, w: *check.Ways, patterns: []const []const u8, text: []const u8, o: regex.Options, q: Question) !void {
    var room: [64]?Span = undefined;
    const groups = room[0 .. w.re[0].width / 2];
    _ = try w.captures(text, .{}, groups);
    const to = @min(q.to, text.len);
    _ = try w.captures(text, .{ .from = @min(q.from, to), .to = to, .anchored = q.anchored }, groups);
    try w.stream(gpa, text, q.pieces);
    try w.streamKeeping(gpa, text, q.pieces, 16);
    var hits: [3][3]bool = undefined;
    for (&w.re, &w.s, &hits) |*re, *s, *h| re.matchSet(s, text, h[0..patterns.len]);
    for (hits[1..]) |h| try std.testing.expectEqualSlices(bool, hits[0][0..patterns.len], h[0..patterns.len]);
    if (patterns.len > 1) for (patterns, 0..) |p, i| {
        var alone = try regex.compile(gpa, p, o);
        defer alone.deinit();
        var s: regex.Scratch = try .init(gpa, &alone);
        defer s.deinit();
        try std.testing.expectEqual(hits[0][i], alone.isMatch(&s, text));
    };
}

/// Leaves out what is not needed for the engines to disagree, and says what is left.
fn shrink(patterns: []const []const u8, text: []const u8, o: regex.Options, q: Question) !void {
    const a = std.heap.smp_allocator;
    var parts: [4][]const u8 = undefined;
    const n = patterns.len;
    @memcpy(parts[0..n], patterns);
    parts[n] = text;
    var again = true;
    while (again) {
        again = false;
        for (0..n + 1) |k| {
            var size: usize = parts[k].len;
            while (size > 0) : (size /= 2) {
                var at: usize = 0;
                while (at + size <= parts[k].len) {
                    const old = parts[k];
                    parts[k] = try std.mem.concat(a, u8, &.{ old[0..at], old[at + size ..] });
                    var w = check.Ways.init(a, parts[0..n], o) catch {
                        parts[k] = old;
                        at += 1;
                        continue;
                    };
                    defer w.deinit();
                    if (w.re[0].width <= 64) if (compare(a, &w, parts[0..n], parts[n], o, q)) |_| {} else |_| {
                        again = true;
                        continue;
                    };
                    parts[k] = old;
                    at += 1;
                }
            }
        }
    }
    std.debug.print("least:", .{});
    for (parts[0 .. n + 1]) |x| std.debug.print(" \"{f}\"", .{std.zig.fmtString(x)});
    std.debug.print(" {any}\n", .{q});
}

const Shared = struct {
    cases: std.atomic.Value(usize) = .init(0),
    compiled: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
};

fn one(seed: u64, emit: ?*std.Io.Writer, shared: *Shared, alone: bool) !void {
    var prng: Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Guarded memory is slow to get, so not always.
    const gpa = if (emit == null and r.uintLessThan(u8, 200) == 0) (if (r.boolean()) guard.Place.end.allocator() else guard.Place.start.allocator()) else std.heap.smp_allocator;

    var patterns: [3][]const u8 = undefined;
    const count: usize = if (emit == null and r.uintLessThan(u8, 6) == 0) 3 else 1;
    for (patterns[0..count]) |*p| {
        var out: std.ArrayList(u8) = .empty;
        // Strings that lie in each other, for the prefilters.
        if (emit == null and r.uintLessThan(u8, 4) == 0) {
            for (0..1 + r.uintLessThan(usize, 6)) |i| {
                if (i > 0) try out.append(a, '|');
                for (0..1 + r.uintLessThan(usize, 7)) |_| try out.appendSlice(a, ([_][]const u8{ "a", "b", "c", "ab", "é" })[r.uintLessThan(usize, 5)]);
            }
            if (r.boolean()) try out.appendSlice(a, "\\w*");
        } else try alternation(r, &out, a, 3);
        if (emit == null and r.uintLessThan(u8, 4) == 0) damage(r, out.items);
        p.* = out.items;
    }
    var o: regex.Options = .{
        .longest = r.uintLessThan(u8, 3) == 0,
        .case_insensitive = r.uintLessThan(u8, 8) == 0,
        .empty_in_char = emit != null or r.uintLessThan(u8, 4) == 0,
    };
    if (emit == null) {
        o.multi_line = r.uintLessThan(u8, 8) == 0;
        o.dot_newline = r.uintLessThan(u8, 8) == 0;
        o.unicode_perl = r.uintLessThan(u8, 4) == 0;
        o.bytes = r.uintLessThan(u8, 6) == 0;
        o.syntax = if (r.uintLessThan(u8, 12) == 0) .posix else .re2;
    }
    _ = shared.cases.fetchAdd(1, .monotonic);
    errdefer {
        shared.failed.store(true, .monotonic);
        std.debug.print("seed {d}: {any}\n", .{ seed, o });
        for (patterns[0..count]) |p| std.debug.print("  \"{f}\"\n", .{std.zig.fmtString(p)});
    }
    var w = check.Ways.init(gpa, patterns[0..count], o) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return,
    };
    defer w.deinit();
    _ = shared.compiled.fetchAdd(1, .monotonic);
    for (0..4) |_| {
        var t: std.ArrayList(u8) = .empty;
        const long = r.uintLessThan(u8, 10) == 0;
        for (0..r.uintLessThan(usize, if (long) 200 else 12)) |_| try t.appendSlice(a, pieces[r.uintLessThan(usize, pieces.len)]);
        if (emit == null and r.uintLessThan(u8, 4) == 0) damage(r, t.items);
        const text = try gpa.dupe(u8, t.items);
        defer gpa.free(text);
        errdefer std.debug.print("  in \"{f}\"\n", .{std.zig.fmtString(text)});
        if (w.re[0].width > 64) return;
        if (emit) |out| {
            var room: [64]?Span = undefined;
            const groups = room[0 .. w.re[0].width / 2];
            const m = try w.captures(text, .{}, groups);
            try out.print("{d}\t{x}\t{x}\t", .{ @as(u8, @intFromBool(o.longest)) + 2 * @as(u8, @intFromBool(o.case_insensitive)), patterns[0], text });
            if (m == null) try out.writeAll("-") else for (groups) |g| if (g) |s| try out.print("{d},{d} ", .{ s.start, s.end }) else try out.writeAll("- ");
            try out.writeByte('\n');
            continue;
        }
        const from = r.uintLessThan(usize, text.len + 1);
        const q: Question = .{ .from = from, .to = from + r.uintLessThan(usize, text.len - from + 1), .anchored = r.boolean(), .pieces = 1 + r.uintLessThan(usize, 9) };
        compare(gpa, &w, patterns[0..count], text, o, q) catch |e| {
            if (alone) try shrink(patterns[0..count], text, o, q);
            return e;
        };
    }
}

fn work(io: std.Io, until: std.Io.Timestamp, first: u64, end: u64, step: u64, shared: *Shared) void {
    var seed = first;
    while (seed < end and !shared.failed.load(.monotonic) and std.Io.Timestamp.now(io, .awake).nanoseconds < until.nanoseconds) : (seed += step) one(seed, null, shared, false) catch |e| std.debug.print("seed {d}: {t}\n", .{ seed, e });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = try std.fmt.parseInt(u64, args[1], 10);
    const seed = try std.fmt.parseInt(u64, args[2], 10);
    var shared: Shared = .{};
    if (args.len > 3 and std.mem.eql(u8, args[3], "emit")) {
        var buffer: [1 << 16]u8 = undefined;
        var out = std.Io.File.stdout().writer(init.io, &buffer);
        for (0..seconds) |i| try one(seed + i, &out.interface, &shared, false);
        return out.interface.flush();
    }
    const counted = args.len > 3 and std.mem.eql(u8, args[3], "count");
    if (args.len > 3 and !counted) return one(seed, null, &shared, true);
    var until = std.Io.Timestamp.now(init.io, .awake);
    until.nanoseconds += (if (counted) 3600 else seconds) * std.time.ns_per_s;
    const end = if (counted) seed + seconds else std.math.maxInt(u64);
    const n = try std.Thread.getCpuCount();
    const threads = try init.gpa.alloc(std.Thread, n);
    defer init.gpa.free(threads);
    for (threads, 0..) |*t, i| t.* = try .spawn(.{}, work, .{ init.io, until, seed + i, end, n, &shared });
    for (threads) |t| t.join();
    if (!counted) std.debug.print("{d} cases, {d} compiled\n", .{ shared.cases.load(.monotonic), shared.compiled.load(.monotonic) });
    if (shared.failed.load(.monotonic)) std.process.exit(1);
}
