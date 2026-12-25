const std = @import("std");
const regex = @import("root.zig");
const check = @import("check.zig");
const vectors = @import("vectors");
const toml = @import("zig_toml");
const parse = @import("parse.zig");
const Span = regex.Span;
const gpa = std.testing.allocator;

test "RE2's search tests" {
    var r: check.Re2 = .{ .gpa = gpa, .lines = std.mem.splitScalar(u8, vectors.search, '\n') };
    try r.run(0, 1);
    try std.testing.expectEqual(1888, r.cases);
}

test "Go's tests of what a pattern may be" {
    var lines = std.mem.splitScalar(u8, vectors.parse, '\n');
    var failed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        parseTest(line) catch |e| {
            failed += 1;
            std.debug.print("{s}: {t}\n", .{ line, e });
        };
    }
    try std.testing.expectEqual(0, failed);
    const Many = struct { []const u8, usize, []const u8, usize, []const u8, ?regex.Error };
    // Go's limits are the same but for its size, which is counted in another way.
    for ([_]Many{
        .{ "(", 999, "", 0, ")", null },
        .{ "(?:", 999, "", 0, ")*", null },
        .{ "(", 1000, "", 0, ")", error.NestingTooDeep },
        .{ "(?:", 1000, "", 0, ")*", error.NestingTooDeep },
        .{ "", 0, "|", 12345, "", null },
        .{ "(", 1, "(xx?)", 1000, "){1000}", error.PatternTooBig },
        .{ "", 0, "(xx?){1000}", 1000, "", error.PatternTooBig },
        .{ "", 0, "\\pL", 27000, "", error.PatternTooBig },
    }) |x| {
        var p: std.ArrayList(u8) = .empty;
        defer p.deinit(gpa);
        for (0..x[1]) |_| try p.appendSlice(gpa, x[0]);
        for (0..x[3]) |_| try p.appendSlice(gpa, x[2]);
        for (0..@max(x[1], @intFromBool(x[4].len > 1 and x[1] == 0))) |_| try p.appendSlice(gpa, x[4]);
        for ([_]regex.Regex.Syntax{ .re2, .posix }) |syntax| {
            if (syntax == .posix and std.mem.startsWith(u8, x[0], "(?")) continue;
            var o: regex.Options = .{ .syntax = syntax };
            o.limits.pattern = 1 << 20;
            if (regex.compile(gpa, p.items, o)) |re| {
                var copy = re;
                copy.deinit();
                try std.testing.expectEqual(null, x[5]);
            } else |e| if (x[5] == null or (syntax == .re2 and e != x[5].?)) {
                std.debug.print("{s} {d}, {s} {d}: {t}\n", .{ x[0], x[1], x[2], x[3], e });
                return e;
            }
        }
    }
}

fn parseTest(line: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var it = std.mem.splitScalar(u8, line, '\t');
    const what = it.next().?;
    const pattern = try check.unquote(a, try std.fmt.allocPrint(a, "\"{s}\"", .{it.next().?}));
    if (std.mem.startsWith(u8, what, "class") or std.mem.startsWith(u8, what, "valid")) {
        var work: u64 = 1 << 30;
        var p: parse.Parser = .init(a, a, pattern, .{
            .flags = .{ .dot_newline = true, .case_insensitive = what[what.len - 1] == 'i' },
            .max_nesting = 999,
            .max_repeat = 1000,
            .max_groups = 1000,
        }, &work);
        const tree = try p.parse();
        if (what[0] == 'v') return;
        var out: std.Io.Writer.Allocating = .init(a);
        if (tree.root.kind != .class and tree.root.kind != .fail) return error.NoClass;
        if (tree.root.kind == .class) for (tree.root.kind.class.ranges, 0..) |r, i| {
            if (i > 0) try out.writer.writeByte(' ');
            try out.writer.print("0x{x}", .{r.lo});
            if (r.hi > r.lo) try out.writer.print("-0x{x}", .{r.hi});
        };
        return std.testing.expectEqualStrings(it.next().?, out.written());
    }
    for ([_]regex.Regex.Syntax{ .re2, .posix }, [_][]const u8{ "onlyPerl", "onlyPOSIX" }) |syntax, only| {
        if (regex.compile(gpa, pattern, .{ .syntax = syntax })) |re| {
            var copy = re;
            copy.deinit();
            if (!std.mem.eql(u8, what, only)) return error.ShouldNotCompile;
        } else |e| if (std.mem.eql(u8, what, only)) return e;
    }
}

