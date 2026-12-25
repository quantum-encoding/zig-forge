//! A strict reader for XML 1.0 (fifth edition) with namespaces, for untrusted documents.
//!
//! Every rule of well-formedness that applies without a document type definition is checked.
//! A DOCTYPE may name an external subset, which is never opened; one with an internal subset is
//! refused, so no entity but the five predefined ones exists and text cannot grow. The document
//! is read in one pass without recursion, into nodes that point into the source where they can.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    /// Not well-formed. `Diagnostic` says where and why.
    Malformed,
    /// A document type definition inside the document.
    InternalSubset,
    /// An encoding other than UTF-8, UTF-16, US-ASCII and ISO-8859-1.
    UnsupportedEncoding,
    /// Past one of `Limits`.
    TooLarge,
};

pub const Limits = struct {
    max_bytes: usize = 64 << 20,
    max_nodes: usize = 2_000_000,
    max_attributes: usize = 4_000_000,
    max_attributes_per_element: usize = 1024,
    max_depth: usize = 512,
};

pub const Diagnostic = struct {
    /// Offset in the document, once it is UTF-8.
    offset: usize = 0,
    reason: []const u8 = "",

    /// Line and column, from 1, both counted in the UTF-8 text.
    pub fn position(d: Diagnostic, text: []const u8) [2]usize {
        const before = text[0..@min(d.offset, text.len)];
        const start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
        return .{ std.mem.count(u8, before, "\n") + 1, before.len - start + 1 };
    }
};

pub const Id = u32;
pub const none: Id = std.math.maxInt(Id);

pub const Attribute = struct {
    /// Namespace name; empty for none.
    ns: []const u8,
    name: []const u8,
    value: []const u8,
};

pub const Node = struct {
    kind: enum { element, text },
    /// Elements: namespace name (empty for none) and local name.
    ns: []const u8 = "",
    name: []const u8 = "",
    /// Text: its characters. Neighbouring text and CDATA sections are one node.
    text: []const u8 = "",
    first_attribute: u32 = 0,
    attribute_count: u32 = 0,
    parent: Id = none,
    first_child: Id = none,
    last_child: Id = none,
    next: Id = none,
    prev: Id = none,
};

pub const xml_ns = "http://www.w3.org/XML/1998/namespace";
const xmlns_ns = "http://www.w3.org/2000/xmlns/";

/// A document read to the end. Node 0 is the root element.
pub const Document = struct {
    arena: std.heap.ArenaAllocator.State,
    nodes: []const Node,
    attributes: []const Attribute,

    /// `source` must outlive the document.
    pub fn parse(gpa: Allocator, source: []const u8, limits: Limits, diagnostic: ?*Diagnostic) Error!Document {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var ignored: Diagnostic = .{};
        if (source.len > limits.max_bytes) return error.TooLarge;
        var p: Parser = .{ .gpa = gpa, .arena = arena.allocator(), .s = undefined, .limits = limits, .diagnostic = diagnostic orelse &ignored };
        defer p.deinit();
        p.s = try decode(p.arena, source, p.diagnostic);
        try p.document();
        const nodes = try p.arena.dupe(Node, p.nodes.items);
        const attributes = try p.arena.dupe(Attribute, p.attributes.items);
        return .{ .arena = arena.state, .nodes = nodes, .attributes = attributes };
    }

    pub fn deinit(d: *Document, gpa: Allocator) void {
        d.arena.promote(gpa).deinit();
        d.* = undefined;
    }

    pub fn attributesOf(d: *const Document, id: Id) []const Attribute {
        const n = d.nodes[id];
        return d.attributes[n.first_attribute..][0..n.attribute_count];
    }

    /// The value of an attribute, by namespace name (empty for none) and local name.
    pub fn attribute(d: *const Document, id: Id, ns: []const u8, name: []const u8) ?[]const u8 {
        for (d.attributesOf(id)) |a| {
            if (std.mem.eql(u8, a.name, name) and std.mem.eql(u8, a.ns, ns)) return a.value;
        }
        return null;
    }
};

// ---- encodings ------------------------------------------------------------------------------

fn bad(d: *Diagnostic, offset: usize, reason: []const u8) Error {
    d.* = .{ .offset = offset, .reason = reason };
    return error.Malformed;
}

