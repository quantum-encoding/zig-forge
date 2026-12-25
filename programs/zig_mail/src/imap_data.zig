//! The data in the answers of an IMAP server (RFC 9051 section 7, RFC 3501), read from one whole
//! response with its literals in place. Strings are the server's bytes, unchecked and not decoded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const date = @import("date.zig");
const text = @import("text.zig");

pub const Error = Allocator.Error || error{BadResponse};

/// Structures inside structures.
pub const max_depth = 64;

pub const Lexer = struct {
    s: []const u8,
    i: usize = 0,

    pub fn peek(l: *const Lexer) ?u8 {
        return if (l.i < l.s.len) l.s[l.i] else null;
    }

    pub fn take(l: *Lexer, c: u8) bool {
        if (l.peek() != c) return false;
        l.i += 1;
        return true;
    }

    pub fn expect(l: *Lexer, c: u8) Error!void {
        if (!l.take(c)) return error.BadResponse;
    }

    /// Spaces; some servers write two, or one at the end.
    pub fn spaces(l: *Lexer) void {
        while (l.take(' ')) {}
    }

    pub fn atEnd(l: *Lexer) bool {
        l.spaces();
        return l.i == l.s.len;
    }

    fn until(l: *Lexer, comptime also: []const u8) Error![]const u8 {
        const start = l.i;
        while (l.i < l.s.len) : (l.i += 1) {
            const c = l.s[l.i];
            if (c <= ' ' or c == 0x7f or std.mem.indexOfScalar(u8, "()\"{" ++ also, c) != null) break;
        }
        if (l.i == start) return error.BadResponse;
        return l.s[start..l.i];
    }

    /// An atom, a flag or a number.
    pub fn word(l: *Lexer) Error![]const u8 {
        return l.until("");
    }

    pub fn number(l: *Lexer, comptime T: type) Error!T {
        return parseNumber(T, try l.word());
    }

    /// A quoted string or a literal.
    pub fn string(l: *Lexer, a: Allocator) Error![]const u8 {
        if (l.take('"')) {
            const start = l.i;
            var escapes = false;
            while (true) : (l.i += 1) switch (l.peek() orelse return error.BadResponse) {
                '"' => break,
                '\\' => {
                    escapes = true;
                    l.i += 1;
                    const c = l.peek() orelse return error.BadResponse;
                    if (c == '\r' or c == '\n') return error.BadResponse;
                },
                '\r', '\n' => return error.BadResponse,
                else => {},
            };
            const raw = l.s[start..l.i];
            l.i += 1;
            if (!escapes) return raw;
            const out = try a.alloc(u8, raw.len);
            var n: usize = 0;
            var i: usize = 0;
            while (i < raw.len) : (i += 1) {
                if (raw[i] == '\\') i += 1;
                out[n] = raw[i];
                n += 1;
            }
            return out[0..n];
        }
        _ = l.take('~');
        try l.expect('{');
        const end = std.mem.indexOfScalarPos(u8, l.s, l.i, '}') orelse return error.BadResponse;
        const n = try parseNumber(usize, l.s[l.i..end]);
        l.i = end + 1;
        try l.expect('\r');
        try l.expect('\n');
        if (n > l.s.len - l.i) return error.BadResponse;
        defer l.i += n;
        return l.s[l.i..][0..n];
    }

    /// Null for NIL.
    pub fn nstring(l: *Lexer, a: Allocator) Error!?[]const u8 {
        switch (l.peek() orelse return error.BadResponse) {
            '"', '{', '~' => return try l.string(a),
            else => {
                if (!std.ascii.eqlIgnoreCase(try l.word(), "NIL")) return error.BadResponse;
                return null;
            },
        }
    }

    pub fn astring(l: *Lexer, a: Allocator) Error![]const u8 {
        return switch (l.peek() orelse return error.BadResponse) {
            '"', '{' => l.string(a),
            else => l.word(),
        };
    }

    /// Whatever comes, lists with all they hold.
    pub fn skip(l: *Lexer) Error!void {
        var depth: usize = 0;
        while (true) {
            l.spaces();
            switch (l.peek() orelse return error.BadResponse) {
                '(' => {
                    l.i += 1;
                    depth += 1;
                },
                ')' => {
                    if (depth == 0) return error.BadResponse;
                    l.i += 1;
                    depth -= 1;
                },
                '"', '{' => {
                    var none: std.heap.FixedBufferAllocator = .init(&.{});
                    // Only an escape needs memory, and by then the string has been passed.
                    _ = l.string(none.allocator()) catch |e| if (e != error.OutOfMemory) return e;
                },
                else => {
                    const literal8 = std.mem.startsWith(u8, l.s[l.i..], "~{");
                    if (literal8) l.i += 1 else _ = try l.word();
                    if (literal8) continue;
                },
            }
            if (depth == 0) return;
        }
    }

    /// The words of "(a b c)".
    pub fn words(l: *Lexer, a: Allocator) Error![]const []const u8 {
        try l.expect('(');
        var out: std.ArrayList([]const u8) = .empty;
        while (true) {
            l.spaces();
            if (l.take(')')) return out.items;
            try out.append(a, try l.word());
        }
    }
};