test "Fowler's tests, as Go has them for RE2's choice of groups" {
    var count: usize = 0;
    var failed: usize = 0;
    for (vectors.fowler) |file| {
        var lines = std.mem.splitScalar(u8, file[1], '\n');
        var number: usize = 0;
        var before: []const u8 = "";
        while (lines.next()) |line| {
            number += 1;
            if (line.len == 0 or line[0] == '#') continue;
            var it = std.mem.tokenizeScalar(u8, line, '\t');
            const flags = it.next() orelse continue;
            if (std.mem.startsWith(u8, flags, "NOTE")) continue;
            // ":HA#100:" is a name.
            const f = if (flags[0] == ':') flags[(std.mem.indexOfScalarPos(u8, flags, 1, ':') orelse continue) + 1 ..] else flags;
            if (std.mem.indexOfScalar(u8, f, 'E') == null) continue;
            var pattern = it.next() orelse continue;
            if (std.mem.eql(u8, pattern, "SAME")) pattern = before;
            before = pattern;
            var text = it.next() orelse continue;
            if (std.mem.eql(u8, text, "NULL")) text = "";
            if (std.mem.eql(u8, pattern, "NIL") or std.mem.eql(u8, text, "NIL")) continue;
            const want = it.next() orelse continue;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            if (std.mem.indexOfScalar(u8, f, '$') != null) {
                pattern = try check.unquote(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "\"{s}\"", .{pattern}));
                text = try check.unquote(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "\"{s}\"", .{text}));
            }
            count += 1;
            fowler(pattern, text, want, std.mem.indexOfScalar(u8, f, 'i') != null) catch |e| {
                failed += 1;
                std.debug.print("{s}:{d}: {t}: {s}\n", .{ file[0], number, e, line });
            };
        }
    }
    try std.testing.expectEqual(0, failed);
    try std.testing.expectEqual(346, count);
}

fn fowler(pattern: []const u8, text: []const u8, want: []const u8, fold: bool) !void {
    var w = check.Ways.init(gpa, &.{pattern}, .{ .syntax = .posix, .longest = true, .case_insensitive = fold, .bytes = !std.unicode.utf8ValidateSlice(text) }) catch |e|
        return if (want[0] == 'E' or want[0] == 'B') {} else e;
    defer w.deinit();
    if (want[0] != '(' and !std.mem.eql(u8, want, "NOMATCH")) return error.ShouldNotCompile;
    var got: [32]?Span = undefined;
    const groups = got[0..w.re[0].groupCount(0)];
    const m = try w.captures(text, .{}, groups);
    if (want[0] != '(') return if (m == null) {} else error.ShouldNotMatch;
    if (m == null) return error.NoMatch;
    var it = std.mem.tokenizeAny(u8, want, "()");
    var i: usize = 0;
    // What is not listed is not tested, as in the original.
    while (it.next()) |pair| : (i += 1) {
        const comma = std.mem.indexOfScalar(u8, pair, ',').?;
        const s: ?Span = if (pair[0] == '?') null else .{
            .start = try std.fmt.parseInt(usize, pair[0..comma], 10),
            .end = try std.fmt.parseInt(usize, pair[comma + 1 ..], 10),
        };
        try std.testing.expectEqual(s, groups[i]);
    }
}

/// What patterns in the tests of rust's regex have that RE2's syntax does not, or reads in
/// another way: operations on classes, flags u, x and R, kinds of word edges, more
/// properties, and an empty flag group, which is an error there.
const not_here = [_][]const u8{ "&&", "\\b{", "\\<", "\\>", "\\u", "\\p{Emoji", "\\p{gcb", "\\p{wb", "\\p{sb", "(?)" };

fn hasOther(pattern: []const u8) bool {
    for (not_here) |x| if (std.mem.indexOf(u8, pattern, x) != null) return true;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, pattern, i, "(?")) |at| : (i = at + 2)
        for (pattern[at + 2 ..]) |c| switch (c) {
            'u', 'x', 'R' => return true,
            'i', 'm', 's', 'U', '-' => {},
            else => break,
        };
    return false;
}