/// The document as UTF-8 without a byte order mark.
fn decode(arena: Allocator, s: []const u8, d: *Diagnostic) Error![]const u8 {
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) return checkUtf8(s[3..], d, true);
    if (std.mem.startsWith(u8, s, "\xFF\xFE")) return utf16(arena, s[2..], .little, d);
    if (std.mem.startsWith(u8, s, "\xFE\xFF")) return utf16(arena, s[2..], .big, d);
    if (std.mem.startsWith(u8, s, "<\x00?\x00")) return utf16(arena, s, .little, d);
    if (std.mem.startsWith(u8, s, "\x00<\x00?")) return utf16(arena, s, .big, d);
    const name = declaredEncoding(s) orelse return checkUtf8(s, d, false);
    if (isName(name, &.{"UTF-8"})) return checkUtf8(s, d, false);
    if (isName(name, &.{"US-ASCII"})) {
        for (s, 0..) |c, i| if (c >= 0x80) return bad(d, i, "a byte that is not ASCII");
        return s;
    }
    if (isName(name, &.{ "ISO-8859-1", "ISO_8859-1", "LATIN1" })) {
        var high: usize = 0;
        for (s) |c| high += c >> 7;
        if (high == 0) return s;
        const out = try arena.alloc(u8, s.len + high);
        var n: usize = 0;
        for (s) |c| {
            if (c < 0x80) {
                out[n] = c;
                n += 1;
            } else {
                out[n] = 0xC0 | (c >> 6);
                out[n + 1] = 0x80 | (c & 0x3F);
                n += 2;
            }
        }
        return out;
    }
    // Declared as UTF-16, yet the declaration itself was readable as bytes.
    if (isName(name, &.{ "UTF-16", "UTF-16LE", "UTF-16BE" })) return bad(d, 0, "declared as UTF-16 but is not");
    return error.UnsupportedEncoding;
}

fn isName(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return false;
}

/// A first look at the XML declaration; the parser checks it in full later.
fn declaredEncoding(s: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, s, "<?xml") or s.len < 6 or !isSpace(s[5])) return null;
    const end = std.mem.indexOf(u8, s[0..@min(s.len, 1024)], "?>") orelse return null;
    const at = std.mem.indexOf(u8, s[0..end], "encoding") orelse return null;
    var i = at + "encoding".len;
    while (i < end and (isSpace(s[i]) or s[i] == '=')) i += 1;
    if (i >= end or (s[i] != '"' and s[i] != '\'')) return null;
    const close = std.mem.indexOfScalarPos(u8, s[0..end], i + 1, s[i]) orelse return null;
    return s[i + 1 .. close];
}

fn checkUtf8(s: []const u8, d: *Diagnostic, marked: bool) Error![]const u8 {
    if (marked) if (declaredEncoding(s)) |name| {
        if (!isName(name, &.{"UTF-8"})) return bad(d, 0, "the byte order mark and the declared encoding differ");
    };
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + n > s.len or !std.unicode.utf8ValidateSlice(s[i..][0..n])) break;
        i += n;
    }
    return bad(d, i, "not valid UTF-8");
}

fn utf16(arena: Allocator, s: []const u8, endian: std.builtin.Endian, d: *Diagnostic) Error![]const u8 {
    if (s.len % 2 != 0) return bad(d, 0, "half a UTF-16 unit at the end");
    var size: usize = 0;
    // Two rounds: measure, then write.
    var out: []u8 = &.{};
    for (0..2) |round| {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            var cp: u21 = std.mem.readInt(u16, s[i..][0..2], endian);
            i += 2;
            if (cp >= 0xDC00 and cp < 0xE000) return bad(d, n, "an unpaired surrogate");
            if (cp >= 0xD800 and cp < 0xDC00) {
                const low: u21 = if (i < s.len) std.mem.readInt(u16, s[i..][0..2], endian) else 0;
                if (low < 0xDC00 or low >= 0xE000) return bad(d, n, "an unpaired surrogate");
                i += 2;
                cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
            }
            const len = std.unicode.utf8CodepointSequenceLength(cp) catch return bad(d, n, "an unpaired surrogate");
            if (round == 1) _ = std.unicode.utf8Encode(cp, out[n..][0..len]) catch return bad(d, n, "an unpaired surrogate");
            n += len;
        }
        size = n;
        if (round == 0) out = try arena.alloc(u8, size);
    }
    if (declaredEncoding(out)) |name| {
        if (!isName(name, &.{ "UTF-16", if (endian == .little) "UTF-16LE" else "UTF-16BE" })) return bad(d, 0, "the document is UTF-16 but declares another encoding");
    }
    return out;
}

