//! Writes messages. Every value is checked before it is written: nothing a caller passes, from
//! a subject to a file name, can end a header line, so none can add a header.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const text = @import("text.zig");
const codec = @import("codec.zig");
const encoded_word = @import("encoded_word.zig");
const address = @import("address.zig");
const Date = @import("date.zig").Date;
pub const Mailbox = address.Mailbox;

pub const Error = error{
    /// A field name or value with a character that must not be there, or a field that has a
    /// place of its own in `Draft`.
    BadHeader,
    BadAddress,
    BadDate,
    /// A media type, parameter or file name.
    BadParameter,
    /// Text that is not UTF-8, a part of a type that has a form of its own, an empty multipart,
    /// or an attached message with bare CRs, NULs or lines over 998 bytes.
    BadBody,
    /// An address that is not ASCII, without `Options.utf8`.
    NeedsUtf8,
    TooDeep,
} || Writer.Error;

pub const Entropy = struct {
    ctx: ?*anyopaque = null,
    fillFn: *const fn (ctx: ?*anyopaque, out: []u8) void,

    pub fn fill(e: Entropy, out: []u8) void {
        e.fillFn(e.ctx, out);
    }
};

pub const Options = struct {
    /// Write UTF-8 in headers (RFC 6532). Only for a transport with SMTPUTF8, end to end.
    utf8: bool = false,
    /// For the boundaries of multiparts. They must not be guessable by whoever writes a part.
    entropy: Entropy,
};

pub const Extra = struct {
    name: []const u8,
    value: []const u8,
    /// `text`: any UTF-8, encoded where it must be. `structured`: ASCII in the field's own
    /// grammar, folded at its spaces and otherwise written as it is.
    kind: enum { text, structured } = .text,
};

/// There is no Bcc: who gets a copy belongs in the envelope.
pub const Draft = struct {
    from: []const Mailbox,
    /// Needed when `from` has more than one.
    sender: ?Mailbox = null,
    reply_to: []const Mailbox = &.{},
    to: []const Mailbox = &.{},
    cc: []const Mailbox = &.{},
    subject: []const u8 = "",
    date: Date,
    /// Without the angle brackets; see `messageId`.
    message_id: ?[]const u8 = null,
    in_reply_to: []const []const u8 = &.{},
    references: []const []const u8 = &.{},
    extra: []const Extra = &.{},
    body: Body,
};

pub const Param = struct { name: []const u8, value: []const u8 };

pub const Body = union(enum) {
    text: Text,
    data: Data,
    multipart: Multipart,
    /// A whole message, attached as message/rfc822.
    message: []const u8,

    /// UTF-8 whose lines end with LF or CRLF.
    pub const Text = struct {
        text: []const u8,
        subtype: []const u8 = "plain",
        /// Besides charset.
        params: []const Param = &.{},
        disposition: ?Disposition = null,
    };

    /// Bytes, sent as base64.
    pub const Data = struct {
        bytes: []const u8,
        media_type: []const u8 = "application/octet-stream",
        params: []const Param = &.{},
        disposition: ?Disposition = .{},
        /// Without the angle brackets, for `cid:` links.
        content_id: ?[]const u8 = null,
    };

    pub const Multipart = struct {
        /// mixed, alternative, related ...
        subtype: []const u8 = "mixed",
        params: []const Param = &.{},
        parts: []const Body,
    };
};

pub const Disposition = struct {
    kind: enum { attachment, @"inline" } = .attachment,
    file_name: ?[]const u8 = null,
};

pub const max_depth = 32;