test "the tests of rust's regex" {
    var ran: usize = 0;
    var sets: usize = 0;
    var skipped: usize = 0;
    var syntax: usize = 0;
    var failed: usize = 0;
    for (vectors.rust) |file| {
        var doc = try toml.parseToml(gpa, file[1]);
        defer doc.deinit(gpa);
        for (doc.get("test").?.array.items.items) |item| {
            const t = item.table;
            const name = t.get("name").?.string;
            const what = rust(file[0], t) catch |e| {
                failed += 1;
                std.debug.print("{s}/{s}: {t}\n", .{ file[0], name, e });
                continue;
            };
            switch (what) {
                .ran => ran += 1,
                .set => sets += 1,
                .kind => skipped += 1,
                .syntax => syntax += 1,
            }
        }
    }
    try std.testing.expectEqual([5]usize{ 0, 482, 55, 48, 254 }, [_]usize{ failed, ran, sets, skipped, syntax });
}

fn flag(t: *toml.Table, name: []const u8, default: bool) bool {
    return if (t.get(name)) |v| v.boolean else default;
}

fn kind(t: *toml.Table, name: []const u8, is: []const u8, default: bool) bool {
    return if (t.get(name)) |v| std.mem.eql(u8, v.string, is) else default;
}

fn rust(file: []const u8, t: *toml.Table) !enum { ran, set, kind, syntax } {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (t.get("line-terminator") != null) return .kind;
    const overlapping = kind(t, "search-kind", "overlapping", false);
    const all = kind(t, "match-kind", "all", false);
    if (kind(t, "search-kind", "earliest", false) or all != overlapping) return .kind;
    var patterns: std.ArrayList([]const u8) = .empty;
    switch (t.get("regex").?) {
        .string => |s| try patterns.append(a, s),
        .array => |x| for (x.items.items) |s| try patterns.append(a, s.string),
        else => unreachable,
    }
    if (patterns.items.len == 0) return .kind;
    for (patterns.items) |p| if (hasOther(p)) return .syntax;
    // A smaller library, whose classes are ASCII and whose texts are always UTF-8.
    const lite = std.mem.eql(u8, file, "regex-lite");
    if (lite and flag(t, "case-insensitive", false)) return .kind;
    const unicode = flag(t, "unicode", true) or lite;
    var text = t.get("haystack").?.string;
    if (flag(t, "unescape", false)) text = try unescape(a, text);
    var w = check.Ways.init(gpa, patterns.items, .{
        .longest = kind(t, "match-kind", "leftmost-longest", false),
        .case_insensitive = flag(t, "case-insensitive", false),
        .unicode_perl = !lite,
        .bytes = !unicode,
        .empty_in_char = !flag(t, "utf8", true),
        .limits = .{ .repeat = 5000 },
    }) catch |e| {
        if (!flag(t, "compiles", true)) return .ran;
        return if (e == error.BadClassName) .syntax else e;
    };
    defer w.deinit();
    if (!flag(t, "compiles", true)) return error.ShouldNotCompile;
    const matches = t.get("matches").?.array.items.items;
    var in: regex.Input = .{ .anchored = flag(t, "anchored", false) };
    if (t.get("bounds")) |b| switch (b) {
        .table => |x| in = .{ .anchored = in.anchored, .from = @intCast(x.get("start").?.integer), .to = @intCast(x.get("end").?.integer) },
        .array => |x| in = .{ .anchored = in.anchored, .from = @intCast(x.items.items[0].integer), .to = @intCast(x.items.items[1].integer) },
        else => unreachable,
    };
    if (overlapping) {
        // Which patterns match is what a set tells.
        if (in.anchored or in.to != null or t.get("match-limit") != null) return .kind;
        var want: [16]bool = @splat(false);
        var got: [16]bool = undefined;
        for (matches) |m| want[if (m == .table) @intCast(m.table.get("id").?.integer) else 0] = true;
        const n = patterns.items.len;
        for (&w.re, &w.s) |*re, *s| {
            re.matchSet(s, text, got[0..n]);
            try std.testing.expectEqualSlices(bool, want[0..n], got[0..n]);
        }
        return .set;
    }
    const limit: usize = if (t.get("match-limit")) |l| @intCast(l.integer) else std.math.maxInt(usize);
    var last: ?usize = null;
    var i: usize = 0;
    var room: [32]?Span = undefined;
    while (i < limit) {
        const m = try w.captures(text, in, &room) orelse break;
        in.from = m.end;
        if (m.start == m.end and last == m.end) {
            in.from += 1;
            continue;
        }
        last = m.end;
        if (i == matches.len) return error.TooMany;
        try expectMatch(matches[i], m, &room);
        i += 1;
    }
    if (i != matches.len) return error.TooFew;
    if (!in.anchored and in.to == null) for ([_]usize{ 1, 2, 7 }) |n| try w.stream(gpa, text, n);
    return .ran;
}

