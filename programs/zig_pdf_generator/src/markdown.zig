// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Markdown → PDF renderer.
//!
//! Self-contained minimal markdown parser + PDF renderer. Handles the common
//! documentation-style subset:
//!   - Headings H1–H6 (#, ##, ...)
//!   - Paragraphs with inline **bold**, *italic*, ***bold italic***, `code`, [link](url)
//!   - Inline marking, nestable with the above and with each other:
//!       ~~struck through~~            ==highlighted==
//!       [text]{color=red bg=#fee2e2 strike underline}   (any subset of the four)
//!     and CriticMarkup for a redline:
//!       {--deleted--}  {++inserted++}  {~~old~>new~~}  {==highlighted==}
//!     A backslash before one of ``\ ` * ~ = [ ] { }`` prints that character.
//!   - Bullet lists (`- ` or `* `) and ordered lists (`1. `), nested by
//!     indentation (two spaces or more, or a tab) up to MAX_LIST_DEPTH deep;
//!     an indented line after an item continues it. An item prints the number
//!     typed on it, except that a repeated number counts on: `1. 1. 1.` prints
//!     1, 2, 3 while `4. 5. 7.` prints 4, 5, 7 and `1. 2. 1.` starts again
//!   - Horizontal rules (`---`)
//!   - Fenced code blocks (``` ... ```)
//!   - Blockquotes (`> `)
//!   - Optional YAML frontmatter at top (`---\nkey: value\n---`) — extracts
//!     title/author/date for the PDF metadata
//!
//!   - Pipe tables; `\|` is a pipe inside a cell
//!   - Images, `![alt](name)`: on a line of their own as a block, or inside a
//!     paragraph, heading, list item or table cell on the text's baseline.
//!     They are resolved only against the in-memory images a letter supplies
//!     (`LetterInput.images`), never the filesystem or the network. A block
//!     image that is missing or undecodable is left out; an inline one prints
//!     its alt text

const std = @import("std");
const warnings = @import("warnings.zig");
const document = @import("document.zig");
const image_lib = @import("image.zig");

/// How a background image is fitted to the page.
pub const BackgroundFit = enum { cover, contain, stretch };

/// Letterhead + closing furniture for the "letter" document type. The body is
/// authored as Markdown and flowed through the same multi-page engine that
/// `generateFromMarkdown` uses; this struct only describes the framing drawn
/// before (letterhead) and after (signature) the flowing body, plus an optional
/// full-page background image painted behind every page.
pub const LetterInput = struct {
    body_markdown: []const u8 = "",

    // Full-page background. Path, `data:` URL, or raw base64. "" = none.
    background_image: []const u8 = "",
    background_opacity: f32 = 1.0, // <1 paints it faint (watermark-like)
    background_fit: BackgroundFit = .cover,

    // Letterhead (page 1, above the body)
    company_name: []const u8 = "",
    company_address: []const u8 = "", // newline- or "|"-separated lines
    sender_contact: []const u8 = "", // e.g. "hello@acme.com · +44 …"
    date: []const u8 = "",
    reference: []const u8 = "",
    recipient_name: []const u8 = "",
    recipient_address: []const u8 = "", // newline- or "|"-separated lines
    subject: []const u8 = "", // rendered as "Re: <subject>"

    // Closing (after the body)
    closing: []const u8 = "", // e.g. "Yours sincerely,"
    signature_name: []const u8 = "",
    signature_title: []const u8 = "",
    // Drawn/scanned signature image (path, `data:` URL, or raw base64; PNG
    // with transparency recommended). "" = leave the wet-signature gap.
    signature_image: []const u8 = "",
    /// Images the body's `![alt](name)` lines refer to.
    images: []const BodyImage = &.{},

    accent_hex: []const u8 = "#1a1a1a",
    margin: f32 = 64,
    /// Justify the body paragraphs (distribute inter-word space to both margins).
    justify: bool = false,
    /// AES-256 (V5/R6) encryption: when `password` is non-empty the PDF is
    /// encrypted (open password = `password`; permissions password =
    /// `owner_password` or `password` if blank). Native targets only.
    password: []const u8 = "",
    owner_password: []const u8 = "",
    /// 32 bytes of random material the encryption file key/salts/IVs derive from.
    /// null => sourced from the OS CSPRNG (native). The WASM host-seeded export
    /// sets it explicitly (WASM has no in-module CSPRNG). An all-zero seed is
    /// refused by the engine.
    seed: ?[32]u8 = null,
};

/// 32 random bytes for the encryption seed (file key / salts / IVs derive from
/// it). Native: from the OS CSPRNG. WASM has no CSPRNG here, so it returns
/// zeros — WASM callers must not request encryption (the export omits password).
const osSeed = @import("pdf_crypt.zig").osSeed;

// =============================================================================
// Data Model
// =============================================================================

pub const SpanKind = enum { text, bold, italic, bold_italic, code, link, image };

pub const Span = struct {
    kind: SpanKind,
    text: []const u8,
    /// Link target: set on `.link`, and on a styled span inside a link. On
    /// `.image`, the image's reference (`text` is its alt text).
    url: []const u8 = "",
    strike: bool = false, // line through the middle of the text
    underline: bool = false,
    color: ?document.Color = null, // text colour; null = the block's own
    bg: ?document.Color = null, // highlight painted behind the text
};

pub const ListItem = struct {
    spans: []const Span,
    /// Nesting level: 0 for the list itself, 1 for a list inside an item, …
    depth: u8 = 0,
    ordered: bool = false,
    /// The number an ordered item prints.
    number: u32 = 0,
    /// A blank line follows it before the next item: paragraph spacing.
    loose: bool = false,
};

/// Lists nest this deep; an item indented further stays at the last level.
pub const MAX_LIST_DEPTH = 6;

pub const BlockKind = enum {
    heading,
    paragraph,
    bullet_list,
    ordered_list,
    code_block,
    blockquote,
    horizontal_rule,
    table,
    image,
};

pub const TableCell = struct {
    spans: []const Span,
};

pub const TableRow = struct {
    cells: []const TableCell,
};

pub const Table = struct {
    header: TableRow,
    rows: []const TableRow,
};

pub const Block = struct {
    kind: BlockKind,
    // heading
    level: u8 = 1,
    // heading / paragraph / blockquote
    spans: []const Span = &[_]Span{},
    // bullet_list / ordered_list
    items: []const ListItem = &[_]ListItem{},
    // code_block
    code: []const u8 = "",
    // table
    table: ?Table = null,
    // image: the reference inside `(...)` and the alt text
    image_ref: []const u8 = "",
    image_alt: []const u8 = "",
};

/// `![alt](ref)` filling the whole (trimmed) line, or null.
fn parseImageLine(line: []const u8) ?struct { alt: []const u8, ref: []const u8 } {
    if (!std.mem.startsWith(u8, line, "![") or line[line.len - 1] != ')') return null;
    const close_alt = std.mem.indexOf(u8, line, "](") orelse return null;
    const ref = std.mem.trim(u8, line[close_alt + 2 .. line.len - 1], " \t");
    if (ref.len == 0 or std.mem.indexOfAny(u8, ref, " ()") != null) return null;
    return .{ .alt = line[2..close_alt], .ref = ref };
}

/// An image a letter body may show, named as its Markdown reference names it
/// (the whole reference, or its final path component). Exactly one of
/// `bytes` (raw PNG/JPEG) and `base64` (raw base64 or a `data:` URL) is set.
pub const BodyImage = struct {
    name: []const u8,
    bytes: []const u8 = "",
    base64: []const u8 = "",
};

pub const Frontmatter = struct {
    title: []const u8 = "",
    author: []const u8 = "",
    date: []const u8 = "",
    description: []const u8 = "",
    justify: bool = false, // `justify: true` in frontmatter justifies body paragraphs
};

pub const ParsedDocument = struct {
    frontmatter: Frontmatter,
    blocks: []const Block,
};

// =============================================================================
// Parser
// =============================================================================

/// Parse markdown text into a structured document. All slices in the result
/// reference the input string — they do not allocate new text buffers.
/// Caller owns the top-level arrays (blocks, items, spans).
pub fn parse(allocator: std.mem.Allocator, md: []const u8) !ParsedDocument {
    var result = ParsedDocument{
        .frontmatter = .{},
        .blocks = &[_]Block{},
    };

    var rest = md;

    // YAML frontmatter — only if file starts with "---\n"
    if (std.mem.startsWith(u8, rest, "---\n") or std.mem.startsWith(u8, rest, "---\r\n")) {
        const after_open = if (std.mem.startsWith(u8, rest, "---\r\n")) rest[5..] else rest[4..];
        if (std.mem.indexOf(u8, after_open, "\n---")) |close_idx| {
            const yaml_body = after_open[0..close_idx];
            result.frontmatter = parseFrontmatter(yaml_body);
            // Skip past closing "---\n"
            const after_close = after_open[close_idx + 4 ..];
            rest = if (after_close.len > 0 and after_close[0] == '\n') after_close[1..] else after_close;
            // Also trim a trailing \r if present
            if (rest.len > 0 and rest[0] == '\r') rest = rest[1..];
        }
    }

    var blocks: std.ArrayListUnmanaged(Block) = .empty;

    var lines = lineIterator(rest);
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");

        // Skip blank lines, and the blank lines of a blockquote
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ">")) continue;

        // Horizontal rule
        if (isHorizontalRule(trimmed)) {
            try blocks.append(allocator, .{ .kind = .horizontal_rule });
            continue;
        }

        // Heading
        if (trimmed[0] == '#') {
            var level: u8 = 0;
            while (level < trimmed.len and trimmed[level] == '#' and level < 6) level += 1;
            if (level > 0 and level < trimmed.len and trimmed[level] == ' ') {
                const heading_text = std.mem.trim(u8, trimmed[level + 1 ..], " \t");
                const spans = try parseInlineSpans(allocator, heading_text);
                try blocks.append(allocator, .{ .kind = .heading, .level = level, .spans = spans });
                continue;
            }
        }

        // Fenced code block
        if (std.mem.startsWith(u8, trimmed, "```")) {
            var code_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer code_buf.deinit(allocator);
            while (lines.next()) |code_line| {
                const code_trim = std.mem.trimEnd(u8, code_line, "\r");
                if (std.mem.startsWith(u8, std.mem.trimStart(u8, code_trim, " \t"), "```")) break;
                if (code_buf.items.len > 0) try code_buf.append(allocator, '\n');
                try code_buf.appendSlice(allocator, code_trim);
            }
            const code_owned = try code_buf.toOwnedSlice(allocator);
            try blocks.append(allocator, .{ .kind = .code_block, .code = code_owned });
            continue;
        }

        // Blockquote
        if (std.mem.startsWith(u8, trimmed, "> ")) {
            const quote_text = trimmed[2..];
            const spans = try parseInlineSpans(allocator, quote_text);
            try blocks.append(allocator, .{ .kind = .blockquote, .spans = spans });
            continue;
        }

        // Pipe table — header row followed by separator row
        if (looksLikeTableRow(trimmed)) {
            const next_peek = lines.peek();
            if (next_peek) |nl| {
                const nl_trim = std.mem.trim(u8, nl, " \t\r");
                if (isTableSeparator(nl_trim)) {
                    _ = lines.next(); // consume the separator row
                    const header = try parseTableRow(allocator, trimmed);
                    var rows: std.ArrayListUnmanaged(TableRow) = .empty;
                    while (true) {
                        const nxt = lines.peek() orelse break;
                        const nxt_trim = std.mem.trim(u8, nxt, " \t\r");
                        if (nxt_trim.len == 0) break;
                        if (!looksLikeTableRow(nxt_trim)) break;
                        _ = lines.next();
                        try rows.append(allocator, try parseTableRow(allocator, nxt_trim));
                    }
                    try blocks.append(allocator, .{
                        .kind = .table,
                        .table = .{
                            .header = header,
                            .rows = try rows.toOwnedSlice(allocator),
                        },
                    });
                    continue;
                }
            }
        }

        // Image on its own line
        if (parseImageLine(trimmed)) |img| {
            try blocks.append(allocator, .{ .kind = .image, .image_ref = img.ref, .image_alt = img.alt });
            continue;
        }

        // Bullet or ordered list
        if (listMarker(trimmed) != null) {
            try parseList(allocator, &blocks, &lines, line);
            continue;
        }

        // Default: paragraph — collect consecutive non-blank, non-structural lines
        var para_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer para_buf.deinit(allocator);
        try para_buf.appendSlice(allocator, trimmed);

        // Peek ahead for continuation lines
        while (true) {
            const next_line = lines.peek() orelse break;
            const next_trim = std.mem.trim(u8, next_line, " \t\r");
            if (startsNewBlock(next_trim)) break;
            _ = lines.next();
            try para_buf.append(allocator, ' ');
            try para_buf.appendSlice(allocator, next_trim);
        }

        const para_text = try allocator.dupe(u8, para_buf.items);
        const spans = try parseInlineSpans(allocator, para_text);
        try blocks.append(allocator, .{ .kind = .paragraph, .spans = spans });
    }

    result.blocks = try blocks.toOwnedSlice(allocator);
    return result;
}

