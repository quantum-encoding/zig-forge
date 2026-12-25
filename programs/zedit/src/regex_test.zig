//! The regular expressions against GNU grep and sed (`vectors/regex.golden`), POSIX examples,
//! refused patterns and hostile ones.

const std = @import("std");
const core = @import("core.zig");
const regex = core.regex;
const Text = core.Text;
const Regex = regex.Regex;

const testing = std.testing;
const gpa = testing.allocator;
const golden = @embedFile("vectors/regex.golden");

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| out[i * s.len ..][0..s.len].* = s[0..s.len].*;
        const done = out;
        break :blk &done;
    };
}

fn textOf(s: []const u8) !Text {
    var t = try Text.init(gpa, 5);
    errdefer t.deinit();
    // Small pieces, so matches cross them.
    var at: usize = 0;
    while (at < s.len) : (at += 3) try t.appendOwned(try gpa.dupe(u8, s[at..@min(at + 3, s.len)]));
    return t;
}

fn find(re: *const Regex, t: *const Text, from: u64, budget: u64) !?regex.Match {
    var s = try regex.Search.init(gpa, re, from);
    defer s.deinit();
    while (true) switch (s.run(t, budget, t.len())) {
        .found => |m| return m,
        .none => return null,
        .paused => {},
    };
}

/// Replace every match as sed's `s///g` does.
fn replaceAll(re: *const Regex, t: *const Text, tpl: regex.Template) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);
    var it: core.search.Matches = .{ .re = re };
    var at: u64 = 0;
    while (try it.next(gpa, t)) |m| {
        try copyTo(&out, t, at, m.start);
        const caps = try regex.captures(gpa, re, t, m);
        try tpl.write(gpa, &out, t, m, &caps, "\n");
        at = m.end;
    }
    try copyTo(&out, t, at, t.len());
    return out.toOwnedSlice(gpa);
}

fn copyTo(out: *std.ArrayListUnmanaged(u8), t: *const Text, from: u64, to: u64) !void {
    const part = try t.dupeRange(gpa, from, to);
    defer gpa.free(part);
    try out.appendSlice(gpa, part);
}