fn expectMatch(want: toml.Value, m: regex.Match, groups: []const ?Span) !void {
    var list = want;
    if (want == .table) {
        try std.testing.expectEqual(want.table.get("id").?.integer, m.pattern);
        list = want.table.get("span") orelse want.table.get("spans").?;
    }
    const x = list.array.items.items;
    if (x[0] == .integer) return std.testing.expectEqual(Span{ .start = @intCast(x[0].integer), .end = @intCast(x[1].integer) }, groups[0].?);
    for (x, groups[0..x.len]) |s, g| {
        const p = s.array.items.items;
        try std.testing.expectEqual(if (p.len == 0) null else Span{ .start = @intCast(p[0].integer), .end = @intCast(p[1].integer) }, g);
    }
}

fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\') {
            try out.append(a, s[i]);
            continue;
        }
        i += 1;
        switch (s[i]) {
            'x' => {
                try out.append(a, try std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16));
                i += 2;
            },
            'n' => try out.append(a, '\n'),
            'r' => try out.append(a, '\r'),
            't' => try out.append(a, '\t'),
            '\\' => try out.append(a, '\\'),
            else => return error.UnknownEscape,
        }
    }
    return out.items;
}

test "names, groups, replacing, quoting" {
    var re = try regex.compile(gpa, "(?P<year>\\d{4})-(?<month>\\d\\d)|(x)", .{});
    defer re.deinit();
    var s: regex.Scratch = try .init(gpa, &re);
    defer s.deinit();
    try std.testing.expectEqual(4, re.groupCount(0));
    try std.testing.expectEqual(2, re.groupIndex(0, "month"));
    try std.testing.expectEqual(null, re.groupIndex(0, "day"));
    try std.testing.expectEqualStrings("year", re.groupName(0, 1).?);
    try std.testing.expectEqual(null, re.groupName(0, 3));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try re.replaceAll(&s, "on 2026-12, x, 1999-01.", "\\2/\\1\\\\\\7", &out.writer);
    try std.testing.expectEqualStrings("on 12/2026\\, /\\, 01/1999\\.", out.written());
    try std.testing.expectError(error.BadReplacement, re.replaceAll(&s, "x", "\\q", &out.writer));
    try std.testing.expectError(error.BadReplacement, re.replaceAll(&s, "", "\\", &out.writer));
    // More room than groups, and less.
    var many: [6]?Span = undefined;
    try std.testing.expect(re.captures(&s, "x", .{}, &many) != null);
    try std.testing.expectEqualSlices(?Span, &.{ .{ .start = 0, .end = 1 }, null, null, .{ .start = 0, .end = 1 }, null, null }, &many);
    try std.testing.expect(re.captures(&s, "x", .{}, many[0..1]) != null);
    // Places outside the text.
    try std.testing.expectEqual(null, re.find(&s, "x", .{ .from = 2 }));
    try std.testing.expectEqual(null, re.find(&s, "x", .{ .from = 1, .to = 0 }));
    try std.testing.expectEqual(regex.Match{ .start = 0, .end = 1 }, re.find(&s, "x", .{ .to = 9 }));

    var all: [256]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(i);
    for ([_][]const u8{ all[0..128], "a.b*c☃{2}", "" }, [_]bool{ false, false, false }) |text, bytes| {
        out.clearRetainingCapacity();
        try regex.quote(text, &out.writer);
        var q = try regex.compile(gpa, out.written(), .{ .bytes = bytes });
        defer q.deinit();
        var t: regex.Scratch = try .init(gpa, &q);
        defer t.deinit();
        try std.testing.expectEqual(regex.Match{ .start = 0, .end = text.len }, q.find(&t, text, .{}));
    }
}

