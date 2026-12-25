//! For tests: asks every engine the same question.

const std = @import("std");
pub const regex = @import("root.zig");
const Regex = regex.Regex;
const Span = regex.Span;

pub const Ways = struct {
    /// With the caches as they are by default, with caches too small to be of use, and
    /// with threads only.
    re: [3]Regex,
    s: [3]regex.Scratch,

    pub const caches = [3]usize{ 2 << 20, 3000, 0 };

    pub fn init(gpa: std.mem.Allocator, patterns: []const []const u8, options: regex.Options) !Ways {
        var w: Ways = undefined;
        w.re[0] = try regex.compileSet(gpa, patterns, options, null);
        errdefer w.re[0].deinit();
        var n: usize = 0;
        errdefer for (w.s[0..n]) |*s| s.deinit();
        // The program is the same, only what is searched with differs.
        for (caches, &w.re, &w.s) |c, *re, *s| {
            re.* = w.re[0];
            re.options.limits.cache = c;
            s.* = try .init(gpa, re);
            n += 1;
        }
        return w;
    }

    pub fn deinit(w: *Ways) void {
        for (&w.s) |*s| s.deinit();
        w.re[0].deinit();
    }

    /// The first match with its groups, after making sure that all agree on it. `groups`
    /// must have room for all groups.
    pub fn captures(w: *Ways, text: []const u8, in: regex.Input, groups: []?Span) !?regex.Match {
        var first: ?regex.Match = undefined;
        var room: [64]?Span = undefined;
        for (&w.re, &w.s, 0..) |*re, *s, i| {
            const mine = if (i == 0) groups else room[0..groups.len];
            const m = re.captures(s, text, in, mine);
            if (i == 0) first = m;
            try std.testing.expectEqual(first, m);
            try std.testing.expectEqual(m, re.find(s, text, in));
            if (m != null) for (groups, mine) |a, b| try std.testing.expectEqual(a, b);
            if (in.from == 0 and in.to == null and !in.anchored) try std.testing.expectEqual(m != null, re.isMatch(s, text));
        }
        return first;
    }

    /// The text in pieces of `size` bytes has to give what an iterator gives.
    pub fn stream(w: *Ways, gpa: std.mem.Allocator, text: []const u8, size: usize) !void {
        return w.streamKeeping(gpa, text, size, 1 << 20);
    }

    /// The same with little room, which may fail but must not give another answer.
    pub fn streamKeeping(w: *Ways, gpa: std.mem.Allocator, text: []const u8, size: usize, most: usize) !void {
        for (&w.re) |*re| try w.streamWith(gpa, re, text, size, most);
    }

    fn streamWith(w: *Ways, gpa: std.mem.Allocator, re: *const Regex, text: []const u8, size: usize, most: usize) !void {
        var it = w.re[0].iterator(&w.s[0], text);
        var st: regex.Stream = try .init(gpa, re, .{ .groups = true, .most = most });
        defer st.deinit();
        var a: [32]?Span = undefined;
        var b: [32]?Span = undefined;
        var at: usize = 0;
        while (true) {
            while (st.next(&b) catch |e| return if (most < 1 << 20) {} else e) |m| {
                try std.testing.expectEqual(it.nextCaptures(&a), m);
                for (a, b) |x, y| try std.testing.expectEqual(x, y);
            }
            if (at == text.len) {
                if (st.ended) break;
                st.finish();
                continue;
            }
            const n = @min(size, text.len - at);
            try st.push(text[at..][0..n]);
            at += n;
        }
        try std.testing.expectEqual(null, it.next());
    }
};

