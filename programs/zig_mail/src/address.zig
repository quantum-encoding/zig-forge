//! Address lists: RFC 5322 section 3.4 with the obsolete forms of section 4.4, and UTF-8
//! (RFC 6532). What does not follow the grammar is an error and not a guess: two readers that
//! guess differently are how a forged sender gets through.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const header = @import("header.zig");
const encoded_word = @import("encoded_word.zig");
const Lexer = header.Lexer;

pub const Error = error{ BadAddress, TooManyAddresses, OutOfMemory };

pub const Mailbox = struct {
    /// Decoded, for display. From the comment behind the address when there is no other name.
    name: []const u8 = "",
    /// Without quotes, so it may hold any character but controls. UTF-8, as is `domain`.
    local: []const u8,
    /// Without white space and comments; a domain literal keeps its brackets.
    domain: []const u8,
};

pub const Address = union(enum) {
    mailbox: Mailbox,
    group: struct { name: []const u8, members: []const Mailbox },
};

pub const max_addresses = 10_000;

/// An address list as To, Cc and the like hold it. Empty elements are allowed (section 4.4).
/// Slices are of `value` or allocated from `a`; use an arena.
pub fn parseList(a: Allocator, value: []const u8) Error![]const Address {
    var p: Parser = .{ .a = a, .l = .{ .s = try header.unfold(a, value) } };
    return p.list() catch |e| switch (e) {
        error.Syntax => error.BadAddress,
        else => |other| other,
    };
}

/// All mailboxes of a list, those in groups too.
pub fn parseMailboxes(a: Allocator, value: []const u8) Error![]const Mailbox {
    var out: std.ArrayList(Mailbox) = .empty;
    for (try parseList(a, value)) |x| switch (x) {
        .mailbox => |m| try out.append(a, m),
        .group => |g| try out.appendSlice(a, g.members),
    };
    return out.items;
}

/// `local@domain` alone, with nothing around it: no name, no comments, no obsolete forms.
pub fn parseBare(a: Allocator, s: []const u8) Error!Mailbox {
    var p: Parser = .{ .a = a, .l = .{ .s = s }, .strict = true };
    const m = p.addrSpec() catch |e| switch (e) {
        error.Syntax => return error.BadAddress,
        else => |other| return other,
    };
    return if (p.l.i == s.len) m else error.BadAddress;
}

/// The identifiers of Message-ID, In-Reply-To and References, without their angle brackets.
/// Text between them is skipped (section 4.5.4). An identifier that is not in the grammar is
/// taken as it stands if it holds no white space.
pub fn parseMessageIds(a: Allocator, value: []const u8) Allocator.Error![]const []const u8 {
    const s = try header.unfold(a, value);
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '<')) |at| {
        const close = std.mem.indexOfScalarPos(u8, s, at, '>') orelse break;
        i = close + 1;
        const inside = s[at + 1 .. close];
        if (inside.len == 0) continue;
        var p: Parser = .{ .a = a, .l = .{ .s = inside } };
        if (p.addrSpec()) |m| {
            if (p.l.i == inside.len) {
                // The quotes are part of an identifier.
                const quoted = std.mem.indexOfScalar(u8, inside, '"') != null;
                try out.append(a, if (quoted) inside else try std.mem.concat(a, u8, &.{ m.local, "@", m.domain }));
                continue;
            }
        } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        for (inside) |c| {
            if (text.isWsp(c) or text.isControl(c) or c == '<') break;
        } else try out.append(a, inside);
    }
    return out.items;
}