pub fn parseNumber(comptime T: type, s: []const u8) Error!T {
    if (s.len == 0) return error.BadResponse;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.BadResponse;
    return std.fmt.parseInt(T, s, 10) catch return error.BadResponse;
}

pub const Flags = struct {
    seen: bool = false,
    answered: bool = false,
    flagged: bool = false,
    deleted: bool = false,
    draft: bool = false,
    /// All others, "$Junk" or "\Recent".
    others: []const []const u8 = &.{},

    const names = .{ .seen = "\\Seen", .answered = "\\Answered", .flagged = "\\Flagged", .deleted = "\\Deleted", .draft = "\\Draft" };

    pub fn parse(a: Allocator, l: *Lexer) Error!Flags {
        const list = try l.words(a);
        var f: Flags = .{};
        var others: std.ArrayList([]const u8) = .empty;
        next: for (list) |w| {
            inline for (comptime std.meta.fieldNames(@TypeOf(names))) |n| if (std.ascii.eqlIgnoreCase(w, @field(names, n))) {
                @field(f, n) = true;
                continue :next;
            };
            try others.append(a, w);
        }
        f.others = others.items;
        return f;
    }

    /// "(\Seen $Junk)".
    pub fn write(f: Flags, w: *std.Io.Writer) (std.Io.Writer.Error || error{BadArgument})!void {
        var before: []const u8 = "(";
        inline for (comptime std.meta.fieldNames(@TypeOf(names))) |n| if (@field(f, n)) {
            try w.print("{s}{s}", .{ before, @field(names, n) });
            before = " ";
        };
        for (f.others) |o| {
            if (!isAtom(if (o.len != 0 and o[0] == '\\') o[1..] else o)) return error.BadArgument;
            try w.print("{s}{s}", .{ before, o });
            before = " ";
        }
        try w.writeAll(if (before[0] == '(') "()" else ")");
    }
};

pub fn isAtom(s: []const u8) bool {
    for (s) |c| if (c <= ' ' or c >= 0x7f or std.mem.indexOfScalar(u8, "(){%*\"\\]", c) != null) return false;
    return s.len != 0;
}

/// Unique identifiers from `first` to `last`, both included.
pub const Range = struct {
    first: u32,
    last: u32,

    pub fn one(uid: u32) Range {
        return .{ .first = uid, .last = uid };
    }

    /// Every message from this one on. Unlike "n:*", which always has the last message in it.
    pub fn from(uid: u32) Range {
        return .{ .first = uid, .last = std.math.maxInt(u32) };
    }

    pub const all: Range = .from(1);
};

/// "1:4,7" in order and without overlaps.
pub fn parseRanges(a: Allocator, s: []const u8) Error![]const Range {
    var out: std.ArrayList(Range) = .empty;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |item| try out.append(a, try parseRange(item));
    return normalize(out.items);
}

/// "4" or "1:4", whichever end is written first.
pub fn parseRange(s: []const u8) Error!Range {
    const colon = std.mem.indexOfScalar(u8, s, ':');
    const x = try parseNumber(u32, s[0 .. colon orelse s.len]);
    const y = if (colon) |c| try parseNumber(u32, s[c + 1 ..]) else x;
    if (x == 0 or y == 0) return error.BadResponse;
    return .{ .first = @min(x, y), .last = @max(x, y) };
}

/// Sorts and joins, in place.
pub fn normalize(ranges: []Range) []const Range {
    std.mem.sortUnstable(Range, ranges, {}, struct {
        fn less(_: void, x: Range, y: Range) bool {
            return x.first < y.first;
        }
    }.less);
    var n: usize = 0;
    for (ranges) |r| {
        if (n != 0 and r.first <= ranges[n - 1].last +| 1) {
            ranges[n - 1].last = @max(ranges[n - 1].last, r.last);
        } else {
            ranges[n] = r;
            n += 1;
        }
    }
    return ranges[0..n];
}

