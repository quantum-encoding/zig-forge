//! Values with parameters: Content-Type (RFC 2045 section 5.1), Content-Disposition (RFC 2183),
//! and the continuations and charsets of RFC 2231.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const header = @import("header.zig");
const charset = @import("charset.zig");
const codec = @import("codec.zig");
const Lexer = header.Lexer;

pub const max_params = 128;

pub const Param = struct {
    /// Lower case.
    name: []const u8,
    /// UTF-8, without control characters but the tab.
    value: []const u8,
};

pub const Value = struct {
    /// `text/plain` or `attachment`, in lower case.
    main: []const u8,
    params: []const Param = &.{},
    /// Some parameter could not be read, or came twice (the first one counts).
    damaged: bool = false,

    pub fn get(v: Value, name: []const u8) ?[]const u8 {
        for (v.params) |p| if (std.mem.eql(u8, p.name, name)) return p.value;
        return null;
    }

    /// The part before the slash.
    pub fn major(v: Value) []const u8 {
        return v.main[0 .. std.mem.indexOfScalar(u8, v.main, '/') orelse v.main.len];
    }

    /// The part behind the slash.
    pub fn minor(v: Value) []const u8 {
        return v.main[@min(v.major().len + 1, v.main.len)..];
    }
};

const Raw = struct {
    /// Lower case, without the asterisks.
    name: []const u8,
    /// The number of a continuation.
    section: ?u8,
    /// Percent-encoded.
    extended: bool,
    value: []const u8,
};

pub const Form = enum { media_type, token };

/// Null if the main value itself is not in the grammar. Parameters are read as far as they
/// make sense. Use an arena.
pub fn parse(a: Allocator, value: []const u8, form: Form) Allocator.Error!?Value {
    var l: Lexer = .{ .s = try header.unfold(a, value) };
    const main = mainValue(a, &l, form) catch |e| switch (e) {
        error.Syntax => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    var raw: std.ArrayList(Raw) = .empty;
    var damaged = false;
    while (true) {
        const more = parameter(a, &l, &raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {
                damaged = true;
                // Go on behind the next semicolon.
                l.i = std.mem.indexOfScalarPos(u8, l.s, @min(l.i, l.s.len), ';') orelse break;
                continue;
            },
        };
        if (!more) break;
        if (raw.items.len == max_params) {
            damaged = damaged or l.peek() != null;
            break;
        }
    }
    var out: std.ArrayList(Param) = .empty;
    for (raw.items) |r| {
        const done = for (out.items) |o| {
            if (std.mem.eql(u8, o.name, r.name)) break true;
        } else false;
        if (done) continue;
        if (try combine(a, raw.items, r.name, &damaged)) |v| try out.append(a, .{ .name = r.name, .value = v });
    }
    return .{ .main = main, .params = out.items, .damaged = damaged };
}

fn mainValue(a: Allocator, l: *Lexer, form: Form) (Lexer.Error || Allocator.Error)![]const u8 {
    try l.skip();
    const first = try l.run(text.isToken);
    try l.skip();
    var second: []const u8 = "";
    if (form == .media_type) {
        if (!l.take('/')) return error.Syntax;
        try l.skip();
        second = try l.run(text.isToken);
        try l.skip();
    }
    if (l.peek() != null and l.peek() != ';') return error.Syntax;
    const all = if (form == .media_type) try std.mem.concat(a, u8, &.{ first, "/", second }) else first;
    return std.ascii.allocLowerString(a, all);
}

/// One `; name=value`. False at the end.
fn parameter(a: Allocator, l: *Lexer, out: *std.ArrayList(Raw)) (Lexer.Error || Allocator.Error)!bool {
    try l.skip();
    if (l.peek() == null) return false;
    if (!l.take(';')) return error.Syntax;
    try l.skip();
    if (l.peek() == null) return false;
    if (l.peek() == ';') return true;
    const full = try std.ascii.allocLowerString(a, try l.run(text.isToken));
    try l.skip();
    if (!l.take('=')) return error.Syntax;
    try l.skip();
    var value: text.List = .empty;
    if (l.peek() == '"') {
        try l.quoted(a, &value);
    } else {
        // Common senders leave the quotes out around spaces, slashes and brackets. So everything
        // up to the semicolon counts, or up to a comment.
        const start = l.i;
        while (l.peek()) |c| : (l.i += 1) {
            if (c == ';' or c == '"') break;
            if (c == '(' and l.i > start and text.isWsp(l.s[l.i - 1])) break;
        }
        const v = text.trim(l.s[start..l.i]);
        if (v.len == 0) return error.Syntax;
        try value.appendSlice(a, v);
    }
    var name = full;
    const extended = name.len > 1 and name[name.len - 1] == '*';
    if (extended) name = name[0 .. name.len - 1];
    var section: ?u8 = null;
    if (std.mem.lastIndexOfScalar(u8, name, '*')) |star| if (star != 0) {
        if (sectionNumber(name[star + 1 ..])) |n| {
            section = n;
            name = name[0..star];
        }
    };
    try out.append(a, .{ .name = name, .section = section, .extended = extended, .value = value.items });
    return true;
}

fn sectionNumber(s: []const u8) ?u8 {
    if (s.len == 0 or s.len > 3 or s.len > 1 and s[0] == '0') return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u8, s, 10) catch null;
}

