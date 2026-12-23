//! Patterns of -P and -I: "*", "?", "[a-z]", "[^a-z]", "\" and alternatives with "|".
//! A slash at the end asks for a directory.

const std = @import("std");

pub fn match(p: []const u8, name: []const u8, dir: bool, fold: bool) bool {
    var from: usize = 0;
    var i: usize = 0;
    while (i <= p.len) : (i += 1) {
        if (i < p.len and p[i] == '\\') {
            i += 1;
            continue;
        }
        if (i < p.len and p[i] != '|') continue;
        if (alternative(p[from..@min(i, p.len)], name, dir, fold)) return true;
        from = i + 1;
    }
    return false;
}

fn alternative(p0: []const u8, name: []const u8, dir: bool, fold: bool) bool {
    var p = p0;
    // tree takes nothing, and a set without its end, for anything.
    if (p.len == 0 or !closed(p)) return true;
    if (p.len > 1 and p[p.len - 1] == '/') {
        if (!dir) return false;
        p = p[0 .. p.len - 1];
    }
    var a: usize = 0;
    var b: usize = 0;
    // Where to go on when a later part fails: after the last star, one further on.
    var star: ?usize = null;
    var mark: usize = 0;
    while (true) {
        if (a < p.len and p[a] == '*') {
            a += 1;
            star = a;
            mark = b;
            continue;
        }
        if (b == name.len) {
            if (a == p.len) return true;
            return false;
        }
        if (a < p.len) if (one(p[a..], name[b], fold)) |n| {
            a += n;
            b += 1;
            continue;
        };
        a = star orelse return false;
        mark += 1;
        b = mark;
        if (mark > name.len) return false;
    }
}

fn closed(p: []const u8) bool {
    var i: usize = 0;
    while (i < p.len) : (i += 1) switch (p[i]) {
        '\\' => i += 1,
        '[' => i = end(p, i) orelse return false,
        else => {},
    };
    return true;
}

/// Where the set that starts at `i` ends.
fn end(p: []const u8, open: usize) ?usize {
    var i = open + 1;
    if (i < p.len and p[i] == '^') i += 1;
    if (i < p.len and p[i] == ']') i += 1;
    while (i < p.len) : (i += 1) switch (p[i]) {
        '\\' => i += 1,
        ']' => return i,
        else => {},
    };
    return null;
}

fn low(c: u8, fold: bool) u8 {
    return if (fold) std.ascii.toLower(c) else c;
}

/// Match one element that is no star; returns its length.
fn one(p: []const u8, c0: u8, fold: bool) ?usize {
    const c = low(c0, fold);
    switch (p[0]) {
        '?' => return 1,
        '\\' => return if (p.len > 1 and low(p[1], fold) == c) 2 else null,
        '[' => {
            const e = end(p, 0).?;
            var i: usize = 1;
            const not = p[1] == '^';
            if (not) i = 2;
            var hit = false;
            while (i < e) : (i += 1) {
                if (p[i] == '\\' and i + 1 < e) i += 1;
                const a = low(p[i], fold);
                var z = a;
                if (i + 2 < e and p[i + 1] == '-') {
                    i += 2;
                    if (p[i] == '\\' and i + 1 < e) i += 1;
                    z = low(p[i], fold);
                }
                if (c >= a and c <= z) hit = true;
            }
            return if (hit != not) e + 1 else null;
        },
        else => return if (low(p[0], fold) == c) 1 else null,
    }
}

test "patterns" {
    const Case = struct { []const u8, []const u8, bool, bool };
    // Wanted: what tree 2.2.1 lists with -P.
    for ([_]Case{
        .{ "a*|B", "a.txt", false, true }, .{ "a*|B", "B", false, true },      .{ "a*|B", "b", false, false },
        .{ "a?txt", "a.txt", false, true }, .{ "[a-c]*", "a9", false, true },   .{ "[^a]*", "a9", false, false },
        .{ "[^a]*", "x", false, true },     .{ "x[!.]tar", "x.tar", false, true }, .{ "sub/", "sub", true, true },
        .{ "sub/", "sub", false, false },   .{ "[", "x", false, true },         .{ "\\*", "x", false, false },
        .{ "**", "x", false, true },        .{ "*x*", "a.txt", false, true },   .{ "a\\.txt", "a.txt", false, true },
        .{ "*b*c", "abxbc", false, true },  .{ "*b*c", "abxb", false, false },
    }) |c| try std.testing.expectEqual(c[3], match(c[0], c[1], c[2], false));
    try std.testing.expect(match("A*TXT", "a.txt", false, true));
}