test "limits and the pattern that is wrong" {
    var which: ?usize = 7;
    try std.testing.expectError(error.MissingParen, regex.compileSet(gpa, &.{ "a", "(b", "c" }, .{}, &which));
    try std.testing.expectEqual(1, which);
    try std.testing.expectError(error.PatternTooBig, regex.compileSet(gpa, &.{}, .{}, &which));
    const Case = struct { []const u8, regex.Limits, regex.Error };
    for ([_]Case{
        .{ "abcd", .{ .pattern = 3 }, error.PatternTooBig },
        .{ "((a))", .{ .nesting = 1 }, error.NestingTooDeep },
        .{ "a{5}", .{ .repeat = 4 }, error.BadRepeatSize },
        .{ "(?:a{3}){2}", .{ .repeat = 5 }, error.BadRepeatSize },
        .{ "(a)(b)", .{ .groups = 1 }, error.PatternTooBig },
        .{ "abc", .{ .memory = 100 }, error.PatternTooBig },
        .{ "\\pL", .{ .work = 100 }, error.PatternTooBig },
        .{ "abcabc", .{ .work = 5 }, error.PatternTooBig },
        .{ "abcabc", .{ .scratch = 300 }, error.PatternTooBig },
    }) |c| try std.testing.expectError(c[2], regex.compile(gpa, c[0], .{ .limits = c[1] }));
}

test "sets" {
    var re = try regex.compileSet(gpa, &.{ "foo", "ba[rz]", "\\d+$", "^x" }, .{}, null);
    defer re.deinit();
    var s: regex.Scratch = try .init(gpa, &re);
    defer s.deinit();
    var hits: [4]bool = undefined;
    re.matchSet(&s, "a baz foo 7", &hits);
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, false }, &hits);
    try std.testing.expectEqual(regex.Match{ .start = 2, .end = 5, .pattern = 1 }, re.find(&s, "a baz foo 7", .{}));
}

/// Everything once, with an allocator that may fail or be watched.
fn everything(a: std.mem.Allocator, pattern: []const u8, text_: []const u8, o: regex.Options) !void {
    const text = try a.dupe(u8, text_);
    defer a.free(text);
    const p = try a.dupe(u8, pattern);
    defer a.free(p);
    var re = try regex.compile(a, p, o);
    defer re.deinit();
    var s: regex.Scratch = try .init(a, &re);
    defer s.deinit();
    var groups: [4]?Span = undefined;
    var st: regex.Stream = try .init(a, &re, .{ .groups = true });
    defer st.deinit();
    for (text) |*b| {
        try st.push(b[0..1]);
        while (try st.next(&groups)) |_| {}
    }
    st.finish();
    while (try st.next(&groups)) |_| {}
    // A cache that cannot grow must not change the answer.
    var again: regex.Scratch = try .init(std.testing.allocator, &re);
    defer again.deinit();
    var x = re.iterator(&s, text);
    var y = re.iterator(&again, text);
    while (y.next()) |m| try std.testing.expectEqual(m, x.next());
    try std.testing.expectEqual(null, x.next());
    try std.testing.expectEqual(re.isMatch(&again, text), re.isMatch(&s, text));
}

const watched = [_]struct { []const u8, []const u8, regex.Options }{
    .{ "(?i)(foo|ba[rz])+\\b|(\\w)$", "xx foobar Baz foo\nfoob q", .{} },
    .{ "Sherlock Holmes", "a Sherlock Holme Sherlock Holmes", .{} },
    .{ "alpha|beta|gamma|delta|epsilon", "alph bet gamm epsilo xxxxxxxxxxxxxxxxxxxxxx delta", .{} },
    .{ "[xyz]", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaz", .{} },
    .{ "(\\pL+)\\W*(☃|\\b)", "é☃ δδ𝛿 x", .{ .unicode_perl = true, .longest = true } },
    .{ "\\xff[^a]\\C", "ab\xff\xfe\xfd", .{ .bytes = true } },
    .{ "", "é", .{} },
    .{ "\\B", "\xff\xe2\x98", .{ .empty_in_char = true, .unicode_perl = true } },
};

test "when memory runs out" {
    for (watched) |w| {
        // Each allocation in turn is the one that fails.
        var i: usize = 0;
        while (true) : (i += 1) {
            var f: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
            if (everything(f.allocator(), w[0], w[1], w[2])) |_| {
                if (!f.has_induced_failure) break;
            } else |e| try std.testing.expectEqual(error.OutOfMemory, e);
            try std.testing.expectEqual(f.allocated_bytes, f.freed_bytes);
        }
    }
}

test "pages around every buffer that may not be touched" {
    const guard = @import("guard");
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ guard.Place.start, guard.Place.end }) |place| for (watched) |w| {
        try everything(place.allocator(), w[0], w[1], w[2]);
        // Every length of text, so that vectors meet the end in every way.
        var re = try regex.compile(gpa, w[0], w[2]);
        defer re.deinit();
        var s: regex.Scratch = try .init(gpa, &re);
        defer s.deinit();
        for (0..w[1].len + 1) |n| {
            const text = try place.allocator().dupe(u8, w[1][w[1].len - n ..]);
            defer place.allocator().free(text);
            _ = re.find(&s, text, .{});
        }
    };
}

