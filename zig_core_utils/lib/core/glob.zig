//! Shell file name patterns, as fnmatch(3) matches them in the C and C.UTF-8 locales.

const std = @import("std");

pub const Options = struct {
    /// `*` and `?` do not match a slash (FNM_PATHNAME).
    path: bool = false,
    /// A leading dot must be matched by a dot in the pattern (FNM_PERIOD).
    period: bool = false,
    /// Ignore the case of ASCII letters (FNM_CASEFOLD).
    fold: bool = false,
    /// Characters are UTF-8 sequences rather than bytes.
    utf8: bool = false,
};

/// Whether the whole of `s` matches. Takes time proportional to the product of the
/// lengths at worst, so hostile patterns cannot make it run away.
pub fn match(pat: []const u8, s: []const u8, o: Options) bool {
    if (o.period and s.len > 0 and s[0] == '.' and (pat.len == 0 or (pat[0] != '.' and !(pat[0] == '\\' and pat.len > 1 and pat[1] == '.')))) return false;
    var p: usize = 0;
    var i: usize = 0;
    // Where to resume when a later part fails: after the last star, one further on.
    var star: ?usize = null;
    var mark: usize = 0;
    while (true) {
        if (p < pat.len and pat[p] == '*') {
            while (p < pat.len and pat[p] == '*') p += 1;
            star = p;
            mark = i;
            continue;
        }
        if (i == s.len) return p == pat.len or (star != null and star.? == pat.len and p == star.?);
        if (p < pat.len) if (one(pat[p..], s[i..], o)) |r| {
            p += r.pat;
            i += r.str;
            continue;
        };
        const b = star orelse return false;
        if (o.path and s[mark] == '/') return false;
        if (o.period and o.path and mark > 0 and s[mark - 1] == '/' and s[mark] == '.') return false;
        mark += charLen(s[mark..], o);
        i = mark;
        p = b;
    }
}

fn charLen(s: []const u8, o: Options) usize {
    if (!o.utf8 or s[0] < 0x80) return 1;
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return 1;
    if (n > s.len or !std.unicode.utf8ValidateSlice(s[0..n])) return 1;
    return n;
}

const Step = struct { pat: usize, str: usize };

fn low(c: u8, o: Options) u8 {
    return if (o.fold) std.ascii.toLower(c) else c;
}

/// Match one pattern element, not a star, against the first character of `s`.
fn one(pat: []const u8, s: []const u8, o: Options) ?Step {
    switch (pat[0]) {
        '?' => {
            if (o.path and s[0] == '/') return null;
            return .{ .pat = 1, .str = charLen(s, o) };
        },
        '[' => if (class(pat, s, o)) |r| {
            if (o.path and s[0] == '/') return null;
            return if (r.hit) .{ .pat = r.len, .str = charLen(s, o) } else null;
        },
        '\\' => if (pat.len > 1) {
            return if (low(pat[1], o) == low(s[0], o)) .{ .pat = 2, .str = 1 } else null;
        } else return null,
        else => {},
    }
    return if (low(pat[0], o) == low(s[0], o)) .{ .pat = 1, .str = 1 } else null;
}

fn codepoint(s: []const u8, o: Options) struct { v: u32, len: usize } {
    const n = charLen(s, o);
    if (n == 1) return .{ .v = s[0], .len = 1 };
    return .{ .v = std.unicode.utf8Decode(s[0..n]) catch s[0], .len = n };
}

