//! Pattern matching (POSIX.1-2024 2.14): `*`, `?`, bracket expressions with classes, and
//! backslash as the quoting character. Matching is by a set of positions in the pattern, so
//! no pattern takes exponential time.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Bracket = struct { negate: bool, body: []const u8 };

const Token = union(enum) {
    any_string,
    any_char,
    char: u21,
    /// The text between the brackets.
    set: Bracket,
};

/// Whether an unquoted character makes this a pattern at all.
pub fn hasMagic(p: []const u8) bool {
    var i: usize = 0;
    while (i < p.len) : (i += 1) switch (p[i]) {
        '\\' => i += 1,
        '*', '?' => return true,
        '[' => if (bracketEnd(p, i) != null) return true,
        else => {},
    };
    return false;
}

/// Text that matches itself.
pub fn quote(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '*', '?', '[', ']', '\\', '-', '!', '^', ':', '.', '=' => try out.append(a, '\\'),
            else => {},
        }
        try out.append(a, c);
    }
}

/// Remove the backslashes `quote` put in, and any other.
pub fn unquote(a: Allocator, p: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, p.len);
    var i: usize = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '\\' and i + 1 < p.len) i += 1;
        out.appendAssumeCapacity(p[i]);
    }
    return out.items;
}

const Char = struct { cp: u21, len: usize };