pub const Address = struct {
    /// Null for none. Encoded words are not decoded.
    name: ?[]const u8,
    /// Null at the end of a group.
    mailbox: ?[]const u8,
    /// Null at both ends of a group.
    host: ?[]const u8,
};

pub const Envelope = struct {
    date: ?[]const u8,
    /// `encoded_word` decodes it.
    subject: ?[]const u8,
    from: []const Address,
    sender: []const Address,
    reply_to: []const Address,
    to: []const Address,
    cc: []const Address,
    bcc: []const Address,
    in_reply_to: ?[]const u8,
    message_id: ?[]const u8,

    pub fn parse(a: Allocator, l: *Lexer) Error!Envelope {
        try l.expect('(');
        var e: Envelope = undefined;
        inline for (comptime std.meta.fieldNames(Envelope)) |n| {
            l.spaces();
            const F = @TypeOf(@field(e, n));
            @field(e, n) = if (F == []const Address) try addresses(a, l) else try l.nstring(a);
        }
        l.spaces();
        try l.expect(')');
        return e;
    }

    fn addresses(a: Allocator, l: *Lexer) Error![]const Address {
        if (!l.take('(')) return if (try l.nstring(a) == null) &.{} else error.BadResponse;
        var out: std.ArrayList(Address) = .empty;
        while (true) {
            l.spaces();
            if (l.take(')')) return out.items;
            try l.expect('(');
            var v: [4]?[]const u8 = undefined;
            for (&v) |*x| {
                l.spaces();
                x.* = try l.nstring(a);
            }
            l.spaces();
            try l.expect(')');
            try out.append(a, .{ .name = v[0], .mailbox = v[2], .host = v[3] });
        }
    }
};

pub const Param = struct { name: []const u8, value: []const u8 };

/// A BODYSTRUCTURE: the parts of a message as the server sees them.
pub const Structure = struct {
    /// As the server writes them: "TEXT" or "text".
    type: []const u8,
    subtype: []const u8,
    params: []const Param = &.{},
    id: ?[]const u8 = null,
    description: ?[]const u8 = null,
    encoding: []const u8 = "7BIT",
    /// Of the encoded part.
    size: u64 = 0,
    lines: ?u64 = null,
    disposition: ?[]const u8 = null,
    disposition_params: []const Param = &.{},
    /// Of the message in a message/rfc822.
    envelope: ?*const Envelope = null,
    /// The parts of a multipart, or the one body of a message/rfc822.
    children: []const Structure = &.{},

    pub fn isMultipart(s: *const Structure) bool {
        return std.ascii.eqlIgnoreCase(s.type, "multipart");
    }

    /// The part with this number, as in `Section.part` (RFC 9051 section 6.4.5.1).
    pub fn find(s: *const Structure, part: []const u32) ?*const Structure {
        var body = s;
        for (part, 1..) |n, depth| {
            if (n == 0) return null;
            const p = if (body.isMultipart()) p: {
                if (n > body.children.len) return null;
                break :p &body.children[n - 1];
            } else if (n == 1) body else return null;
            if (depth == part.len) return p;
            body = if (p.isMultipart()) p else if (p.envelope != null and p.children.len == 1) &p.children[0] else return null;
        }
        return s;
    }

    pub fn parse(a: Allocator, l: *Lexer) Error!Structure {
        return parseAt(a, l, 0);
    }

    fn parseAt(a: Allocator, l: *Lexer, depth: usize) Error!Structure {
        if (depth == max_depth) return error.BadResponse;
        try l.expect('(');
        var s: Structure = .{ .type = "multipart", .subtype = "mixed" };
        l.spaces();
        if (l.peek() == '(') {
            var children: std.ArrayList(Structure) = .empty;
            while (l.peek() == '(') {
                try children.append(a, try parseAt(a, l, depth + 1));
                l.spaces();
            }
            s.children = children.items;
            if (l.peek() != ')') s.subtype = try l.nstring(a) orelse "mixed";
            if (more(l)) s.params = try parseParams(a, l);
        } else {
            s.type = try l.nstring(a) orelse "text";
            l.spaces();
            s.subtype = try l.nstring(a) orelse "plain";
            l.spaces();
            s.params = try parseParams(a, l);
            l.spaces();
            s.id = try l.nstring(a);
            l.spaces();
            s.description = try l.nstring(a);
            l.spaces();
            s.encoding = try l.nstring(a) orelse "7BIT";
            l.spaces();
            s.size = try l.number(u64);
            const eq = std.ascii.eqlIgnoreCase;
            if (s.isMultipart()) return error.BadResponse; // it would have parts
            if (eq(s.type, "message") and (eq(s.subtype, "rfc822") or eq(s.subtype, "global")) and more(l) and l.peek() == '(') {
                const e = try a.create(Envelope);
                e.* = try .parse(a, l);
                s.envelope = e;
                l.spaces();
                const child = try a.alloc(Structure, 1);
                child[0] = try parseAt(a, l, depth + 1);
                s.children = child;
                l.spaces();
                s.lines = try l.number(u64);
            } else if (eq(s.type, "text") and more(l)) {
                if (std.ascii.isDigit(l.peek().?)) s.lines = try l.number(u64);
            }
            if (more(l)) try l.skip(); // the MD5
        }
        if (more(l)) {
            if (l.take('(')) {
                s.disposition = try l.nstring(a);
                l.spaces();
                s.disposition_params = try parseParams(a, l);
                l.spaces();
                try l.expect(')');
            } else try l.skip();
        }
        // Language, location, and what may come one day.
        while (more(l)) try l.skip();
        try l.expect(')');
        return s;
    }

    fn more(l: *Lexer) bool {
        l.spaces();
        return l.peek() != null and l.peek() != ')';
    }

    fn parseParams(a: Allocator, l: *Lexer) Error![]const Param {
        if (!l.take('(')) return if (try l.nstring(a) == null) &.{} else error.BadResponse;
        var out: std.ArrayList(Param) = .empty;
        while (true) {
            l.spaces();
            if (l.take(')')) return out.items;
            const name = try l.nstring(a) orelse "";
            l.spaces();
            try out.append(a, .{ .name = name, .value = try l.nstring(a) orelse "" });
        }
    }
};