/// Tests as RE2 writes them: strings, patterns, and four answers for each pair.
pub const Re2 = struct {
    gpa: std.mem.Allocator,
    lines: std.mem.SplitIterator(u8, .scalar),
    number: usize = 0,
    cases: usize = 0,
    patterns: usize = 0,

    /// Runs one pattern in `of`, those whose number leaves `part`.
    pub fn run(r: *Re2, part: usize, of: usize) !void {
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        var strings: std.ArrayList([]const u8) = .empty;
        var in_strings = false;
        var ways: ?[4]Ways = null;
        defer if (ways) |*w| for (w) |*x| x.deinit();
        var pattern: []const u8 = "";
        var next: usize = 0;
        while (r.lines.next()) |line| {
            r.number += 1;
            if (line.len == 0 or line[0] == '#' or std.ascii.isUpper(line[0])) continue;
            if (std.mem.eql(u8, line, "strings")) {
                strings.clearRetainingCapacity();
                _ = arena.reset(.retain_capacity);
                strings = .empty;
                in_strings = true;
                continue;
            }
            if (std.mem.eql(u8, line, "regexps")) {
                in_strings = false;
                next = strings.items.len;
                continue;
            }
            if (line[0] == '"') {
                if (in_strings) {
                    try strings.append(arena.allocator(), try unquote(arena.allocator(), line));
                    continue;
                }
                if (next != strings.items.len) return error.OutOfStep;
                next = 0;
                r.patterns += 1;
                if (ways) |*w| for (w) |*x| x.deinit();
                ways = null;
                if (r.patterns % of != part) continue;
                pattern = try unquote(arena.allocator(), line);
                const full = try std.fmt.allocPrint(arena.allocator(), "\\A(?:{s})\\z", .{pattern});
                var w: [4]Ways = undefined;
                var n: usize = 0;
                errdefer for (w[0..n]) |*x| x.deinit();
                // Empty matches in the middle of characters are what RE2 has, for \B.
                while (n < 4) : (n += 1) w[n] = Ways.init(r.gpa, &.{if (n % 2 == 0) full else pattern}, .{ .longest = n >= 2, .empty_in_char = true }) catch |e| {
                    std.debug.print("line {d}: \"{s}\": {t}\n", .{ r.number, pattern, e });
                    return e;
                };
                ways = w;
                continue;
            }
            if (next >= strings.items.len) return error.OutOfStep;
            const text = strings.items[next];
            next += 1;
            const w = if (ways) |*w| w else continue;
            r.cases += 1;
            var answers = std.mem.splitScalar(u8, line, ';');
            for (w, 0..) |*x, k| {
                const want = answers.next() orelse return error.OutOfStep;
                errdefer std.debug.print("line {d}, answer {d}: \"{s}\" in \"{f}\": want {s}\n", .{ r.number, k, pattern, std.zig.fmtString(text), want });
                var got: [32]?Span = undefined;
                const groups = got[0..x.re[0].groupCount(0)];
                const m = try x.captures(text, .{}, groups);
                if (std.mem.eql(u8, want, "-")) {
                    try std.testing.expectEqual(null, m);
                    continue;
                }
                if (m == null) return error.NoMatch;
                var pairs = std.mem.splitScalar(u8, want, ' ');
                for (groups) |g| try std.testing.expectEqual(try span(pairs.next() orelse return error.FewerGroups), g);
                if (pairs.next() != null) return error.MoreGroups;
            }
        }
    }

    fn span(s: []const u8) !?Span {
        if (std.mem.eql(u8, s, "-")) return null;
        const dash = std.mem.indexOfScalar(u8, s, '-') orelse return error.OutOfStep;
        return .{ .start = try std.fmt.parseInt(usize, s[0..dash], 10), .end = try std.fmt.parseInt(usize, s[dash + 1 ..], 10) };
    }
};

/// What a string in double quotes, with C's escapes, stands for.
pub fn unquote(a: std.mem.Allocator, line: []const u8) ![]const u8 {
    const s = line[1 .. line.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\') {
            try out.append(a, s[i]);
            continue;
        }
        i += 1;
        switch (s[i]) {
            'n' => try out.append(a, '\n'),
            'r' => try out.append(a, '\r'),
            't' => try out.append(a, '\t'),
            'x' => {
                try out.append(a, try std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16));
                i += 2;
            },
            '0'...'3' => {
                try out.append(a, try std.fmt.parseInt(u8, s[i..][0..3], 8));
                i += 2;
            },
            '"', '\\' => |c| try out.append(a, c),
            else => return error.UnknownEscape,
        }
    }
    return out.items;
}