/// Writes the message with CRLF line ends. On an error, what is written already is worthless.
pub fn write(w: *Writer, draft: *const Draft, options: Options) Error!void {
    var h: Folder = .{ .w = w, .utf8 = options.utf8 };
    if (!draft.date.writable()) return error.BadDate;
    var buf: [40]u8 = undefined;
    var d: Writer = .fixed(&buf);
    try draft.date.format(&d);
    try h.structured("Date", d.buffered());
    if (draft.from.len == 0 or draft.from.len > 1 and draft.sender == null) return error.BadAddress;
    try h.mailboxes("From", draft.from);
    if (draft.sender) |s| try h.mailboxes("Sender", &.{s});
    if (draft.reply_to.len != 0) try h.mailboxes("Reply-To", draft.reply_to);
    if (draft.to.len != 0) try h.mailboxes("To", draft.to);
    if (draft.cc.len != 0) try h.mailboxes("Cc", draft.cc);
    if (draft.message_id) |id| try h.ids("Message-ID", &.{id});
    if (draft.in_reply_to.len != 0) try h.ids("In-Reply-To", draft.in_reply_to);
    if (draft.references.len != 0) try h.ids("References", draft.references);
    if (draft.subject.len != 0) try h.unstructured("Subject", draft.subject);
    for (draft.extra) |x| {
        if (!text.allOf(x.name, isFieldName) or isReserved(x.name)) return error.BadHeader;
        switch (x.kind) {
            .text => try h.unstructured(x.name, x.value),
            .structured => try h.structured(x.name, x.value),
        }
    }
    try h.structured("MIME-Version", "1.0");
    try writeBody(&h, draft.body, options, 0);
}

/// `<random>@domain`, for `Draft.message_id`.
pub fn messageId(a: Allocator, entropy: Entropy, domain: []const u8) (Allocator.Error || error{BadAddress})![]const u8 {
    var bits: [16]u8 = undefined;
    entropy.fill(&bits);
    const id = try std.fmt.allocPrint(a, "{x}@{s}", .{ bits, domain });
    errdefer a.free(id);
    if (!isId(id, false)) return error.BadAddress;
    return id;
}

fn isFieldName(c: u8) bool {
    return c > ' ' and c < 0x7f and c != ':';
}

fn isReserved(name: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(name, "Content-")) return true;
    for ([_][]const u8{ "Date", "From", "Sender", "Reply-To", "To", "Cc", "Bcc", "Message-ID", "In-Reply-To", "References", "Subject", "MIME-Version" }) |r| {
        if (std.ascii.eqlIgnoreCase(name, r)) return true;
    }
    return false;
}

/// Something that reads back as one identifier: `left@right` without quoting.
fn isId(id: []const u8, utf8: bool) bool {
    if (id.len > 900 or !utf8 and !text.isAscii(id) or !std.unicode.utf8ValidateSlice(id)) return false;
    const at = std.mem.indexOfScalar(u8, id, '@') orelse return false;
    return isDotAtom(id[0..at]) and isDotAtom(id[at + 1 ..]);
}

fn isDotAtom(s: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |atom| if (!text.allOf(atom, text.isAtext)) return false;
    return true;
}

fn isDomain(s: []const u8) bool {
    if (s.len > 255) return false;
    if (s.len > 2 and s[0] == '[' and s[s.len - 1] == ']') {
        for (s[1 .. s.len - 1]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == ':' or c == '-')) return false;
        return true;
    }
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        for (label) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80)) return false;
    }
    return true;
}

