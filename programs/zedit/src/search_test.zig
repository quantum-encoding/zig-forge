//! Finding forwards and backwards with wrapping, and replacing everything.

const std = @import("std");
const core = @import("core.zig");
const regex = core.regex;
const search = core.search;
const Document = core.Document;

const testing = std.testing;
const gpa = testing.allocator;

fn docOf(s: []const u8) !Document {
    var d = try Document.init(gpa, 11);
    errdefer d.deinit();
    if (s.len > 0) try d.appendLoaded(try gpa.dupe(u8, s));
    d.detectNewline();
    return d;
}

fn expectText(d: *const Document, want: []const u8) !void {
    const got = try d.text.dupeRange(gpa, 0, d.len());
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

fn findFrom(d: *const Document, re: *const regex.Regex, from: u64, dir: search.Direction, budget: u64) !?struct { regex.Match, bool } {
    var f = try search.Finder.init(gpa, re, &d.text, from, dir);
    defer f.deinit();
    while (true) switch (f.run(&d.text, budget)) {
        .found => |m| return .{ m, f.wrapped },
        .none => return null,
        .paused => {},
    };
}

test "next and previous match against a list of all matches, from every place, going round" {
    const s = "foo bar\nfoofoo\r\n\nbaz foo\nx\xFFfoo\n";
    var d = try docOf(s);
    defer d.deinit();
    for ([_][]const u8{ "fo+", "o", "^", "$", "nothing", "x*" }) |pat| {
        var re = try regex.Regex.compile(gpa, pat, .{});
        defer re.deinit();
        var all: std.ArrayListUnmanaged(regex.Match) = .empty;
        defer all.deinit(gpa);
        var it: search.Matches = .{ .re = &re };
        while (try it.next(gpa, &d.text)) |m| try all.append(gpa, m);
        // Places a cursor can be in: character starts outside a CRLF pair, and here not inside
        // a match or right after it, where the next match may be one the list does not have.
        var at: u64 = 0;
        while (at <= s.len) : (at = if (at == s.len) at + 1 else d.right(at)) {
            const inside = for (all.items) |m| {
                if (at > m.start and at <= m.end) break true;
            } else false;
            if (inside) continue;
            errdefer std.debug.print("/{s}/ from {}\n", .{ pat, at });
            var next: ?regex.Match = null;
            var prev: ?regex.Match = null;
            for (all.items) |m| {
                if (next == null and m.start >= at) next = m;
                if (m.start < at) prev = m;
            }
            for ([_]u64{ 1, 1 << 20 }) |budget| {
                const f = try findFrom(&d, &re, at, .forward, budget);
                const b = try findFrom(&d, &re, at, .backward, budget);
                if (all.items.len == 0) {
                    try testing.expect(f == null and b == null);
                    continue;
                }
                try testing.expectEqual(next orelse all.items[0], f.?[0]);
                try testing.expectEqual(next == null, f.?[1]);
                try testing.expectEqual(prev orelse all.items[all.items.len - 1], b.?[0]);
                try testing.expectEqual(prev == null, b.?[1]);
            }
        }
    }
}

test "backwards over many blocks" {
    var s: std.ArrayListUnmanaged(u8) = .empty;
    defer s.deinit(gpa);
    for (0..40_000) |i| try s.print(gpa, "line {d}\n", .{i});
    var d = try docOf(s.items);
    defer d.deinit();
    var re = try regex.Regex.compile(gpa, "^line 1?7$", .{});
    defer re.deinit();
    const want = std.mem.indexOf(u8, s.items, "line 17\n").?;
    const r = (try findFrom(&d, &re, d.len(), .backward, 1000)).?;
    try testing.expectEqual(@as(u64, want), r[0].start);
    try testing.expect(!r[1]);
}

fn replaceAll(d: *Document, pat: []const u8, with: []const u8, budget: u64) !usize {
    var re = try regex.Regex.compile(gpa, pat, .{});
    defer re.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var r = try search.Replacer.init(gpa, &re, try regex.Template.parse(arena.allocator(), with, false, re.groups));
    defer r.deinit();
    while (true) switch (try r.run(d, budget, .at(0))) {
        .working => {},
        .done => |n| return n,
    };
}

test "replace all is one undo step, whatever the slice size" {
    for ([_]u64{ 1, 1 << 20 }) |budget| {
        var d = try docOf("key = value\r\nother=thing\r\nlast");
        defer d.deinit();
        try testing.expectEqual(@as(usize, 2), try replaceAll(&d, "(\\w+) ?= ?(\\w+)", "\\2\\n&", budget));
        try expectText(&d, "value\r\nkey = value\r\nthing\r\nother=thing\r\nlast");
        _ = try d.undo();
        try expectText(&d, "key = value\r\nother=thing\r\nlast");
        try testing.expect(!d.modified());
        try testing.expectEqual(@as(usize, 0), try replaceAll(&d, "nothing", "x", budget));
        try testing.expect(!d.modified());
    }
}

test "sed's own answers for s///g on several lines" {
    // printf 'baaac\nxyz\n\nabab' | sed -E 's/a*/x/g', 's/$/!/', 's/^/> /g', 's/b|$/-/g'
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "a*", "x", "xbxcx\nxxxyxzx\nx\nxbxbx" },
        .{ "$", "!", "baaac!\nxyz!\n!\nabab!" },
        .{ "^", "> ", "> baaac\n> xyz\n> \n> abab" },
        .{ "b|$", "-", "-aaac-\nxyz-\n-\na-a-" },
    };
    for (cases) |c| {
        var d = try docOf("baaac\nxyz\n\nabab");
        defer d.deinit();
        _ = try replaceAll(&d, c[0], c[1], 100);
        try expectText(&d, c[2]);
    }
}

test "a cancelled replace leaves the text as it was" {
    var s: std.ArrayListUnmanaged(u8) = .empty;
    defer s.deinit(gpa);
    for (0..10_000) |_| try s.appendSlice(gpa, "ab");
    var d = try docOf(s.items);
    defer d.deinit();
    var re = try regex.Regex.compile(gpa, "a", .{});
    defer re.deinit();
    var r = try search.Replacer.init(gpa, &re, .{ .parts = &.{.{ .text = "ccc" }} });
    defer r.deinit();
    while (!r.begun) try testing.expect(try r.run(&d, 1 << 20, .at(0)) == .working);
    try testing.expect(d.modified());
    r.cancel(&d);
    try testing.expect(!d.modified());
    try expectText(&d, s.items);
}

test "replacement text: what is refused" {
    const T = regex.Template;
    try testing.expectError(error.NoSuchGroup, T.parse(gpa, "\\2", false, 1));
    try testing.expectError(error.TrailingBackslash, T.parse(gpa, "\\", false, 1));
    try testing.expectError(error.UnknownEscape, T.parse(gpa, "\\q", false, 1));
}
