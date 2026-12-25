//! Words, paths and `%` patterns.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const List = std.ArrayList(u8);

pub fn decimal(buf: *[20]u8, n: u64) []const u8 {
    return buf[0..std.fmt.printInt(buf, n, 10, .lower, .{})];
}

pub fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t';
}
pub fn isSpace(b: u8) bool {
    return b == ' ' or (b >= '\t' and b <= '\r');
}
pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn trim(s: []const u8) []const u8 {
    return trimRight(trimLeft(s));
}
pub fn trimLeft(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and isSpace(s[i])) i += 1;
    return s[i..];
}
pub fn trimRight(s: []const u8) []const u8 {
    var n = s.len;
    while (n > 0 and isSpace(s[n - 1])) n -= 1;
    return s[0..n];
}

pub const Words = struct {
    s: []const u8,
    i: usize = 0,

    pub fn init(s: []const u8) Words {
        return .{ .s = s };
    }
    pub fn next(w: *Words) ?[]const u8 {
        while (w.i < w.s.len and isSpace(w.s[w.i])) w.i += 1;
        if (w.i == w.s.len) return null;
        const from = w.i;
        while (w.i < w.s.len and !isSpace(w.s[w.i])) w.i += 1;
        return w.s[from..w.i];
    }
    pub fn rest(w: *Words) []const u8 {
        return trimLeft(w.s[w.i..]);
    }
};

/// Puts one space between the words it is given.
pub const Joiner = struct {
    out: *List,
    gpa: Allocator,
    any: bool = false,

    pub fn word(j: *Joiner, parts: []const []const u8) Allocator.Error!void {
        if (j.any) try j.out.append(j.gpa, ' ');
        j.any = true;
        for (parts) |p| try j.out.appendSlice(j.gpa, p);
    }
};

/// Text with at most one `%` that stands for a stem. `\%` is a plain percent sign, and
/// backslashes before a `%` quote each other; elsewhere a backslash is itself.
pub const Pattern = struct {
    prefix: []const u8,
    suffix: []const u8 = "",
    wild: bool = false,

    /// Allocates only when there is a quoted percent sign.
    pub fn parse(a: Allocator, s: []const u8) Allocator.Error!Pattern {
        const first = std.mem.indexOfScalar(u8, s, '%') orelse return .{ .prefix = s };
        if (first == 0 or s[first - 1] != '\\')
            return .{ .prefix = s[0..first], .suffix = s[first + 1 ..], .wild = true };
        var out: List = .empty;
        errdefer out.deinit(a);
        var from: usize = 0;
        var i = first;
        while (true) {
            var b = i;
            while (b > from and s[b - 1] == '\\') b -= 1;
            const n = i - b;
            try out.appendSlice(a, s[from .. b + n / 2]);
            if (n % 2 == 0) return .{ .prefix = try out.toOwnedSlice(a), .suffix = s[i + 1 ..], .wild = true };
            try out.append(a, '%');
            from = i + 1;
            i = std.mem.indexOfScalarPos(u8, s, from, '%') orelse {
                try out.appendSlice(a, s[from..]);
                return .{ .prefix = try out.toOwnedSlice(a) };
            };
        }
    }

    pub fn match(p: Pattern, s: []const u8) ?[]const u8 {
        if (!p.wild) return if (eql(p.prefix, s)) s else null;
        if (s.len < p.prefix.len + p.suffix.len) return null;
        if (!std.mem.startsWith(u8, s, p.prefix) or !std.mem.endsWith(u8, s, p.suffix)) return null;
        return s[p.prefix.len .. s.len - p.suffix.len];
    }
    pub fn len(p: Pattern) usize {
        return p.prefix.len + p.suffix.len + @intFromBool(p.wild);
    }
};

/// Every word of `s` that matches `from`, written as `to`; the others as they are.
pub fn patsubst(gpa: Allocator, tmp: Allocator, out: *List, s: []const u8, from: []const u8, to: []const u8) Allocator.Error!void {
    const p = try Pattern.parse(tmp, from);
    if (!p.wild) return replaceWords(gpa, out, s, p.prefix, to);
    const r: Pattern = try .parse(tmp, to);
    var j: Joiner = .{ .out = out, .gpa = gpa };
    var it: Words = .init(s);
    while (it.next()) |w| {
        const stem = p.match(w) orelse {
            try j.word(&.{w});
            continue;
        };
        if (r.wild) try j.word(&.{ r.prefix, stem, r.suffix }) else try j.word(&.{r.prefix});
    }
}