/// Whether a trimmed line ends the paragraph or list item above it.
fn startsNewBlock(trimmed: []const u8) bool {
    return trimmed.len == 0 or trimmed[0] == '#' or
        std.mem.startsWith(u8, trimmed, "```") or
        std.mem.startsWith(u8, trimmed, "> ") or std.mem.eql(u8, trimmed, ">") or
        listMarker(trimmed) != null or
        isHorizontalRule(trimmed) or
        looksLikeTableRow(trimmed);
}

fn isHorizontalRule(line: []const u8) bool {
    if (line.len < 3) return false;
    const c = line[0];
    if (c != '-' and c != '_' and c != '*') return false;
    for (line) |b| if (b != c and b != ' ') return false;
    // Count the rule char — need at least 3
    var count: usize = 0;
    for (line) |b| {
        if (b == c) count += 1;
    }
    return count >= 3;
}

fn looksLikeTableRow(line: []const u8) bool {
    if (line.len < 3) return false;
    if (line[0] != '|') return false;
    // Must contain at least one more '|' somewhere after position 0
    for (line[1..]) |b| {
        if (b == '|') return true;
    }
    return false;
}

fn isTableSeparator(line: []const u8) bool {
    if (line.len < 3) return false;
    if (line[0] != '|') return false;
    var saw_dash = false;
    for (line) |b| {
        switch (b) {
            '|', ' ', '\t', ':' => {},
            '-' => saw_dash = true,
            else => return false,
        }
    }
    return saw_dash;
}

fn parseTableRow(allocator: std.mem.Allocator, line: []const u8) !TableRow {
    // Strip leading/trailing pipe and split on |
    var trimmed = line;
    if (trimmed.len > 0 and trimmed[0] == '|') trimmed = trimmed[1..];
    if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '|' and !isEscapedAt(trimmed, trimmed.len - 1)) trimmed = trimmed[0 .. trimmed.len - 1];

    var cells: std.ArrayListUnmanaged(TableCell) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= trimmed.len) : (i += 1) {
        if (i < trimmed.len and (trimmed[i] != '|' or isEscapedAt(trimmed, i))) continue;
        const cell_text = std.mem.trim(u8, trimmed[start..i], " \t");
        const spans = try parseInlineSpans(allocator, cell_text);
        try cells.append(allocator, .{ .spans = spans });
        start = i + 1;
    }
    return .{ .cells = try cells.toOwnedSlice(allocator) };
}

/// Whether an odd number of backslashes stands before `text[at]`.
fn isEscapedAt(text: []const u8, at: usize) bool {
    var n: usize = 0;
    while (n < at and text[at - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}

const ListMarker = struct { ordered: bool, number: u32 = 0, text: []const u8 };

/// The marker a trimmed line opens with (`- `, `* `, or up to nine digits and
/// `. `) and the text after it, or null when the line is not a list item.
fn listMarker(line: []const u8) ?ListMarker {
    if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) {
        return .{ .ordered = false, .text = line[2..] };
    }
    var i: usize = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == 0 or i > 9 or !std.mem.startsWith(u8, line[i..], ". ")) return null;
    const number = std.fmt.parseInt(u32, line[0..i], 10) catch return null;
    return .{ .ordered = true, .number = number, .text = line[i + 2 ..] };
}

/// Column of a line's first character past its indentation; a tab goes to the
/// next multiple of four.
fn indentOf(line: []const u8) usize {
    var col: usize = 0;
    for (line) |c| switch (c) {
        ' ' => col += 1,
        '\t' => col += 4 - col % 4,
        else => break,
    };
    return col;
}

/// Read a list from `first_line`, its first item, to the last item that
/// belongs to it. Items indented under another become nested items; blank
/// lines between items keep the list going; a marker of the other kind at the
/// outermost level starts a new list.
fn parseList(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayListUnmanaged(Block),
    lines: *LineIterator,
    first_line: []const u8,
) !void {
    const Level = struct { indent: usize, ordered: bool, number: u32, typed: u32 };
    var levels: [MAX_LIST_DEPTH]Level = undefined;
    var depth: usize = 0;
    var items: std.ArrayListUnmanaged(ListItem) = .empty;

    var raw = first_line;
    while (true) {
        const marker = listMarker(std.mem.trim(u8, raw, " \t\r")).?;
        const indent = indentOf(raw);
        const opens = Level{ .indent = indent, .ordered = marker.ordered, .number = marker.number, .typed = marker.number };
        if (items.items.len == 0) {
            levels[0] = opens;
        } else {
            while (depth > 0 and indent < levels[depth].indent) depth -= 1;
            const level = &levels[depth];
            if (indent >= level.indent + 2 and depth + 1 < MAX_LIST_DEPTH) {
                depth += 1;
                levels[depth] = opens;
            } else {
                const repeated = level.ordered and marker.ordered and marker.number == level.typed;
                level.number = if (repeated) level.number +| 1 else marker.number;
                level.typed = marker.number;
                level.ordered = marker.ordered;
            }
        }

        // The item's text, joined with any indented lines that continue it.
        var text: []const u8 = marker.text;
        var joined: std.ArrayListUnmanaged(u8) = .empty;
        while (lines.peek()) |next| {
            const next_trim = std.mem.trim(u8, next, " \t\r");
            if (startsNewBlock(next_trim) or indentOf(next) < 2 or parseImageLine(next_trim) != null) break;
            _ = lines.next();
            if (joined.items.len == 0) try joined.appendSlice(allocator, text);
            try joined.append(allocator, ' ');
            try joined.appendSlice(allocator, next_trim);
            text = joined.items;
        }
        try items.append(allocator, .{
            .spans = try parseInlineSpans(allocator, text),
            .depth = @intCast(depth),
            .ordered = levels[depth].ordered,
            .number = levels[depth].number,
        });

        // The next item, past any blank lines, if it belongs to this list.
        var ahead = lines.*;
        var blank = false;
        const next = while (ahead.next()) |line| {
            if (std.mem.trim(u8, line, " \t\r").len > 0) break line;
            blank = true;
        } else break;
        const next_trim = std.mem.trim(u8, next, " \t\r");
        const next_marker = listMarker(next_trim) orelse break;
        if (isHorizontalRule(next_trim)) break;
        if (next_marker.ordered != levels[0].ordered and indentOf(next) < levels[0].indent + 2) break;
        items.items[items.items.len - 1].loose = blank;
        lines.* = ahead;
        raw = next;
    }

    try blocks.append(allocator, .{
        .kind = if (levels[0].ordered) .ordered_list else .bullet_list,
        .items = try items.toOwnedSlice(allocator),
    });
}

// Colours of the marks that carry no colour of their own.
const HIGHLIGHT_BG = document.Color{ .r = 0.996, .g = 0.941, .b = 0.541 }; // #fef08a
const DELETED_INK = document.Color{ .r = 0.725, .g = 0.110, .b = 0.110 }; // #b91c1c
const DELETED_BG = document.Color{ .r = 0.996, .g = 0.886, .b = 0.886 }; // #fee2e2
const INSERTED_INK = document.Color{ .r = 0.086, .g = 0.396, .b = 0.204 }; // #166534
const INSERTED_BG = document.Color{ .r = 0.863, .g = 0.988, .b = 0.906 }; // #dcfce7

/// Marks nest at most this deep; anything deeper is printed as typed, so
/// hostile input cannot recurse without bound.
const MAX_INLINE_DEPTH: u8 = 8;

/// The formatting in force at a point in the text: what the enclosing marks
/// have switched on.
const InlineStyle = struct {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    underline: bool = false,
    color: ?document.Color = null,
    bg: ?document.Color = null,
    /// Target of the link this text is inside; "" outside one.
    url: []const u8 = "",

    fn span(self: InlineStyle, kind: ?SpanKind, text: []const u8) Span {
        const k: SpanKind = kind orelse if (self.bold and self.italic)
            SpanKind.bold_italic
        else if (self.bold)
            SpanKind.bold
        else if (self.italic)
            SpanKind.italic
        else if (self.url.len > 0)
            SpanKind.link
        else
            SpanKind.text;
        return .{
            .kind = k,
            .text = text,
            .url = self.url,
            .strike = self.strike,
            .underline = self.underline,
            .color = self.color,
            .bg = self.bg,
        };
    }

    fn deleted(self: InlineStyle) InlineStyle {
        var s = self;
        s.strike = true;
        s.color = DELETED_INK;
        s.bg = DELETED_BG;
        return s;
    }

    fn inserted(self: InlineStyle) InlineStyle {
        var s = self;
        s.color = INSERTED_INK;
        s.bg = INSERTED_BG;
        return s;
    }

    fn highlighted(self: InlineStyle) InlineStyle {
        var s = self;
        s.bg = HIGHLIGHT_BG;
        return s;
    }
};

const NAMED_COLORS = [_]struct { name: []const u8, hex: []const u8 }{
    .{ .name = "black", .hex = "0f0f0f" },  .{ .name = "white", .hex = "ffffff" },
    .{ .name = "grey", .hex = "71717a" },   .{ .name = "gray", .hex = "71717a" },
    .{ .name = "red", .hex = "b91c1c" },    .{ .name = "green", .hex = "166534" },
    .{ .name = "blue", .hex = "1d4ed8" },   .{ .name = "orange", .hex = "c2410c" },
    .{ .name = "purple", .hex = "7e22ce" }, .{ .name = "yellow", .hex = "fef08a" },
    .{ .name = "pink", .hex = "fbcfe8" },   .{ .name = "lightred", .hex = "fee2e2" },
    .{ .name = "lightgreen", .hex = "dcfce7" }, .{ .name = "lightblue", .hex = "dbeafe" },
    .{ .name = "lightgrey", .hex = "e4e4e7" }, .{ .name = "lightgray", .hex = "e4e4e7" },
};

/// `#rgb`, `#rrggbb` or one of NAMED_COLORS (any case); null for anything else.
pub fn parseColor(s: []const u8) ?document.Color {
    if (s.len > 0 and s[0] == '#') {
        const hex = s[1..];
        var rgb: [3]u8 = undefined;
        if (hex.len == 6) {
            for (&rgb, 0..) |*c, i| {
                const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return null;
                const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return null;
                c.* = hi * 16 + lo;
            }
        } else if (hex.len == 3) {
            for (&rgb, 0..) |*c, i| c.* = (std.fmt.charToDigit(hex[i], 16) catch return null) * 17;
        } else return null;
        return .{
            .r = @as(f32, @floatFromInt(rgb[0])) / 255.0,
            .g = @as(f32, @floatFromInt(rgb[1])) / 255.0,
            .b = @as(f32, @floatFromInt(rgb[2])) / 255.0,
        };
    }
    for (NAMED_COLORS) |n| {
        if (std.ascii.eqlIgnoreCase(n.name, s)) return document.Color.fromHex(n.hex);
    }
    return null;
}

/// The attribute list of `[text]{…}` applied over `base`: space-separated
/// `color=<colour>`, `bg=<colour>`, `strike`, `underline`. Null when the list
/// is empty or holds anything else, so `[x]{y}` in ordinary prose is left alone.
fn parseSpanAttrs(attrs: []const u8, base: InlineStyle) ?InlineStyle {
    var style = base;
    var any = false;
    var it = std.mem.tokenizeAny(u8, attrs, " \t");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "strike")) {
            style.strike = true;
        } else if (std.mem.eql(u8, tok, "underline")) {
            style.underline = true;
        } else if (std.mem.startsWith(u8, tok, "color=")) {
            style.color = parseColor(tok["color=".len..]) orelse return null;
        } else if (std.mem.startsWith(u8, tok, "bg=")) {
            style.bg = parseColor(tok["bg=".len..]) orelse return null;
        } else return null;
        any = true;
    }
    return if (any) style else null;
}

const StyledSpanMatch = struct {
    text_start: usize,
    text_end: usize,
    style: InlineStyle,
    end: usize,
};