/// Null when the bracket is not closed, so "[" stands for itself.
fn class(pat: []const u8, s: []const u8, o: Options) ?struct { hit: bool, len: usize } {
    const c0 = codepoint(s, o).v;
    var i: usize = 1;
    const neg = i < pat.len and (pat[i] == '!' or pat[i] == '^');
    if (neg) i += 1;
    var hit = false;
    var first = true;
    while (true) : (first = false) {
        if (i >= pat.len) return null;
        if (pat[i] == ']' and !first) return .{ .hit = hit != neg, .len = i + 1 };
        if (pat[i] == '[' and i + 1 < pat.len and pat[i + 1] == ':') {
            const e = std.mem.indexOfPos(u8, pat, i + 2, ":]") orelse return null;
            if (c0 < 128 and inClass(pat[i + 2 .. e], @intCast(c0), o.fold)) hit = true;
            i = e + 2;
            continue;
        }
        if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
        const lo = codepoint(pat[i..], o);
        i += lo.len;
        var hi = lo.v;
        if (i + 1 < pat.len and pat[i] == '-' and pat[i + 1] != ']') {
            i += 1;
            if (pat[i] == '\\' and i + 1 < pat.len) i += 1;
            const x = codepoint(pat[i..], o);
            hi = x.v;
            i += x.len;
        }
        if (c0 >= lo.v and c0 <= hi) hit = true;
        if (o.fold and c0 < 128) for ([_]u8{ std.ascii.toLower(@intCast(c0)), std.ascii.toUpper(@intCast(c0)) }) |c| {
            if (c >= lo.v and c <= hi) hit = true;
        };
    }
}

fn inClass(name: []const u8, c: u8, fold: bool) bool {
    const eq = std.mem.eql;
    const A = std.ascii;
    if (eq(u8, name, "alpha")) return A.isAlphabetic(c);
    if (eq(u8, name, "digit")) return A.isDigit(c);
    if (eq(u8, name, "alnum")) return A.isAlphanumeric(c);
    if (eq(u8, name, "upper")) return A.isUpper(c) or (fold and A.isLower(c));
    if (eq(u8, name, "lower")) return A.isLower(c) or (fold and A.isUpper(c));
    if (eq(u8, name, "space")) return A.isWhitespace(c);
    if (eq(u8, name, "blank")) return c == ' ' or c == '\t';
    if (eq(u8, name, "punct")) return A.isPrint(c) and c != ' ' and !A.isAlphanumeric(c);
    if (eq(u8, name, "print")) return A.isPrint(c);
    if (eq(u8, name, "graph")) return A.isPrint(c) and c != ' ';
    if (eq(u8, name, "cntrl")) return A.isControl(c);
    if (eq(u8, name, "xdigit")) return A.isHex(c);
    return false;
}

test "patterns" {
    const T = struct { []const u8, []const u8, bool, Options };
    // POSIX.1-2017 2.13 and the glibc fnmatch manual.
    for ([_]T{
        .{ "*.txt", "a.txt", true, .{} },        .{ "*.txt", "a.txt2", false, .{} },
        .{ "*", "", true, .{} },                 .{ "?", "", false, .{} },
        .{ "a*b*c", "aXbYbZc", true, .{} },      .{ "a*b*c", "aXbYbZ", false, .{} },
        .{ "[ab].*", "a.x", true, .{} },         .{ "[!ab]*", "a", false, .{} },
        .{ "[]a]", "]", true, .{} },             .{ "[a-c]", "b", true, .{} },
        .{ "[", "[", true, .{} },                .{ "[a", "[a", true, .{} },
        .{ "\\*", "*", true, .{} },              .{ "\\*", "x", false, .{} },
        .{ "*", ".hid", true, .{} },             .{ "*", ".hid", false, .{ .period = true } },
        .{ ".*", ".hid", true, .{ .period = true } },
        .{ "*", "a/b", true, .{} },              .{ "*", "a/b", false, .{ .path = true } },
        .{ "a/*", "a/b", true, .{ .path = true } },
        .{ "*.TXT", "a.txt", true, .{ .fold = true } },
        .{ "[[:digit:]]x", "5x", true, .{} },    .{ "[[:upper:]]", "a", true, .{ .fold = true } },
        .{ "h?llo", "h\xc3\xa9llo", true, .{ .utf8 = true } },
        .{ "h?llo", "h\xc3\xa9llo", false, .{} },
        .{ "h[\xc3\xa0-\xc3\xaf]", "h\xc3\xa9", true, .{ .utf8 = true } },
    }) |t| {
        errdefer std.debug.print("{s} {s}\n", .{ t[0], t[1] });
        try std.testing.expectEqual(t[2], match(t[0], t[1], t[3]));
    }
    // A pattern that makes backtracking matchers take exponential time.
    try std.testing.expect(!match("a*a*a*a*a*a*a*a*a*a*a*a*b", "a" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .{}));
}