test "3000 random patterns: matches as CPython finds them exhaustively and grep -oE; groups as sed -E" {
    var f = std.mem.splitScalar(u8, std.mem.trimEnd(u8, golden, "\n"), '\n');
    _ = f.next(); // the versions
    var n: usize = 0;
    var wrong: usize = 0;
    var grep_agrees: usize = 0;
    var same_groups: usize = 0;
    var other_groups: usize = 0;
    // Set to see where sed's groups differ.
    const verbose = false;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    while (f.next()) |first| : (n += 1) {
        const pattern = first[1..];
        const icase = f.next().?[1] == 'i';
        const line = f.next().?[1..];
        const want_found = f.next().?[1..];
        grep_agrees += @intFromBool(f.next().?[1] == '=');
        const want_sub = f.next().?[1..];
        var re = Regex.compile(gpa, pattern, .{ .ignore_case = icase }) catch |e| {
            std.debug.print("{s}: {t}\n", .{ pattern, e });
            return e;
        };
        defer re.deinit();
        var t = try textOf(line);
        defer t.deinit();

        var found: std.ArrayListUnmanaged(u8) = .empty;
        defer found.deinit(gpa);
        var it: core.search.Matches = .{ .re = &re };
        while (try it.next(gpa, &t)) |m| {
            // grep -o does not print empty matches.
            if (m.start == m.end) continue;
            if (found.items.len > 0) try found.append(gpa, 0x1f);
            try copyTo(&found, &t, m.start, m.end);
        }
        const tpl = try regex.Template.parse(arena.allocator(), switch (@min(re.groups, 2)) {
            0 => "[&]",
            1 => "[&|\\1]",
            else => "[&|\\1|\\2]",
        }, false, re.groups);
        const sub = try replaceAll(&re, &t, tpl);
        defer gpa.free(sub);
        if (!std.mem.eql(u8, want_found, found.items)) wrong += 1;
        const sed_usable = !std.mem.eql(u8, want_sub, "!");
        if (sed_usable) {
            if (std.mem.eql(u8, want_sub, sub)) same_groups += 1 else other_groups += 1;
        }
        if (!std.mem.eql(u8, want_found, found.items) or (verbose and sed_usable and !std.mem.eql(u8, want_sub, sub))) {
            std.debug.print("/{s}/{s} on \"{s}\"\n  grep {s}\n  here {s}\n  sed  {s}\n  here {s}\n", .{ pattern, if (icase) "i" else "", line, want_found, found.items, want_sub, sub });
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    try testing.expectEqual(@as(usize, 3000), n);
    // GNU grep misses CPython's exhaustive answer in 5 cases; sed's groups break the POSIX rule
    // in the 18 others, all repeated groups that can match nothing or hold an anchor.
    try testing.expectEqual(@as(usize, 2995), grep_agrees);
    try testing.expectEqual(@as(usize, 2976), same_groups);
    try testing.expectEqual(@as(usize, 18), other_groups);
}

fn expectMatch(pattern: []const u8, opts: regex.Options, line: []const u8, want: ?[]const u8) !void {
    errdefer std.debug.print("/{s}/ on \"{s}\"\n", .{ pattern, line });
    var re = try Regex.compile(gpa, pattern, opts);
    defer re.deinit();
    var t = try textOf(line);
    defer t.deinit();
    // The same whether or not the search is interrupted at every byte.
    const m = try find(&re, &t, 0, 1 << 20);
    try testing.expectEqual(m, try find(&re, &t, 0, 1));
    if (want) |w| {
        const got = try t.dupeRange(gpa, m.?.start, m.?.end);
        defer gpa.free(got);
        try testing.expectEqualStrings(w, got);
    } else try testing.expectEqual(@as(?regex.Match, null), m);
}

test "lines: anchors, CRLF, bytes that are not UTF-8, plain text, case" {
    try expectMatch("^b", .{}, "ab\nba", "b");
    try expectMatch("a$", .{}, "ab\nba", "a");
    try expectMatch("b.a", .{}, "ab\nba", null);
    try expectMatch("[^x]+", .{}, "\nab\ncd", "ab");
    try expectMatch("b.*$", .{}, "abc\r\nx", "bc");
    try expectMatch("c[[:space:]]", .{}, "abc\r\nx", null);
    try expectMatch("c.d", .{}, "c\rd", "c\rd");
    try expectMatch("a.b", .{}, "a\xFFb", null);
    try expectMatch("a[^x]b", .{}, "a\xFFb a-b", "a-b");
    try expectMatch("b$", .{}, "a\xE2\x82b", "b");
    try expectMatch("a.*(b", .{ .literal = true }, "xa.*(by", "a.*(b");
    try expectMatch("STRASSE \u{416}", .{ .ignore_case = true, .literal = true }, "Strasse \u{436}", "Strasse \u{436}");
    try expectMatch("[a-c]+", .{ .ignore_case = true }, "xABCd", "ABC");
    try expectMatch("a{2", .{}, "xa{2}", "a{2");
    try expectMatch("", .{}, "abc", "");
}

test "patterns that are refused, and why" {
    const cases = [_]struct { []const u8, regex.CompileError }{
        .{ "a(b", error.UnmatchedParen },                                        .{ "a)b", error.UnmatchedParen },                      .{ "[ab", error.UnmatchedBracket },
        .{ "[]", error.UnmatchedBracket },                                       .{ "[b-a]", error.BadRange },                          .{ "[[:nope:]]", error.BadClass },
        .{ "[[:word:]]", error.BadClass },                                       .{ "a\\", error.TrailingBackslash },                   .{ "*a", error.NothingToRepeat },
        .{ "a|+", error.NothingToRepeat },                                       .{ "{2}", error.NothingToRepeat },                     .{ "(a)\\1", error.BackReference },
        .{ "a\\nb", error.Newline },                                             .{ "a\nb", error.Newline },                            .{ "\\q", error.UnknownEscape },
        .{ "a{3,2}", error.BadRepeat },                                          .{ "a{1001}", error.BadRepeat },                       .{ "\xFF", error.NotUtf8 },
        .{ "[[=ab=]]", error.BadClass },                                         .{ "[[.", error.UnmatchedBracket },                    .{ "[a-", error.UnmatchedBracket },
        .{ repeat("(", 100), error.PatternTooComplex },                          .{ repeat("a", 5000), error.PatternTooLong },          .{ "((((a{99}){99}){99}){99}){99}", error.PatternTooComplex },
        .{ "((((a{0,99}){0,99}){0,99}){0,99}){0,99}", error.PatternTooComplex }, .{ "a" ++ repeat("*", 100), error.PatternTooComplex },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectError(c[1], Regex.compile(gpa, c[0], .{}));
        try testing.expect(regex.describe(c[1]).len > 0);
    }
}

test "patterns that make backtracking engines hang are quick" {
    const line = repeat("a", 2000) ++ "!";
    for ([_][]const u8{ "(a+)+$", "(a|aa)+$", "(a*)*b", "(a?){300}a{300}b", "([a-z]+)*\\1?x" }) |pattern| {
        var re = Regex.compile(gpa, pattern, .{}) catch |e| {
            try testing.expectEqual(error.BackReference, e);
            continue;
        };
        defer re.deinit();
        var t = try textOf(line);
        defer t.deinit();
        try testing.expectEqual(@as(?regex.Match, null), try find(&re, &t, 0, 1 << 20));
    }
    // Groups over a long match either come out or are refused, in bounded work.
    var re = try Regex.compile(gpa, "((a|a)*)*", .{});
    defer re.deinit();
    var t = try textOf(repeat("a", 60_000));
    defer t.deinit();
    try testing.expectError(error.TooComplex, regex.captures(gpa, &re, &t, .{ .start = 0, .end = 60_000 }));
}

test "fuzz: random patterns and texts, any bytes, never crash and never match outside the text" {
    var prng = std.Random.DefaultPrng.init(777);
    const rand = prng.random();
    const syntax = "ab.*+?()[]{}|^$\\,-:=0129wWsSbB<>dDt\xC3\xA9\xFF\n &";
    var compiled: usize = 0;
    for (0..15_000) |_| {
        var pat: [24]u8 = undefined;
        const n = rand.uintAtMost(usize, pat.len);
        for (pat[0..n]) |*b| b.* = if (rand.uintLessThan(u8, 30) == 0) rand.int(u8) else syntax[rand.uintLessThan(usize, syntax.len)];
        var re = Regex.compile(gpa, pat[0..n], .{ .ignore_case = rand.boolean() }) catch continue;
        defer re.deinit();
        compiled += 1;
        var buf: [40]u8 = undefined;
        for (&buf) |*b| b.* = if (rand.uintLessThan(u8, 10) == 0) rand.int(u8) else syntax[rand.uintLessThan(usize, syntax.len)];
        var t = try textOf(buf[0..rand.uintAtMost(usize, buf.len)]);
        defer t.deinit();
        var it: core.search.Matches = .{ .re = &re };
        var at: u64 = 0;
        while (try it.next(gpa, &t)) |m| {
            try testing.expect(m.start >= at and m.end >= m.start and m.end <= t.len());
            at = m.end;
            const c = try regex.captures(gpa, &re, &t, m);
            for (c.spans) |s| if (s) |g| try testing.expect(g[0] <= g[1] and g[1] <= m.end - m.start);
        }
    }
    try testing.expect(compiled > 2000);
}
