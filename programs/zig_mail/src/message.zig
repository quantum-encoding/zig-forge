//! Reads a message into its parts (RFC 5322, RFC 2046). One pass over the bytes whatever the
//! nesting, no copies of bodies, and a bound on everything a sender can multiply.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const header = @import("header.zig");
const param = @import("param.zig");
const codec = @import("codec.zig");
const charset = @import("charset.zig");
const address = @import("address.zig");
const date = @import("date.zig");
const encoded_word = @import("encoded_word.zig");
const Field = header.Field;

pub const Limits = struct {
    /// Of one header, in bytes.
    max_header: usize = 1 << 20,
    /// Of one header.
    max_fields: usize = 2000,
    max_parts: usize = 2000,
    /// Parts inside parts.
    max_depth: usize = 32,
};

pub const Error = error{ HeaderTooLarge, TooManyFields, TooManyParts, TooDeep, OutOfMemory };

/// What is wrong with a message. It was read all the same.
pub const Defects = packed struct {
    /// A header ended without a blank line; the body starts where the last field ended.
    header_unterminated: bool = false,
    /// Content-Type is there but is not in the grammar, or is there twice. Read as text/plain in
    /// the first case, the first one counts in the second.
    bad_content_type: bool = false,
    /// A multipart type without a usable boundary. The part is not divided.
    no_boundary: bool = false,
    /// A multipart whose first delimiter never came.
    no_parts: bool = false,
    /// A multipart without its closing delimiter.
    unclosed: bool = false,
    /// A multipart or message under an encoding it must not have (RFC 2045 section 6.4). For a
    /// multipart the encoding is not looked at; a message is left whole.
    bad_encoding: bool = false,
    /// A CR inside a header that no LF follows. It is an ordinary character here, but some
    /// readers end the line there and so see other fields.
    bare_cr: bool = false,

    pub fn any(d: Defects) bool {
        return @as(u7, @bitCast(d)) != 0;
    }
};

pub const Encoding = enum { identity, base64, quoted_printable, unknown };

pub const Part = struct {
    /// Index in `Message.parts`. Part 0 is the message itself.
    parent: ?u32,
    depth: u32,
    first_child: ?u32 = null,
    next_sibling: ?u32 = null,
    fields: []const Field,
    /// Not decoded. For a multipart: everything, delimiters included.
    body: []const u8 = "",
    content_type: param.Value,
    encoding: Encoding,
    defects: Defects = .{},

    /// The first field of that name.
    pub fn field(p: *const Part, name: []const u8) ?Field {
        for (p.fields) |f| if (f.is(name)) return f;
        return null;
    }

    pub fn count(p: *const Part, name: []const u8) usize {
        var n: usize = 0;
        for (p.fields) |f| n += @intFromBool(f.is(name));
        return n;
    }

    /// An unstructured field (Subject, Comments) as UTF-8 for display, without line ends.
    pub fn textOf(p: *const Part, a: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        const f = p.field(name) orelse return null;
        return try encoded_word.decode(a, text.trim(try header.unfold(a, f.value)));
    }

    /// The addresses of the first field of that name. Check `count` where only one is allowed.
    pub fn addresses(p: *const Part, a: Allocator, name: []const u8) address.Error![]const address.Address {
        return address.parseList(a, (p.field(name) orelse return &.{}).value);
    }

    pub fn sentAt(p: *const Part) ?date.Date {
        return date.parse((p.field("Date") orelse return null).value) catch null;
    }

    pub fn isMultipart(p: *const Part) bool {
        return std.mem.eql(u8, p.content_type.major(), "multipart");
    }

    /// The body with its transfer encoding undone.
    pub fn decoded(p: *const Part, a: Allocator) Allocator.Error!codec.Decoded {
        return switch (if (p.first_child != null or p.isMultipart()) .identity else p.encoding) {
            .base64 => codec.decodeBase64(a, p.body),
            .quoted_printable => codec.decodeQuotedPrintable(a, p.body),
            .identity => .{ .bytes = p.body },
            .unknown => .{ .bytes = p.body, .damaged = true },
        };
    }

    /// The decoded body as UTF-8. Line ends stay as they are.
    pub fn textBody(p: *const Part, a: Allocator) (Allocator.Error || error{UnknownCharset})![]const u8 {
        const cs = charset.find(p.content_type.get("charset") orelse "utf-8") orelse return error.UnknownCharset;
        var out: text.List = .empty;
        try charset.append(a, &out, cs, (try p.decoded(a)).bytes, .keep);
        return out.items;
    }

    /// `inline` or `attachment` or another word, with its parameters.
    pub fn disposition(p: *const Part, a: Allocator) Allocator.Error!?param.Value {
        return param.parse(a, (p.field("Content-Disposition") orelse return null).value, .token);
    }

    /// The name the sender gave the file, decoded, also from the encoded words some senders
    /// wrongly put there. Text from a stranger: see `safeFileName`.
    pub fn fileName(p: *const Part, a: Allocator) Allocator.Error!?[]const u8 {
        const d = try p.disposition(a);
        const name = (if (d) |v| v.get("filename") else null) orelse p.content_type.get("name") orelse return null;
        return try encoded_word.decode(a, name);
    }
};