/// Longest bracketed text `[…]` a link or marked span may hold. Bounds the
/// work per `[`, so a long run of unclosed brackets costs linear time.
const MAX_BRACKET_TEXT: usize = 4096;
/// Longest link target, for the same reason.
const MAX_URL: usize = 8192;

/// Index of the `]` matching the `[` at `start`, counting nested pairs.
fn findBracketClose(text: []const u8, start: usize) ?usize {
    var depth: u32 = 1;
    var i = start + 1;
    const limit = @min(text.len, start + 1 + MAX_BRACKET_TEXT);
    while (i < limit) : (i += 1) {
        if (text[i] == '[') depth += 1;
        if (text[i] == ']') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// `[text]{attrs}` starting at `start` (which holds the `[`), or null.
fn findStyledSpan(text: []const u8, start: usize, base: InlineStyle) ?StyledSpanMatch {
    const i = findBracketClose(text, start) orelse return null;
    if (i + 1 >= text.len or text[i + 1] != '{') return null;
    const close = std.mem.indexOfScalarPos(u8, text, i + 2, '}') orelse return null;
    const style = parseSpanAttrs(text[i + 2 .. close], base) orelse return null;
    return .{ .text_start = start + 1, .text_end = i, .style = style, .end = close + 1 };
}

/// The closing `delim` of a `~~…~~` / `==…==` mark opened just before `from`:
/// the first one after at least one character and not preceded by a space.
fn findCloser(text: []const u8, from: usize, delim: []const u8) ?usize {
    var p = from;
    while (std.mem.indexOfPos(u8, text, p, delim)) |at| {
        if (at > from and text[at - 1] != ' ') return at;
        p = at + 1;
    }
    return null;
}

fn isEscapable(c: u8) bool {
    return switch (c) {
        '\\', '`', '*', '~', '=', '[', ']', '{', '}', '|', '!' => true,
        else => false,
    };
}

// Inline span parser. Returns the spans that together reconstruct the input
// text with its formatting; marks nest (see the file header for the syntax).
fn parseInlineSpans(allocator: std.mem.Allocator, text: []const u8) ![]const Span {
    var spans: std.ArrayListUnmanaged(Span) = .empty;
    try parseInlineInto(allocator, &spans, text, .{}, 0);
    return spans.toOwnedSlice(allocator);
}

fn parseInlineInto(
    allocator: std.mem.Allocator,
    spans: *std.ArrayListUnmanaged(Span),
    text: []const u8,
    style: InlineStyle,
    depth: u8,
) error{OutOfMemory}!void {
    if (depth >= MAX_INLINE_DEPTH) {
        if (text.len > 0) try spans.append(allocator, style.span(null, text));
        return;
    }

    var i: usize = 0;
    var plain_start: usize = 0;
    // Once a closing delimiter is known to be absent from the rest of the
    // text, later openers of that kind are not searched for again.
    var no_strike_close = false;
    var no_mark_close = false;
    var no_critic_close = false;

    while (i < text.len) {
        const c = text[i];

        // Backslash escape: the next character is printed, not interpreted.
        if (c == '\\' and i + 1 < text.len and isEscapable(text[i + 1])) {
            if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
            plain_start = i + 1;
            i += 2;
            continue;
        }

        // Inline code
        if (c == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                try spans.append(allocator, style.span(.code, text[i + 1 .. end]));
                i = end + 1;
                plain_start = i;
                continue;
            }
        }

        // CriticMarkup: {--deleted--} {++inserted++} {==highlighted==} {~~old~>new~~}
        if (c == '{' and !no_critic_close and i + 2 < text.len and text[i + 1] == text[i + 2]) {
            const m = text[i + 1];
            if (m == '-' or m == '+' or m == '=' or m == '~') {
                const closer = [3]u8{ m, m, '}' };
                if (std.mem.indexOfPos(u8, text, i + 3, &closer)) |close| {
                    const inner = text[i + 3 .. close];
                    const arrow = if (m == '~') std.mem.indexOf(u8, inner, "~>") else null;
                    if (m != '~' or arrow != null) {
                        if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                        switch (m) {
                            '-' => try parseInlineInto(allocator, spans, inner, style.deleted(), depth + 1),
                            '+' => try parseInlineInto(allocator, spans, inner, style.inserted(), depth + 1),
                            '=' => try parseInlineInto(allocator, spans, inner, style.highlighted(), depth + 1),
                            else => {
                                try parseInlineInto(allocator, spans, inner[0..arrow.?], style.deleted(), depth + 1);
                                try parseInlineInto(allocator, spans, inner[arrow.? + 2 ..], style.inserted(), depth + 1);
                            },
                        }
                        i = close + 3;
                        plain_start = i;
                        continue;
                    }
                } else if (std.mem.indexOfScalarPos(u8, text, i + 3, '}') == null) {
                    no_critic_close = true;
                }
            }
        }

        // ~~struck through~~ and ==highlighted==
        if ((c == '~' or c == '=') and i + 2 < text.len and text[i + 1] == c and text[i + 2] != ' ') {
            const gave_up = if (c == '~') &no_strike_close else &no_mark_close;
            if (!gave_up.*) {
                const delim = [2]u8{ c, c };
                if (findCloser(text, i + 2, &delim)) |close| {
                    if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                    var inner_style = style;
                    if (c == '~') inner_style.strike = true else inner_style.bg = HIGHLIGHT_BG;
                    try parseInlineInto(allocator, spans, text[i + 2 .. close], inner_style, depth + 1);
                    i = close + 2;
                    plain_start = i;
                    continue;
                }
                gave_up.* = true;
            }
        }

        // Image ![alt](ref), or ![alt](ref "title")
        if (c == '!' and i + 1 < text.len and text[i + 1] == '[') {
            if (findLink(text, i + 1)) |found| {
                const target = std.mem.trim(u8, text[found.url_start..found.url_end], " \t");
                const ref = target[0 .. std.mem.indexOfAny(u8, target, " \t") orelse target.len];
                if (ref.len > 0) {
                    if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                    var img = style.span(.image, text[found.text_start..found.text_end]);
                    img.url = ref;
                    try spans.append(allocator, img);
                    i = found.end;
                    plain_start = i;
                    continue;
                }
            }
        }

        // Link [text](url), or a marked span [text]{color=… bg=… strike underline}
        if (c == '[') {
            if (if (style.url.len == 0) findLink(text, i) else null) |found| {
                if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                const inner = text[found.text_start..found.text_end];
                const url = text[found.url_start..found.url_end];
                if (url.len == 0) {
                    try spans.append(allocator, style.span(.link, inner));
                } else {
                    var link_style = style;
                    link_style.url = url;
                    try parseInlineInto(allocator, spans, inner, link_style, depth + 1);
                }
                i = found.end;
                plain_start = i;
                continue;
            }
            if (findStyledSpan(text, i, style)) |found| {
                if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                try parseInlineInto(allocator, spans, text[found.text_start..found.text_end], found.style, depth + 1);
                i = found.end;
                plain_start = i;
                continue;
            }
        }

        // Bold / italic / bold-italic — asterisks
        if (c == '*') {
            var star_count: usize = 0;
            while (i + star_count < text.len and text[i + star_count] == '*' and star_count < 3) star_count += 1;
            // Asterisks standing alone between spaces ("2 * 3 * 4") are text.
            if (standsAlone(text, i, star_count)) {
                i += star_count;
                continue;
            }
            // Find a closing run of at least as many asterisks. A longer run
            // closes with its last ones; the rest belong to marks opened inside.
            var search_from = i + star_count;
            var matched = false;
            while (search_from < text.len) {
                const maybe_close = std.mem.indexOfScalarPos(u8, text, search_from, '*') orelse break;
                var close_count: usize = 0;
                while (maybe_close + close_count < text.len and text[maybe_close + close_count] == '*' and close_count < 3) close_count += 1;
                if (close_count >= star_count and !standsAlone(text, maybe_close, close_count)) {
                    if (i > plain_start) try spans.append(allocator, style.span(null, text[plain_start..i]));
                    var inner_style = style;
                    if (star_count != 1) inner_style.bold = true;
                    if (star_count != 2) inner_style.italic = true;
                    const close_at = maybe_close + close_count - star_count;
                    try parseInlineInto(allocator, spans, text[i + star_count .. close_at], inner_style, depth + 1);
                    i = close_at + star_count;
                    plain_start = i;
                    matched = true;
                    break;
                }
                search_from = maybe_close + close_count;
            }
            if (matched) continue;
        }

        i += 1;
    }

    if (plain_start < text.len) {
        try spans.append(allocator, style.span(null, text[plain_start..]));
    }
}

/// Whether the run of `n` characters at `at` has a space, or the end of the
/// text, on both sides.
fn standsAlone(text: []const u8, at: usize, n: usize) bool {
    const before = at == 0 or text[at - 1] == ' ' or text[at - 1] == '\t';
    const after = at + n >= text.len or text[at + n] == ' ' or text[at + n] == '\t';
    return before and after;
}

const LinkMatch = struct {
    text_start: usize,
    text_end: usize,
    url_start: usize,
    url_end: usize,
    end: usize,
};

fn findLink(text: []const u8, start: usize) ?LinkMatch {
    // [text](url) — the text_end ] must be followed immediately by (
    const text_close = findBracketClose(text, start) orelse return null;
    if (text_close + 1 >= text.len or text[text_close + 1] != '(') return null;
    const url_open = text_close + 2;
    const limit = @min(text.len, url_open + MAX_URL);
    const url_close = std.mem.indexOfScalarPos(u8, text[0..limit], url_open, ')') orelse return null;
    return .{
        .text_start = start + 1,
        .text_end = text_close,
        .url_start = url_open,
        .url_end = url_close,
        .end = url_close + 1,
    };
}

fn parseFrontmatter(yaml: []const u8) Frontmatter {
    var fm = Frontmatter{};
    var it = std.mem.splitScalar(u8, yaml, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        var value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        // Strip surrounding quotes
        if (value.len >= 2) {
            if ((value[0] == '"' and value[value.len - 1] == '"') or
                (value[0] == '\'' and value[value.len - 1] == '\''))
            {
                value = value[1 .. value.len - 1];
            }
        }
        if (std.mem.eql(u8, key, "title")) fm.title = value
        else if (std.mem.eql(u8, key, "author")) fm.author = value
        else if (std.mem.eql(u8, key, "date")) fm.date = value
        else if (std.mem.eql(u8, key, "description")) fm.description = value
        else if (std.mem.eql(u8, key, "justify")) fm.justify = std.mem.eql(u8, value, "true");
    }
    return fm;
}

// Line iterator with peek — splits on \n, leaves \r to be trimmed later.
const LineIterator = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *LineIterator) ?[]const u8 {
        if (self.pos >= self.src.len) return null;
        const start = self.pos;
        const nl = std.mem.indexOfScalarPos(u8, self.src, start, '\n') orelse {
            self.pos = self.src.len;
            return self.src[start..];
        };
        self.pos = nl + 1;
        return self.src[start..nl];
    }

    fn peek(self: *LineIterator) ?[]const u8 {
        const saved = self.pos;
        defer self.pos = saved;
        return self.next();
    }
};

fn lineIterator(src: []const u8) LineIterator {
    return .{ .src = src };
}

// =============================================================================
// Renderer
// =============================================================================

// Layout constants
const INK_BLACK = document.Color{ .r = 0.059, .g = 0.059, .b = 0.059 }; // #0f0f0f
const MUTED_GREY = document.Color{ .r = 0.322, .g = 0.322, .b = 0.357 }; // #52525b
const SUBTLE_GREY = document.Color{ .r = 0.443, .g = 0.443, .b = 0.478 }; // #71717a
const BORDER_GREY = document.Color{ .r = 0.894, .g = 0.894, .b = 0.906 }; // #e4e4e7
const CODE_BG = document.Color{ .r = 0.961, .g = 0.961, .b = 0.949 }; // #f5f5f4
const LINK_COLOR = document.Color{ .r = 0.149, .g = 0.388, .b = 0.835 }; // #2463d5
const ACCENT_RED = document.Color{ .r = 0.863, .g = 0.149, .b = 0.149 }; // #dc2626

const BODY_SIZE: f32 = 11;
const LINE_HEIGHT: f32 = 15;
const PARAGRAPH_GAP: f32 = 8;
const BLOCK_GAP: f32 = 14;
const CODE_SIZE: f32 = 10;
const CODE_LINE_HEIGHT: f32 = 13;