/// The value of a parameter from all its pieces. An extended value counts before a plain one of
/// the same name, which is there for old readers. Null if section 0 is missing.
fn combine(a: Allocator, raw: []const Raw, name: []const u8, damaged: *bool) Allocator.Error!?[]const u8 {
    const whole_ext = pick(raw, name, null, true, damaged);
    if (whole_ext) |r| {
        var bytes: text.List = .empty;
        const e = splitExtended(r.value);
        try appendPercent(a, &bytes, e.rest);
        return try convert(a, e.charset, bytes.items);
    }
    var bytes: text.List = .empty;
    var n: u8 = 0;
    var cs: charset.Charset = .utf8;
    while (n < max_params) : (n += 1) {
        const r = pick(raw, name, n, null, damaged) orelse break;
        var v = r.value;
        if (n == 0 and r.extended) {
            const e = splitExtended(v);
            cs = e.charset;
            v = e.rest;
        }
        if (r.extended) try appendPercent(a, &bytes, v) else try bytes.appendSlice(a, v);
    }
    if (n != 0) return try convert(a, cs, bytes.items);
    const r = pick(raw, name, null, false, damaged) orelse {
        damaged.* = true;
        return null;
    };
    return try convert(a, .utf8, r.value);
}

fn pick(raw: []const Raw, name: []const u8, section: ?u8, ext: ?bool, damaged: *bool) ?Raw {
    var found: ?Raw = null;
    for (raw) |r| {
        if (r.section != section or !std.mem.eql(u8, r.name, name)) continue;
        if (ext) |e| if (r.extended != e) continue;
        if (found != null) damaged.* = true else found = r;
    }
    return found;
}

fn convert(a: Allocator, cs: charset.Charset, bytes: []const u8) Allocator.Error![]const u8 {
    var out: text.List = .empty;
    try charset.append(a, &out, cs, bytes, .replace);
    return out.items;
}

const Extended = struct { charset: charset.Charset, rest: []const u8 };

/// `charset'language'text`, still percent-encoded. An unknown charset is read as UTF-8.
fn splitExtended(s: []const u8) Extended {
    const none: Extended = .{ .charset = .utf8, .rest = s };
    const one = std.mem.indexOfScalar(u8, s, '\'') orelse return none;
    const two = std.mem.indexOfScalarPos(u8, s, one + 1, '\'') orelse return none;
    return .{ .charset = charset.find(s[0..one]) orelse .utf8, .rest = s[two + 1 ..] };
}