// ---- characters -----------------------------------------------------------------------------

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isChar(cp: u21) bool {
    return switch (cp) {
        0x9, 0xA, 0xD, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF => true,
        else => false,
    };
}

fn isNameStart(cp: u21) bool {
    return switch (cp) {
        ':', '_', 'A'...'Z', 'a'...'z' => true,
        0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF, 0x370...0x37D, 0x37F...0x1FFF => true,
        0x200C...0x200D, 0x2070...0x218F, 0x2C00...0x2FEF, 0x3001...0xD7FF => true,
        0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF => true,
        else => false,
    };
}

fn isNameChar(cp: u21) bool {
    return isNameStart(cp) or switch (cp) {
        '-', '.', '0'...'9', 0xB7, 0x300...0x36F, 0x203F...0x2040 => true,
        else => false,
    };
}

// ---- the parser -----------------------------------------------------------------------------

/// For names from bindings that are in force together.
fn sameNamespace(a: []const u8, b: []const u8) bool {
    return a.len == b.len and (a.len == 0 or a.ptr == b.ptr);
}

const Binding = struct { prefix: []const u8, uri: []const u8 };
const Open = struct { id: Id, name: []const u8, bindings: usize };
const RawAttribute = struct { name: []const u8, value: []const u8, at: usize };