const HEADING_SIZES = [_]f32{ 22, 17, 14, 12, 11, 11 };
const HEADING_GAPS_BEFORE = [_]f32{ 22, 20, 16, 12, 10, 10 };
const HEADING_GAPS_AFTER = [_]f32{ 10, 8, 6, 4, 4, 4 };

const BULLET_INDENT: f32 = 18;
const BULLET_TEXT_INDENT: f32 = 32;
/// How far each nested list sits to the right of the one around it.
const LIST_NEST_INDENT: f32 = 18;

/// Images a body may supply, and the pixels they may decode to in total
/// (four bytes each while the document is built).
pub const MAX_BODY_IMAGES = 1024;
const MAX_BODY_IMAGE_PIXELS: u64 = 100_000_000;

/// An image registered with the document, and its size in points.
const PlacedImage = struct { id: []const u8, w: f32, h: f32 };

/// One word, one space, or one inline image, measured.
const WordDraw = struct {
    kind: SpanKind,
    text: []const u8,
    width: f32,
    url: []const u8,
    is_space: bool,
    strike: bool,
    underline: bool,
    color: ?document.Color,
    bg: ?document.Color,
    image: ?PlacedImage = null,
};

/// The words of one line, `words[begin..end]` without the spaces at its ends,
/// and where the next line starts. `wrapped` is false on a paragraph's last.
const LineBreak = struct { begin: usize, end: usize, next: usize, wrapped: bool };

/// Fill a line greedily from `words[start..]`; null when only spaces are left.
fn breakLine(words: []const WordDraw, start: usize, max_width: f32) ?LineBreak {
    var begin = start;
    while (begin < words.len and words[begin].is_space) begin += 1;
    if (begin == words.len) return null;
    var width: f32 = 0;
    var i = begin;
    while (i < words.len) : (i += 1) {
        if (width + words[i].width > max_width and i > begin) break;
        width += words[i].width;
    }
    var end = i;
    while (words[end - 1].is_space) end -= 1;
    return .{ .begin = begin, .end = end, .next = i, .wrapped = i < words.len };
}

/// How much further below the line above a line's baseline sits, to clear an
/// inline image taller than the text (images stand on the baseline).
fn imageRise(words: []const WordDraw, size_px: f32) f32 {
    var rise: f32 = 0;
    for (words) |w| if (w.image) |img| {
        rise = @max(rise, img.h - size_px * 0.8);
    };
    return rise;
}