test "prefilters find what a plain search finds" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for ([_][]const u8{
        "abca",      "a",                     "ab|c",     "abc|bca|cab|aab|bbb",       "(?i)abc|cc",
        "aab|b|ca",  "abcabcabcabcabcabcabc", "a[abc]b",  "(?:ab|ba)(?:cc|a)|cbc|bab", "aa|ab|ac|ba|bb|bc|ca|cb",
        "[ab]c[ab]", "(?:abc)+a?",            "abc|abca", "a{3,}|b{4}|c{5}",
    }) |pattern| {
        var w = try check.Ways.init(gpa, &.{pattern}, .{});
        defer w.deinit();
        try std.testing.expect(w.re[0].filter != null);
        w.re[2].filter = null;
        for (0..300) |_| {
            var text: [90]u8 = undefined;
            const n = r.uintLessThan(usize, text.len + 1);
            for (text[0..n]) |*b| b.* = "abcA."[r.uintLessThan(usize, 5)];
            var groups: [1]?Span = undefined;
            _ = try w.captures(text[0..n], .{ .from = r.uintLessThan(usize, n + 1) }, &groups);
        }
    }
}

test "empty matches are between characters" {
    const text = "aaé☃a𝛿𝛿bé";
    var w = try check.Ways.init(gpa, &.{""}, .{});
    defer w.deinit();
    for (&w.re, &w.s) |*re, *s| {
        var it = re.iterator(s, text);
        var chars = (try std.unicode.Utf8View.init(text)).iterator();
        while (true) {
            try std.testing.expectEqual(regex.Match{ .start = chars.i, .end = chars.i }, it.next());
            if (chars.nextCodepointSlice() == null) break;
        }
        try std.testing.expectEqual(null, it.next());
        // A byte that only could begin a character stands alone.
        it = re.iterator(s, "b\xe9é");
        for ([_]usize{ 0, 1, 2, 4 }) |i| try std.testing.expectEqual(i, it.next().?.start);
        try std.testing.expectEqual(null, it.next());
    }
    try w.stream(gpa, text, 1);
}

test "the longest of several patterns" {
    // Those that begin first, of them the longest, of them the first pattern.
    for ([_]struct { [2][]const u8, regex.Match }{
        .{ .{ "b", "ab" }, .{ .start = 0, .end = 2, .pattern = 1 } },
        .{ .{ "ab", "a[b]" }, .{ .start = 0, .end = 2, .pattern = 0 } },
        .{ .{ "a", "ab" }, .{ .start = 0, .end = 2, .pattern = 1 } },
    }) |x| {
        var w = try check.Ways.init(gpa, &x[0], .{ .longest = true });
        defer w.deinit();
        var groups: [1]?Span = undefined;
        try std.testing.expectEqual(x[1], try w.captures("ab", .{}, &groups));
    }
}

test "bytes that are no character are none for any class" {
    // The Unicode Standard, table 3-7: too long, surrogates, too large, cut short.
    for ([_][]const u8{
        "\xc0\x80", "\xc1\xbf", "\xe0\x9f\xbf", "\xed\xa0\x80", "\xed\xbf\xbf", "\xf0\x8f\xbf\xbf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xe2\x98", "\x80", "\xff",
    }) |bad| for ([_][]const u8{ "(?s:.)", "\\PL", "[^a]", "[\\x{80}-\\x{10ffff}]", "\\W", "\\P{Greek}+" }) |pattern| {
        var w = try check.Ways.init(gpa, &.{pattern}, .{});
        defer w.deinit();
        var groups: [1]?Span = undefined;
        try std.testing.expectEqual(null, try w.captures(bad, .{}, &groups));
    };
}