const Parser = struct {
    gpa: Allocator,
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    limits: Limits,
    diagnostic: *Diagnostic,
    nodes: std.ArrayList(Node) = .empty,
    attributes: std.ArrayList(Attribute) = .empty,
    open: std.ArrayList(Open) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    /// Where the declarations of the tag being read start.
    tag_bindings: usize = 0,
    raw: std.ArrayList(RawAttribute) = .empty,
    buffer: std.ArrayList(u8) = .empty,

    fn deinit(p: *Parser) void {
        p.nodes.deinit(p.gpa);
        p.attributes.deinit(p.gpa);
        p.open.deinit(p.gpa);
        p.bindings.deinit(p.gpa);
        p.raw.deinit(p.gpa);
        p.buffer.deinit(p.gpa);
    }

    fn fail(p: *Parser, reason: []const u8) Error {
        return bad(p.diagnostic, p.i, reason);
    }

    fn at(p: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], prefix);
    }

    fn take(p: *Parser, prefix: []const u8) bool {
        if (!p.at(prefix)) return false;
        p.i += prefix.len;
        return true;
    }

    fn space(p: *Parser) bool {
        const from = p.i;
        while (p.i < p.s.len and isSpace(p.s[p.i])) p.i += 1;
        return p.i > from;
    }

    /// The character at `p.i`; the text is known to be valid UTF-8.
    fn peek(p: *const Parser) ?struct { cp: u21, len: u3 } {
        if (p.i >= p.s.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(p.s[p.i]) catch return null;
        if (p.i + len > p.s.len) return null;
        return .{ .cp = std.unicode.utf8Decode(p.s[p.i..][0..len]) catch return null, .len = len };
    }

    fn name(p: *Parser) Error![]const u8 {
        const from = p.i;
        while (p.peek()) |c| {
            if (!(if (p.i == from) isNameStart(c.cp) else isNameChar(c.cp))) break;
            p.i += c.len;
        }
        if (p.i == from) return p.fail("a name is missing");
        return p.s[from..p.i];
    }

    /// Up to `end`, which is consumed; checks that the characters are allowed.
    fn until(p: *Parser, end: []const u8, reason: []const u8) Error![]const u8 {
        const from = p.i;
        const stop = std.mem.indexOfPos(u8, p.s, from, end) orelse return p.fail(reason);
        try p.checkChars(from, stop);
        p.i = stop + end.len;
        return p.s[from..stop];
    }

    fn checkChars(p: *Parser, from: usize, to: usize) Error!void {
        for (p.s[from..to], from..) |c, i| switch (c) {
            0x20...0xEE, 0xF0...0xFF, '\t', '\n', '\r' => {},
            // U+FFFE and U+FFFF; surrogates are not valid UTF-8 and cannot appear.
            0xEF => if (i + 2 < p.s.len and p.s[i + 1] == 0xBF and p.s[i + 2] >= 0xBE) {
                p.i = i;
                return p.fail("a character XML does not allow");
            },
            else => {
                p.i = i;
                return p.fail("a character XML does not allow");
            },
        };
    }

    fn document(p: *Parser) Error!void {
        if (p.at("<?xml") and p.s.len > 5 and isSpace(p.s[5])) try p.declaration();
        var doctype = false;
        while (true) {
            _ = p.space();
            if (p.take("<!--")) {
                try p.comment();
            } else if (p.take("<?")) {
                try p.instruction();
            } else if (p.at("<!DOCTYPE")) {
                if (doctype) return p.fail("a second DOCTYPE");
                doctype = true;
                try p.documentType();
            } else break;
        }
        if (p.i >= p.s.len or p.s[p.i] != '<') return p.fail("the root element is missing");
        try p.elements();
        while (true) {
            _ = p.space();
            if (p.take("<!--")) {
                try p.comment();
            } else if (p.take("<?")) {
                try p.instruction();
            } else break;
        }
        if (p.i < p.s.len) return p.fail("something after the root element");
    }

    fn declaration(p: *Parser) Error!void {
        p.i += 5;
        const version = try p.pseudo("version") orelse return p.fail("the XML declaration has no version");
        if (version.len < 3 or !std.mem.startsWith(u8, version, "1.")) return p.fail("not a version 1 document");
        for (version[2..]) |c| if (!std.ascii.isDigit(c)) return p.fail("not a version 1 document");
        if (try p.pseudo("encoding")) |e| {
            if (e.len == 0 or !std.ascii.isAlphabetic(e[0])) return p.fail("a bad encoding name");
            for (e) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return p.fail("a bad encoding name");
        }
        if (try p.pseudo("standalone")) |v| {
            if (!std.mem.eql(u8, v, "yes") and !std.mem.eql(u8, v, "no")) return p.fail("standalone is neither yes nor no");
        }
        _ = p.space();
        if (!p.take("?>")) return p.fail("a bad XML declaration");
    }

    /// One `name="value"` of the XML declaration, if it comes next.
    fn pseudo(p: *Parser, want: []const u8) Error!?[]const u8 {
        const from = p.i;
        const spaced = p.space();
        if (!p.at(want)) {
            p.i = from;
            return null;
        }
        if (!spaced) return p.fail("a space is missing");
        p.i += want.len;
        try p.equals();
        const quote = try p.quoteMark();
        return try p.until(quote, "a closing quote is missing");
    }

    fn equals(p: *Parser) Error!void {
        _ = p.space();
        if (!p.take("=")) return p.fail("'=' is missing");
        _ = p.space();
    }

    fn quoteMark(p: *Parser) Error![]const u8 {
        if (p.take("\"")) return "\"";
        if (p.take("'")) return "'";
        return p.fail("a quote is missing");
    }

    fn comment(p: *Parser) Error!void {
        _ = try p.until("--", "a comment is not closed");
        if (!p.take(">")) return p.fail("'--' inside a comment");
    }

    fn instruction(p: *Parser) Error!void {
        const target = try p.name();
        if (std.ascii.eqlIgnoreCase(target, "xml")) return p.fail("an XML declaration that is not at the start");
        if (std.mem.indexOfScalar(u8, target, ':') != null) return p.fail("a colon in the name of a processing instruction");
        if (p.take("?>")) return;
        if (!p.space()) return p.fail("a space is missing");
        _ = try p.until("?>", "a processing instruction is not closed");
    }

    fn documentType(p: *Parser) Error!void {
        p.i += "<!DOCTYPE".len;
        if (!p.space()) return p.fail("a space is missing");
        _ = try split(p, try p.name());
        const spaced = p.space();
        if (p.at("SYSTEM") or p.at("PUBLIC")) {
            if (!spaced) return p.fail("a space is missing");
            const public = p.s[p.i] == 'P';
            p.i += 6;
            if (public) {
                if (!p.space()) return p.fail("a space is missing");
                const from = p.i;
                for (try p.until(try p.quoteMark(), "a closing quote is missing")) |c| switch (c) {
                    'a'...'z', 'A'...'Z', '0'...'9', ' ', '\r', '\n' => {},
                    '-', '\'', '(', ')', '+', ',', '.', '/', ':', '=', '?', ';', '!', '*', '#', '@', '$', '_', '%' => {},
                    else => {
                        p.i = from;
                        return p.fail("a character a public identifier cannot have");
                    },
                };
            }
            if (!p.space()) return p.fail("a space is missing");
            _ = try p.until(try p.quoteMark(), "a closing quote is missing");
            _ = p.space();
        }
        if (p.at("[")) {
            p.diagnostic.* = .{ .offset = p.i, .reason = "an internal DTD subset, which is not supported" };
            return error.InternalSubset;
        }
        if (!p.take(">")) return p.fail("a bad DOCTYPE");
    }

    fn elements(p: *Parser) Error!void {
        try p.bindings.append(p.gpa, .{ .prefix = "xml", .uri = xml_ns });
        try p.startTag();
        while (p.open.items.len > 0) {
            if (p.i >= p.s.len) return p.fail("an element is not closed");
            if (p.s[p.i] != '<' or p.at("<![CDATA[")) {
                try p.text();
            } else if (p.take("<!--")) {
                try p.comment();
            } else if (p.take("<?")) {
                try p.instruction();
            } else if (p.take("</")) {
                const o = p.open.items[p.open.items.len - 1];
                const from = p.i;
                if (!std.mem.eql(u8, try p.name(), o.name)) {
                    p.i = from;
                    return p.fail("an end tag that does not match its start tag");
                }
                _ = p.space();
                if (!p.take(">")) return p.fail("a bad end tag");
                p.close();
            } else {
                try p.startTag();
            }
        }
    }

    fn close(p: *Parser) void {
        const o = p.open.pop().?;
        p.bindings.shrinkRetainingCapacity(o.bindings);
    }

    fn append(p: *Parser, n: Node) Error!Id {
        if (p.nodes.items.len >= @min(p.limits.max_nodes, none)) return error.TooLarge;
        const id: Id = @intCast(p.nodes.items.len);
        var node = n;
        if (p.open.items.len > 0) {
            const parent = p.open.items[p.open.items.len - 1].id;
            node.parent = parent;
            node.prev = p.nodes.items[parent].last_child;
            if (node.prev == none) p.nodes.items[parent].first_child = id else p.nodes.items[node.prev].next = id;
            p.nodes.items[parent].last_child = id;
        }
        try p.nodes.append(p.gpa, node);
        return id;
    }

    /// Prefix (empty for none) and local name.
    fn split(p: *Parser, qualified: []const u8) Error![2][]const u8 {
        const colon = std.mem.indexOfScalar(u8, qualified, ':') orelse return .{ "", qualified };
        const local = qualified[colon + 1 ..];
        const first = if (local.len == 0) 0 else std.unicode.utf8Decode(local[0 .. std.unicode.utf8ByteSequenceLength(local[0]) catch 1]) catch 0;
        if (colon == 0 or !isNameStart(first) or std.mem.indexOfScalar(u8, local, ':') != null) return p.fail("a name with a misplaced colon");
        return .{ qualified[0..colon], local };
    }

    fn lookup(p: *Parser, prefix: []const u8) Error![]const u8 {
        var i = p.bindings.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, p.bindings.items[i].prefix, prefix)) return p.bindings.items[i].uri;
        }
        if (prefix.len == 0) return "";
        return p.fail("a prefix that is not declared");
    }

    fn startTag(p: *Parser) Error!void {
        const start = p.i;
        p.i += 1;
        const qualified = try p.name();
        const first_binding = p.bindings.items.len;
        p.tag_bindings = first_binding;
        p.raw.clearRetainingCapacity();
        const empty = while (true) {
            const spaced = p.space();
            if (p.take("/>")) break true;
            if (p.take(">")) break false;
            if (p.i >= p.s.len) return p.fail("a tag is not closed");
            if (!spaced) return p.fail("a space is missing");
            const from = p.i;
            const n = try p.name();
            try p.equals();
            const v = try p.attributeValue();
            if (try p.declares(n, v, from)) continue;
            if (p.raw.items.len >= p.limits.max_attributes_per_element) return error.TooLarge;
            try p.raw.append(p.gpa, .{ .name = n, .value = v, .at = from });
        };
        const end = p.i;
        if (p.attributes.items.len + p.raw.items.len > @min(p.limits.max_attributes, std.math.maxInt(u32))) return error.TooLarge;
        const first: u32 = @intCast(p.attributes.items.len);
        for (p.raw.items) |r| {
            p.i = r.at;
            const parts = try p.split(r.name);
            const ns = if (parts[0].len == 0) "" else try p.lookup(parts[0]);
            try p.attributes.append(p.gpa, .{ .ns = ns, .name = parts[1], .value = r.value });
        }
        p.i = start;
        try p.distinct(p.attributes.items[first..]);
        const parts = try p.split(qualified);
        if (std.mem.eql(u8, parts[0], "xmlns")) return p.fail("the prefix xmlns is reserved");
        const id = try p.append(.{
            .kind = .element,
            .ns = try p.lookup(parts[0]),
            .name = parts[1],
            .first_attribute = first,
            .attribute_count = @intCast(p.raw.items.len),
        });
        p.i = end;
        if (p.open.items.len >= p.limits.max_depth) return error.TooLarge;
        try p.open.append(p.gpa, .{ .id = id, .name = qualified, .bindings = first_binding });
        if (empty) p.close();
    }

    /// Whether the attribute is a namespace declaration, which is then in force.
    fn declares(p: *Parser, n: []const u8, uri: []const u8, from: usize) Error!bool {
        const prefix = if (std.mem.eql(u8, n, "xmlns")) "" else if (std.mem.startsWith(u8, n, "xmlns:")) n["xmlns:".len..] else return false;
        const end = p.i;
        p.i = from;
        if (n.len > 5) {
            _ = try p.split(n);
            if (uri.len == 0) return p.fail("a prefix bound to no namespace");
        }
        if (std.mem.eql(u8, prefix, "xmlns")) return p.fail("the prefix xmlns is reserved");
        if (std.mem.eql(u8, prefix, "xml") != std.mem.eql(u8, uri, xml_ns)) return p.fail("the prefix xml and its namespace belong together");
        if (std.mem.eql(u8, uri, xmlns_ns)) return p.fail("the namespace of xmlns is reserved");
        p.i = end;
        return p.bind(prefix, uri, from);
    }

    /// Declarations of the tag being read are those past the last open element's.
    fn bind(p: *Parser, prefix: []const u8, uri: []const u8, from: usize) Error!bool {
        for (p.bindings.items[p.tag_bindings..]) |b| if (std.mem.eql(u8, b.prefix, prefix)) {
            p.i = from;
            return p.fail("an attribute given twice");
        };
        // Every prefix is looked up in this list.
        if (p.bindings.items.len >= 256) return error.TooLarge;
        // Equal names in force share their bytes, and `sameNamespace` need not read them.
        const shared = for (p.bindings.items) |b| {
            if (std.mem.eql(u8, b.uri, uri)) break b.uri;
        } else uri;
        try p.bindings.append(p.gpa, .{ .prefix = prefix, .uri = shared });
        return true;
    }

    fn distinct(p: *Parser, list: []const Attribute) Error!void {
        if (list.len <= 12) {
            for (list, 0..) |a, i| for (list[0..i]) |b| {
                if (sameNamespace(a.ns, b.ns) and std.mem.eql(u8, a.name, b.name)) return p.fail("an attribute given twice");
            };
            return;
        }
        const Context = struct {
            pub fn hash(_: @This(), a: Attribute) u64 {
                var h: std.hash.Wyhash = .init(if (a.ns.len == 0) 0 else @intFromPtr(a.ns.ptr));
                h.update(a.name);
                return h.final();
            }
            pub fn eql(_: @This(), a: Attribute, b: Attribute) bool {
                return sameNamespace(a.ns, b.ns) and std.mem.eql(u8, a.name, b.name);
            }
        };
        var seen: std.HashMapUnmanaged(Attribute, void, Context, 80) = .empty;
        defer seen.deinit(p.gpa);
        for (list) |a| {
            if ((try seen.getOrPut(p.gpa, a)).found_existing) return p.fail("an attribute given twice");
        }
    }

    fn attributeValue(p: *Parser) Error![]const u8 {
        const quote = (try p.quoteMark())[0];
        const from = p.i;
        const end = std.mem.indexOfScalarPos(u8, p.s, from, quote) orelse return p.fail("a closing quote is missing");
        const v = p.s[from..end];
        try p.checkChars(from, end);
        if (std.mem.indexOfScalar(u8, v, '<')) |i| {
            p.i = from + i;
            return p.fail("'<' in an attribute value");
        }
        if (std.mem.indexOfAny(u8, v, "&\t\n\r") == null) {
            p.i = end + 1;
            return v;
        }
        p.buffer.clearRetainingCapacity();
        while (p.i < end) switch (p.s[p.i]) {
            '&' => try p.reference(),
            '\r' => {
                try p.buffer.append(p.gpa, ' ');
                p.i += if (p.at("\r\n")) 2 else 1;
            },
            '\t', '\n' => {
                try p.buffer.append(p.gpa, ' ');
                p.i += 1;
            },
            else => |c| {
                try p.buffer.append(p.gpa, c);
                p.i += 1;
            },
        };
        p.i = end + 1;
        return p.arena.dupe(u8, p.buffer.items);
    }

    /// `&#1;`, `&#x1;` or one of the five names, into the buffer.
    fn reference(p: *Parser) Error!void {
        const from = p.i;
        p.i += 1;
        if (p.take("#")) {
            const base: u8 = if (p.take("x")) 16 else 10;
            var v: u32 = 0;
            const digits = p.i;
            while (p.i < p.s.len) : (p.i += 1) {
                const c = std.fmt.charToDigit(p.s[p.i], base) catch break;
                v = @min(v * base + c, 0x110000);
            }
            if (p.i == digits or !p.take(";") or !isChar(@intCast(v))) {
                p.i = from;
                return p.fail("a bad character reference");
            }
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(v), &b) catch return p.fail("a bad character reference");
            return p.buffer.appendSlice(p.gpa, b[0..n]);
        }
        const n = try p.name();
        if (!p.take(";")) return p.fail("';' is missing after a reference");
        const names = [_][]const u8{ "amp", "lt", "gt", "quot", "apos" };
        for (names, "&<>\"'") |known, c| {
            if (std.mem.eql(u8, known, n)) return p.buffer.append(p.gpa, c);
        }
        p.i = from;
        return p.fail("an entity that is not declared");
    }

    /// Text and CDATA sections up to the next tag, comment or instruction.
    fn text(p: *Parser) Error!void {
        p.buffer.clearRetainingCapacity();
        // A stretch without references or carriage returns needs no copy.
        const from = p.i;
        const stop = std.mem.indexOfScalarPos(u8, p.s, from, '<') orelse return p.fail("an element is not closed");
        const plain = p.s[from..stop];
        if (stop > from and !std.mem.startsWith(u8, p.s[stop..], "<![CDATA[") and std.mem.indexOfAny(u8, plain, "&\r") == null) {
            try p.checkText(from, stop);
            p.i = stop;
            return p.addText(plain);
        }
        while (p.i < p.s.len) {
            if (p.take("<![CDATA[")) {
                try p.appendLines(try p.until("]]>", "a CDATA section is not closed"));
            } else if (p.s[p.i] == '<') {
                break;
            } else if (p.s[p.i] == '&') {
                try p.reference();
            } else {
                const end = std.mem.indexOfAnyPos(u8, p.s, p.i, "<&") orelse return p.fail("an element is not closed");
                try p.checkText(p.i, end);
                try p.appendLines(p.s[p.i..end]);
                p.i = end;
            }
        }
        if (p.buffer.items.len > 0) try p.addText(try p.arena.dupe(u8, p.buffer.items));
    }

    fn checkText(p: *Parser, from: usize, to: usize) Error!void {
        try p.checkChars(from, to);
        if (std.mem.indexOf(u8, p.s[from..to], "]]>")) |i| {
            p.i = from + i;
            return p.fail("']]>' in text");
        }
    }

    fn appendLines(p: *Parser, s: []const u8) Error!void {
        for (s, 0..) |c, i| {
            if (c != '\r') {
                try p.buffer.append(p.gpa, c);
            } else if (i + 1 >= s.len or s[i + 1] != '\n') {
                try p.buffer.append(p.gpa, '\n');
            }
        }
    }

    fn addText(p: *Parser, t: []const u8) Error!void {
        // A comment or an instruction between two stretches of text leaves two nodes.
        _ = try p.append(.{ .kind = .text, .text = t });
    }
};