fn appendPercent(a: Allocator, out: *text.List, s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const b = if (s[i] == '%' and i + 2 < s.len) codec.hexPair(s[i + 1], s[i + 2]) else null;
        try out.append(a, b orelse s[i]);
        if (b != null) i += 2;
    }
}

test "parameters" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, []const u8, ?[]const u8, bool };
    for ([_]C{
        // RFC 2231 sections 3, 4 and 4.1. The last one lacks its semicolons in the RFC.
        .{ "message/external-body; access-type=URL;\r\n URL*0=\"ftp://\";\r\n URL*1=\"cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar\"", "url", "ftp://cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar", false },
        .{ "application/x-stuff;\r\n title*=us-ascii'en-us'This%20is%20%2A%2A%2Afun%2A%2A%2A", "title", "This is ***fun***", false },
        .{ "application/x-stuff; title*0*=us-ascii'en'This%20is%20even%20more%20; title*1*=%2A%2A%2Afun%2A%2A%2A%20; title*2=\"isn't it!\"", "title", "This is even more ***fun*** isn't it!", false },
        // RFC 2045 section 5.1.
        .{ "text/plain; charset=us-ascii (Plain text)", "charset", "us-ascii", false },
        .{ "text/plain; charset=\"us-ascii\"", "charset", "us-ascii", false },
        // Order and gaps.
        .{ "a/b; x*1=b; x*0=a; x*3=d", "x", "ab", false },
        .{ "a/b; x*1=b", "x", null, true },
        .{ "a/b; x*01=b; x*0=a", "x", "a", false },
        .{ "a/b; x=old; x*=utf-8''n%C3%A9w", "x", "n\u{e9}w", false },
        .{ "a/b; x*0*=utf-8''%C3; x*1*=%A9", "x", "\u{e9}", false },
        .{ "a/b; x*=iso-8859-15''%A4", "x", "\u{20ac}", false },
        .{ "a/b; x*=''%41%4", "x", "A%4", false },
        .{ "a/b; x*=plain", "x", "plain", false },
        .{ "a/b; x*=a%27b%27c", "x", "a'b'c", false },
        // Damage.
        .{ "a/b; x=1; X=2", "x", "1", true },
        .{ "a/b; x; y=2", "y", "2", true },
        .{ "a/b; x=My File.txt; y=2", "x", "My File.txt", false },
        .{ "a/b; x=a/b=c", "x", "a/b=c", false },
        .{ "a/b; x=\"open; y=1", "x", null, true },
        .{ "a/b; x=\"a\" junk; y=1", "y", "1", true },
        .{ "a/b; x=\"a\rb\"", "x", "a\u{FFFD}b", false },
        .{ "a/b; x*=utf-8''a%0D%0AB:", "x", "a\u{FFFD}\u{FFFD}B:", false },
        .{ "a/b;;; x=1;", "x", "1", false },
        .{ "a/b; =1; *=2; *0=3", "x", null, true },
    }) |c| {
        const v = (try parse(a, c[0], .media_type)).?;
        errdefer std.debug.print("{s}\n", .{c[0]});
        if (c[2]) |want| try t.expectEqualStrings(want, v.get(c[1]) orelse return error.Missing) else try t.expect(v.get(c[1]) == null);
        try t.expectEqual(c[3], v.damaged);
    }
    for ([_][]const u8{ "", "text", "text/", "/plain", "text/plain x", "text/plain, a/b", "text /", "(", "a/b(" }) |bad| try t.expect(try parse(a, bad, .media_type) == null);
    const v = (try parse(a, " TEXT / Plain (x) ", .media_type)).?;
    try t.expectEqualStrings("text", v.major());
    try t.expectEqualStrings("plain", v.minor());
    try t.expectEqualStrings("attachment", (try parse(a, "Attachment", .token)).?.main);
}