const Parser = struct {
    a: Allocator,
    l: Lexer,
    /// Neither white space nor comments nor quoted strings with spaces around them.
    strict: bool = false,
    count: usize = 0,

    const E = Error || Lexer.Error;

    fn cfws(p: *Parser) E!void {
        if (!p.strict) try p.l.skip();
    }

    fn list(p: *Parser) E![]const Address {
        var out: std.ArrayList(Address) = .empty;
        while (true) {
            try p.cfws();
            if (p.l.peek() == null) return out.items;
            if (p.l.take(',')) continue;
            try out.append(p.a, try p.address());
            if (p.l.peek() != null and !p.l.take(',')) return error.Syntax;
        }
    }

    fn address(p: *Parser) E!Address {
        const start = p.l.i;
        const name = try p.phrase();
        const c = p.l.peek() orelse return error.Syntax;
        if (c == ':' and name.words != 0) {
            p.l.i += 1;
            return .{ .group = .{ .name = name.text, .members = try p.members() } };
        }
        return .{ .mailbox = try p.mailboxAfter(start, name.text) };
    }

    fn members(p: *Parser) E![]const Mailbox {
        var out: std.ArrayList(Mailbox) = .empty;
        while (true) {
            try p.cfws();
            if (p.l.take(',')) continue;
            if (p.l.take(';')) {
                try p.cfws();
                return out.items;
            }
            const start = p.l.i;
            const name = try p.phrase();
            try out.append(p.a, try p.mailboxAfter(start, name.text));
            if (p.l.peek() != ',' and p.l.peek() != ';') return error.Syntax;
        }
    }

    /// What follows a phrase. If that is no "<", the phrase was a local part: read it again.
    fn mailboxAfter(p: *Parser, start: usize, name: []const u8) E!Mailbox {
        p.count += 1;
        if (p.count > max_addresses) return error.TooManyAddresses;
        if (p.l.take('<')) {
            try p.cfws();
            try p.route();
            var m = try p.addrSpec();
            if (!p.l.take('>')) return error.Syntax;
            try p.cfws();
            m.name = name;
            return m;
        }
        p.l.i = start;
        p.l.comment = null;
        var m = try p.addrSpec();
        if (p.l.comment) |c| m.name = text.trim(try encoded_word.decode(p.a, try header.unescape(p.a, c)));
        return m;
    }

    /// obs-route: `@a.example,@b.example:`
    fn route(p: *Parser) E!void {
        if (p.l.peek() != '@') return;
        while (true) {
            if (p.l.take('@')) {
                _ = try p.domain();
            } else if (p.l.take(',')) {
                try p.cfws();
            } else if (p.l.take(':')) {
                return p.cfws();
            } else return error.Syntax;
        }
    }

    fn addrSpec(p: *Parser) E!Mailbox {
        var local: text.List = .empty;
        p.l.comment = null;
        while (true) {
            try p.cfws();
            if (p.l.peek() == '"') try p.l.quoted(p.a, &local) else try local.appendSlice(p.a, try p.l.run(text.isAtext));
            try p.cfws();
            if (!p.l.take('.')) break;
            try local.append(p.a, '.');
        }
        if (!text.isPlain(local.items) or !p.l.take('@')) return error.Syntax;
        p.l.comment = null; // only one behind the address can be a name
        const d = try p.domain();
        if (!text.isPlain(d)) return error.Syntax;
        return .{ .local = local.items, .domain = d };
    }

    fn domain(p: *Parser) E![]const u8 {
        var out: text.List = .empty;
        try p.cfws();
        if (p.l.peek() == '[') {
            const start = p.l.i;
            p.l.i += 1;
            _ = try p.l.run(isDtext);
            if (!p.l.take(']')) return error.Syntax;
            const literal = p.l.s[start..p.l.i];
            try p.cfws();
            return literal;
        }
        while (true) {
            try out.appendSlice(p.a, try p.l.run(text.isAtext));
            try p.cfws();
            if (!p.l.take('.')) return out.items;
            try out.append(p.a, '.');
            try p.cfws();
        }
    }

    fn isDtext(c: u8) bool {
        return c > ' ' and c < 0x7f and c != '[' and c != ']' and c != '\\';
    }

    const Phrase = struct { text: []const u8, words: usize };

    /// Atoms, dots (obs-phrase) and quoted strings, up to the first other character. Encoded
    /// words are looked for in the atoms only (RFC 2047 section 5).
    fn phrase(p: *Parser) E!Phrase {
        var out: text.List = .empty;
        var atoms: text.List = .empty;
        var words: usize = 0;
        while (true) {
            const before = p.l.i;
            try p.cfws();
            const space = p.l.i != before and words != 0;
            const c = p.l.peek() orelse break;
            if (c == '"') {
                try p.flushAtoms(&out, &atoms);
                if (space) try out.append(p.a, ' ');
                var q: text.List = .empty;
                try p.l.quoted(p.a, &q);
                try text.appendUtf8(p.a, &out, q.items, .replace);
            } else if (c == '.' or text.isAtext(c)) {
                if (space) try atoms.append(p.a, ' ');
                try atoms.appendSlice(p.a, try p.l.run(isAtomOrDot));
            } else break;
            words += 1;
        }
        try p.flushAtoms(&out, &atoms);
        return .{ .text = text.trim(out.items), .words = words };
    }

    fn isAtomOrDot(c: u8) bool {
        return c == '.' or text.isAtext(c);
    }

    fn flushAtoms(p: *Parser, out: *text.List, atoms: *text.List) E!void {
        try out.appendSlice(p.a, try encoded_word.decode(p.a, atoms.items));
        atoms.clearRetainingCapacity();
    }
};