/// Which part of a message to fetch.
pub const Section = struct {
    /// 1.2 as { 1, 2 }; empty for the message itself.
    part: []const u32 = &.{},
    what: What = .all,
    /// For `.fields` and `.fields_not`.
    names: []const []const u8 = &.{},
    /// Only so many bytes, from there on.
    from: ?u32 = null,
    count: u32 = std.math.maxInt(u32),
    /// Have the server set \Seen.
    mark_seen: bool = false,

    pub const What = enum {
        all,
        /// The header of the message, or of the message/rfc822 at `part`.
        header,
        /// Of that header, the fields in `names`, or all but those.
        fields,
        fields_not,
        /// The message without its header.
        text,
        /// The header of the part itself.
        mime,
    };

    pub fn write(s: Section, w: *std.Io.Writer) (std.Io.Writer.Error || error{BadArgument})!void {
        if (s.what == .mime and s.part.len == 0) return error.BadArgument;
        try w.writeAll(if (s.mark_seen) "BODY[" else "BODY.PEEK[");
        for (s.part, 0..) |n, i| {
            if (n == 0) return error.BadArgument;
            try w.print("{s}{d}", .{ if (i == 0) "" else ".", n });
        }
        if (s.what != .all) {
            if (s.part.len != 0) try w.writeByte('.');
            try w.writeAll(s.keyword());
        }
        if (s.what == .fields or s.what == .fields_not) {
            if (s.names.len == 0) return error.BadArgument;
            for (s.names, 0..) |n, i| {
                if (!isAtom(n) or std.mem.indexOfScalar(u8, n, ':') != null) return error.BadArgument;
                try w.print("{s}{s}", .{ if (i == 0) " (" else " ", n });
            }
            try w.writeByte(')');
        }
        try w.writeByte(']');
        if (s.from) |from| {
            if (s.count == 0) return error.BadArgument;
            try w.print("<{d}.{d}>", .{ from, s.count });
        }
    }

    fn keyword(s: Section) []const u8 {
        return switch (s.what) {
            .all => "",
            .header => "HEADER",
            .fields => "HEADER.FIELDS",
            .fields_not => "HEADER.FIELDS.NOT",
            .text => "TEXT",
            .mime => "MIME",
        };
    }

    /// Whether the server's "1.HEADER.FIELDS (To "Cc")" is this one.
    fn matches(s: Section, echo: []const u8, origin: ?u32) bool {
        if (!std.meta.eql(origin, s.from)) return false;
        const space = std.mem.indexOfScalar(u8, echo, ' ');
        var it = std.mem.splitScalar(u8, echo[0 .. space orelse echo.len], '.');
        for (s.part) |n| {
            const got = parseNumber(u32, it.next() orelse return false) catch return false;
            if (got != n) return false;
        }
        if (!std.ascii.eqlIgnoreCase(if (it.index == null) "" else it.rest(), s.keyword())) return false;
        if (s.what != .fields and s.what != .fields_not) return space == null;
        var count: usize = 0;
        var names = std.mem.tokenizeAny(u8, echo[space orelse return false ..], " ()\"");
        while (names.next()) |n| : (count += 1) {
            for (s.names) |want| {
                if (std.ascii.eqlIgnoreCase(n, want)) break;
            } else return false;
        }
        return count == s.names.len;
    }
};