test "a brace with a leading zero is only a brace, as in RE2" {
    for ([_][2][]const u8{ .{ "^a{01}$", "a{01}" }, .{ "^a{0,01}$", "a{0,01}" }, .{ "^a{1,02}b$", "a{1,02}b" } }) |x| {
        var re = try regex.compile(gpa, x[0], .{});
        defer re.deinit();
        var s: regex.Scratch = try .init(gpa, &re);
        defer s.deinit();
        try std.testing.expect(re.isMatch(&s, x[1]));
        try std.testing.expect(!re.isMatch(&s, "a"));
    }
}

test "what is held to the start of the text" {
    // Only speed depends on this: such a pattern is not tried anywhere else.
    for ([_]struct { []const u8, bool }{
        .{ "^a", true },       .{ "a?^b", true },  .{ "(\\Aa|^b)+", true }, .{ "a^b", false },
        .{ "(?:^a)*", false }, .{ "^a|b", false }, .{ "(?m)^a", false },
    }) |x| {
        var re = try regex.compile(gpa, x[0], .{});
        defer re.deinit();
        try std.testing.expectEqual(x[1], re.from_start);
    }
}

test "held to a place, in patterns that are not one-pass" {
    var w = try check.Ways.init(gpa, &.{"(a*)a|(b|bc)c"}, .{});
    defer w.deinit();
    var groups: [3]?Span = undefined;
    try std.testing.expectEqual(null, try w.captures("xa", .{ .anchored = true }, &groups));
    try std.testing.expectEqual(regex.Match{ .start = 1, .end = 3 }, try w.captures("xbcaa", .{ .from = 1, .anchored = true }, &groups));
    try std.testing.expectEqual(null, try w.captures("xxbc", .{ .from = 1, .anchored = true }, &groups));
}

test "a stream keeps no more than it may" {
    for ([_]usize{ 0, 2 << 20 }) |cache| {
        // A match, after which anything may follow that makes it longer.
        var re = try regex.compile(gpa, "a(?:[^z]*z)?", .{ .limits = .{ .cache = cache } });
        defer re.deinit();
        var st: regex.Stream = try .init(gpa, &re, .{ .most = 64 });
        defer st.deinit();
        try st.push("a");
        for (0..20) |i| {
            try st.push("0123456789");
            if (st.next(&.{})) |m| try std.testing.expectEqual(null, m) else |e| {
                try std.testing.expectEqual(error.TooMuchToKeep, e);
                try std.testing.expect(i >= 6);
                break;
            }
            try std.testing.expect(st.text.items.len <= 64 + 10 + 8);
        } else return error.KeptTooMuch;
        // Nothing matched yet: only threads are kept, and no text.
        var other = try regex.compile(gpa, "a[^z]*(z)", .{ .limits = .{ .cache = cache } });
        defer other.deinit();
        var long: regex.Stream = try .init(gpa, &other, .{ .most = 64, .groups = true });
        defer long.deinit();
        try long.push("..a");
        for (0..1000) |_| {
            try std.testing.expectEqual(null, try long.next(&.{}));
            try std.testing.expect(long.text.items.len <= 64 + 10 + 8);
            try long.push("0123456789");
        }
        try long.push("z.....");
        var groups: [2]?Span = undefined;
        try std.testing.expectEqual(regex.Match{ .start = 2, .end = 10004 }, try long.next(&groups));
        try std.testing.expectEqual(Span{ .start = 10003, .end = 10004 }, groups[1].?);
    }
}

test "classes that are not named to the end" {
    var re = try regex.compile(gpa, "[[:alpha][[:b]", .{});
    defer re.deinit();
    var s: regex.Scratch = try .init(gpa, &re);
    defer s.deinit();
    // "[", ":", "a", "l", "p", "h" and then "[", ":", "b".
    try std.testing.expectEqual(regex.Match{ .start = 1, .end = 3 }, re.find(&s, "xl:", .{}));
    try std.testing.expectEqual(null, re.find(&s, "xl", .{}));
}

test "what is looked for first, cut in every place" {
    const text = "Sherlock Holme Professor Moriart Sherlock Holmes, Professor Moriarty";
    for ([_][]const u8{ "Sherlock Holmes", "Sherlock (Holmes)", "Sherlock Holmes|Professor Moriarty", "Sherlock Holmes|ck|art" }) |pattern| {
        var w = try check.Ways.init(gpa, &.{pattern}, .{});
        defer w.deinit();
        for (1..text.len) |size| try w.stream(gpa, text, size);
    }
}