const Renderer = struct {
    allocator: std.mem.Allocator,
    doc: document.PdfDocument,
    doc_parsed: ParsedDocument,

    font_regular: []const u8,
    font_bold: []const u8,
    font_oblique: []const u8,
    font_bold_oblique: []const u8,
    font_code: []const u8,

    current_y: f32,
    page_width: f32 = document.A4_WIDTH,
    page_height: f32 = document.A4_HEIGHT,
    margin_left: f32 = 60,
    margin_right: f32 = 60,
    margin_top: f32 = 60,
    margin_bottom: f32 = 60,
    usable_width: f32,

    pages: std.ArrayListUnmanaged(document.ContentStream),
    page_number: u32 = 1,
    total_pages: u32 = 1,

    // Optional full-page background image, painted first on every page so all
    // text/tables sit on top of it (painter order == z-order).
    bg_image_id: ?[]const u8 = null,
    bg_gs_id: ?[]const u8 = null, // opacity ExtGState, when background_opacity < 1
    bg_x: f32 = 0,
    bg_y: f32 = 0,
    bg_w: f32 = 0,
    bg_h: f32 = 0,

    // Optional signature image, drawn in the closing block in place of the
    // blank wet-signature gap. Sized at natural aspect, 40pt tall (capped
    // 180pt wide) — roughly the 50×20mm convention for document signatures.
    sig_image_id: ?[]const u8 = null,
    sig_w: f32 = 0,
    sig_h: f32 = 0,

    // Optional letterhead/closing furniture (letter document type).
    letter: ?LetterInput = null,

    // When true, body paragraphs are justified to both margins.
    justify: bool = false,

    // Body images already placed in the document, by index into the letter's
    // `images` (null = could not be decoded), so each is decoded once.
    placed_images: std.AutoHashMapUnmanaged(usize, ?PlacedImage) = .empty,
    body_image_pixels: u64 = 0,

    // Top of the open blockquote's bar on the current page.
    quote_bar_top: ?f32 = null,

    fn init(allocator: std.mem.Allocator, parsed: ParsedDocument) Renderer {
        var r = Renderer{
            .allocator = allocator,
            .doc = document.PdfDocument.init(allocator),
            .doc_parsed = parsed,
            .font_regular = undefined,
            .font_bold = undefined,
            .font_oblique = undefined,
            .font_bold_oblique = undefined,
            .font_code = undefined,
            .current_y = 0,
            .usable_width = 0,
            .pages = .empty,
        };
        r.usable_width = r.page_width - r.margin_left - r.margin_right;
        r.font_regular = r.doc.getFontId(.helvetica);
        r.font_bold = r.doc.getFontId(.helvetica_bold);
        r.font_oblique = r.doc.getFontId(.helvetica_oblique);
        r.font_bold_oblique = r.doc.getFontId(.helvetica_bold_oblique);
        r.font_code = r.doc.getFontId(.courier);
        r.current_y = r.page_height - r.margin_top;
        return r;
    }

    fn deinit(self: *Renderer) void {
        for (self.pages.items) |*page| page.deinit();
        self.pages.deinit(self.allocator);
        self.placed_images.deinit(self.allocator);
        self.doc.deinit();
    }

    fn fontForSpan(self: *const Renderer, kind: SpanKind) []const u8 {
        return switch (kind) {
            .text, .link, .image => self.font_regular,
            .bold => self.font_bold,
            .italic => self.font_oblique,
            .bold_italic => self.font_bold_oblique,
            .code => self.font_code,
        };
    }

    fn fontEnumForSpan(kind: SpanKind) document.Font {
        return switch (kind) {
            .text, .link, .image => .helvetica,
            .bold => .helvetica_bold,
            .italic => .helvetica_oblique,
            .bold_italic => .helvetica_bold_oblique,
            .code => .courier,
        };
    }

    fn checkPageBreak(self: *Renderer, content: *document.ContentStream, needed: f32) !void {
        if (self.current_y - needed >= self.margin_bottom) return;
        try self.newPage(content);
    }

    fn newPage(self: *Renderer, content: *document.ContentStream) !void {
        if (self.quote_bar_top) |top| try self.drawQuoteBar(content, top);
        try self.pages.append(self.allocator, content.*);
        content.* = document.ContentStream.init(self.allocator);
        self.current_y = self.page_height - self.margin_top;
        try self.drawPageBackground(content); // first op on the new page → behind text
        if (self.letter != null) try self.drawRunningHeader(content);
        if (self.quote_bar_top != null) self.quote_bar_top = self.current_y + 4;
    }

    /// Height between the first baseline of a continuation page and the
    /// bottom margin: the most `checkPageBreak` can ever make room for.
    fn freshPageSpace(self: *const Renderer) f32 {
        const header: f32 = if (self.letter) |L| (if (L.company_name.len > 0) RUNNING_HEADER_HEIGHT else 0) else 0;
        return self.page_height - self.margin_top - self.margin_bottom - header;
    }

    const RUNNING_HEADER_HEIGHT: f32 = 24;

    // Compact running header for letter continuation pages (page 2+). The full
    // letterhead/recipient block stays on page 1; here we repeat just the
    // company name + a thin rule for continuity, then push the body below it.
    // Drawn with direct content ops (no wrapping) so it can't re-trigger a page
    // break at the top of a fresh page.
    fn drawRunningHeader(self: *Renderer, content: *document.ContentStream) !void {
        const L = self.letter orelse return;
        if (L.company_name.len == 0) return;
        const accent = document.Color.fromHex(L.accent_hex);
        const hy = self.current_y;
        try content.drawText(L.company_name, self.margin_left, hy, self.font_bold, 10, accent);
        if (L.subject.len > 0) {
            var buf: [256]u8 = undefined;
            const re = std.fmt.bufPrint(&buf, "Re: {s}", .{L.subject}) catch L.subject;
            const w = document.Font.helvetica.measureText(re, 9);
            try content.drawText(re, self.page_width - self.margin_right - w, hy, self.font_regular, 9, SUBTLE_GREY);
        }
        const rule_y = hy - 6;
        try content.drawLine(self.margin_left, rule_y, self.page_width - self.margin_right, rule_y, BORDER_GREY, 0.5);
        self.current_y = rule_y - 18; // body continues below the running header
    }

    // Decode + register the background image and pre-compute its draw rect.
    // No-op if the source is empty; an unreadable one is left out with a warning,
    // so a bad image never fails the whole document.
    fn resolveBackground(self: *Renderer, src: []const u8, opacity: f32, fit: BackgroundFit) !void {
        if (src.len == 0) return;
        const loaded = try image_lib.loadOptionalImage(self.allocator, src) orelse return warnings.leftOut(.background);
        self.bg_image_id = self.doc.addImage(loaded.image) catch return warnings.leftOut(.background);
        if (opacity > 0 and opacity < 1) {
            self.bg_gs_id = self.doc.getOpacityExtGStateId(opacity);
        }
        const iw: f32 = @floatFromInt(loaded.image.width);
        const ih: f32 = @floatFromInt(loaded.image.height);
        if (iw <= 0 or ih <= 0) return;
        switch (fit) {
            .stretch => {
                self.bg_x = 0;
                self.bg_y = 0;
                self.bg_w = self.page_width;
                self.bg_h = self.page_height;
            },
            // cover = fill the page (crop overflow); contain = fit inside (letterbox)
            .cover, .contain => {
                const sx = self.page_width / iw;
                const sy = self.page_height / ih;
                const s = if (fit == .cover) @max(sx, sy) else @min(sx, sy);
                self.bg_w = iw * s;
                self.bg_h = ih * s;
                self.bg_x = (self.page_width - self.bg_w) / 2;
                self.bg_y = (self.page_height - self.bg_h) / 2;
            },
        }
    }

    // Decode + register the signature image at natural aspect: 40pt tall,
    // capped at 180pt wide. An unreadable one leaves the wet-signature gap and a
    // warning.
    fn resolveSignatureImage(self: *Renderer, src: []const u8) !void {
        if (src.len == 0) return;
        const loaded = try image_lib.loadOptionalImage(self.allocator, src) orelse return warnings.leftOut(.signature);
        const iw: f32 = @floatFromInt(loaded.image.width);
        const ih: f32 = @floatFromInt(loaded.image.height);
        if (iw <= 0 or ih <= 0) return;
        self.sig_image_id = self.doc.addImage(loaded.image) catch return warnings.leftOut(.signature);
        self.sig_h = 40;
        self.sig_w = @min(iw * (self.sig_h / ih), 180);
    }

    fn drawPageBackground(self: *Renderer, content: *document.ContentStream) !void {
        const id = self.bg_image_id orelse return;
        if (self.bg_gs_id) |gs| {
            try content.drawImageWithOpacity(id, gs, self.bg_x, self.bg_y, self.bg_w, self.bg_h);
        } else {
            try content.drawImage(id, self.bg_x, self.bg_y, self.bg_w, self.bg_h);
        }
    }

    // Draw a single left-aligned line of text and advance current_y.
    fn drawLine(self: *Renderer, content: *document.ContentStream, text: []const u8, kind: SpanKind, size: f32, color: document.Color) !void {
        if (text.len == 0) return;
        const spans = &[_]Span{.{ .kind = kind, .text = text }};
        try self.drawSpans(content, spans, self.margin_left, self.usable_width, size, size * 1.3, color, false);
    }

    // Draw newline- or "|"-separated address lines as small grey text.
    fn drawMultiline(self: *Renderer, content: *document.ContentStream, text: []const u8, color: document.Color) !void {
        if (text.len == 0) return;
        const sep: u8 = if (std.mem.indexOfScalar(u8, text, '\n') != null) '\n' else '|';
        var it = std.mem.splitScalar(u8, text, sep);
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            try self.drawLine(content, line, .text, 10, color);
        }
    }

    fn drawLetterhead(self: *Renderer, content: *document.ContentStream, L: LetterInput) !void {
        const accent = document.Color.fromHex(L.accent_hex);

        // Company name + contact block (the letterhead).
        try self.drawLine(content, L.company_name, .bold, 20, accent);
        self.current_y -= 2;
        try self.drawMultiline(content, L.company_address, SUBTLE_GREY);
        try self.drawLine(content, L.sender_contact, .text, 10, SUBTLE_GREY);

        self.current_y -= 10;
        try content.drawLine(self.margin_left, self.current_y, self.page_width - self.margin_right, self.current_y, BORDER_GREY, 0.75);
        self.current_y -= 22;

        // Date / reference.
        try self.drawLine(content, L.date, .text, 10, INK_BLACK);
        if (L.reference.len > 0) {
            var buf: [256]u8 = undefined;
            const ref = std.fmt.bufPrint(&buf, "Ref: {s}", .{L.reference}) catch L.reference;
            try self.drawLine(content, ref, .text, 10, SUBTLE_GREY);
        }
        self.current_y -= 8;

        // Recipient block.
        try self.drawLine(content, L.recipient_name, .bold, 11, INK_BLACK);
        try self.drawMultiline(content, L.recipient_address, INK_BLACK);
        self.current_y -= 14;

        // Subject line.
        if (L.subject.len > 0) {
            var buf: [512]u8 = undefined;
            const subj = std.fmt.bufPrint(&buf, "Re: {s}", .{L.subject}) catch L.subject;
            try self.drawLine(content, subj, .bold, 12, INK_BLACK);
            self.current_y -= 10;
        }
    }

    fn drawSignature(self: *Renderer, content: *document.ContentStream, L: LetterInput) !void {
        if (L.closing.len == 0 and L.signature_name.len == 0) return;
        // Keep the closing block together on one page.
        try self.checkPageBreak(content, 80 + self.sig_h);
        self.current_y -= 18;
        try self.drawLine(content, L.closing, .text, 11, INK_BLACK);
        if (self.sig_image_id) |sid| {
            // Drawn signature replaces the blank wet-signature gap.
            self.current_y -= self.sig_h + 6;
            try content.drawImage(sid, self.margin_left, self.current_y, self.sig_w, self.sig_h);
            self.current_y -= 14;
        } else {
            self.current_y -= 36; // blank space for a wet/scanned signature
        }
        try self.drawLine(content, L.signature_name, .bold, 11, INK_BLACK);
        try self.drawLine(content, L.signature_title, .text, 10, SUBTLE_GREY);
    }

    // Lay out spans across multiple lines, wrapping on word boundaries.
    // size_px = font size in points for all non-code spans; code is drawn one point smaller.
    fn drawSpans(
        self: *Renderer,
        content: *document.ContentStream,
        spans: []const Span,
        x_start: f32,
        max_width: f32,
        size_px: f32,
        line_h: f32,
        color: document.Color,
        justify: bool,
    ) !void {
        const words = try self.layoutWords(spans, size_px, max_width);
        defer self.allocator.free(words);
        var at: usize = 0;
        while (breakLine(words, at, max_width)) |line| {
            // A paragraph's last line is always ragged, never justified.
            try self.emitLine(content, words[line.begin..line.end], x_start, max_width, size_px, line_h, color, justify and line.wrapped);
            at = line.next;
        }
    }

    /// The spans as measured words. A tab counts as a space. A word wider than
    /// `max_width` (a long URL) is cut into pieces that fit, so it wraps
    /// instead of running off the page or into the next column.
    fn layoutWords(self: *Renderer, spans: []const Span, size_px: f32, max_width: f32) ![]WordDraw {
        var words: std.ArrayListUnmanaged(WordDraw) = .empty;
        errdefer words.deinit(self.allocator);

        for (spans) |span| {
            var word = WordDraw{
                .kind = span.kind,
                .text = "",
                .width = 0,
                .url = span.url,
                .is_space = false,
                .strike = span.strike,
                .underline = span.underline,
                .color = span.color,
                .bg = span.bg,
            };
            if (span.kind == .image) {
                word.url = "";
                if (try self.placeBodyImage(span.url)) |placed| {
                    var img = placed;
                    if (img.w > max_width and max_width > 0) {
                        img.h *= max_width / img.w;
                        img.w = max_width;
                    }
                    word.image = img;
                    word.width = img.w;
                    try words.append(self.allocator, word);
                    continue;
                }
                word.kind = .text; // the alt text stands in
            }
            const font = fontEnumForSpan(word.kind);
            const size = if (span.kind == .code) size_px - 1 else size_px;
            var i: usize = 0;
            while (i < span.text.len) {
                if (span.text[i] == ' ' or span.text[i] == '\t') {
                    word.text = " ";
                    word.is_space = true;
                    word.width = font.measureText(" ", size);
                    try words.append(self.allocator, word);
                    i += 1;
                    continue;
                }
                const start = i;
                while (i < span.text.len and span.text[i] != ' ' and span.text[i] != '\t') i += 1;
                word.is_space = false;
                var rest = span.text[start..i];
                word.width = font.measureText(rest, size);
                if (word.width > max_width and max_width >= size) {
                    while (true) {
                        const n = fittingPrefix(rest, font, size, max_width);
                        if (n == rest.len) break;
                        word.text = rest[0..n];
                        word.width = font.measureText(word.text, size);
                        try words.append(self.allocator, word);
                        rest = rest[n..];
                    }
                    word.width = font.measureText(rest, size);
                }
                word.text = rest;
                try words.append(self.allocator, word);
            }
        }
        return words.toOwnedSlice(self.allocator);
    }

    /// Bytes of the longest prefix of `text` that fits `max_width`: whole
    /// characters, and at least one.
    fn fittingPrefix(text: []const u8, font: document.Font, size: f32, max_width: f32) usize {
        var width: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            const at = i;
            const c = document.utf8ToWinAnsi(text, &i);
            width += @as(f32, @floatFromInt(font.charWidth(c))) * size / 1000.0;
            if (width > max_width and at > 0) return at;
        }
        return text.len;
    }

    /// Height the spans take when wrapped to `max_width`: at least one line.
    fn measureSpansHeight(self: *Renderer, spans: []const Span, max_width: f32, size_px: f32, line_h: f32) !f32 {
        const words = try self.layoutWords(spans, size_px, max_width);
        defer self.allocator.free(words);
        var height: f32 = 0;
        var at: usize = 0;
        while (breakLine(words, at, max_width)) |line| {
            height += line_h + imageRise(words[line.begin..line.end], size_px);
            at = line.next;
        }
        return @max(line_h, height);
    }

    fn emitLine(
        self: *Renderer,
        content: *document.ContentStream,
        words: []const WordDraw,
        x_start: f32,
        max_width: f32,
        size_px: f32,
        line_h: f32,
        color: document.Color,
        justify: bool,
    ) !void {
        try self.checkPageBreak(content, line_h + imageRise(words, size_px));
        try self.drawLineAt(content, words, x_start, max_width, size_px, line_h, color, justify);
    }

    /// Draw one line of words at current_y, whatever room is left, and move
    /// current_y to the next baseline.
    fn drawLineAt(
        self: *Renderer,
        content: *document.ContentStream,
        words: []const WordDraw,
        x_start: f32,
        max_width: f32,
        size_px: f32,
        line_h: f32,
        color: document.Color,
        justify: bool,
    ) !void {
        self.current_y -= imageRise(words, size_px);

        // Justification: spread the slack (max_width − natural width) evenly
        // across the inter-word gaps so the line fills to both margins.
        var extra_per_gap: f32 = 0;
        if (justify) {
            var natural: f32 = 0;
            var gaps: usize = 0;
            for (words) |w| {
                natural += w.width;
                if (w.is_space) gaps += 1;
            }
            const slack = max_width - natural;
            if (gaps > 0 and slack > 0) {
                extra_per_gap = slack / @as(f32, @floatFromInt(gaps));
            }
        }

        // Highlights go down first so the text is painted over them. Adjacent
        // words sharing a highlight become one rectangle (no seams between them).
        {
            var x = x_start;
            var run: ?document.Color = null;
            var run_x0: f32 = 0;
            for (words) |w| {
                const same = if (run) |r| (if (w.bg) |b| sameColor(r, b) else false) else false;
                if (!same) {
                    if (run) |r| try drawHighlight(content, r, run_x0, x, self.current_y, size_px);
                    run = w.bg;
                    run_x0 = x;
                }
                x += w.width + (if (w.is_space) extra_per_gap else 0);
            }
            if (run) |r| try drawHighlight(content, r, run_x0, x, self.current_y, size_px);
        }

        var x = x_start;
        // A contiguous run of struck-through or underlined words in one colour
        // gets one line across it, spaces included.
        var strike_run: ?document.Color = null;
        var strike_x0: f32 = 0;
        var under_run: ?document.Color = null;
        var under_x0: f32 = 0;
        // Track a contiguous run of link words (same URL) so the whole phrase
        // becomes one clickable annotation, even across the spaces within it.
        var link_active = false;
        var link_url: []const u8 = "";
        var link_x0: f32 = 0;
        var link_x1: f32 = 0;

        for (words) |w| {
            const font_id = self.fontForSpan(w.kind);
            const effective_size = if (w.kind == .code) size_px - 1 else size_px;
            const effective_color = w.color orelse switch (w.kind) {
                .link => LINK_COLOR,
                .code => INK_BLACK,
                else => if (w.url.len > 0) LINK_COLOR else color,
            };
            if (w.image) |img| {
                try content.drawImage(img.id, x, self.current_y, img.w, img.h);
            } else {
                try content.drawText(w.text, x, self.current_y, font_id, effective_size, effective_color);
            }

            const strike_same = if (strike_run) |r| w.strike and sameColor(r, effective_color) else false;
            if (!strike_same) {
                if (strike_run) |r| try drawTextRule(content, r, strike_x0, x, self.current_y + size_px * STRIKE_RISE, size_px);
                strike_run = if (w.strike) effective_color else null;
                strike_x0 = x;
            }
            const under_same = if (under_run) |r| w.underline and sameColor(r, effective_color) else false;
            if (!under_same) {
                if (under_run) |r| try drawTextRule(content, r, under_x0, x, self.current_y - size_px * UNDERLINE_DROP, size_px);
                under_run = if (w.underline) effective_color else null;
                under_x0 = x;
            }

            const is_link = w.url.len > 0;
            if (is_link and link_active and std.mem.eql(u8, link_url, w.url)) {
                link_x1 = x + w.width; // extend the current run
            } else {
                if (link_active) try self.flushLinkRun(link_url, link_x0, link_x1, size_px);
                if (is_link) {
                    link_active = true;
                    link_url = w.url;
                    link_x0 = x;
                    link_x1 = x + w.width;
                } else {
                    link_active = false;
                }
            }
            // Widen inter-word gaps for justification (the glyph is drawn at its
            // natural width; the extra is pure advance).
            x += w.width + (if (w.is_space) extra_per_gap else 0);
        }
        if (link_active) try self.flushLinkRun(link_url, link_x0, link_x1, size_px);
        if (strike_run) |r| try drawTextRule(content, r, strike_x0, x, self.current_y + size_px * STRIKE_RISE, size_px);
        if (under_run) |r| try drawTextRule(content, r, under_x0, x, self.current_y - size_px * UNDERLINE_DROP, size_px);

        self.current_y -= line_h;
    }

    // Where the strike and underline rules sit relative to the baseline, and
    // how far a highlight reaches below and above it, as fractions of the
    // font size (Helvetica: x-height 0.52, ascender 0.72, descender 0.21).
    const STRIKE_RISE: f32 = 0.27;
    const UNDERLINE_DROP: f32 = 0.13;
    const HIGHLIGHT_BELOW: f32 = 0.25;
    const HIGHLIGHT_ABOVE: f32 = 0.80;

    fn sameColor(a: document.Color, b: document.Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b;
    }

    fn drawHighlight(content: *document.ContentStream, bg: document.Color, x0: f32, x1: f32, baseline: f32, size_px: f32) !void {
        if (x1 <= x0) return;
        try content.drawRect(x0 - 1, baseline - size_px * HIGHLIGHT_BELOW, x1 - x0 + 2, size_px * (HIGHLIGHT_BELOW + HIGHLIGHT_ABOVE), bg, null);
    }

    fn drawTextRule(content: *document.ContentStream, ink: document.Color, x0: f32, x1: f32, y: f32, size_px: f32) !void {
        if (x1 <= x0) return;
        try content.drawLine(x0, y, x1, y, ink, @max(0.5, size_px * 0.06));
    }

    // Record a clickable link annotation for a run drawn on the current line,
    // tagged with the page currently being assembled. A URL the document
    // refuses as unsafe (javascript:, file:, …) stays plain text.
    fn flushLinkRun(self: *Renderer, url: []const u8, x0: f32, x1: f32, size_px: f32) !void {
        if (x1 <= x0 or url.len == 0) return;
        const y1 = self.current_y - size_px * 0.18;
        const y2 = self.current_y + size_px * 0.78;
        self.doc.setAnnotationPage(@intCast(self.pages.items.len));
        self.doc.addLinkAnnotation(x0, y1, x1, y2, url) catch |err| switch (err) {
            error.UnsafeLinkUrl => {},
            else => return err,
        };
    }

    fn drawHeading(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        const level = @min(@max(block.level, 1), 6);
        const size = HEADING_SIZES[level - 1];
        const gap_before = HEADING_GAPS_BEFORE[level - 1];
        const gap_after = HEADING_GAPS_AFTER[level - 1];

        self.current_y -= gap_before - BLOCK_GAP;

        // Reserve room for heading plus at least three body lines so a heading
        // never appears as the last thing on a page (widow prevention).
        try self.checkPageBreak(content, size + gap_after + LINE_HEIGHT * 3);

        // Promote plain text spans to bold so measurement and drawing both use
        // helvetica-bold glyph widths. Without this, "Activity log" measured
        // with helvetica-regular widths but drawn bold overlaps — spaces vanish.
        const promoted = try self.promoteTextToBold(block.spans);
        defer self.allocator.free(promoted);

        try self.drawSpans(content, promoted, self.margin_left, self.usable_width, size, size * 1.25, INK_BLACK, false);
        self.current_y -= gap_after;
    }

    /// Copy spans, flipping plain-text kind to bold. Used for headings so that
    /// the bold rendering matches bold measurement.
    fn promoteTextToBold(self: *Renderer, spans: []const Span) ![]Span {
        const out = try self.allocator.alloc(Span, spans.len);
        for (spans, 0..) |s, i| {
            out[i] = s;
            out[i].kind = if (s.kind == .text) .bold else if (s.kind == .italic) .bold_italic else s.kind;
        }
        return out;
    }

    fn drawParagraph(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        try self.drawSpans(content, block.spans, self.margin_left, self.usable_width, BODY_SIZE, LINE_HEIGHT, INK_BLACK, self.justify);
        self.current_y -= PARAGRAPH_GAP;
    }

    fn drawBlockquote(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        // Grey left bar + indented prose
        try self.checkPageBreak(content, LINE_HEIGHT * 2);
        const text_x = self.margin_left + 14;
        const text_w = self.usable_width - 14;
        self.quote_bar_top = self.current_y + 4;
        try self.drawSpans(content, block.spans, text_x, text_w, BODY_SIZE, LINE_HEIGHT, MUTED_GREY, false);
        // The bar beside the prose, from its top on this page
        try self.drawQuoteBar(content, self.quote_bar_top.?);
        self.quote_bar_top = null;
        self.current_y -= PARAGRAPH_GAP;
    }

    fn drawQuoteBar(self: *Renderer, content: *document.ContentStream, top: f32) !void {
        if (top <= self.current_y + 3) return;
        try content.drawLine(self.margin_left, top, self.margin_left, self.current_y + 3, BORDER_GREY, 3);
    }

    fn drawList(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        for (block.items) |item| {
            try self.checkPageBreak(content, LINE_HEIGHT + 4);

            const nest = @as(f32, @floatFromInt(item.depth)) * LIST_NEST_INDENT;
            const left = self.margin_left + nest;
            const text_x = left + BULLET_TEXT_INDENT;
            const text_w = self.usable_width - nest - BULLET_TEXT_INDENT;
            if (item.ordered) {
                var num_buf: [16]u8 = undefined;
                const num_str = try std.fmt.bufPrint(&num_buf, "{d}.", .{item.number});
                // A number too wide for the gutter grows to the left of it.
                const num_w = document.Font.helvetica.measureText(num_str, BODY_SIZE);
                const num_x = @min(left + BULLET_INDENT - 4, text_x - 2 - num_w);
                try content.drawText(num_str, num_x, self.current_y, self.font_regular, BODY_SIZE, MUTED_GREY);
            } else {
                // Red 3px dot; a ring for a nested item
                const cx = left + BULLET_INDENT;
                const cy = self.current_y + 4;
                if (item.depth % 2 == 0) {
                    try content.drawCircle(cx, cy, 1.7, ACCENT_RED, null);
                } else {
                    try content.drawCircle(cx, cy, 1.5, null, ACCENT_RED);
                }
            }

            try self.drawSpans(content, item.spans, text_x, text_w, BODY_SIZE, LINE_HEIGHT, INK_BLACK, false);
            self.current_y -= 2; // small gap between items
            if (item.loose) self.current_y -= PARAGRAPH_GAP - 2;
        }
        self.current_y -= PARAGRAPH_GAP - 2;
    }

    fn drawCodeBlock(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        const pad: f32 = 10;
        const inner_w = self.usable_width - pad * 2;

        // Pre-wrap every source line so nothing runs off the page.
        var all_visual_lines: std.ArrayListUnmanaged([]const u8) = .empty;
        defer all_visual_lines.deinit(self.allocator);

        var source_iter = std.mem.splitScalar(u8, block.code, '\n');
        var expanded: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (expanded.items) |e| self.allocator.free(e);
            expanded.deinit(self.allocator);
        }
        while (source_iter.next()) |source_line| {
            var src_line = source_line;
            if (std.mem.indexOfScalar(u8, source_line, '\t') != null) {
                const spaced = try std.mem.replaceOwned(u8, self.allocator, source_line, "\t", "    ");
                expanded.append(self.allocator, spaced) catch |err| {
                    self.allocator.free(spaced);
                    return err;
                };
                src_line = spaced;
            }
            if (src_line.len == 0) {
                try all_visual_lines.append(self.allocator, "");
                continue;
            }
            const wrapped = try document.wrapText(self.allocator, src_line, .courier, CODE_SIZE, inner_w);
            defer self.allocator.free(wrapped.lines);
            if (wrapped.lines.len == 0) {
                try all_visual_lines.append(self.allocator, src_line);
            } else {
                for (wrapped.lines) |wl| try all_visual_lines.append(self.allocator, wl);
            }
        }

        const all = all_visual_lines.items;
        const whole = @as(f32, @floatFromInt(all.len)) * CODE_LINE_HEIGHT + pad * 2;
        if (whole + 6 <= self.freshPageSpace()) {
            try self.checkPageBreak(content, whole + 6);
            return self.drawCodeBox(content, all, pad);
        }
        // Longer than a page: fill what is left of this one, then the next.
        const min_lines: f32 = 3;
        try self.checkPageBreak(content, min_lines * CODE_LINE_HEIGHT + pad * 2 + 6);
        var rest: []const []const u8 = all;
        while (rest.len > 0) {
            const room = self.current_y - self.margin_bottom - pad * 2 - 6;
            const n: usize = if (room >= CODE_LINE_HEIGHT) @intFromFloat(@min(room / CODE_LINE_HEIGHT, 10_000)) else 1;
            const take = @min(n, rest.len);
            try self.drawCodeBox(content, rest[0..take], pad);
            rest = rest[take..];
            if (rest.len > 0) try self.newPage(content);
        }
    }

    fn drawCodeBox(self: *Renderer, content: *document.ContentStream, lines: []const []const u8, pad: f32) !void {
        const code_height = @as(f32, @floatFromInt(lines.len)) * CODE_LINE_HEIGHT + pad * 2;
        const x = self.margin_left;
        const w = self.usable_width;
        const top_y = self.current_y + 2;
        const bottom_y = top_y - code_height;

        try content.drawRoundedRect(x, bottom_y, w, code_height, 4, CODE_BG);

        var text_y = top_y - pad - CODE_SIZE;
        for (lines) |line| {
            try content.drawText(line, x + pad, text_y, self.font_code, CODE_SIZE, INK_BLACK);
            text_y -= CODE_LINE_HEIGHT;
        }

        self.current_y = bottom_y - PARAGRAPH_GAP;
    }

    /// Measure the height a table row will consume once all its cells are
    /// wrapped to column width. Used to ensure page breaks happen BETWEEN rows
    /// rather than mid-cell (which produced huge blank gaps).
    fn measureRowHeight(
        self: *Renderer,
        row: TableRow,
        col_w: f32,
        col_pad: f32,
        above_pad: f32,
        below_pad: f32,
        line_h: f32,
    ) !f32 {
        var text_height: f32 = line_h;
        const inner_w = col_w - col_pad * 2;
        for (row.cells) |cell| {
            text_height = @max(text_height, try self.measureSpansHeight(cell.spans, inner_w, BODY_SIZE, line_h));
        }
        return above_pad + text_height + below_pad;
    }

    fn drawTable(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        const tbl = block.table orelse return;
        // A row with more cells than the header widens the table: its last
        // cells would otherwise be drawn past the page's right edge.
        var ncols = tbl.header.cells.len;
        for (tbl.rows) |row| ncols = @max(ncols, row.cells.len);
        if (ncols == 0) return;

        // Tight table layout: top/bottom padding sized to ascender/descender
        // extents so borders sit cleanly above and below the text without
        // cutting through glyphs.
        const col_pad: f32 = 8;
        const above_text_pad: f32 = 10; // clearance above ascender for top border
        const below_text_pad: f32 = 5; // clearance below descender for bottom border
        const table_line_h: f32 = 13;
        const col_w = self.usable_width / @as(f32, @floatFromInt(ncols));
        const row_height_min: f32 = above_text_pad + table_line_h + below_text_pad;

        const cell_border = document.Color{ .r = 0.70, .g = 0.70, .b = 0.72 }; // slightly stronger so cells read clearly

        // Measure the header row's actual height (it may wrap across multiple lines)
        const header_h = try self.measureRowHeight(tbl.header, col_w, col_pad, above_text_pad, below_text_pad, table_line_h);

        // Reserve room for the header + at least one data row (or measured first row)
        const first_row_h = if (tbl.rows.len > 0)
            try self.measureRowHeight(tbl.rows[0], col_w, col_pad, above_text_pad, below_text_pad, table_line_h)
        else
            row_height_min;
        const page_room = self.freshPageSpace();
        const with_first = header_h + first_row_h + 8;
        try self.checkPageBreak(content, if (with_first <= page_room) with_first else @min(header_h, page_room) + 8);

        // Draw the header row (borders + text)
        if (header_h > page_room) {
            try self.drawTallRow(content, tbl.header, ncols, col_w, col_pad, above_text_pad, below_text_pad, table_line_h, true, cell_border, true);
        } else {
            try self.drawTableRowWithBorders(content, tbl.header, ncols, col_w, col_pad, above_text_pad, below_text_pad, table_line_h, true, cell_border, true);
        }

        // Data rows — pre-measure each row's height so multi-line cells don't get
        // split across pages mid-cell (which previously left a huge blank gap
        // between the row's top half and its continuation on the next page).
        // When a page break occurs mid-table the continuation row needs its
        // own top border (the previous row's bottom border is on the prior page).
        for (tbl.rows) |row| {
            const row_h = try self.measureRowHeight(row, col_w, col_pad, above_text_pad, below_text_pad, table_line_h);
            if (row_h > page_room) {
                try self.drawTallRow(content, row, ncols, col_w, col_pad, above_text_pad, below_text_pad, table_line_h, false, cell_border, false);
                continue;
            }
            const y_before = self.current_y;
            try self.checkPageBreak(content, row_h);
            const page_broke = self.current_y > y_before; // y jumps upward on break
            try self.drawTableRowWithBorders(content, row, ncols, col_w, col_pad, above_text_pad, below_text_pad, table_line_h, false, cell_border, page_broke);
        }

        // current_y is the table's bottom border; the next block draws its
        // first baseline at current_y, so leave room for that line's ascent
        // as well as the usual gap.
        self.current_y -= PARAGRAPH_GAP + BODY_SIZE;
    }

    /// Draw a table row with full cell borders (top edge, bottom edge, left,
    /// right, and internal column separators). Call with is_first_row=true for
    /// the very first row (header) to also draw the top border of the table.
    fn drawTableRowWithBorders(
        self: *Renderer,
        content: *document.ContentStream,
        row: TableRow,
        ncols: usize,
        col_w: f32,
        col_pad: f32,
        above_pad: f32,
        below_pad: f32,
        line_h: f32,
        is_header: bool,
        cell_border: document.Color,
        is_first_row: bool,
    ) !void {
        const table_left = self.margin_left;
        const table_right = self.page_width - self.margin_right;

        // Row top is the current y position. Text baseline will be pushed
        // `above_pad` points below this — `above_pad` must exceed the font's
        // ascender height so the top border clears the glyph caps.
        const row_top = self.current_y;

        if (is_first_row) {
            try content.drawLine(table_left, row_top, table_right, row_top, cell_border, 0.6);
        }

        self.current_y -= above_pad;
        try self.drawTableRow(content, row, col_w, col_pad, line_h, is_header);

        // After drawTableRow, current_y = first_baseline - N*line_h.
        // The descender of the LAST line sits at current_y + line_h - 2
        // (where 2pt ≈ helvetica descender depth). Place the bottom border
        // `below_pad` points beneath that so it doesn't touch the descender.
        const descender_adj: f32 = 2;
        self.current_y = self.current_y + line_h - descender_adj - below_pad;

        const row_bottom = self.current_y;

        try self.drawRowEdges(content, ncols, col_w, row_top, row_bottom, is_header, cell_border);
    }

    /// The bottom and vertical borders of a row, or of the part of a row that
    /// is on this page.
    fn drawRowEdges(self: *Renderer, content: *document.ContentStream, ncols: usize, col_w: f32, row_top: f32, row_bottom: f32, is_header: bool, cell_border: document.Color) !void {
        const table_left = self.margin_left;
        const table_right = self.page_width - self.margin_right;
        const bottom_weight: f32 = if (is_header) 0.9 else 0.5;
        try content.drawLine(table_left, row_bottom, table_right, row_bottom, cell_border, bottom_weight);

        try content.drawLine(table_left, row_top, table_left, row_bottom, cell_border, 0.6);
        try content.drawLine(table_right, row_top, table_right, row_bottom, cell_border, 0.6);
        var ci: usize = 1;
        while (ci < ncols) : (ci += 1) {
            const vx = table_left + @as(f32, @floatFromInt(ci)) * col_w;
            try content.drawLine(vx, row_top, vx, row_bottom, cell_border, 0.4);
        }
    }

    /// A row taller than a page, laid out across as many as it needs: each
    /// page takes the next lines of every cell and closes with a border.
    fn drawTallRow(
        self: *Renderer,
        content: *document.ContentStream,
        row: TableRow,
        ncols: usize,
        col_w: f32,
        col_pad: f32,
        above_pad: f32,
        below_pad: f32,
        line_h: f32,
        is_header: bool,
        cell_border: document.Color,
        is_first_row: bool,
    ) !void {
        const inner_w = col_w - col_pad * 2;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cells = try arena.alloc([]const WordDraw, row.cells.len);
        const next = try arena.alloc(usize, row.cells.len);
        @memset(next, 0);
        for (cells, row.cells) |*words, cell| {
            const spans = if (is_header) try self.promoteTextToBold(cell.spans) else cell.spans;
            defer if (is_header) self.allocator.free(spans);
            const laid = try self.layoutWords(spans, BODY_SIZE, inner_w);
            defer self.allocator.free(laid);
            words.* = try arena.dupe(WordDraw, laid);
        }

        var top_border = is_first_row;
        if (self.current_y - above_pad - below_pad - line_h * 3 < self.margin_bottom) {
            try self.newPage(content);
            top_border = true;
        }
        while (true) {
            const row_top = self.current_y;
            const first_baseline = row_top - above_pad;
            // Lines are drawn while their baseline stays above this.
            const floor = self.margin_bottom + below_pad;
            var lowest = first_baseline;
            var more = false;
            for (cells, next, 0..) |words, *at, c| {
                const x = self.margin_left + @as(f32, @floatFromInt(c)) * col_w + col_pad;
                self.current_y = first_baseline;
                var drawn: usize = 0;
                while (breakLine(words, at.*, inner_w)) |line| : (drawn += 1) {
                    const line_words = words[line.begin..line.end];
                    // One line always goes down, so every page makes progress.
                    if (drawn > 0 and self.current_y - imageRise(line_words, BODY_SIZE) < floor) {
                        more = true;
                        break;
                    }
                    lowest = @min(lowest, self.current_y - imageRise(line_words, BODY_SIZE));
                    try self.drawLineAt(content, line_words, x, inner_w, BODY_SIZE, line_h, INK_BLACK, false);
                    at.* = line.next;
                }
            }
            const row_bottom = lowest - 2 - below_pad;
            if (top_border) {
                try content.drawLine(self.margin_left, row_top, self.page_width - self.margin_right, row_top, cell_border, 0.6);
            }
            try self.drawRowEdges(content, ncols, col_w, row_top, row_bottom, is_header, cell_border);
            self.current_y = row_bottom;
            if (!more) return;
            try self.newPage(content);
            top_border = true;
        }
    }

    fn drawTableRow(
        self: *Renderer,
        content: *document.ContentStream,
        row: TableRow,
        col_w: f32,
        col_pad: f32,
        line_h: f32,
        is_header: bool,
    ) !void {
        const start_y = self.current_y;
        var max_consumed: f32 = 0;

        for (row.cells, 0..) |cell, i| {
            const col_x = self.margin_left + @as(f32, @floatFromInt(i)) * col_w + col_pad;
            const inner_w = col_w - col_pad * 2;

            self.current_y = start_y;

            const spans_to_draw = if (is_header) try self.promoteTextToBold(cell.spans) else cell.spans;
            defer if (is_header) self.allocator.free(spans_to_draw);

            try self.drawSpans(content, spans_to_draw, col_x, inner_w, BODY_SIZE, line_h, INK_BLACK, false);

            const consumed = start_y - self.current_y;
            if (consumed > max_consumed) max_consumed = consumed;
        }

        self.current_y = start_y - max_consumed;
    }

    /// Index of the body image a reference names: whole reference first, then
    /// by final path component (`./images/1-logo.png` finds `1-logo.png`).
    fn findBodyImage(self: *const Renderer, ref: []const u8) ?usize {
        const L = self.letter orelse return null;
        for (L.images, 0..) |img, i| if (std.mem.eql(u8, img.name, ref)) return i;
        const base = if (std.mem.lastIndexOfAny(u8, ref, "/\\")) |i| ref[i + 1 ..] else ref;
        for (L.images, 0..) |img, i| {
            const ib = if (std.mem.lastIndexOfAny(u8, img.name, "/\\")) |k| img.name[k + 1 ..] else img.name;
            if (std.mem.eql(u8, ib, base)) return i;
        }
        return null;
    }

    /// The body image a reference names, registered with the document, at its
    /// natural size (96 dpi) scaled down to the text width and to half the
    /// page height. Null when the letter supplies no such image, or it is not
    /// a PNG or JPEG this engine reads.
    fn placeBodyImage(self: *Renderer, ref: []const u8) !?PlacedImage {
        const index = self.findBodyImage(ref) orelse return null;
        if (self.placed_images.get(index)) |known| return known;
        const placed = self.loadBodyImage(self.letter.?.images[index]) catch |err| switch (err) {
            error.OutOfMemory, error.TooManyImages, error.BodyImagesTooLarge => return err,
            else => null,
        };
        try self.placed_images.put(self.allocator, index, placed);
        return placed;
    }

    fn loadBodyImage(self: *Renderer, source: BodyImage) !?PlacedImage {
        const img: document.Image = if (source.bytes.len > 0)
            try image_lib.loadImage(self.allocator, source.bytes)
        else if (source.base64.len > 0)
            (try image_lib.loadImageFromBase64(self.allocator, source.base64)).image
        else
            return null;
        if (img.width == 0 or img.height == 0) return null;
        if (img.format != .jpeg) {
            self.body_image_pixels += @as(u64, img.width) * img.height;
            if (self.body_image_pixels > MAX_BODY_IMAGE_PIXELS) return error.BodyImagesTooLarge;
        }
        const id = try self.doc.addImage(img);

        const px_to_pt: f32 = 0.75;
        var w: f32 = @as(f32, @floatFromInt(img.width)) * px_to_pt;
        var h: f32 = @as(f32, @floatFromInt(img.height)) * px_to_pt;
        const max_h = (self.page_height - self.margin_top - self.margin_bottom) / 2;
        if (w > self.usable_width) {
            h *= self.usable_width / w;
            w = self.usable_width;
        }
        if (h > max_h) {
            w *= max_h / h;
            h = max_h;
        }
        return .{ .id = id, .w = w, .h = h };
    }

    /// An image on a line of its own, kept whole on one page. One that
    /// `placeBodyImage` cannot find or read is left out.
    fn drawImageBlock(self: *Renderer, content: *document.ContentStream, block: Block) !void {
        const img = (try self.placeBodyImage(block.image_ref)) orelse return;
        try self.checkPageBreak(content, img.h + PARAGRAPH_GAP);
        self.current_y -= img.h;
        try content.drawImage(img.id, self.margin_left, self.current_y, img.w, img.h);
        self.current_y -= PARAGRAPH_GAP + BODY_SIZE;
    }

    fn drawHorizontalRule(self: *Renderer, content: *document.ContentStream) !void {
        try self.checkPageBreak(content, 20);
        self.current_y -= 6;
        try content.drawLine(self.margin_left, self.current_y, self.page_width - self.margin_right, self.current_y, BORDER_GREY, 0.5);
        self.current_y -= 14;
    }

    fn drawFooter(self: *Renderer, content: *document.ContentStream) !void {
        const y = self.margin_bottom - 24;
        // Letter footer: company name bottom-left, repeated on every page.
        if (self.letter) |L| {
            if (L.company_name.len > 0) {
                try content.drawText(L.company_name, self.margin_left, y, self.font_regular, 9, SUBTLE_GREY);
            }
        }
        if (self.total_pages > 1) {
            var buf: [32]u8 = undefined;
            const pg = try std.fmt.bufPrint(&buf, "{d} / {d}", .{ self.page_number, self.total_pages });
            const w = document.Font.helvetica.measureText(pg, 9);
            try content.drawText(pg, self.page_width - self.margin_right - w, y, self.font_regular, 9, SUBTLE_GREY);
        }
    }

    fn render(self: *Renderer) ![]const u8 {
        var content = document.ContentStream.init(self.allocator);
        errdefer content.deinit();

        // Background on the first page (subsequent pages get it via checkPageBreak).
        try self.drawPageBackground(&content);

        // Letter mode: draw the letterhead instead of a frontmatter title.
        if (self.letter) |L| {
            try self.drawLetterhead(&content, L);
        }

        // Optional title block from frontmatter
        const fm = self.doc_parsed.frontmatter;
        if (self.letter == null and fm.title.len > 0) {
            const t_spans = &[_]Span{.{ .kind = .bold, .text = fm.title }};
            try self.drawSpans(&content, t_spans, self.margin_left, self.usable_width, 26, 32, INK_BLACK, false);
            self.current_y -= 4;
            if (fm.date.len > 0 or fm.author.len > 0) {
                var meta: std.ArrayListUnmanaged(u8) = .empty;
                defer meta.deinit(self.allocator);
                if (fm.author.len > 0) try meta.appendSlice(self.allocator, fm.author);
                if (fm.author.len > 0 and fm.date.len > 0) try meta.appendSlice(self.allocator, "  \u{00B7}  ");
                if (fm.date.len > 0) try meta.appendSlice(self.allocator, fm.date);
                const m_spans = &[_]Span{.{ .kind = .text, .text = meta.items }};
                try self.drawSpans(&content, m_spans, self.margin_left, self.usable_width, 10, 14, SUBTLE_GREY, false);
            }
            self.current_y -= 18;
        }

        for (self.doc_parsed.blocks) |block| {
            switch (block.kind) {
                .heading => try self.drawHeading(&content, block),
                .paragraph => try self.drawParagraph(&content, block),
                .blockquote => try self.drawBlockquote(&content, block),
                .bullet_list, .ordered_list => try self.drawList(&content, block),
                .code_block => try self.drawCodeBlock(&content, block),
                .horizontal_rule => try self.drawHorizontalRule(&content),
                .table => try self.drawTable(&content, block),
                .image => try self.drawImageBlock(&content, block),
            }
        }

        // Letter closing / signature after the flowing body.
        if (self.letter) |L| {
            try self.drawSignature(&content, L);
        }

        // Save final page
        try self.pages.append(self.allocator, content);
        content.buffer = .empty;

        self.total_pages = @intCast(self.pages.items.len);
        for (self.pages.items, 0..) |*page, idx| {
            self.page_number = @intCast(idx + 1);
            try self.drawFooter(page);
            try self.doc.addPage(page);
        }

        return try self.doc.build();
    }
};