test "lists that are not in the grammar" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "a",                 "a@",            "@b",           "a@b c@d",     "a@b <c@d>",
        "<a@b",              "a@b>",          "<a@b> c",      "<a@b><c@d>",  "\"a@b",
        "a@b (",             "a..b@c",        ".a@b",         "a.@b",        "a@b..c",
        "a@.b",              "a@b.",          "a@@b",         "a@b@c",       "<@r:a@b",
        "<>",                "x: a@b",        "x: y: a@b;;",  ": a@b;",      "a@[1.2.3.4",
        "a@[b]c",            "a@b;",          "\"a\x00b\"@c", "\"a\rb\"@c",  "=?utf-8?q?<a@b>?= <c@d>",
        "a\x00@b",           "x <a@b>, c <d", "<a@b>\r",      "a@b, , c",    "a,b@c",
        "John, Doe <a@b.c>", "\xe9@b",        "a@\xe9",       "a@b\u{9b}2J", "\"\u{85}\"@b",
    }) |bad| t.expectError(error.BadAddress, parseList(a, bad)) catch |e| {
        std.debug.print("accepted: {s}\n", .{bad});
        return e;
    };
    for ([_][]const u8{ "", " ", ",", " , (x) ,", "x:;", "x:,;" }) |empty| try t.expectEqual(0, (try parseMailboxes(a, empty)).len);
    for ([_][]const u8{ "a @b", "a@b ", "(x)a@b", "<a@b>", "a@b,", "" }) |bad| try t.expectError(error.BadAddress, parseBare(a, bad));
    try t.expectEqualStrings("a b", (try parseBare(a, "\"a b\"@c.d")).local);
    const wide = try parseBare(a, "\u{c2}\u{a0}\u{e9}@\u{e9}.d");
    try t.expectEqualStrings("\u{c2}\u{a0}\u{e9}", wide.local);
    try t.expectEqualStrings("\u{e9}.d", wide.domain);
}

test "names" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "a@b (Some (nested) \\\" one)", "Some (nested) \" one" },
        .{ "(first) a@b", "" }, // before the address
        .{ "\"=?utf-8?q?a?=\" <a@b>", "=?utf-8?q?a?=" }, // no encoded words in quoted strings
        .{ "=?utf-8?q?a?= =?utf-8?q?b?= \"c\"  d <a@b>", "ab c d" },
        .{ "\"a\r\n b\" <a@b>", "a b" },
        .{ "=?utf-8?q?x=40evil.example=3E=2C?= <a@b>", "x@evil.example>," },
        .{ "\"evil@x\" <a@b>", "evil@x" },
        .{ "John Q. Public <a@b>", "John Q. Public" },
        .{ "J\u{f6}rg <a@b>", "J\u{f6}rg" },
    };
    for (cases) |c| {
        const m = try parseMailboxes(a, c[0]);
        try t.expectEqual(1, m.len);
        try t.expectEqualStrings(c[1], m[0].name);
        try t.expectEqualStrings("a@b", try std.mem.concat(a, u8, &.{ m[0].local, "@", m[0].domain }));
    }
}
