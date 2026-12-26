// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Minimal streaming XML parser for XLSX files
//!
//! Handles what xlsx parts hold: elements with attributes, text content
//! (whitespace-only text included), CDATA, the predefined entities, character
//! references and end-of-line handling. Skips processing instructions,
//! comments and DOCTYPE. It does not check well-formedness, except that
//! `finish` tells a document that breaks off from a whole one.

const std = @import("std");
const Allocator = std.mem.Allocator;

const whitespace = " \t\r\n";

pub const Attr = struct {
    /// As written, with its prefix.
    name: []const u8,
    /// As written: `decodeAlloc` resolves references.
    value: []const u8,
};

/// The attributes of one start tag, read from its text when asked for, so
/// that there is no limit on how many a tag may have.
pub const Attrs = struct {
    raw: []const u8,

    pub fn iterate(self: Attrs) Iterator {
        return .{ .raw = self.raw };
    }

    pub const Iterator = struct {
        raw: []const u8,
        pos: usize = 0,

        pub fn next(self: *Iterator) ?Attr {
            const raw = self.raw;
            while (true) {
                const start = std.mem.indexOfNonePos(u8, raw, self.pos, whitespace) orelse return null;
                const end = std.mem.indexOfAnyPos(u8, raw, start, "=" ++ whitespace) orelse return null;
                const eq = std.mem.indexOfNonePos(u8, raw, end, whitespace) orelse return null;
                self.pos = eq;
                if (raw[eq] != '=') continue;
                const open = std.mem.indexOfNonePos(u8, raw, eq + 1, whitespace) orelse return null;
                if (raw[open] != '"' and raw[open] != '\'') return null;
                const close = std.mem.indexOfScalarPos(u8, raw, open + 1, raw[open]) orelse return null;
                self.pos = close + 1;
                return .{ .name = raw[start..end], .value = raw[open + 1 .. close] };
            }
        }
    };
};

pub const Event = union(enum) {
    element_start: ElementStart,
    element_end: []const u8,
    text: []const u8,

    pub const ElementStart = struct {
        name: []const u8,
        attrs: Attrs,
        self_closing: bool,
    };
};