// =============================================================================
// Public API
// =============================================================================

/// Render a markdown string to a PDF. Returned slice is owned by caller.
pub fn generateFromMarkdown(allocator: std.mem.Allocator, md: []const u8) ![]u8 {
    // Everything transient goes in an arena so we don't leak parsed nodes.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const parsed = try parse(arena_alloc, md);
    var renderer = Renderer.init(arena_alloc, parsed);
    defer renderer.deinit();
    renderer.justify = parsed.frontmatter.justify; // `justify: true` in frontmatter

    const pdf_bytes = try renderer.render();
    return try allocator.dupe(u8, pdf_bytes);
}

/// Render a "letter": a Markdown body flowed through the same multi-page engine,
/// framed by an optional letterhead + signature, on top of an optional full-page
/// background image. Returned slice is owned by caller.
pub fn generateLetter(allocator: std.mem.Allocator, in: LetterInput) ![]u8 {
    if (in.images.len > MAX_BODY_IMAGES) return error.TooManyImages;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const parsed = try parse(arena_alloc, in.body_markdown);
    var renderer = Renderer.init(arena_alloc, parsed);
    defer renderer.deinit();

    // Apply the requested margins uniformly.
    renderer.margin_left = in.margin;
    renderer.margin_right = in.margin;
    renderer.margin_top = in.margin;
    renderer.margin_bottom = in.margin;
    renderer.usable_width = renderer.page_width - in.margin - in.margin;
    renderer.current_y = renderer.page_height - in.margin;

    try renderer.resolveBackground(in.background_image, in.background_opacity, in.background_fit);
    try renderer.resolveSignatureImage(in.signature_image);
    renderer.letter = in;
    renderer.justify = in.justify;

    if (in.password.len > 0) {
        const owner = if (in.owner_password.len > 0) in.owner_password else in.password;
        try renderer.doc.enableEncryption(in.password, owner, document.DEFAULT_PERMS, in.seed orelse osSeed());
    }

    const pdf_bytes = try renderer.render();
    return try allocator.dupe(u8, pdf_bytes);
}