/// One field at a time, folded so that lines stay under 79 characters where there is a place to
/// fold, and under 999 bytes always.
const Folder = struct {
    w: *Writer,
    utf8: bool,
    col: usize = 0,
    /// Nothing stands behind the name yet.
    fresh: bool = false,

    const soft = 78;
    const hard = 998;

    fn begin(h: *Folder, name: []const u8) Error!void {
        if (name.len > 100) return error.BadHeader;
        try h.w.writeAll(name);
        try h.w.writeByte(':');
        h.col = name.len + 1;
        h.fresh = true;
    }

    fn end(h: *Folder) Error!void {
        try h.w.writeAll("\r\n");
    }

    fn glue(h: *Folder, c: u8) Error!void {
        try h.w.writeByte(c);
        h.col += 1;
    }

    /// `space` and then the pieces, which stay together; on a new line if this one is full.
    fn unit(h: *Folder, space: []const u8, pieces: []const []const u8) Error!void {
        var len = space.len;
        for (pieces) |p| len += p.len;
        if (len >= hard) return error.BadHeader;
        if (h.col + len >= (if (h.fresh) @as(usize, hard) else soft)) {
            try h.w.writeAll("\r\n");
            h.col = 0;
        }
        h.fresh = false;
        try h.w.writeAll(space);
        for (pieces) |p| try h.w.writeAll(p);
        h.col += len;
    }

    /// Words behind the white space they have in `s`, which neither starts nor ends with any.
    fn words(h: *Folder, s: []const u8) Error!void {
        var space: []const u8 = " ";
        var i: usize = 0;
        while (i < s.len) {
            const start = i;
            while (i < s.len and !text.isWsp(s[i])) i += 1;
            try h.unit(space, &.{s[start..i]});
            const gap = i;
            while (i < s.len and text.isWsp(s[i])) i += 1;
            space = s[gap..i];
        }
    }

    fn structured(h: *Folder, name: []const u8, value: []const u8) Error!void {
        if (value.len == 0 or !foldable(value) or !h.fits(value)) return error.BadHeader;
        try h.begin(name);
        try h.words(value);
        try h.end();
    }

    fn unstructured(h: *Folder, name: []const u8, value: []const u8) Error!void {
        if (text.hasControl(value) or !std.unicode.utf8ValidateSlice(value)) return error.BadHeader;
        try h.begin(name);
        if (foldable(value) and h.fits(value) and !looksEncoded(value)) try h.words(value) else try h.encoded(value);
        try h.end();
    }

    fn encoded(h: *Folder, s: []const u8) Error!void {
        var e: encoded_word.Encoder = .init(s);
        var buf: [75]u8 = undefined;
        while (try e.next(&buf)) |word| try h.unit(" ", &.{word});
    }

    fn fits(h: *const Folder, s: []const u8) bool {
        return if (h.utf8) std.unicode.utf8ValidateSlice(s) else text.isAscii(s);
    }

    fn mailboxes(h: *Folder, name: []const u8, list: []const Mailbox) Error!void {
        try h.begin(name);
        for (list, 0..) |m, i| {
            if (i != 0) try h.glue(',');
            try h.mailbox(m);
        }
        try h.end();
    }

    fn mailbox(h: *Folder, m: Mailbox) Error!void {
        if (m.local.len == 0 or m.local.len > 64 or text.hasControl(m.local) or !isDomain(m.domain)) return error.BadAddress;
        for ([_][]const u8{ m.local, m.domain }) |s| if (!h.fits(s)) {
            return if (std.unicode.utf8ValidateSlice(s)) error.NeedsUtf8 else error.BadAddress;
        };
        var buf: [130]u8 = undefined;
        const local = if (isDotAtom(m.local)) m.local else try quote(&buf, m.local);
        if (m.name.len == 0) return h.unit(" ", &.{ local, "@", m.domain });
        try h.displayName(m.name);
        try h.unit(" ", &.{ "<", local, "@", m.domain, ">" });
    }

    fn displayName(h: *Folder, name: []const u8) Error!void {
        if (text.hasControl(name) or !std.unicode.utf8ValidateSlice(name)) return error.BadHeader;
        // Readers differ on encoded words in quoted strings, so what looks like one is encoded.
        if (!foldable(name) or !h.fits(name) or looksEncoded(name) or name.len > 60) return h.encoded(name);
        for (name) |c| {
            if (!text.isAtext(c) and c != ' ') break;
        } else if (std.mem.indexOf(u8, name, "  ") == null) return h.words(name);
        var buf: [130]u8 = undefined;
        try h.unit(" ", &.{try quote(&buf, name)});
    }

    fn ids(h: *Folder, name: []const u8, list: []const []const u8) Error!void {
        try h.begin(name);
        for (list) |id| {
            if (!isId(id, h.utf8)) return error.BadHeader;
            try h.unit(" ", &.{ "<", id, ">" });
        }
        try h.end();
    }

    fn param(h: *Folder, p: Param) Error!void {
        if (p.name.len > 40 or !text.allOf(p.name, isParamName)) return error.BadParameter;
        if (text.hasControl(p.value) or !std.unicode.utf8ValidateSlice(p.value)) return error.BadParameter;
        try h.glue(';');
        if (text.isAscii(p.value) and p.value.len <= 60 and !looksEncoded(p.value)) {
            if (text.allOf(p.value, text.isToken)) return h.unit(" ", &.{ p.name, "=", p.value });
            var buf: [130]u8 = undefined;
            return h.unit(" ", &.{ p.name, "=", try quote(&buf, p.value) });
        }
        // RFC 2231, in pieces of at most 50 characters. A piece may end inside a character.
        const charset_name = "utf-8''";
        var length: usize = charset_name.len;
        for (p.value) |c| length += if (isAttrChar(c)) 1 else 3;
        var i: usize = 0;
        var section: usize = 0;
        while (i < p.value.len) : (section += 1) {
            if (section == 100) return error.BadParameter;
            if (section != 0) try h.glue(';');
            var buf: [60]u8 = undefined;
            var piece: Writer = .fixed(&buf);
            if (section == 0) try piece.writeAll(charset_name);
            while (i < p.value.len and piece.end <= 50) : (i += 1) {
                if (isAttrChar(p.value[i])) try piece.writeByte(p.value[i]) else {
                    try piece.writeByte('%');
                    try codec.writeHex(&piece, p.value[i]);
                }
            }
            var number: [8]u8 = undefined;
            var n: Writer = .fixed(&number);
            if (length > 50) try n.print("*{d}*=", .{section}) else try n.writeAll("*=");
            try h.unit(" ", &.{ p.name, n.buffered(), piece.buffered() });
        }
    }
};