pub const XmlParser = struct {
    data: []const u8,
    pos: usize = 0,
    /// Buffer for decoded text.
    buf: [4096]u8 = undefined,
    pending_self_close: ?[]const u8 = null,
    /// Where the text or CDATA section being given out ends. It is kept,
    /// since a long one comes in pieces and looking again for each of them
    /// takes time in the square of its length.
    run_end: usize = 0,
    in_cdata: bool = false,
    /// Open elements.
    depth: usize = 0,
    seen_element: bool = false,
    /// A tag, comment or section has no end, or an end tag no start.
    broken: bool = false,

    pub fn init(data: []const u8) XmlParser {
        return .{ .data = data };
    }

    /// Whether the document, read to its end, was a whole one.
    pub fn finish(self: *const XmlParser) error{Malformed}!void {
        if (self.broken or self.depth != 0 or !self.seen_element) return error.Malformed;
    }

    pub fn next(self: *XmlParser) ?Event {
        if (self.pending_self_close) |name| {
            self.pending_self_close = null;
            self.depth -= 1;
            return .{ .element_end = name };
        }
        // Skipped constructs loop here rather than recurse, so that many of
        // them in a row do not use up the stack.
        while (self.pos < self.data.len) {
            if (self.in_cdata and self.pos == self.run_end) {
                self.in_cdata = false;
                self.pos += "]]>".len;
            } else if (self.in_cdata) {
                return self.textEvent();
            } else if (self.data[self.pos] != '<') {
                if (self.pos >= self.run_end) self.run_end = std.mem.indexOfScalarPos(u8, self.data, self.pos, '<') orelse self.data.len;
                return self.textEvent();
            } else if (self.parseTag()) |event| return event;
        }
        return null;
    }

    /// The next piece of the text up to `run_end`. Whitespace-only text is
    /// given out too: a rich-text run of just " " is content.
    fn textEvent(self: *XmlParser) Event {
        const raw = self.data[self.pos..self.run_end];
        const plain = std.mem.indexOfAny(u8, raw, if (self.in_cdata) "\r" else "&\r") orelse raw.len;
        if (plain == raw.len or plain > self.buf.len) {
            self.pos += plain;
            return .{ .text = raw[0..plain] };
        }
        const decoded = decodeRun(raw, &self.buf, !self.in_cdata);
        self.pos += decoded.consumed;
        return .{ .text = decoded.text };
    }

    /// Reads what starts with '<'; null if that was nothing to report.
    fn parseTag(self: *XmlParser) ?Event {
        const rest = self.data[self.pos..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            self.skipPast(4, "-->");
            return null;
        }
        if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            self.pos += "<![CDATA[".len;
            self.run_end = std.mem.indexOfPos(u8, self.data, self.pos, "]]>") orelse {
                self.breakOff();
                return null;
            };
            self.in_cdata = true;
            return null;
        }
        if (std.mem.startsWith(u8, rest, "<?")) {
            self.skipPast(2, "?>");
            return null;
        }
        if (std.mem.startsWith(u8, rest, "<!")) {
            self.skipDoctype();
            return null;
        }
        if (std.mem.startsWith(u8, rest, "</")) {
            const start = self.pos + 2;
            const end = std.mem.indexOfScalarPos(u8, self.data, start, '>') orelse {
                self.breakOff();
                return null;
            };
            self.pos = end + 1;
            if (self.depth == 0) self.broken = true else self.depth -= 1;
            return .{ .element_end = stripNamespace(std.mem.trim(u8, self.data[start..end], whitespace)) };
        }

        const name_start = self.pos + 1;
        const name_end = std.mem.indexOfAnyPos(u8, self.data, name_start, ">/" ++ whitespace) orelse {
            self.breakOff();
            return null;
        };
        // The end of the tag is the first '>' outside quotes.
        var end = name_end;
        while (true) {
            end = std.mem.indexOfAnyPos(u8, self.data, end, ">\"'") orelse {
                self.breakOff();
                return null;
            };
            if (self.data[end] == '>') break;
            end = 1 + (std.mem.indexOfScalarPos(u8, self.data, end + 1, self.data[end]) orelse {
                self.breakOff();
                return null;
            });
        }
        const self_closing = end > name_end and self.data[end - 1] == '/';
        const name = stripNamespace(self.data[name_start..name_end]);
        self.pos = end + 1;
        self.seen_element = true;
        self.depth += 1;
        if (self_closing) self.pending_self_close = name;
        return .{ .element_start = .{
            .name = name,
            .attrs = .{ .raw = self.data[name_end .. end - @intFromBool(self_closing)] },
            .self_closing = self_closing,
        } };
    }

    fn breakOff(self: *XmlParser) void {
        self.broken = true;
        self.pos = self.data.len;
    }

    fn skipPast(self: *XmlParser, opening: usize, closing: []const u8) void {
        const at = std.mem.indexOfPos(u8, self.data, self.pos + opening, closing) orelse return self.breakOff();
        self.pos = at + closing.len;
    }

    /// `<!DOCTYPE …>` with its internal subset in brackets, if any.
    fn skipDoctype(self: *XmlParser) void {
        self.pos += 2;
        var in_subset = false;
        while (self.pos < self.data.len) switch (self.data[self.pos]) {
            '"', '\'' => |quote| {
                self.pos = 1 + (std.mem.indexOfScalarPos(u8, self.data, self.pos + 1, quote) orelse return self.breakOff());
            },
            '<' => if (std.mem.startsWith(u8, self.data[self.pos..], "<!--")) self.skipPast(4, "-->") else {
                self.pos += 1;
            },
            '[', ']' => |c| {
                in_subset = c == '[';
                self.pos += 1;
            },
            '>' => {
                self.pos += 1;
                if (!in_subset) return;
            },
            else => self.pos += 1,
        };
        self.broken = true;
    }
};