// =============================================================================
// Tests — inline marking
// =============================================================================

fn testSpans(arena: *std.heap.ArenaAllocator, text: []const u8) ![]const Span {
    return parseInlineSpans(arena.allocator(), text);
}

fn expectColor(want: document.Color, got: ?document.Color) !void {
    const g = got orelse return error.TestExpectedColor;
    try std.testing.expectApproxEqAbs(want.r, g.r, 0.002);
    try std.testing.expectApproxEqAbs(want.g, g.g, 0.002);
    try std.testing.expectApproxEqAbs(want.b, g.b, 0.002);
}

test "~~strike~~ and ==highlight== mark only what they enclose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try testSpans(&arena, "keep ~~gone away~~ and ==look here== end");
    try std.testing.expectEqual(@as(usize, 5), s.len);
    try std.testing.expectEqualStrings("keep ", s[0].text);
    try std.testing.expect(!s[0].strike and s[0].bg == null);
    try std.testing.expectEqualStrings("gone away", s[1].text);
    try std.testing.expect(s[1].strike and s[1].bg == null);
    try std.testing.expectEqualStrings(" and ", s[2].text);
    try std.testing.expect(!s[2].strike and s[2].bg == null);
    try std.testing.expectEqualStrings("look here", s[3].text);
    try std.testing.expect(!s[3].strike);
    try expectColor(HIGHLIGHT_BG, s[3].bg);
    try std.testing.expectEqualStrings(" end", s[4].text);
}