pub const Message = struct {
    /// Its number for now: it changes when messages before it go.
    seq: u32,
    /// Its number for good, as long as the mailbox has the same UIDVALIDITY. 0 if not given.
    uid: u32 = 0,
    flags: ?Flags = null,
    /// When the server got it.
    received: ?date.Date = null,
    size: ?u64 = null,
    envelope: ?*const Envelope = null,
    structure: ?*const Structure = null,
    /// One for each section asked for; null if the server gave none.
    sections: []?[]const u8 = &.{},

    /// What follows "* 12 FETCH ".
    pub fn parse(a: Allocator, l: *Lexer, seq: u32, sections: []const Section) Error!Message {
        var m: Message = .{ .seq = seq, .sections = try a.alloc(?[]const u8, sections.len) };
        @memset(m.sections, null);
        try l.expect('(');
        while (true) {
            l.spaces();
            if (l.take(')')) break;
            const name = try l.until("[");
            const eq = std.ascii.eqlIgnoreCase;
            var section: ?[]const u8 = null;
            var origin: ?u32 = null;
            if (l.take('[')) {
                const start = l.i;
                var quoted = false;
                while (true) : (l.i += 1) switch (l.peek() orelse return error.BadResponse) {
                    '"' => quoted = !quoted,
                    ']' => if (!quoted) break,
                    '\r', '\n' => return error.BadResponse,
                    else => {},
                };
                section = l.s[start..l.i];
                l.i += 1;
                if (l.take('<')) {
                    const end = std.mem.indexOfScalarPos(u8, l.s, l.i, '>') orelse return error.BadResponse;
                    origin = try parseNumber(u32, l.s[l.i..end]);
                    l.i = end + 1;
                }
            }
            l.spaces();
            if (section) |echo| {
                if (!eq(name, "BODY")) {
                    try l.skip();
                    continue;
                }
                const bytes = try l.nstring(a);
                for (sections, m.sections) |s, *to| if (to.* == null and s.matches(echo, origin)) {
                    to.* = bytes;
                    break;
                };
            } else if (eq(name, "UID")) {
                m.uid = try l.number(u32);
                if (m.uid == 0) return error.BadResponse;
            } else if (eq(name, "FLAGS")) {
                m.flags = try .parse(a, l);
            } else if (eq(name, "RFC822.SIZE")) {
                m.size = try l.number(u64);
            } else if (eq(name, "INTERNALDATE")) {
                m.received = try parseDate(try l.string(a));
            } else if (eq(name, "ENVELOPE")) {
                const e = try a.create(Envelope);
                e.* = try .parse(a, l);
                m.envelope = e;
            } else if (eq(name, "BODYSTRUCTURE") or eq(name, "BODY")) {
                const s = try a.create(Structure);
                s.* = try .parse(a, l);
                m.structure = s;
            } else try l.skip();
        }
        return m;
    }

    /// Takes over what another answer has on the same message.
    pub fn merge(m: *Message, other: Message) void {
        m.seq = other.seq;
        inline for (.{ "flags", "received", "size", "envelope", "structure" }) |n| if (@field(other, n)) |v| {
            @field(m, n) = v;
        };
        for (m.sections, other.sections) |*to, from| if (from) |v| {
            to.* = v;
        };
    }
};

/// "17-Jul-1996 02:44:25 -0700".
fn parseDate(s: []const u8) Error!date.Date {
    var buf: [40]u8 = undefined;
    if (s.len > buf.len) return error.BadResponse;
    var n: usize = 0;
    for (s, buf[0..s.len]) |c, *to| {
        to.* = if (c == '-' and n < 2) ' ' else c;
        if (c == '-') n += 1;
    }
    return date.parse(buf[0..s.len]) catch return error.BadResponse;
}

/// `17-Jul-1996`, and with `time` the rest.
pub fn writeDate(w: *std.Io.Writer, d: date.Date, time: bool) (std.Io.Writer.Error || error{BadArgument})!void {
    if (!d.writable()) return error.BadArgument;
    var buf: [40]u8 = undefined;
    var it = std.mem.tokenizeScalar(u8, std.fmt.bufPrint(&buf, "{f}", .{d}) catch unreachable, ' '); // zig-lens-ignore: CATCH-UNREACHABLE `format` writes 31 bytes
    _ = it.next(); // the day of the week
    const day = it.next().?;
    const month = it.next().?;
    try w.print("{s}{s}-{s}-{s}", .{ if (time and day.len == 1) " " else "", day, month, it.next().? });
    if (time) try w.print(" {s}", .{it.rest()});
}