/// The character at the front. A byte that is no valid UTF-8 is a character by itself, of a
/// value no real one has.
pub fn decode(s: []const u8, utf8: bool) Char {
    const c = s[0];
    if (!utf8 or c < 0x80) return .{ .cp = c, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(c) catch return .{ .cp = @as(u21, 0x110000) + c, .len = 1 };
    if (n > s.len) return .{ .cp = @as(u21, 0x110000) + c, .len = 1 };
    const cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .cp = @as(u21, 0x110000) + c, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// The character at the back.
fn decodeLast(s: []const u8, utf8: bool) Char {
    const c = s[s.len - 1];
    if (!utf8 or c < 0x80) return .{ .cp = c, .len = 1 };
    var n: usize = 1;
    while (n < 4 and n < s.len and s[s.len - n] & 0xC0 == 0x80) n += 1;
    const d = decode(s[s.len - n ..], true);
    if (d.len == n) return d;
    return .{ .cp = @as(u21, 0x110000) + c, .len = 1 };
}

/// Index of the `]` that ends the bracket expression at `i`, or null if it is a plain `[`.
fn bracketEnd(p: []const u8, i: usize) ?usize {
    var j = i + 1;
    if (j < p.len and (p[j] == '!' or p[j] == '^')) j += 1;
    var first = true;
    while (j < p.len) {
        switch (p[j]) {
            ']' => if (!first) return j,
            '\\' => {
                j += 1;
                if (j >= p.len) return null;
            },
            '[' => if (j + 1 < p.len and (p[j + 1] == ':' or p[j + 1] == '.' or p[j + 1] == '=')) {
                if (std.mem.indexOfPos(u8, p, j + 2, &.{ p[j + 1], ']' })) |e| j = e + 1;
            },
            else => {},
        }
        j += 1;
        first = false;
    }
    return null;
}

fn inClass(name: []const u8, cp: u21) bool {
    if (cp > 0x7F) return false;
    const c: u8 = @intCast(cp);
    const Class = enum { alnum, alpha, blank, cntrl, digit, graph, lower, print, punct, space, upper, xdigit };
    return switch (std.meta.stringToEnum(Class, name) orelse return false) {
        .alnum => std.ascii.isAlphanumeric(c),
        .alpha => std.ascii.isAlphabetic(c),
        .blank => c == ' ' or c == '\t',
        .cntrl => std.ascii.isControl(c),
        .digit => std.ascii.isDigit(c),
        .graph => c > 0x20 and c < 0x7F,
        .lower => std.ascii.isLower(c),
        .print => c >= 0x20 and c < 0x7F,
        .punct => c > 0x20 and c < 0x7F and !std.ascii.isAlphanumeric(c),
        .space => std.ascii.isWhitespace(c),
        .upper => std.ascii.isUpper(c),
        .xdigit => std.ascii.isHex(c),
    };
}

const Element = struct { cp: ?u21, len: usize };

/// One member of a bracket expression that is no class: x, \x, [.x.] or [=x=].
fn element(b: []const u8, utf8: bool) Element {
    if (b[0] == '\\' and b.len > 1) {
        const d = decode(b[1..], utf8);
        return .{ .cp = d.cp, .len = 1 + d.len };
    }
    if (b[0] == '[' and b.len > 1 and (b[1] == '.' or b[1] == '=')) {
        if (std.mem.indexOfPos(u8, b, 2, &.{ b[1], ']' })) |e| {
            const s = b[2..e];
            if (s.len == 0) return .{ .cp = null, .len = e + 2 };
            const d = decode(s, utf8);
            return .{ .cp = if (d.len == s.len) d.cp else null, .len = e + 2 };
        }
    }
    const d = decode(b, utf8);
    return .{ .cp = d.cp, .len = d.len };
}

fn inBracket(x: Bracket, cp: u21, utf8: bool) bool {
    const b = x.body;
    var i: usize = 0;
    var hit = false;
    while (i < b.len) {
        if (b[i] == '[' and i + 1 < b.len and b[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, b, i + 2, ":]")) |e| {
                if (inClass(b[i + 2 .. e], cp)) hit = true;
                i = e + 2;
                continue;
            }
        }
        const lo = element(b[i..], utf8);
        i += lo.len;
        if (i + 1 < b.len and b[i] == '-') {
            const hi = element(b[i + 1 ..], utf8);
            i += 1 + hi.len;
            if (lo.cp != null and hi.cp != null and lo.cp.? <= cp and cp <= hi.cp.?) hit = true;
        } else if (lo.cp == cp) hit = true;
    }
    return hit != x.negate;
}

pub const Pattern = struct {
    tokens: []Token,
    utf8: bool,

    pub fn compile(a: Allocator, p: []const u8, utf8: bool) !Pattern {
        var t: std.ArrayList(Token) = .empty;
        var i: usize = 0;
        while (i < p.len) switch (p[i]) {
            '*' => {
                if (t.items.len == 0 or t.items[t.items.len - 1] != .any_string) try t.append(a, .any_string);
                i += 1;
            },
            '?' => {
                try t.append(a, .any_char);
                i += 1;
            },
            '[' => if (bracketEnd(p, i)) |e| {
                const negate = p[i + 1] == '!' or p[i + 1] == '^';
                try t.append(a, .{ .set = .{ .negate = negate, .body = p[i + 1 + @intFromBool(negate) .. e] } });
                i = e + 1;
            } else {
                try t.append(a, .{ .char = '[' });
                i += 1;
            },
            else => {
                if (p[i] == '\\' and i + 1 < p.len) i += 1;
                const d = decode(p[i..], utf8);
                try t.append(a, .{ .char = d.cp });
                i += d.len;
            },
        };
        return .{ .tokens = t.items, .utf8 = utf8 };
    }

    fn accepts(p: Pattern, t: Token, cp: u21) bool {
        return switch (t) {
            .any_string => unreachable,
            .any_char => true,
            .char => |c| c == cp,
            .set => |s| inBracket(s, cp, p.utf8),
        };
    }

    /// Whether all of `s` matches.
    pub fn matches(p: Pattern, s: []const u8) bool {
        // Going back to the last `*` alone is enough.
        var i: usize = 0;
        var t: usize = 0;
        var star: ?usize = null;
        var resume_at: usize = 0;
        while (i < s.len) {
            if (t < p.tokens.len) {
                if (p.tokens[t] == .any_string) {
                    star = t;
                    t += 1;
                    resume_at = i;
                    continue;
                }
                const d = decode(s[i..], p.utf8);
                if (p.accepts(p.tokens[t], d.cp)) {
                    t += 1;
                    i += d.len;
                    continue;
                }
            }
            const x = star orelse return false;
            resume_at += decode(s[resume_at..], p.utf8).len;
            i = resume_at;
            t = x + 1;
        }
        while (t < p.tokens.len and p.tokens[t] == .any_string) t += 1;
        return t == p.tokens.len;
    }

    /// Length of the shortest or longest part that matches at the front, or at the back.
    pub fn trim(p: Pattern, a: Allocator, s: []const u8, back: bool, longest: bool) !?usize {
        const n = p.tokens.len;
        // Places in the pattern where the match may be, seen from the end it starts at.
        var now = try a.alloc(bool, n + 1);
        var then = try a.alloc(bool, n + 1);
        @memset(now, false);
        now[0] = true;
        var used: usize = 0;
        var found: ?usize = null;
        while (true) {
            var alive = false;
            for (0..n + 1) |i| if (now[i]) {
                alive = true;
                if (i < n and p.at(i, back) == .any_string) now[i + 1] = true;
            };
            if (now[n]) {
                found = used;
                if (!longest) return found;
            }
            if (!alive or used == s.len) return found;
            const d = if (back) decodeLast(s[0 .. s.len - used], p.utf8) else decode(s[used..], p.utf8);
            used += d.len;
            @memset(then, false);
            for (0..n) |i| if (now[i]) {
                const t = p.at(i, back);
                if (t == .any_string) then[i] = true else if (p.accepts(t, d.cp)) then[i + 1] = true;
            };
            std.mem.swap([]bool, &now, &then);
        }
    }

    fn at(p: Pattern, i: usize, back: bool) Token {
        return p.tokens[if (back) p.tokens.len - 1 - i else i];
    }
};