test "spaced == and ~~ in prose are not marks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "if a == b and c == d", "about ~~ 5 or ~~ 6", "==", "~~~~", "x ==y", "{--never closed" }) |text| {
        const s = try testSpans(&arena, text);
        try std.testing.expectEqual(@as(usize, 1), s.len);
        try std.testing.expectEqualStrings(text, s[0].text);
        try std.testing.expect(!s[0].strike and s[0].bg == null and s[0].color == null);
    }
}

test "CriticMarkup substitution is a struck red deletion then a green insertion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try testSpans(&arena, "We {~~recieve~>receive~~} it, {--not--}{++now++} {==noted==}.");
    try std.testing.expectEqual(@as(usize, 9), s.len);
    try std.testing.expectEqualStrings("recieve", s[1].text);
    try std.testing.expect(s[1].strike);
    try expectColor(DELETED_INK, s[1].color);
    try expectColor(DELETED_BG, s[1].bg);
    try std.testing.expectEqualStrings("receive", s[2].text);
    try std.testing.expect(!s[2].strike);
    try expectColor(INSERTED_INK, s[2].color);
    try expectColor(INSERTED_BG, s[2].bg);
    try std.testing.expectEqualStrings(" it, ", s[3].text);
    try std.testing.expect(s[3].color == null and s[3].bg == null);
    try std.testing.expectEqualStrings("not", s[4].text);
    try std.testing.expect(s[4].strike);
    try std.testing.expectEqualStrings("now", s[5].text);
    try expectColor(INSERTED_INK, s[5].color);
    try std.testing.expectEqualStrings("noted", s[7].text);
    try expectColor(HIGHLIGHT_BG, s[7].bg);
    try std.testing.expect(s[7].color == null);
    // A substitution with no `~>` is not one.
    const lit = try testSpans(&arena, "{~~no arrow~~}");
    try std.testing.expect(!lit[0].strike and lit[0].color == null);
}

test "[text]{attrs} sets colour, highlight, strike and underline; unknown attrs leave the text alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try testSpans(&arena, "[warn]{color=#ff0000 bg=#0f0 underline strike}");
    try std.testing.expectEqual(@as(usize, 1), s.len);
    try std.testing.expectEqualStrings("warn", s[0].text);
    try expectColor(.{ .r = 1, .g = 0, .b = 0 }, s[0].color);
    try expectColor(.{ .r = 0, .g = 1, .b = 0 }, s[0].bg);
    try std.testing.expect(s[0].underline and s[0].strike);

    for ([_][]const u8{ "[x]{nope}", "[x]{color=notacolour}", "[x]{color=#12345}", "[x]{color=#gggggg}", "[x]{}", "[x]{color=red", "[x] {color=red}" }) |text| {
        const lit = try testSpans(&arena, text);
        try std.testing.expectEqual(@as(usize, 1), lit.len);
        try std.testing.expectEqualStrings(text, lit[0].text);
        try std.testing.expect(lit[0].color == null);
    }
    // A link is still a link.
    const link = try testSpans(&arena, "[site](https://example.com)");
    try std.testing.expectEqual(SpanKind.link, link[0].kind);
    try std.testing.expectEqualStrings("https://example.com", link[0].url);
}

test "marks nest: bold inside a deletion, a deletion inside bold, code keeps the marking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try testSpans(&arena, "{--old **very** `x`--}");
    try std.testing.expectEqual(@as(usize, 4), a.len);
    try std.testing.expectEqual(SpanKind.text, a[0].kind);
    try std.testing.expectEqual(SpanKind.bold, a[1].kind);
    try std.testing.expectEqualStrings("very", a[1].text);
    try std.testing.expectEqual(SpanKind.code, a[3].kind);
    for (a) |sp| try std.testing.expect(sp.strike);

    const b = try testSpans(&arena, "**keep ~~drop~~ *lean***");
    try std.testing.expectEqual(@as(usize, 4), b.len);
    try std.testing.expectEqual(SpanKind.bold, b[0].kind);
    try std.testing.expect(!b[0].strike);
    try std.testing.expectEqual(SpanKind.bold, b[1].kind);
    try std.testing.expect(b[1].strike);
    try std.testing.expectEqual(SpanKind.bold_italic, b[3].kind);
    try std.testing.expectEqualStrings("lean", b[3].text);
}

test "a backslash prints the mark character; an unclosed backtick prints once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try testSpans(&arena, "\\~~not struck~~ \\{--kept--}");
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |sp| {
        try std.testing.expect(!sp.strike and sp.color == null);
        try joined.appendSlice(arena.allocator(), sp.text);
    }
    try std.testing.expectEqualStrings("~~not struck~~ {--kept--}", joined.items);

    const t = try testSpans(&arena, "cost is 5` per unit");
    try std.testing.expectEqual(@as(usize, 1), t.len);
    try std.testing.expectEqualStrings("cost is 5` per unit", t[0].text);
}

test "marks nested past the limit are printed as typed, and nothing is lost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const levels = MAX_INLINE_DEPTH + 4;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    for (0..levels) |_| try text.append(a, '[');
    try text.append(a, 'x');
    for (0..levels) |_| try text.appendSlice(a, "]{underline}");
    const s = try parseInlineSpans(a, text.items);
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |sp| {
        try std.testing.expect(sp.underline);
        try joined.appendSlice(a, sp.text);
    }
    // The outer MAX_INLINE_DEPTH pairs are marks; the 4 inside them are text.
    try std.testing.expectEqualStrings("[[[[x]{underline}]{underline}]{underline}]{underline}", joined.items);
}

test "bracketed text longer than MAX_BRACKET_TEXT is not a link or a marked span" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { len: usize, marked: bool }{
        .{ .len = MAX_BRACKET_TEXT - 1, .marked = true },
        .{ .len = MAX_BRACKET_TEXT + 1, .marked = false },
    }) |case| {
        for ([_][]const u8{ "](https://example.com)", "]{strike}" }) |tail| {
            var text: std.ArrayListUnmanaged(u8) = .empty;
            try text.append(a, '[');
            try text.appendNTimes(a, 'a', case.len);
            try text.appendSlice(a, tail);
            const s = try parseInlineSpans(a, text.items);
            try std.testing.expectEqual(@as(usize, 1), s.len);
            const is_marked = s[0].kind == .link or s[0].strike;
            try std.testing.expectEqual(case.marked, is_marked);
            try std.testing.expectEqual(if (case.marked) case.len else text.items.len, s[0].text.len);
        }
    }
}

test "parseColor accepts #rgb, #rrggbb and names, and nothing else" {
    try expectColor(.{ .r = 1, .g = 0, .b = 0 }, parseColor("#f00"));
    try expectColor(.{ .r = 0.2, .g = 0.4, .b = 0.6 }, parseColor("#336699"));
    try expectColor(.{ .r = 0.725, .g = 0.110, .b = 0.110 }, parseColor("Red"));
    for ([_][]const u8{ "", "#", "#12", "#1234", "#12345", "#1234567", "#gg0000", "336699", "reddish", "#+1+1+1", "#1_1_1_", "#-1-1-1" }) |bad| {
        try std.testing.expect(parseColor(bad) == null);
    }
}

/// Byte offset of `needle` in `hay`, failing the test when it is absent.
fn mustFind(hay: []const u8, needle: []const u8) !usize {
    return std.mem.indexOf(u8, hay, needle) orelse {
        std.debug.print("missing in PDF: {s}\n", .{needle});
        return error.TestExpectedInPdf;
    };
}

test "a redline paints the highlight under the text and the strike over it" {
    const pdf = try generateFromMarkdown(std.testing.allocator, "We {~~recieve~>receive~~} it.");
    defer std.testing.allocator.free(pdf);
    // Fill and stroke operators carry the colours (content streams are not
    // compressed in test builds).
    const del_bg = try mustFind(pdf, "0.996 0.886 0.886 rg");
    const ins_bg = try mustFind(pdf, "0.863 0.988 0.906 rg");
    const del_text = try mustFind(pdf, "(recieve) Tj");
    const ins_text = try mustFind(pdf, "(receive) Tj");
    const strike = try mustFind(pdf, "0.725 0.110 0.110 RG");
    try std.testing.expect(del_bg < del_text and ins_bg < ins_text);
    try std.testing.expect(strike > del_text);
    // One strike only: the insertion is not struck.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, pdf, " RG\n"));
    // Text outside the marks has no highlight behind it.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, " re\n"));
}

test "a redline inside a table cell renders in every column" {
    const md =
        "| Where | Now | Should be |\n|---|---|---|\n" ++
        "| Page 3 | {--Glenlea--} | {++Glenlee++} |\n" ++
        "| Page 7 | the {~~assesment~>assessment~~} date | ==check== |\n";
    const pdf = try generateFromMarkdown(std.testing.allocator, md);
    defer std.testing.allocator.free(pdf);
    _ = try mustFind(pdf, "(Glenlea) Tj");
    _ = try mustFind(pdf, "(Glenlee) Tj");
    _ = try mustFind(pdf, "(assesment) Tj");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, "0.996 0.886 0.886 rg")); // two deletions
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, "0.863 0.988 0.906 rg")); // two insertions
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, pdf, "0.996 0.941 0.541 rg")); // one highlight
}