/// The modified UTF-7 of RFC 3501 section 5.1.3. `name` is well-formed UTF-8.
pub fn encodeName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: text.List = .empty;
    var units: text.List = .empty;
    var it = (std.unicode.Utf8View.initUnchecked(name)).iterator();
    while (true) {
        const cp = it.nextCodepoint();
        const plain = if (cp) |c| c >= ' ' and c < 0x7f else true;
        if (plain and units.items.len != 0) {
            try out.append(a, '&');
            const to = try out.addManyAsSlice(a, name_encoder.calcSize(units.items.len));
            _ = name_encoder.encode(to, units.items);
            try out.append(a, '-');
            units.clearRetainingCapacity();
        }
        const c = cp orelse return out.items;
        if (plain) {
            try out.append(a, @intCast(c));
            if (c == '&') try out.append(a, '-');
        } else if (c < 0x10000) {
            try units.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(c))));
        } else for ([_]u16{ @intCast(0xd800 + (c - 0x10000 >> 10)), @intCast(0xdc00 + (c - 0x10000 & 0x3ff)) }) |u| {
            try units.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, u)));
        }
    }
}

const name_alphabet = (std.base64.standard_alphabet_chars[0..63] ++ ",").*;
const name_encoder: std.base64.Base64Encoder = .init(name_alphabet, null);
const name_decoder: std.base64.Base64Decoder = .init(name_alphabet, null);

/// Null if it is not what `encodeName` would write.
pub fn decodeName(a: Allocator, wire: []const u8) Allocator.Error!?[]const u8 {
    var out: text.List = .empty;
    var i: usize = 0;
    while (i < wire.len) : (i += 1) {
        if (wire[i] < ' ' or wire[i] >= 0x7f) return null;
        if (wire[i] != '&') {
            try out.append(a, wire[i]);
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, wire, i, '-') orelse return null;
        const in = wire[i + 1 .. end];
        i = end;
        if (in.len == 0) {
            try out.append(a, '&');
            continue;
        }
        const units = try a.alloc(u8, name_decoder.calcSizeForSlice(in) catch return null);
        name_decoder.decode(units, in) catch return null;
        if (units.len % 2 != 0) return null;
        var j: usize = 0;
        while (j < units.len) : (j += 2) {
            var c: u21 = std.mem.readInt(u16, units[j..][0..2], .big);
            if (c >= 0xd800 and c < 0xdc00 and j + 4 <= units.len) {
                const low = std.mem.readInt(u16, units[j + 2 ..][0..2], .big);
                if (low < 0xdc00 or low > 0xdfff) return null;
                c = 0x10000 + ((c - 0xd800) << 10) + (low - 0xdc00);
                j += 2;
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch return null;
            try out.appendSlice(a, buf[0..n]);
        }
    }
    return if (std.mem.eql(u8, try encodeName(a, out.items), wire)) out.items else null;
}

const t = std.testing;

test "names, RFC 3501 section 5.1.3" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "~peter/mail/\u{53f0}\u{5317}/\u{65e5}\u{672c}\u{8a9e}", "~peter/mail/&U,BTFw-/&ZeVnLIqe-" },
        .{ "a&b", "a&-b" },
        .{ "Entw\u{fc}rfe", "Entw&APw-rfe" }, // as Dovecot stores it
        .{ "\u{1f600}", "&2D3eAA-" },
        .{ "", "" },
    }) |c| {
        try t.expectEqualStrings(c[1], try encodeName(a, c[0]));
        try t.expectEqualStrings(c[0], (try decodeName(a, c[1])).?);
    }
    // The first two are the RFC's own wrong examples.
    for ([_][]const u8{ "&Jjo!", "&U,BTFw-&ZeVnLIqe-", "&AGE-", "&", "&2D0-", "&3gA-", "a\xc3\xa9", "&A-", "&AAo", "\n", "&APx-" }) |bad| try t.expectEqual(null, try decodeName(a, bad));
}

fn lexer(s: []const u8) Lexer {
    return .{ .s = s };
}