/// `from` between blanks becomes `to`; the blanks stay as they are.
fn replaceWords(gpa: Allocator, out: *List, s: []const u8, from: []const u8, to: []const u8) Allocator.Error!void {
    var at: usize = 0;
    while (true) {
        const i = if (from.len == 0) s.len else std.mem.indexOfPos(u8, s, at, from) orelse return out.appendSlice(gpa, s[at..]);
        const end = i + from.len;
        const whole = (i == 0 or isSpace(s[i - 1])) and (end == s.len or isSpace(s[end]));
        try out.appendSlice(gpa, s[at..i]);
        try out.appendSlice(gpa, if (whole) to else from);
        if (end == s.len) return;
        at = end;
    }
}

/// With the slash; "" when there is none.
pub fn dirPart(s: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, s, '/') orelse return "";
    return s[0 .. i + 1];
}
pub fn filePart(s: []const u8) []const u8 {
    return s[dirPart(s).len..];
}
/// With the dot; "" when there is none.
pub fn suffixPart(s: []const u8) []const u8 {
    const f = filePart(s);
    const i = std.mem.lastIndexOfScalar(u8, f, '.') orelse return "";
    return f[i..];
}

/// A backslash-newline, the blanks around it and further ones become one space. Backslashes
/// before it quote each other. POSIX keeps the blanks in front.
pub fn collapse(line: []u8, posix: bool) []u8 {
    var i = std.mem.indexOfScalar(u8, line, '\n') orelse return line;
    var out: usize = 0;
    var from: usize = 0;
    while (true) {
        var b = i;
        while (b > from and line[b - 1] == '\\') b -= 1;
        const n = i - b;
        const keep = b + n / 2 - from;
        std.mem.copyForwards(u8, line[out..], line[from..][0..keep]);
        out += keep;
        from = i + 1;
        if (n % 2 == 1) {
            while (from < line.len and isBlank(line[from])) from += 1;
            if (!posix) while (out > 0 and isBlank(line[out - 1])) {
                out -= 1;
            };
            line[out] = ' ';
        } else line[out] = '\n';
        out += 1;
        i = std.mem.indexOfScalarPos(u8, line, from, '\n') orelse break;
    }
    const tail = line.len - from;
    std.mem.copyForwards(u8, line[out..], line[from..]);
    return line[0 .. out + tail];
}

/// Takes the backslash from each `\c`, for the bytes of `set`; `\\c` is a backslash and c.
/// Returns the index of the first c without a backslash, at which the unquoting ends.
pub fn unquoteUntil(line: *[]u8, start: usize, set: []const u8) ?usize {
    var i = start;
    while (i < line.len) : (i += 1) {
        if (std.mem.indexOfScalar(u8, set, line.*[i]) == null) continue;
        var b = i;
        while (b > start and line.*[b - 1] == '\\') b -= 1;
        const n = i - b;
        if (n == 0) return i;
        const drop = n / 2 + n % 2;
        std.mem.copyForwards(u8, line.*[b..], line.*[b + drop ..]);
        line.* = line.*[0 .. line.len - drop];
        i -= drop;
        if (n % 2 == 0) return i;
    }
    return null;
}

/// How make writes a word of MAKEFLAGS, and reads it back.
pub fn quoteFlag(gpa: Allocator, out: *List, s: []const u8) Allocator.Error!void {
    for (s) |b| {
        if (b == '$') try out.append(gpa, '$');
        if (b == '\\' or isBlank(b)) try out.append(gpa, '\\');
        try out.append(gpa, b);
    }
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test Pattern {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try Pattern.parse(a, "a%.c");
    try std.testing.expectEqualStrings("xx", p.match("axx.c").?);
    try std.testing.expectEqual(null, p.match("a.b"));
    // From the manual, 4.4: the\%weird\\%pattern\\ is `the%weird\`, a stem and `pattern\\`.
    const q = try Pattern.parse(a, "the\\%weird\\\\%pattern\\\\");
    try std.testing.expectEqualStrings("the%weird\\", q.prefix);
    try std.testing.expectEqualStrings("pattern\\\\", q.suffix);
}

test collapse {
    var a = "x \\\n   y\\\\\nz".*;
    try std.testing.expectEqualStrings("x y\\\nz", collapse(&a, false));
    var b = "x \\\n   y".*;
    try std.testing.expectEqualStrings("x  y", collapse(&b, true));
}