/// A name that can be created in a directory: the last component, without characters that mean
/// something to a file system on any common system or that hide what the name is, not hidden, at
/// most 200 bytes. Null if nothing is left.
pub fn safeFileName(a: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    const base = name[if (std.mem.lastIndexOfAny(u8, name, "/\\")) |i| i + 1 else 0..];
    var clean: text.List = .empty;
    try text.appendUtf8(a, &clean, base, .replace);
    var out: text.List = .empty;
    var it = std.unicode.Utf8View.initUnchecked(clean.items).iterator();
    while (it.nextCodepointSlice()) |c| switch (std.unicode.utf8Decode(c) catch unreachable) { // zig-lens-ignore: CATCH-UNREACHABLE appendUtf8 writes nothing else
        '<', '>', ':', '"', '|', '?', '*', '\t' => try out.append(a, '_'),
        // Line ends, characters without a width, and those that turn the direction: "exe.gpj"
        // behind one of them is shown as "jpg.exe".
        0x061c, 0x200b, 0x200e, 0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => try out.append(a, '_'),
        else => try out.appendSlice(a, c),
    };
    var n = std.mem.trim(u8, out.items, " .");
    if (n.len > 200) {
        var end: usize = 200;
        while (n[end] & 0xc0 == 0x80) end -= 1;
        n = std.mem.trimEnd(u8, n[0..end], " .");
    }
    if (n.len == 0) return null;
    // Windows gives these a meaning whatever the extension.
    const stem = n[0 .. std.mem.indexOfScalar(u8, n, '.') orelse n.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |r| if (std.ascii.eqlIgnoreCase(stem, r)) return try std.mem.concat(a, u8, &.{ "_", n });
    if (stem.len == 4 and std.ascii.isDigit(stem[3])) for ([_][]const u8{ "com", "lpt" }) |r| {
        if (std.ascii.eqlIgnoreCase(stem[0..3], r)) return try std.mem.concat(a, u8, &.{ "_", n });
    };
    return n;
}

pub const Message = struct {
    arena: std.heap.ArenaAllocator.State,
    gpa: Allocator,
    parts: []const Part,

    /// `bytes` must outlive the message; its slices point there.
    pub fn parse(gpa: Allocator, bytes: []const u8, limits: Limits) Error!Message {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var r: Reader = .{ .a = arena.allocator(), .s = bytes, .limits = limits };
        // A mailbox file's separator line, left in front of the message.
        const first = text.lineAt(bytes, 0);
        if (std.mem.startsWith(u8, first.text, "From ") and header.nameEnd(first.text) == null) r.pos = first.next;
        _ = try r.entity(null, 0, "text/plain");
        const parts = r.parts.items;
        return .{ .arena = arena.state, .gpa = gpa, .parts = parts };
    }

    pub fn deinit(m: *Message) void {
        m.arena.promote(m.gpa).deinit();
        m.* = undefined;
    }

    pub fn root(m: *const Message) *const Part {
        return &m.parts[0];
    }

    pub fn children(m: *const Message, p: *const Part) Children {
        return .{ .parts = m.parts, .at = p.first_child };
    }

    pub const Children = struct {
        parts: []const Part,
        at: ?u32,

        pub fn next(c: *Children) ?*const Part {
            const p = &c.parts[c.at orelse return null];
            c.at = p.next_sibling;
            return p;
        }
    };
};

/// A delimiter line of one of the open multiparts.
const Hit = struct {
    level: usize,
    last: bool,
    /// Where the line starts, and where the next one does.
    start: usize,
    next: usize,
};

const Reader = struct {
    a: Allocator,
    s: []const u8,
    limits: Limits,
    pos: usize = 0,
    parts: std.ArrayList(Part) = .empty,
    /// Of the multiparts that are open, outermost first.
    boundaries: std.ArrayList([]const u8) = .empty,

    /// Reads one entity at `pos`, up to a delimiter of an open multipart, which is returned, or
    /// to the end. Recursion is bounded by `max_depth`.
    fn entity(r: *Reader, parent: ?u32, depth: u32, default_type: []const u8) Error!?Hit {
        if (depth > r.limits.max_depth) return error.TooDeep;
        if (r.parts.items.len >= r.limits.max_parts) return error.TooManyParts;
        const index: u32 = @intCast(r.parts.items.len);
        var defects: Defects = .{};
        const fields = try r.fieldsAt(&defects);
        var part: Part = .{ .parent = parent, .depth = depth, .fields = fields, .content_type = .{ .main = default_type }, .encoding = .identity };
        if (part.field("Content-Type")) |f| {
            if (part.count("Content-Type") > 1) defects.bad_content_type = true;
            if (try param.parse(r.a, f.value, .media_type)) |v| part.content_type = v else {
                part.content_type = .{ .main = "text/plain" };
                defects.bad_content_type = true;
            }
        }
        if (part.field("Content-Transfer-Encoding")) |f| part.encoding = try encodingOf(r.a, f.value);
        const start = r.pos;
        try r.parts.append(r.a, part);

        var hit: ?Hit = null;
        if (part.isMultipart()) {
            if (part.encoding != .identity) defects.bad_encoding = true;
            const boundary = part.content_type.get("boundary") orelse "";
            if (boundary.len == 0 or boundary.len > 256 or text.isWsp(boundary[boundary.len - 1])) {
                defects.no_boundary = true;
                hit = r.scan();
            } else hit = try r.multipart(index, depth, boundary, &defects);
        } else if (std.mem.eql(u8, part.content_type.main, "message/rfc822") or std.mem.eql(u8, part.content_type.main, "message/global")) {
            if (part.encoding == .identity) {
                r.parts.items[index].first_child = index + 1;
                hit = try r.entity(index, depth + 1, "text/plain");
            } else {
                defects.bad_encoding = true;
                hit = r.scan();
            }
        } else hit = r.scan();

        // The line end before a delimiter belongs to the delimiter (RFC 2046 section 5.1.1).
        var end = if (hit) |h| h.start else r.s.len;
        if (hit != null and end > start and r.s[end - 1] == '\n') {
            end -= 1;
            if (end > start and r.s[end - 1] == '\r') end -= 1;
        }
        r.parts.items[index].body = r.s[start..@max(start, end)];
        r.parts.items[index].defects = defects;
        return hit;
    }

    fn multipart(r: *Reader, index: u32, depth: u32, boundary: []const u8, defects: *Defects) Error!?Hit {
        const level = r.boundaries.items.len;
        try r.boundaries.append(r.a, boundary);
        defer r.boundaries.shrinkRetainingCapacity(level);
        const child_type = if (std.mem.eql(u8, r.parts.items[index].content_type.main, "multipart/digest")) "message/rfc822" else "text/plain";
        var hit = r.scan(); // the preamble
        var previous: ?u32 = null;
        while (hit) |h| {
            if (h.level != level) break;
            r.pos = h.next;
            if (h.last) {
                r.boundaries.shrinkRetainingCapacity(level);
                if (previous == null) defects.no_parts = true;
                return r.scan(); // the epilogue
            }
            const child: u32 = @intCast(r.parts.items.len);
            hit = try r.entity(index, depth + 1, child_type);
            if (previous) |p| r.parts.items[p].next_sibling = child else r.parts.items[index].first_child = child;
            previous = child;
        }
        if (previous == null) defects.no_parts = true else defects.unclosed = true;
        return hit;
    }

    /// Goes on to the next delimiter line, or to the end.
    fn scan(r: *Reader) ?Hit {
        while (r.pos < r.s.len) {
            const line = text.lineAt(r.s, r.pos);
            if (r.delimiter(line)) |h| return h;
            r.pos = line.next;
        }
        return null;
    }

    /// The whole line has to fit, but for white space at its end. The innermost multipart is
    /// asked first.
    fn delimiter(r: *const Reader, line: text.Line) ?Hit {
        if (r.boundaries.items.len == 0 or !std.mem.startsWith(u8, line.text, "--")) return null;
        const s = std.mem.trimEnd(u8, line.text[2..], " \t");
        var level = r.boundaries.items.len;
        while (level > 0) {
            level -= 1;
            const b = r.boundaries.items[level];
            if (!std.mem.startsWith(u8, s, b)) continue;
            const last = std.mem.eql(u8, s[b.len..], "--");
            if (last or s.len == b.len) return .{ .level = level, .last = last, .start = r.pos, .next = line.next };
        }
        return null;
    }

    fn fieldsAt(r: *Reader, defects: *Defects) Error![]const Field {
        var out: std.ArrayList(Field) = .empty;
        const start = r.pos;
        // A delimiter ends a header too, even one that could be a field.
        var limit = r.s.len;
        if (r.boundaries.items.len != 0) {
            var i = start;
            while (i < r.s.len) {
                const line = text.lineAt(r.s, i);
                if (line.text.len == 0) break;
                if (r.delimiter(line) != null) {
                    limit = i;
                    break;
                }
                if (!text.isWsp(line.text[0]) and header.nameEnd(line.text) == null) break;
                i = line.next;
                if (i - start > r.limits.max_header) return error.HeaderTooLarge;
            }
        }
        var it: header.Iterator = .{ .bytes = r.s[0..limit], .pos = start };
        while (it.next()) |f| {
            if (it.pos - start > r.limits.max_header) return error.HeaderTooLarge;
            if (out.items.len == r.limits.max_fields) return error.TooManyFields;
            try out.append(r.a, f);
        }
        defects.header_unterminated = it.unterminated;
        // Up to the line at which the header ended, which may be the one with the CR.
        const last = text.lineAt(r.s[0..limit], it.pos);
        defects.bare_cr = hasBareCr(r.s[start..it.pos]) or std.mem.indexOfScalar(u8, last.text, '\r') != null;
        r.pos = it.body orelse limit;
        return out.items;
    }
};

fn hasBareCr(s: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '\r')) |cr| : (i = cr + 1) {
        if (cr + 1 == s.len or s[cr + 1] != '\n') return true;
    }
    return false;
}