test "FETCH, RFC 9051 section 8" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = lexer(
        \\(FLAGS (\Seen) INTERNALDATE "17-Jul-1996 02:44:25 -0700" RFC822.SIZE 4286 ENVELOPE ("Wed, 17 Jul 1996 02:23:25 -0700 (PDT)" "IMAP4rev2 WG mtg summary and minutes" (("Terry Gray" NIL "gray" "cac.washington.edu")) (("Terry Gray" NIL "gray" "cac.washington.edu")) (("Terry Gray" NIL "gray" "cac.washington.edu")) ((NIL NIL "imap" "cac.washington.edu")) ((NIL NIL "minutes" "CNRI.Reston.VA.US")("John Klensin" NIL "KLENSIN" "MIT.EDU")) NIL NIL "<B27397-0100000@cac.washington.ed>") BODY ("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 3028 92))
    );
    const m: Message = try .parse(a, &l, 12, &.{});
    try t.expect(l.atEnd());
    try t.expect(m.flags.?.seen and !m.flags.?.deleted and m.size == 4286);
    try t.expectEqual((try date.parse("17 Jul 1996 02:44:25 -0700")).unix, m.received.?.unix);
    const e = m.envelope.?;
    try t.expectEqualStrings("IMAP4rev2 WG mtg summary and minutes", e.subject.?);
    try t.expectEqualStrings("KLENSIN", e.cc[1].mailbox.?);
    try t.expectEqualStrings("Terry Gray", e.from[0].name.?);
    try t.expectEqual(0, e.bcc.len);
    try t.expectEqual(null, e.in_reply_to);
    try t.expectEqualStrings("<B27397-0100000@cac.washington.ed>", e.message_id.?);
    const s = m.structure.?;
    try t.expect(s.size == 3028 and s.lines == 92 and s.params.len == 1);
}

test "structures, RFC 9051 section 7.5.2" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = lexer(
        \\(("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 1152 23)("TEXT" "PLAIN" ("CHARSET" "US-ASCII" "NAME" "cc.diff") "<960723163407.20117h@cac.washington.edu>" "Compiler diff" "BASE64" 4554 73) "MIXED")
    );
    var s: Structure = try .parse(a, &l);
    try t.expect(l.atEnd() and s.isMultipart() and s.children.len == 2);
    try t.expectEqualStrings("cc.diff", s.find(&.{2}).?.params[1].value);
    try t.expectEqualStrings("Compiler diff", s.children[1].description.?);
    try t.expect(s.find(&.{3}) == null and s.find(&.{0}) == null and s.find(&.{ 1, 1 }) == null and s.find(&.{}).? == &s);
    // With extensions, and a message whose body has parts: the numbers of section 6.4.5.1.
    l = lexer("((\"text\" \"plain\" NIL NIL NIL \"7bit\" 1 1 NIL (\"attachment\" (\"filename\" \"a\\\"b\")) (\"en\" \"de\") NIL)" ++
        "(\"message\" \"rfc822\" NIL NIL NIL \"7bit\" 9 (NIL {3}\r\na)\" NIL NIL NIL NIL NIL NIL NIL NIL) ((\"text\" \"a\" NIL NIL NIL \"7bit\" 1 1)(\"image\" \"b\" NIL NIL NIL \"base64\" 2) \"mixed\") 5) \"mixed\" (\"boundary\" \"x\") NIL NIL \"where\" 5 (1 (\"x\")))");
    s = try .parse(a, &l);
    try t.expect(l.atEnd());
    try t.expectEqualStrings("a\"b", s.find(&.{1}).?.disposition_params[0].value);
    try t.expectEqualStrings("b", s.find(&.{ 2, 2 }).?.subtype);
    try t.expectEqualStrings("a)\"", s.children[1].envelope.?.subject.?);
    try t.expectEqual(5, s.children[1].lines);
    // One part has the number 1, also inside a message.
    l = lexer("(\"message\" \"rfc822\" NIL NIL NIL \"7bit\" 9 (NIL NIL NIL NIL NIL NIL NIL NIL NIL NIL) (\"text\" \"a\" NIL NIL NIL \"7bit\" 1 1) 5)");
    s = try .parse(a, &l);
    try t.expectEqualStrings("rfc822", s.find(&.{1}).?.subtype);
    try t.expectEqualStrings("a", s.find(&.{ 1, 1 }).?.subtype);
    // Too deep.
    for ([_]usize{ max_depth - 1, max_depth }) |n| {
        var deep: text.List = .empty;
        for (0..n) |_| try deep.append(a, '(');
        try deep.appendSlice(a, "(\"text\" \"a\" NIL NIL NIL \"7bit\" 1 1)");
        for (0..n) |_| try deep.appendSlice(a, " \"mixed\")");
        l = lexer(deep.items);
        const got = Structure.parse(a, &l);
        if (n < max_depth) _ = try got else try t.expectError(error.BadResponse, got);
    }
}

test "sections" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = [_]Section{
        .{},
        .{ .part = &.{ 1, 2 }, .what = .fields, .names = &.{ "To", "Cc" } },
        .{ .part = &.{1}, .what = .mime },
        .{ .what = .text, .from = 10, .count = 5, .mark_seen = true },
        .{ .part = &.{1} },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    for (want) |s| {
        try s.write(&out.writer);
        try out.writer.writeByte(' ');
    }
    try t.expectEqualStrings("BODY.PEEK[] BODY.PEEK[1.2.HEADER.FIELDS (To Cc)] BODY.PEEK[1.MIME] BODY[TEXT]<10.5> BODY.PEEK[1] ", out.written());
    var l = lexer("(UID 7 BODY[1] NIL X-NEW (1 \"a\\\\b\" (~{1}\r\n))) body[text]<10> \"text\" BODY[1.2.HEADER.FIELDS (CC \"TO\")] {2}\r\n\r\n BINARY[1] ~{1}\r\n) BODY[1.mime] \"mime\" BODY[] \"all\")");
    const m: Message = try .parse(a, &l, 1, &want);
    try t.expect(l.atEnd() and m.uid == 7);
    for ([_]?[]const u8{ "all", "\r\n", "mime", "text", null }, m.sections) |x, got| if (x) |y| try t.expectEqualStrings(y, got.?) else try t.expectEqual(null, got);
    // Not what was asked for: another piece, the whole for a piece, other fields.
    l = lexer("(BODY[TEXT]<3> \"x\" BODY[TEXT] \"x\" BODY[]<0> \"x\" BODY[1.2.HEADER.FIELDS (To From)] \"x\" BODY[1.2.HEADER.FIELDS (To)] \"x\" BODY[1.2.HEADER.FIELDS.NOT (To Cc)] \"x\" BODY[2] \"x\" BODY[1.1.MIME] \"x\")");
    for ((try Message.parse(a, &l, 1, &want)).sections) |x| try t.expectEqual(null, x);
    for ([_]Section{ .{ .what = .mime }, .{ .what = .fields }, .{ .what = .fields, .names = &.{"a b"} }, .{ .what = .fields, .names = &.{"a\r\nb"} }, .{ .part = &.{0} }, .{ .from = 0, .count = 0 } }) |bad| {
        try t.expectError(error.BadArgument, bad.write(&out.writer));
    }
    for ([_][]const u8{ "", "(", "(UID)", "(UID 0)", "(UID 4294967296)", "(FLAGS)", "(UID 1", "(BODY[] {5}\r\nabc)", "(BODY[] \"a\r\n\")", "(BODY[ x)", "(BODY[]<x> NIL)", "(INTERNALDATE \"x\")", "(BODY ())", "(ENVELOPE (NIL))", "(X ))", "(BODY[] abc)", "(BODY[] {99999999999999999999}\r\n)" }) |bad| {
        l = lexer(bad);
        try t.expectError(error.BadResponse, Message.parse(a, &l, 1, &want));
    }
}

test "ranges, dates and flags" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualSlices(Range, &.{ .{ .first = 1, .last = 9 }, .{ .first = 11, .last = 11 } }, try parseRanges(a, "11,5:3,1:2,4,6:9"));
    try t.expectEqualSlices(Range, &.{.all}, try parseRanges(a, "2:4294967295,1:4294967295"));
    for ([_][]const u8{ "", "0", "1,", "1:", "*", "1:*", "-1", "4294967296" }) |bad| try t.expectError(error.BadResponse, parseRanges(a, bad));
    var out: std.Io.Writer.Allocating = .init(a);
    try writeDate(&out.writer, .{ .unix = 0, .offset_minutes = 60 }, true);
    try writeDate(&out.writer, .{ .unix = 0 }, false);
    try (Flags{}).write(&out.writer);
    try (Flags{ .seen = true, .others = &.{ "$Junk", "\\X" } }).write(&out.writer);
    try t.expectEqualStrings(" 1-Jan-1970 01:00:00 +01001-Jan-1970()(\\Seen $Junk \\X)", out.written());
    for ([_][]const u8{ "", "\\", "a b", "a)", "a\r\n", "\xc3\xa9" }) |bad| try t.expectError(error.BadArgument, (Flags{ .others = &.{bad} }).write(&out.writer));
    try t.expectError(error.BadArgument, writeDate(&out.writer, .{ .unix = std.math.maxInt(i64) }, true));
}