/// `bytes`, one part of a package, as UTF-8. Takes `bytes` over: they are the
/// result or are freed. A part is UTF-8, or UTF-16 with a byte order mark
/// (ECMA-376 Part 2, 8.1.4); anything else is `Malformed`.
pub fn toUtf8(allocator: Allocator, bytes: []u8) error{ OutOfMemory, Malformed }![]u8 {
    const endian: std.builtin.Endian = if (std.mem.startsWith(u8, bytes, "\xff\xfe"))
        .little
    else if (std.mem.startsWith(u8, bytes, "\xfe\xff"))
        .big
    else {
        if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
        allocator.free(bytes);
        return error.Malformed;
    };
    defer allocator.free(bytes);
    if (bytes.len % 2 != 0) return error.Malformed;
    const units = try allocator.alloc(u16, bytes.len / 2 - 1);
    defer allocator.free(units);
    for (units, 1..) |*u, i| u.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, bytes[i * 2 ..][0..2], endian));
    return std.unicode.utf16LeToUtf8Alloc(allocator, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

/// Strip XML namespace prefix (e.g., "x:sheet" → "sheet")
fn stripNamespace(name: []const u8) []const u8 {
    if (std.mem.indexOf(u8, name, ":")) |colon| {
        return name[colon + 1 ..];
    }
    return name;
}

pub const Decoded = struct {
    text: []const u8,
    /// Bytes of the input the text covers.
    consumed: usize,
};

/// Decode character data into `buf`: the five predefined entities, decimal
/// and hex character references (as UTF-8), and XML end-of-line handling
/// (a literal CR LF or lone CR reads as LF; a CR from `&#13;` is kept).
/// An unknown or malformed reference is kept as written. Stops before any
/// piece that would not fit, so `consumed` may be less than `input.len`;
/// with a buffer of at least 4 bytes it always makes progress, and with
/// `buf.len >= input.len` it decodes everything (decoding never grows text).
pub fn decodeText(input: []const u8, buf: []u8) Decoded {
    return decodeRun(input, buf, true);
}

/// `decodeText`; without `references` for CDATA, where `&` is only itself.
fn decodeRun(input: []const u8, buf: []u8, references: bool) Decoded {
    var out: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        var piece: [4]u8 = undefined;
        var piece_len: usize = 1;
        var used: usize = 1;
        const c = input[i];
        if (c == '\r') {
            if (i + 1 < input.len and input[i + 1] == '\n') {
                i += 1; // the LF that follows is the line end
                continue;
            }
            piece[0] = '\n';
        } else if (c == '&' and references) {
            if (decodeReference(input[i..], &piece)) |ref| {
                piece_len = ref.len;
                used = ref.used;
            } else {
                piece[0] = '&';
            }
        } else {
            piece[0] = c;
        }
        if (out + piece_len > buf.len) break;
        @memcpy(buf[out .. out + piece_len], piece[0..piece_len]);
        out += piece_len;
        i += used;
    }
    return .{ .text = buf[0..out], .consumed = i };
}

/// `raw` (an attribute value or other character data) decoded into a new
/// allocation owned by the caller.
pub fn decodeAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, raw.len);
    const decoded = decodeText(raw, buf);
    std.debug.assert(decoded.consumed == raw.len);
    if (decoded.text.len == buf.len) return buf;
    if (allocator.resize(buf, decoded.text.len)) return buf[0..decoded.text.len];
    defer allocator.free(buf);
    return allocator.dupe(u8, decoded.text);
}

const Reference = struct { len: usize, used: usize };

/// The reference at the start of `s` (which begins with '&'), written to
/// `out` as UTF-8, or null when it is not one this decoder knows.
fn decodeReference(s: []const u8, out: *[4]u8) ?Reference {
    const named = [_]struct { []const u8, u8 }{
        .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' },
    };
    for (named) |n| {
        if (matchEntity(s, n[0])) {
            out[0] = n[1];
            return .{ .len = 1, .used = n[0].len };
        }
    }
    if (s.len < 4 or s[1] != '#') return null;
    const hex = s[2] == 'x' or s[2] == 'X';
    const digits_start: usize = if (hex) 3 else 2;
    // At most 6 hex or 7 decimal digits: anything longer is past U+10FFFF.
    const semi = std.mem.indexOfScalarPos(u8, s[0..@min(s.len, digits_start + 8)], digits_start, ';') orelse return null;
    if (semi == digits_start) return null;
    for (s[digits_start..semi]) |d| {
        const ok = if (hex) std.ascii.isHex(d) else std.ascii.isDigit(d);
        if (!ok) return null;
    }
    const cp = std.fmt.parseInt(u21, s[digits_start..semi], if (hex) 16 else 10) catch return null;
    const n = std.unicode.utf8Encode(cp, out) catch return null;
    return .{ .len = n, .used = semi + 1 };
}

fn matchEntity(data: []const u8, entity: []const u8) bool {
    if (data.len < entity.len) return false;
    return std.mem.eql(u8, data[0..entity.len], entity);
}