/// Whether folding `s` at its white space gives it back when unfolded.
fn foldable(s: []const u8) bool {
    return !text.hasControl(s) and (s.len == 0 or !text.isWsp(s[0]) and !text.isWsp(s[s.len - 1])) and longestWord(s) <= 900;
}

fn longestWord(s: []const u8) usize {
    var longest: usize = 0;
    var it = std.mem.tokenizeAny(u8, s, " \t");
    while (it.next()) |word| longest = @max(longest, word.len);
    // A run of white space is written with the word behind it.
    var run: usize = 0;
    var widest: usize = 0;
    for (s) |c| {
        run = if (text.isWsp(c)) run + 1 else 0;
        widest = @max(widest, run);
    }
    return longest + widest;
}

fn looksEncoded(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "=?") != null;
}

fn quote(buf: []u8, s: []const u8) Writer.Error![]const u8 {
    var w: Writer = .fixed(buf);
    try w.writeByte('"');
    for (s) |c| {
        if (c == '"' or c == '\\') try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeByte('"');
    return w.buffered();
}

fn isParamName(c: u8) bool {
    return text.isToken(c) and c != '*' and c != '\'' and c != '%';
}

const isAttrChar = isParamName;

fn writeBody(h: *Folder, body: Body, options: Options, depth: usize) Error!void {
    if (depth > max_depth) return error.TooDeep;
    const w = h.w;
    switch (body) {
        .text => |t| {
            if (!std.unicode.utf8ValidateSlice(t.text)) return error.BadBody;
            try contentType(h, &.{ "text", t.subtype }, t.params, .{ .name = "charset", .value = if (text.isAscii(t.text)) "us-ascii" else "utf-8" });
            const plain = travelsAsItIs(t.text);
            if (!plain) try h.structured("Content-Transfer-Encoding", "quoted-printable");
            if (t.disposition) |d| try disposition(h, d);
            try h.end();
            if (plain) try writeLines(w, t.text) else try codec.writeQuotedPrintable(w, t.text);
            // A message ends with a line end; inside a multipart the text stays as it is.
            if (depth == 0 and !std.mem.endsWith(u8, t.text, "\n")) try w.writeAll("\r\n");
        },
        .data => |d| {
            const slash = std.mem.indexOfScalar(u8, d.media_type, '/') orelse return error.BadParameter;
            const major = d.media_type[0..slash];
            for ([_][]const u8{ "multipart", "message" }) |own| if (std.ascii.eqlIgnoreCase(major, own)) return error.BadBody;
            try contentType(h, &.{ major, d.media_type[slash + 1 ..] }, d.params, null);
            try h.structured("Content-Transfer-Encoding", "base64");
            if (d.disposition) |x| try disposition(h, x);
            if (d.content_id) |id| try h.ids("Content-ID", &.{id});
            try h.end();
            try codec.writeBase64(w, d.bytes);
        },
        .multipart => |m| {
            if (m.parts.len == 0) return error.BadBody;
            // "=_" cannot stand in base64 or quoted-printable text.
            var bits: [16]u8 = undefined;
            options.entropy.fill(&bits);
            var buf: [34]u8 = undefined;
            var b: Writer = .fixed(&buf);
            try b.print("=_{x}", .{bits});
            const boundary = b.buffered();
            try contentType(h, &.{ "multipart", m.subtype }, m.params, .{ .name = "boundary", .value = boundary });
            if (hasEightBit(body, depth)) try h.structured("Content-Transfer-Encoding", "8bit");
            try h.end();
            for (m.parts) |part| {
                try w.print("--{s}\r\n", .{boundary});
                try writeBody(h, part, options, depth + 1);
                try w.writeAll("\r\n");
            }
            try w.print("--{s}--\r\n", .{boundary});
        },
        .message => |bytes| {
            var at: usize = 0;
            while (at < bytes.len) {
                const line = text.lineAt(bytes, at);
                if (line.text.len > 998 or std.mem.indexOfAny(u8, line.text, "\r\x00") != null) return error.BadBody;
                at = line.next;
            }
            try contentType(h, &.{ "message", "rfc822" }, &.{}, null);
            if (!text.isAscii(bytes)) try h.structured("Content-Transfer-Encoding", "8bit");
            try h.end();
            try writeLines(w, bytes);
        },
    }
}

fn hasEightBit(body: Body, depth: usize) bool {
    return switch (body) {
        .message => |bytes| !text.isAscii(bytes),
        .multipart => |m| if (depth > max_depth) false else for (m.parts) |p| {
            if (hasEightBit(p, depth + 1)) break true;
        } else false,
        else => false,
    };
}

fn contentType(h: *Folder, main: *const [2][]const u8, params: []const Param, own: ?Param) Error!void {
    for (main) |m| if (m.len > 100 or !text.allOf(m, text.isToken)) return error.BadParameter;
    try h.begin("Content-Type");
    try h.unit(" ", &.{ main[0], "/", main[1] });
    if (own) |p| try h.param(p);
    for (params, 0..) |p, i| {
        if (own) |o| if (std.ascii.eqlIgnoreCase(o.name, p.name)) return error.BadParameter;
        for (params[0..i]) |before| if (std.ascii.eqlIgnoreCase(before.name, p.name)) return error.BadParameter;
        try h.param(p);
    }
    try h.end();
}

fn disposition(h: *Folder, d: Disposition) Error!void {
    try h.begin("Content-Disposition");
    try h.unit(" ", &.{@tagName(d.kind)});
    if (d.file_name) |name| try h.param(.{ .name = "filename", .value = name });
    try h.end();
}

/// Text that no transport needs to change: ASCII without controls, lines of at most 998 bytes,
/// none that starts with "." or "From " or ends with white space.
fn travelsAsItIs(s: []const u8) bool {
    var at: usize = 0;
    while (at < s.len) {
        const line = text.lineAt(s, at);
        at = line.next;
        const l = line.text;
        if (l.len > 998 or text.hasControl(l) or !text.isAscii(l)) return false;
        if (l.len != 0 and (l[0] == '.' or text.isWsp(l[l.len - 1]))) return false;
        if (std.mem.startsWith(u8, l, "From ")) return false;
    }
    return true;
}

fn writeLines(w: *Writer, s: []const u8) Writer.Error!void {
    var at: usize = 0;
    while (at < s.len) {
        const line = text.lineAt(s, at);
        try w.writeAll(line.text);
        if (line.ended) try w.writeAll("\r\n");
        at = line.next;
    }
}