fn encodingOf(a: Allocator, value: []const u8) Allocator.Error!Encoding {
    const v = (try param.parse(a, value, .token)) orelse return .unknown;
    const names = [_]struct { []const u8, Encoding }{
        .{ "7bit", .identity }, .{ "8bit", .identity },                     .{ "binary", .identity },
        .{ "base64", .base64 }, .{ "quoted-printable", .quoted_printable },
    };
    for (names) |n| if (std.mem.eql(u8, v.main, n[0])) return n[1];
    return .unknown;
}

test "file names" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "../../etc/passwd", "passwd" },    .{ "C:\\x\\y.txt", "y.txt" },                                .{ ".bashrc", "bashrc" },
        .{ "a/", null },                      .{ "..", null },                                             .{ "", null },
        .{ "NUL.txt", "_NUL.txt" },           .{ "com1", "_com1" },                                        .{ "common.txt", "common.txt" },
        .{ "a:b?.txt", "a_b_.txt" },          .{ "a\x00b", "a\u{FFFD}b" },                                 .{ "r\u{e9}sum\u{e9}.pdf", "r\u{e9}sum\u{e9}.pdf" },
        .{ "a\u{202e}gpj.exe", "a_gpj.exe" }, .{ "a\u{2028}\u{2066}\u{200b}\u{feff}\u{61c}b", "a_____b" }, .{ "\u{200d}\u{2030}", "\u{200d}\u{2030}" },
    };
    for (cases) |c| {
        const got = try safeFileName(a, c[0]);
        if (c[1]) |want| try t.expectEqualStrings(want, got.?) else try t.expect(got == null);
    }
    var many: [301]u8 = undefined;
    many[0] = 'x';
    for (0..150) |i| many[1 + 2 * i ..][0..2].* = "\u{e9}".*;
    const cut = (try safeFileName(a, &many)).?;
    try t.expectEqual(199, cut.len);
    try t.expect(std.unicode.utf8ValidateSlice(cut));
}