/// The value of the attribute `name`, which has no prefix: `q:r` is another
/// attribute than `r`.
pub fn getAttr(attrs: Attrs, name: []const u8) ?[]const u8 {
    var it = attrs.iterate();
    while (it.next()) |attr| if (std.mem.eql(u8, attr.name, name)) return attr.value;
    return null;
}

/// The value of the first attribute `local` that has a prefix (`r:id`).
pub fn getPrefixedAttr(attrs: Attrs, local: []const u8) ?[]const u8 {
    var it = attrs.iterate();
    while (it.next()) |attr| {
        const colon = std.mem.indexOfScalar(u8, attr.name, ':') orelse continue;
        if (std.mem.eql(u8, attr.name[colon + 1 ..], local)) return attr.value;
    }
    return null;
}

test "basic XML parsing" {
    const xml = "<root><child attr=\"val\">text</child></root>";
    var parser = XmlParser.init(xml);

    // <root>
    const e1 = parser.next().?;
    try std.testing.expectEqualStrings("root", e1.element_start.name);

    // <child attr="val">
    const e2 = parser.next().?;
    try std.testing.expectEqualStrings("child", e2.element_start.name);
    try std.testing.expectEqualStrings("val", getAttr(e2.element_start.attrs, "attr").?);

    // text
    const e3 = parser.next().?;
    try std.testing.expectEqualStrings("text", e3.text);

    // </child>
    const e4 = parser.next().?;
    try std.testing.expectEqualStrings("child", e4.element_end);

    // </root>
    const e5 = parser.next().?;
    try std.testing.expectEqualStrings("root", e5.element_end);

    try std.testing.expect(parser.next() == null);
}

test "self-closing tags" {
    const xml = "<sheet name=\"S1\" sheetId=\"1\"/>";
    var parser = XmlParser.init(xml);

    const e1 = parser.next().?;
    try std.testing.expectEqualStrings("sheet", e1.element_start.name);
    try std.testing.expect(e1.element_start.self_closing);

    const e2 = parser.next().?;
    try std.testing.expectEqualStrings("sheet", e2.element_end);

    try std.testing.expect(parser.next() == null);
}

test "namespace stripping" {
    const xml = "<x:workbook><x:sheet r:id=\"rId1\"/></x:workbook>";
    var parser = XmlParser.init(xml);

    const e1 = parser.next().?;
    try std.testing.expectEqualStrings("workbook", e1.element_start.name);

    const e2 = parser.next().?;
    try std.testing.expectEqualStrings("sheet", e2.element_start.name);
    try std.testing.expectEqualStrings("rId1", getPrefixedAttr(e2.element_start.attrs, "id").?);
}

test "entity decoding" {
    const xml = "<t>Tom &amp; Jerry &lt;3&gt;</t>";
    var parser = XmlParser.init(xml);

    _ = parser.next(); // <t>
    const text = parser.next().?;
    try std.testing.expectEqualStrings("Tom & Jerry <3>", text.text);
}

test "long text with entities arrives whole, in chunks" {
    const a = std.testing.allocator;
    var doc: std.ArrayListUnmanaged(u8) = .empty;
    defer doc.deinit(a);
    var want: std.ArrayListUnmanaged(u8) = .empty;
    defer want.deinit(a);
    try doc.appendSlice(a, "<t>");
    for (0..3000) |_| {
        try doc.appendSlice(a, "a&amp;\r\n");
        try want.appendSlice(a, "a&\n");
    }
    try doc.appendSlice(a, "</t>");

    var parser = XmlParser.init(doc.items);
    var got: std.ArrayListUnmanaged(u8) = .empty;
    defer got.deinit(a);
    var events: usize = 0;
    while (parser.next()) |ev| switch (ev) {
        .text => |t| {
            try got.appendSlice(a, t);
            events += 1;
        },
        else => {},
    };
    try std.testing.expectEqualStrings(want.items, got.items);
    try std.testing.expect(events > 1);
}

test "whitespace-only text and character references" {
    var parser = XmlParser.init("<t> </t><t>&#65;&#x42;&#xZZ;&bogus;</t>");
    _ = parser.next();
    try std.testing.expectEqualStrings(" ", parser.next().?.text);
    _ = parser.next();
    _ = parser.next();
    try std.testing.expectEqualStrings("AB&#xZZ;&bogus;", parser.next().?.text);
}
