//! DOCX Document Parser
//!
//! Parses DOCX (Office Open XML) files into a structured Document model.
//! DOCX files are ZIP archives containing XML files:
//!   word/document.xml       — main content (paragraphs, tables, images)
//!   word/styles.xml         — style definitions (Heading1, Normal, etc.)
//!   word/_rels/document.xml.rels — relationship map (rId → media files, URLs)
//!   word/media/*            — embedded images

const std = @import("std");
const builtin = @import("builtin");

// Re-exports. claude_code uses libc dirent.d_name (which doesn't exist
// on WASI's struct dirent), and pdf shells out to pdftotext/mutool via
// std.process.run (no subprocess in a WASI sandbox). Gate both so the
// browser-targeted WASM builds can compile this module without dragging
// them in. Native builds get the full surface.
//
// `is_browser` covers both wasm targets we ship: wasm32-wasi (the
// reactor library) and wasm32-freestanding (the zero-import module the
// website embeds directly — see src/wasm.zig).
const is_wasi = builtin.target.os.tag == .wasi;
pub const is_browser = is_wasi or builtin.target.os.tag == .freestanding;
pub const xml = @import("xml.zig");
pub const zip = @import("zip.zig");
pub const rels = @import("rels.zig");
pub const styles = @import("styles.zig");
pub const numbering = @import("numbering.zig");
pub const mdx = @import("mdx.zig");
pub const xlsx = @import("xlsx.zig");
pub const pdf = if (is_browser) struct {} else @import("pdf.zig");
pub const chunker = @import("chunker.zig");
pub const anthropic = @import("anthropic.zig");
pub const claude_code = if (is_browser) struct {} else @import("claude_code.zig");
pub const md_parser = @import("md_parser.zig");
pub const docx_writer = @import("docx_writer.zig");
pub const zip_writer = @import("zip_writer.zig");
pub const deflate_state = @import("deflate_state.zig");
pub const ffi = @import("ffi.zig");
/// std.heap.wasm_allocator guarded against its shrink leak; for WASM builds.
pub const wasm_heap = @import("wasm_heap.zig");
pub const fra = @import("fra.zig");
pub const word_diff = @import("word_diff.zig");
pub const redline = @import("redline.zig");

// Re-export key types
pub const StyleType = styles.StyleType;

// =============================================================================
// Document Model
// =============================================================================

/// A colour as six upper-case hex digits, "RRGGBB". A value, so a run that
/// carries one owns nothing extra.
pub const Rgb = [6]u8;

/// `s` as an Rgb when it is six hex digits, with or without a leading `#`.
pub fn parseRgb(s: []const u8) ?Rgb {
    const hex = if (s.len > 0 and s[0] == '#') s[1..] else s;
    if (hex.len != 6) return null;
    var out: Rgb = undefined;
    for (hex, 0..) |c, i| {
        if (!std.ascii.isHex(c)) return null;
        out[i] = std.ascii.toUpper(c);
    }
    return out;
}

pub const Revision = enum { inserted, deleted };

pub const Run = struct {
    text: []const u8,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    /// A line through the text (`~~text~~`, `w:strike`).
    strike: bool = false,
    /// Word's highlighter, in yellow (`==text==`, `w:highlight`).
    highlight: bool = false,
    is_code: bool = false, // inline `code` — rendered as monospace
    /// Text colour as a borrowed hex string ("FF0000"), for generators whose
    /// colours are constants. Nothing frees it.
    color: ?[]const u8 = null,
    /// Text colour read from input (a Markdown mark, a .docx run). Wins over
    /// `color` when both are set.
    fg: ?Rgb = null,
    /// Background shading behind the text (`w:shd` fill).
    bg: ?Rgb = null,
    /// Font size in half-points (20 = 10pt); null keeps the style's size.
    half_points: ?u16 = null,
    /// A Word tracked change: the run was inserted or deleted, by the author
    /// and on the date in DocxWriterOptions. Null for ordinary text.
    revision: ?Revision = null,
    hyperlink_url: ?[]const u8 = null,
    image_rel_id: ?[]const u8 = null,
    /// The widest an image run may be drawn, in EMU (914400 to the inch);
    /// null for the page default (6 inches). A signature or a row of photos
    /// side by side sets it smaller.
    image_max_width_emu: ?u64 = null,
};

/// How a paragraph's lines sit between the margins (`w:jc`): flush left,
/// centred, flush right, or justified to both margins.
pub const Alignment = enum {
    left,
    center,
    right,
    justify,

    /// The ST_Jc value Word writes for it (ECMA-376 Part 1, 17.18.44).
    pub fn jcValue(self: Alignment) []const u8 {
        return switch (self) {
            .left => "left",
            .center => "center",
            .right => "right",
            .justify => "both",
        };
    }
};

pub const Paragraph = struct {
    style: StyleType = .normal,
    runs: []Run = &[_]Run{},
    is_list_item: bool = false,
    is_ordered: bool = false, // ordered (1. 2. 3.) vs unordered (- * +)
    numbering_level: u8 = 0,
    /// The item's number in its list when the list is numbered (a read
    /// document's word/numbering.xml says so); null for a bullet, a list of
    /// unknown kind, or a paragraph that is not a list item.
    list_number: ?u32 = null,
    /// What Word prints in front of the item when that is not just its number
    /// and a full stop: "(a)", "2.1", "iv)". Set by the reader, on numbered
    /// list items only. Owned.
    list_label: ?[]const u8 = null,
    /// Keep on the same page as the next paragraph (a heading row, a title).
    keep_next: bool = false,
    /// Space after the paragraph in twentieths of a point; null keeps the style's.
    spacing_after: ?u16 = null,
    /// Overrides the style's alignment; null keeps the style's.
    alignment: ?Alignment = null,
};

pub const TableCell = struct {
    paragraphs: []Paragraph = &[_]Paragraph{},
    col_span: u16 = 1,
    /// Cell background as a hex colour ("FFFF00"), or null for none.
    shading: ?[]const u8 = null,
};

pub const TableRow = struct {
    cells: []TableCell = &[_]TableCell{},
    /// Repeat this row at the top of every page the table runs onto.
    header: bool = false,
    /// Keep the row whole: it moves to the next page rather than splitting.
    cant_split: bool = false,
};

pub const Table = struct {
    rows: []TableRow = &[_]TableRow{},
    /// Column widths in twentieths of a point (dxa). Empty = auto-width.
    col_widths: []const u16 = &[_]u16{},
    /// Relative column widths, used when `col_widths` is empty: the page's
    /// text width is shared out in these proportions ({1, 3} gives the second
    /// column three quarters). Empty = equal columns.
    col_weights: []const u16 = &[_]u16{},
    /// No lines at all: no outer edge and none between cells.
    borderless: bool = false,
    /// Border colour as hex ("BBBBBB"); null for Word's automatic colour.
    border_color: ?[]const u8 = null,
    /// Columns keep the widths given instead of growing to fit their text.
    fixed_layout: bool = false,
    /// Space between a cell's edge and its text, in twentieths of a point;
    /// null keeps Word's default.
    cell_margins: ?CellMargins = null,

    pub const CellMargins = struct { top: u16, left: u16, bottom: u16, right: u16 };
};

pub const Element = union(enum) {
    paragraph: Paragraph,
    table: Table,
};

pub const MediaFile = struct {
    /// Always of the form `media/<basename>` — see `sanitizeMediaName`. Never
    /// contains `..`, a backslash, a NUL, or a leading `/`, so consumers that
    /// join it onto an output directory cannot be walked out of it.
    name: []const u8,
    data: []const u8,
};

/// M5 — caps on the media set carried in a parsed `Document`. Independent of
/// the ZIP reader's byte caps: these bound what the in-memory model (and every
/// FFI consumer that walks it) has to hold.
pub const MAX_MEDIA_FILES: usize = 1024;
pub const MAX_MEDIA_TOTAL_BYTES: usize = 128 * 1024 * 1024;

/// Paragraphs, runs, rows and cells a document may have in all. Each takes
/// only a few bytes in a file that is packed well, and a hundred here.
pub const MAX_NODES: usize = 4 * 1024 * 1024;

/// Bytes a document may take in text that it holds once and shows many times:
/// link targets, list labels, notes.
pub const MAX_REPEATED_BYTES: usize = 256 * 1024 * 1024;

/// M7 — reduce a `word/`-relative ZIP entry path to a safe `media/<basename>`.
///
/// ZIP entry names are attacker-controlled: `word/media/../../../etc/passwd`
/// is a perfectly legal entry name and was previously stored verbatim in
/// `Document.media[].name`, which the images FFI hands back to callers who
/// write those names to disk. Returns null for anything that is not a single
/// safe path component under `media/`.
pub fn sanitizeMediaName(rel_path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rel_path, "media/")) return null;
    const tail = rel_path["media/".len..];

    // Must be exactly one component: no separators of either flavour.
    if (tail.len == 0 or tail.len > 128) return null;
    if (std.mem.indexOfAny(u8, tail, "/\\\x00") != null) return null;
    if (std.mem.eql(u8, tail, ".") or std.mem.eql(u8, tail, "..")) return null;
    for (tail) |c| if (c < 0x20 or c == 0x7f) return null;

    // The slice is already `media/<basename>`; no rewriting needed once the
    // tail is known to be a single clean component.
    return rel_path;
}

/// Final path component of a media key, for matching a relationship `Target`
/// (which the producer writes, e.g. `media/image1.png` or `../media/image1.png`)
/// against a sanitized `MediaFile.name`. Both sides are reduced to a basename
/// so sanitizing one side cannot desynchronize the lookup.
pub fn mediaBasename(name: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| return name[slash + 1 ..];
    return name;
}

/// True when a relationship target and a `MediaFile.name` refer to the same
/// embedded image.
pub fn mediaNameMatches(media_name: []const u8, rel_target: []const u8) bool {
    const a = mediaBasename(media_name);
    const b = mediaBasename(rel_target);
    return a.len > 0 and std.mem.eql(u8, a, b);
}

pub const Document = struct {
    elements: []Element,
    media: []MediaFile,
    allocator: std.mem.Allocator,
    // Owned sub-allocations (freed in deinit)
    relationships: []const rels.Relationship = &[_]rels.Relationship{},
    style_map: []const styles.StyleInfo = &[_]styles.StyleInfo{},
    /// Where in `relationships` each id is; empty when they were not read
    /// from a file.
    rel_index: rels.RelIndex = .empty,

    /// The relationship a link or picture names.
    pub fn findRel(self: *const Document, id: []const u8) ?*const rels.Relationship {
        if (self.rel_index.count() == 0) return rels.findRelById(self.relationships, id);
        return &self.relationships[self.rel_index.get(id) orelse return null];
    }

    pub fn deinit(self: *Document) void {
        self.rel_index.deinit(self.allocator);
        for (self.elements) |elem| freeElement(self.allocator, elem);
        self.allocator.free(self.elements);
        freeMedia(self.allocator, self.media);
        self.allocator.free(self.media);
        freeRels(self.allocator, self.relationships);
        styles.freeStyles(self.allocator, self.style_map);
    }
};

fn freeMedia(allocator: std.mem.Allocator, media: []const MediaFile) void {
    for (media) |m| {
        allocator.free(m.data);
        allocator.free(m.name);
    }
}

fn freeRels(allocator: std.mem.Allocator, relationships: []const rels.Relationship) void {
    for (relationships) |rel| {
        allocator.free(rel.id);
        allocator.free(rel.target);
    }
    if (relationships.len > 0) allocator.free(relationships);
}

fn freeElement(allocator: std.mem.Allocator, elem: Element) void {
    switch (elem) {
        .paragraph => |p| freeParagraph(allocator, p),
        .table => |t| {
            for (t.rows) |row| freeRow(allocator, row);
            allocator.free(t.rows);
            // col_widths and col_weights are heap-allocated by builders
            // that set them (fra.zig, the Markdown parser's layout
            // mode); the DOCX parser leaves both as the empty default.
            // Guard on len so freeing the static empty slice is a no-op.
            if (t.col_widths.len > 0) allocator.free(t.col_widths);
            if (t.col_weights.len > 0) allocator.free(t.col_weights);
        },
    }
}

fn freeRow(allocator: std.mem.Allocator, row: TableRow) void {
    for (row.cells) |cell| freeCell(allocator, cell);
    allocator.free(row.cells);
}

fn freeCell(allocator: std.mem.Allocator, cell: TableCell) void {
    for (cell.paragraphs) |p| freeParagraph(allocator, p);
    allocator.free(cell.paragraphs);
}

fn freeParagraph(allocator: std.mem.Allocator, p: Paragraph) void {
    for (p.runs) |run| freeRun(allocator, run);
    allocator.free(p.runs);
    if (p.list_label) |l| allocator.free(l);
}

fn freeRun(allocator: std.mem.Allocator, run: Run) void {
    if (run.text.len > 0) allocator.free(run.text);
    if (run.hyperlink_url) |url| allocator.free(url);
    if (run.image_rel_id) |rel| allocator.free(rel);
}

// =============================================================================
// Parser State Machine
// =============================================================================

/// The deepest list level WordprocessingML defines (`w:ilvl` 0–8).
const max_list_level: u8 = 8;

/// One numbered list's running count at each level.
const ListCounts = [max_list_level + 1]u32;

/// Tables are at most this many columns wide in Word; a span or offset past
/// it is a mistake or an attack.
const max_table_columns: u16 = 63;

/// What a text box interrupts: the paragraph its shape is anchored in.
const Interrupted = struct {
    runs: std.ArrayListUnmanaged(Run),
    text: std.ArrayListUnmanaged(u8),
    style: StyleType,
    style_info: ?*const styles.StyleInfo,
    is_list: bool,
    num_level: ?u8,
    num_id: ?u32,
    hyperlink_url: ?[]const u8,
    in_drawing: bool,
};

/// A footnote or endnote reference, in document order; the n-th prints [n].
const NoteRef = struct { endnote: bool, id: i64 };

const ParserState = struct {
    allocator: std.mem.Allocator,
    relationships: []const rels.Relationship,
    style_map: []const styles.StyleInfo,

    // Document-level collections
    elements: std.ArrayListUnmanaged(Element),

    // Paragraph state
    in_body: bool = false,
    in_paragraph: bool = false,
    in_run: bool = false,
    in_run_props: bool = false,
    in_para_props: bool = false,
    in_hyperlink: bool = false,
    in_table: bool = false,
    in_table_row: bool = false,
    in_table_cell: bool = false,
    in_drawing: bool = false,
    in_num_props: bool = false,
    /// Inside a `w:t` text element. Only its content is run text: `w:delText`
    /// (tracked deletions), `w:instrText` (field codes) and the whitespace
    /// between elements are not.
    in_text: bool = false,

    // Current paragraph being built
    current_runs: std.ArrayListUnmanaged(Run),
    current_style: StyleType = .normal,
    current_is_list: bool = false,
    current_num_level: ?u8 = null,
    /// The paragraph's style, when styles.xml defines it.
    current_style_info: ?*const styles.StyleInfo = null,

    /// Inside an element whose content is not part of the document as it
    /// reads: a tracked deletion, the old place of moved text, or the
    /// fallback copy of a drawing. Counts nested elements of that name.
    skip_name: []const u8 = "",
    skip_depth: usize = 0,
    /// Text, images and text boxes read so far, and that count at the start of
    /// each open mc:AlternateContent: a fallback is read only when the content
    /// it stands in for gave nothing.
    produced: usize = 0,
    alternates: [16]usize = undefined,
    alternate_depth: usize = 0,

    /// Text boxes: how many are open, what the outermost interrupted, and
    /// their paragraphs, which follow the paragraph that anchors them.
    box_depth: usize = 0,
    interrupted: ?Interrupted = null,
    box_paragraphs: std.ArrayListUnmanaged(Paragraph) = .empty,
    /// Tables inside a table cell or a text box: their cells' paragraphs join
    /// the enclosing cell or box, in reading order.
    flat_tables: usize = 0,

    note_refs: std.ArrayListUnmanaged(NoteRef) = .empty,
    /// The paragraph's `w:numId`; null when its numPr names none.
    current_num_id: ?u32 = null,
    /// The document's numbering definitions (borrowed for the parse).
    numbering: numbering.Numbering = .{},
    /// Each numbered list's running count per level, by numId.
    list_counts: std.AutoHashMapUnmanaged(u32, ListCounts) = .empty,
    /// Where the relationships and styles are, by id.
    rel_index: rels.RelIndex = .empty,
    style_index: styles.StyleIndex = .empty,
    /// How much of MAX_NODES and MAX_REPEATED_BYTES is left.
    nodes_left: usize = MAX_NODES,
    repeated_left: usize = MAX_REPEATED_BYTES,

    // Current run being built
    current_text: std.ArrayListUnmanaged(u8),
    current_bold: bool = false,
    current_italic: bool = false,
    current_underline: bool = false,
    current_strike: bool = false,
    current_highlight: bool = false,
    current_fg: ?Rgb = null,
    current_bg: ?Rgb = null,
    current_hyperlink_url: ?[]const u8 = null,
    current_image_rel: ?[]const u8 = null,

    // Table state
    table_rows: std.ArrayListUnmanaged(TableRow),
    row_cells: std.ArrayListUnmanaged(TableCell),
    cell_paragraphs: std.ArrayListUnmanaged(Paragraph),
    current_col_span: u16 = 1,

    fn init(allocator: std.mem.Allocator, relationships: []const rels.Relationship, style_map: []const styles.StyleInfo) ParserState {
        return .{
            .allocator = allocator,
            .relationships = relationships,
            .style_map = style_map,
            .elements = .empty,
            .current_runs = .empty,
            .current_text = .empty,
            .table_rows = .empty,
            .row_cells = .empty,
            .cell_paragraphs = .empty,
        };
    }

    /// Frees what was read and is not part of a document yet: everything,
    /// when reading ends with an error.
    fn deinit(self: *ParserState) void {
        const a = self.allocator;
        if (self.interrupted) |*held| {
            for (held.runs.items) |run| freeRun(a, run);
            held.runs.deinit(a);
            held.text.deinit(a);
        }
        for (self.elements.items) |elem| freeElement(a, elem);
        self.elements.deinit(a);
        for (self.box_paragraphs.items) |p| freeParagraph(a, p);
        self.box_paragraphs.deinit(a);
        self.note_refs.deinit(a);
        self.list_counts.deinit(a);
        self.rel_index.deinit(a);
        self.style_index.deinit(a);
        self.current_text.deinit(a);
        for (self.current_runs.items) |run| freeRun(a, run);
        self.current_runs.deinit(a);
        for (self.cell_paragraphs.items) |p| freeParagraph(a, p);
        self.cell_paragraphs.deinit(a);
        for (self.row_cells.items) |cell| freeCell(a, cell);
        self.row_cells.deinit(a);
        for (self.table_rows.items) |row| freeRow(a, row);
        self.table_rows.deinit(a);
    }

    fn take(left: *usize, n: usize) error{TooLarge}!void {
        if (n > left.*) return error.TooLarge;
        left.* -= n;
    }

    fn finishRun(self: *ParserState) !void {
        try self.emitRun();
        self.resetRunProps();
    }

    /// Add the text or image read so far as a run in the current formatting,
    /// which stays in force: one w:r can hold text, a picture and more text.
    fn emitRun(self: *ParserState) !void {
        if (self.current_text.items.len == 0 and self.current_image_rel == null) return;
        try take(&self.nodes_left, 1);
        if (self.current_hyperlink_url) |url| try take(&self.repeated_left, url.len);

        var run: Run = .{
            .text = "",
            .bold = self.current_bold,
            .italic = self.current_italic,
            .underline = self.current_underline,
            .strike = self.current_strike,
            .highlight = self.current_highlight,
            .fg = self.current_fg,
            .bg = self.current_bg,
        };
        // Copies: the text goes on, the link and the picture outlive the XML.
        errdefer freeRun(self.allocator, run);
        if (self.current_text.items.len > 0) run.text = try self.allocator.dupe(u8, self.current_text.items);
        if (self.current_hyperlink_url) |url| run.hyperlink_url = try self.allocator.dupe(u8, url);
        if (self.current_image_rel) |rel| run.image_rel_id = try self.allocator.dupe(u8, rel);
        try self.current_runs.append(self.allocator, run);

        self.current_text.items.len = 0;
        // Don't clear hyperlink_url here — it persists across runs within a hyperlink
        self.current_image_rel = null;
    }

    fn resetRunProps(self: *ParserState) void {
        self.current_bold = false;
        self.current_italic = false;
        self.current_underline = false;
        self.current_strike = false;
        self.current_highlight = false;
        self.current_fg = null;
        self.current_bg = null;
    }

    /// The count of a numbered list with the next number at `ilvl`: its start
    /// the first time, one more after that. A deeper level starts again after
    /// it, as Word restarts a sub-list under each new item.
    fn countListItem(self: *ParserState, num_id: u32, ilvl: u8, start: u32) !*const ListCounts {
        const lvl = @min(ilvl, max_list_level);
        const entry = try self.list_counts.getOrPut(self.allocator, num_id);
        const counts = entry.value_ptr;
        if (!entry.found_existing) counts.* = @splat(0);
        counts[lvl] = if (counts[lvl] == 0) start else counts[lvl] +| 1;
        for (counts[lvl + 1 ..]) |*deeper| deeper.* = 0;
        return counts;
    }

    fn finishParagraph(self: *ParserState) !void {
        try self.finishRun();

        // numId 0 switches numbering off (ECMA-376 Part 1, 17.9.18).
        // A paragraph without numbering of its own takes its style's.
        var num_id = self.current_num_id;
        var level: u8 = self.current_num_level orelse 0;
        const from_style = if (num_id == null) (if (self.current_style_info) |info| styles.styleNumbering(self.style_map, info) else null) else null;
        if (from_style) |sn| {
            num_id = sn.num_id;
            level = self.current_num_level orelse sn.level;
        }
        const numbered_off = if (num_id) |id| id == 0 else false;
        var is_list = (self.current_is_list or from_style != null) and !numbered_off;
        var list_number: ?u32 = null;
        var label: ?[]u8 = null;
        errdefer if (label) |l| self.allocator.free(l);
        if (is_list) {
            if (num_id) |id| {
                if (self.numbering.level(id, level)) |lvl| {
                    if (lvl.format == .ordered) {
                        const counts = try self.countListItem(id, level, lvl.start);
                        list_number = counts[@min(level, max_list_level)];
                        label = try self.numbering.label(self.allocator, id, level, counts);
                        if (label) |l| try take(&self.repeated_left, l.len);
                    }
                }
            }
        }
        // An empty paragraph holds no item a reader would see numbered.
        if (from_style != null and self.current_runs.items.len == 0) is_list = false;
        if (isHeading(self.current_style)) {
            // A numbered heading is a heading: its number is part of its text.
            if (list_number != null and self.current_runs.items.len > 0) {
                const text = if (label) |l|
                    try std.fmt.allocPrint(self.allocator, "{s} ", .{l})
                else
                    try std.fmt.allocPrint(self.allocator, "{d}. ", .{list_number.?});
                errdefer self.allocator.free(text);
                try self.current_runs.insert(self.allocator, 0, .{ .text = text });
            }
            is_list = false;
        }
        if (label) |l| {
            var plain_buf: [16]u8 = undefined;
            const plain = try std.fmt.bufPrint(&plain_buf, "{d}.", .{list_number.?});
            if (!is_list or std.mem.eql(u8, l, plain) or std.mem.trim(u8, l, " ").len == 0) {
                self.allocator.free(l);
                label = null;
            }
        }
        if (!is_list) list_number = null;

        try take(&self.nodes_left, 1);
        const para = Paragraph{
            .style = self.current_style,
            .runs = try self.current_runs.toOwnedSlice(self.allocator),
            .is_list_item = is_list,
            .is_ordered = list_number != null,
            .numbering_level = level,
            .list_number = list_number,
            .list_label = label,
        };
        label = null;

        if (self.box_depth > 0) {
            errdefer freeParagraph(self.allocator, para);
            try self.box_paragraphs.append(self.allocator, para);
        } else {
            {
                errdefer freeParagraph(self.allocator, para);
                try self.reserveParagraphs(1 + self.box_paragraphs.items.len);
            }
            self.placeParagraph(para);
            for (self.box_paragraphs.items) |boxed| self.placeParagraph(boxed);
            self.box_paragraphs.clearRetainingCapacity();
        }

        self.current_style = .normal;
        self.current_style_info = null;
        self.current_is_list = false;
        self.current_num_level = null;
        self.current_num_id = null;
    }

    fn reserveParagraphs(self: *ParserState, n: usize) !void {
        if (self.in_table_cell) {
            try self.cell_paragraphs.ensureUnusedCapacity(self.allocator, n);
        } else {
            try self.elements.ensureUnusedCapacity(self.allocator, n);
        }
    }

    fn placeParagraph(self: *ParserState, para: Paragraph) void {
        if (self.in_table_cell) {
            // zig-lens-ignore: ASSUME-CAPACITY reserved by reserveParagraphs
            self.cell_paragraphs.appendAssumeCapacity(para);
        } else {
            // zig-lens-ignore: ASSUME-CAPACITY reserved by reserveParagraphs
            self.elements.appendAssumeCapacity(.{ .paragraph = para });
        }
    }

    /// Set aside the paragraph a text box sits in and read the box's own.
    fn openBox(self: *ParserState) void {
        self.box_depth += 1;
        if (self.box_depth > 1) return;
        self.interrupted = .{
            .runs = self.current_runs,
            .text = self.current_text,
            .style = self.current_style,
            .style_info = self.current_style_info,
            .is_list = self.current_is_list,
            .num_level = self.current_num_level,
            .num_id = self.current_num_id,
            .hyperlink_url = self.current_hyperlink_url,
            .in_drawing = self.in_drawing,
        };
        self.current_runs = .empty;
        self.current_text = .empty;
        self.current_style = .normal;
        self.current_style_info = null;
        self.current_is_list = false;
        self.current_num_level = null;
        self.current_num_id = null;
        self.current_hyperlink_url = null;
        self.in_drawing = false;
        self.in_run = false;
    }

    fn closeBox(self: *ParserState) void {
        if (self.box_depth == 0) return;
        self.box_depth -= 1;
        if (self.box_depth > 0) return;
        const held = self.interrupted orelse return;
        self.interrupted = null;
        for (self.current_runs.items) |run| freeRun(self.allocator, run);
        self.current_runs.deinit(self.allocator);
        self.current_text.deinit(self.allocator);
        self.current_runs = held.runs;
        self.current_text = held.text;
        self.current_style = held.style;
        self.current_style_info = held.style_info;
        self.current_is_list = held.is_list;
        self.current_num_level = held.num_level;
        self.current_num_id = held.num_id;
        self.current_hyperlink_url = held.hyperlink_url;
        self.in_drawing = held.in_drawing;
        self.in_run = true;
        self.produced += 1;
    }

    fn appendChar(self: *ParserState, text: []const u8) !void {
        try self.current_text.appendSlice(self.allocator, text);
        self.produced += 1;
    }

    fn finishCell(self: *ParserState) !void {
        try take(&self.nodes_left, 1);
        try self.row_cells.ensureUnusedCapacity(self.allocator, 1);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        self.row_cells.appendAssumeCapacity(.{
            .paragraphs = try self.cell_paragraphs.toOwnedSlice(self.allocator),
            .col_span = self.current_col_span,
        });
        self.current_col_span = 1;
    }

    fn finishRow(self: *ParserState) !void {
        try take(&self.nodes_left, 1);
        try self.table_rows.ensureUnusedCapacity(self.allocator, 1);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        self.table_rows.appendAssumeCapacity(.{
            .cells = try self.row_cells.toOwnedSlice(self.allocator),
        });
    }

    fn finishTable(self: *ParserState) !void {
        try take(&self.nodes_left, 1);
        try self.elements.ensureUnusedCapacity(self.allocator, 1);
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        self.elements.appendAssumeCapacity(.{
            .table = .{
                .rows = try self.table_rows.toOwnedSlice(self.allocator),
            },
        });
    }

    fn handleElementStart(self: *ParserState, es: xml.Event.ElementStart) !void {
        const name = es.name;

        if (self.skip_depth > 0) {
            if (std.mem.eql(u8, name, self.skip_name)) self.skip_depth += 1;
            return;
        }
        if (skippedElement(name)) |skipped| {
            self.skip_name = skipped;
            self.skip_depth = 1;
            return;
        }

        if (std.mem.eql(u8, name, "body")) {
            self.in_body = true;
        } else if (std.mem.eql(u8, name, "AlternateContent")) {
            if (self.alternate_depth < self.alternates.len) self.alternates[self.alternate_depth] = self.produced;
            self.alternate_depth += 1;
        } else if (std.mem.eql(u8, name, "Fallback")) {
            const depth = self.alternate_depth;
            const stands_in = depth > 0 and depth <= self.alternates.len and self.alternates[depth - 1] == self.produced;
            if (!stands_in) {
                self.skip_name = "Fallback";
                self.skip_depth = 1;
            }
        } else if (std.mem.eql(u8, name, "txbxContent")) {
            self.openBox();
        } else if (std.mem.eql(u8, name, "tbl")) {
            if (self.in_table_cell or self.box_depth > 0) {
                self.flat_tables += 1;
            } else {
                self.in_table = true;
            }
        } else if (self.flat_tables > 0 and (std.mem.eql(u8, name, "tr") or std.mem.eql(u8, name, "tc") or
            std.mem.eql(u8, name, "gridSpan") or std.mem.eql(u8, name, "gridBefore")))
        {
            // The shape of a table inside a cell is not kept, its text is.
        } else if (std.mem.eql(u8, name, "tr")) {
            self.in_table_row = true;
        } else if (std.mem.eql(u8, name, "gridBefore")) {
            // The row starts this many columns in: an empty cell holds them.
            const skipped = std.fmt.parseInt(u16, xml.getAttr(es.attrs, "val") orelse "", 10) catch 0;
            if (self.in_table_row and !self.in_table_cell and skipped > 0) {
                try take(&self.nodes_left, 1);
                try self.row_cells.append(self.allocator, .{ .col_span = @min(skipped, max_table_columns) });
            }
        } else if (std.mem.eql(u8, name, "tc")) {
            self.in_table_cell = true;
            self.current_col_span = 1;
        } else if (std.mem.eql(u8, name, "gridSpan")) {
            // Column span for merged cells
            if (xml.getAttr(es.attrs, "val")) |val| {
                self.current_col_span = std.math.clamp(std.fmt.parseInt(u16, val, 10) catch 1, 1, max_table_columns);
            }
        } else if (std.mem.eql(u8, name, "p")) {
            self.in_paragraph = true;
            self.current_style = .normal;
            self.current_style_info = null;
        } else if (std.mem.eql(u8, name, "pPr")) {
            self.in_para_props = true;
        } else if (self.in_para_props and std.mem.eql(u8, name, "pStyle")) {
            // Paragraph style reference
            if (xml.getAttr(es.attrs, "val")) |style_id| {
                if (self.style_index.get(style_id)) |at| {
                    const info = &self.style_map[at];
                    self.current_style = info.style_type;
                    self.current_style_info = info;
                } else {
                    // Try classifying the ID directly
                    self.current_style = styles.classifyStyleId(style_id);
                }
            }
        } else if (self.in_para_props and std.mem.eql(u8, name, "numPr")) {
            self.in_num_props = true;
            self.current_is_list = true;
        } else if (self.in_num_props and std.mem.eql(u8, name, "ilvl")) {
            if (xml.getAttr(es.attrs, "val")) |val| {
                self.current_num_level = std.fmt.parseInt(u8, val, 10) catch 0;
            }
        } else if (self.in_num_props and std.mem.eql(u8, name, "numId")) {
            if (xml.getAttr(es.attrs, "val")) |val| {
                self.current_num_id = std.fmt.parseInt(u32, val, 10) catch null;
            }
        } else if (std.mem.eql(u8, name, "hyperlink")) {
            self.in_hyperlink = true;
            // Look up relationship for URL
            if (xml.getRelAttr(es.attrs, "id")) |rid| {
                if (self.rel_index.get(rid)) |at| {
                    self.current_hyperlink_url = self.relationships[at].target;
                }
            }
        } else if (std.mem.eql(u8, name, "r")) {
            self.in_run = true;
            self.resetRunProps();
        } else if (self.in_run and std.mem.eql(u8, name, "rPr")) {
            self.in_run_props = true;
        } else if (self.in_run_props and std.mem.eql(u8, name, "b")) {
            self.current_bold = onOffValue(xml.getAttr(es.attrs, "val"));
        } else if (self.in_run_props and std.mem.eql(u8, name, "i")) {
            self.current_italic = onOffValue(xml.getAttr(es.attrs, "val"));
        } else if (self.in_run_props and std.mem.eql(u8, name, "u")) {
            const val = xml.getAttr(es.attrs, "val") orelse "single";
            self.current_underline = !std.mem.eql(u8, val, "none");
        } else if (self.in_run_props and (std.mem.eql(u8, name, "strike") or std.mem.eql(u8, name, "dstrike"))) {
            self.current_strike = onOffValue(xml.getAttr(es.attrs, "val"));
        } else if (self.in_run_props and std.mem.eql(u8, name, "highlight")) {
            const val = xml.getAttr(es.attrs, "val") orelse "none";
            self.current_highlight = !std.mem.eql(u8, val, "none");
        } else if (self.in_run_props and std.mem.eql(u8, name, "color")) {
            // "auto" and theme-only colours parse to null: the reader's default.
            self.current_fg = parseRgb(xml.getAttr(es.attrs, "val") orelse "");
        } else if (self.in_run_props and std.mem.eql(u8, name, "shd")) {
            self.current_bg = parseRgb(xml.getAttr(es.attrs, "fill") orelse "");
        } else if (std.mem.eql(u8, name, "drawing") or std.mem.eql(u8, name, "pict")) {
            self.in_drawing = true;
        } else if (self.in_drawing and std.mem.eql(u8, name, "blip")) {
            // Image reference: r:embed="rId4"
            if (xml.getRelAttr(es.attrs, "embed")) |rid| {
                try self.emitRun(); // the text in front of the picture
                self.current_image_rel = rid;
                try self.emitRun();
                self.produced += 1;
            }
        } else if (self.in_run and std.mem.eql(u8, name, "t")) {
            self.in_text = true;
        } else if (self.in_run and std.mem.eql(u8, name, "tab")) {
            try self.appendChar("\t");
        } else if (self.in_run and std.mem.eql(u8, name, "ptab")) {
            try self.appendChar("\t");
        } else if (self.in_run and (std.mem.eql(u8, name, "br") or std.mem.eql(u8, name, "cr"))) {
            // Line break within a run
            try self.appendChar("\n");
        } else if (self.in_run and std.mem.eql(u8, name, "noBreakHyphen")) {
            try self.appendChar("\u{2011}");
        } else if (self.in_run and std.mem.eql(u8, name, "sym")) {
            var utf8: [4]u8 = undefined;
            try self.appendChar(symbolText(&utf8, xml.getAttr(es.attrs, "font") orelse "", xml.getAttr(es.attrs, "char") orelse ""));
        } else if (self.in_run and (std.mem.eql(u8, name, "footnoteReference") or std.mem.eql(u8, name, "endnoteReference"))) {
            const id = std.fmt.parseInt(i64, xml.getAttr(es.attrs, "id") orelse "", 10) catch return;
            try self.note_refs.append(self.allocator, .{ .endnote = name[0] == 'e', .id = id });
            var mark: [24]u8 = undefined;
            try self.appendChar(try std.fmt.bufPrint(&mark, "[{d}]", .{self.note_refs.items.len}));
        }
    }

    fn handleElementEnd(self: *ParserState, name: []const u8) !void {
        if (self.skip_depth > 0) {
            if (std.mem.eql(u8, name, self.skip_name)) self.skip_depth -= 1;
            return;
        }
        if (std.mem.eql(u8, name, "body")) {
            self.in_body = false;
        } else if (std.mem.eql(u8, name, "AlternateContent")) {
            self.alternate_depth -|= 1;
        } else if (std.mem.eql(u8, name, "txbxContent")) {
            self.closeBox();
        } else if (self.flat_tables > 0 and (std.mem.eql(u8, name, "tr") or std.mem.eql(u8, name, "tc"))) {
            // A row or cell of a table inside a cell.
        } else if (self.flat_tables > 0 and std.mem.eql(u8, name, "tbl")) {
            self.flat_tables -= 1;
        } else if (std.mem.eql(u8, name, "tbl")) {
            try self.finishTable();
            self.in_table = false;
        } else if (std.mem.eql(u8, name, "tr")) {
            try self.finishRow();
            self.in_table_row = false;
        } else if (std.mem.eql(u8, name, "tc")) {
            try self.finishCell();
            self.in_table_cell = false;
        } else if (std.mem.eql(u8, name, "p")) {
            try self.finishParagraph();
            self.in_paragraph = false;
        } else if (std.mem.eql(u8, name, "pPr")) {
            self.in_para_props = false;
        } else if (std.mem.eql(u8, name, "numPr")) {
            self.in_num_props = false;
        } else if (std.mem.eql(u8, name, "hyperlink")) {
            try self.finishRun();
            self.in_hyperlink = false;
            self.current_hyperlink_url = null;
        } else if (std.mem.eql(u8, name, "r")) {
            try self.finishRun();
            self.in_run = false;
        } else if (std.mem.eql(u8, name, "t")) {
            self.in_text = false;
        } else if (std.mem.eql(u8, name, "rPr")) {
            self.in_run_props = false;
        } else if (std.mem.eql(u8, name, "drawing") or std.mem.eql(u8, name, "pict")) {
            self.in_drawing = false;
        }
    }

    fn handleText(self: *ParserState, text: []const u8) !void {
        if (self.skip_depth > 0) return;
        if (self.in_run and self.in_text and !self.in_run_props and !self.in_drawing) {
            try self.appendChar(text);
        }
    }
};

/// Elements whose content is left out: a tracked deletion, and the place a
/// tracked move took text from (it is read where it was moved to).
fn skippedElement(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ "del", "moveFrom" }) |n| if (std.mem.eql(u8, name, n)) return n;
    return null;
}

fn isHeading(style: StyleType) bool {
    return switch (style) {
        .heading1, .heading2, .heading3, .heading4, .heading5, .heading6, .title, .subtitle => true,
        else => false,
    };
}

/// A `w:sym` character as text. Its code is a position in a symbol font
/// (often moved up to U+F000), so the common marks are named here; one that is
/// not known prints U+FFFD, so the reader sees that something stood there.
fn symbolText(buf: *[4]u8, font: []const u8, char: []const u8) []const u8 {
    const code = std.fmt.parseInt(u21, char, 16) catch return "\u{FFFD}";
    const low = if (code >= 0xF000 and code <= 0xF0FF) code - 0xF000 else code;
    if (std.ascii.startsWithIgnoreCase(font, "Wingdings") and font.len == "Wingdings".len) return switch (low) {
        0xFC => "\u{2713}", // check mark
        0xFB => "\u{2717}", // cross
        0xFE => "\u{2611}", // ticked box
        0xFD => "\u{2612}", // crossed box
        0xA8, 0x6F, 0x71, 0x72 => "\u{2610}", // empty box
        0xA7, 0x6E => "\u{25AA}", // small square
        0x6C, 0x9F => "\u{2022}", // disc
        0xE0, 0xF0 => "\u{2192}", // right arrow
        0xDF, 0xEF => "\u{2190}", // left arrow
        0x28, 0x29 => "\u{260E}", // telephone
        0x2A => "\u{2709}", // envelope
        0x4A => "\u{263A}", // smiling face
        else => "\u{FFFD}",
    };
    if (std.ascii.eqlIgnoreCase(font, "Symbol")) return switch (low) {
        0xB7 => "\u{2022}",
        0xB0 => "\u{00B0}",
        0xB1 => "\u{00B1}",
        0xB4 => "\u{00D7}",
        0xB8 => "\u{00F7}",
        0xA3 => "\u{2264}",
        0xB3 => "\u{2265}",
        0xB9 => "\u{2260}",
        0xBB => "\u{2248}",
        0xAE => "\u{2192}",
        0xAC => "\u{2190}",
        0xD6 => "\u{221A}",
        0xE5 => "\u{2211}",
        0x61 => "\u{03B1}",
        0x62 => "\u{03B2}",
        0x6D => "\u{03BC}",
        0x70 => "\u{03C0}",
        0x57 => "\u{03A9}",
        0x44 => "\u{0394}",
        0xD2, 0xE2 => "\u{00AE}",
        0xD3, 0xE3 => "\u{00A9}",
        0xD4, 0xE4 => "\u{2122}",
        else => "\u{FFFD}",
    };
    if (code >= 0xE000 and code <= 0xF8FF) return "\u{FFFD}";
    const n = std.unicode.utf8Encode(code, buf) catch return "\u{FFFD}";
    return buf[0..n];
}

const Note = struct { id: i64, text: []u8 };

fn freeNotes(allocator: std.mem.Allocator, notes: []Note) void {
    for (notes) |n| allocator.free(n.text);
    allocator.free(notes);
}

/// word/footnotes.xml or word/endnotes.xml as plain text per note, its
/// paragraphs joined with a space. The separator lines Word keeps there have
/// no text and are left out.
fn parseNotes(allocator: std.mem.Allocator, data: []const u8) ![]Note {
    var notes: std.ArrayListUnmanaged(Note) = .empty;
    errdefer {
        for (notes.items) |n| allocator.free(n.text);
        notes.deinit(allocator);
    }
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(allocator);
    var id: ?i64 = null;
    var in_text = false;
    var skip: usize = 0;

    var parser = xml.XmlParser.init(data);
    parser.keep_whitespace = true;
    while (parser.next()) |event| switch (event) {
        .element_start => |e| {
            if (skippedElement(e.name) != null) {
                skip += 1;
            } else if (std.mem.eql(u8, e.name, "footnote") or std.mem.eql(u8, e.name, "endnote")) {
                id = std.fmt.parseInt(i64, xml.getAttr(e.attrs, "id") orelse "", 10) catch null;
                text.clearRetainingCapacity();
            } else if (std.mem.eql(u8, e.name, "t")) {
                in_text = true;
            } else if (std.mem.eql(u8, e.name, "tab") or std.mem.eql(u8, e.name, "br") or std.mem.eql(u8, e.name, "p")) {
                if (id != null and skip == 0) try text.append(allocator, ' ');
            } else if (std.mem.eql(u8, e.name, "noBreakHyphen")) {
                if (id != null and skip == 0) try text.appendSlice(allocator, "\u{2011}");
            }
        },
        .element_end => |name| {
            if (skippedElement(name) != null) {
                skip -|= 1;
            } else if (std.mem.eql(u8, name, "t")) {
                in_text = false;
            } else if (std.mem.eql(u8, name, "footnote") or std.mem.eql(u8, name, "endnote")) {
                const trimmed = std.mem.trim(u8, text.items, " ");
                if (id != null and trimmed.len > 0) {
                    const owned = try allocator.dupe(u8, trimmed);
                    errdefer allocator.free(owned);
                    try notes.append(allocator, .{ .id = id.?, .text = owned });
                }
                id = null;
            }
        },
        .text => |t| if (in_text and id != null and skip == 0) try text.appendSlice(allocator, t),
    };
    try parser.finish();
    return notes.toOwnedSlice(allocator);
}

/// Add each note the body refers to after the last element, as a paragraph
/// "[n] text" under the number its reference prints.
fn appendNotes(allocator: std.mem.Allocator, archive: *zip.ZipArchive, state: *ParserState) !void {
    if (state.note_refs.items.len == 0) return;
    var parts: [2][]Note = .{ &.{}, &.{} };
    defer for (parts) |notes| freeNotes(allocator, notes);
    for ([_][]const u8{ "word/footnotes.xml", "word/endnotes.xml" }, &parts) |path, *notes| {
        const data = try readPart(allocator, archive, path) orelse continue;
        defer allocator.free(data);
        notes.* = try parseNotes(allocator, data);
    }
    // Every reference looks its note up by id.
    var by_id: [2]std.AutoHashMapUnmanaged(i64, []const u8) = .{ .empty, .empty };
    defer for (&by_id) |*m| m.deinit(allocator);
    for (parts, &by_id) |notes, *m| for (notes) |n| try m.put(allocator, n.id, n.text);

    for (state.note_refs.items, 1..) |ref, n| {
        const text = by_id[@intFromBool(ref.endnote)].get(ref.id) orelse continue;
        try ParserState.take(&state.nodes_left, 2);
        try ParserState.take(&state.repeated_left, text.len);
        const runs = try allocator.alloc(Run, 1);
        errdefer allocator.free(runs);
        const line = try std.fmt.allocPrint(allocator, "[{d}] {s}", .{ n, text });
        errdefer allocator.free(line);
        runs[0] = .{ .text = line };
        try state.elements.append(allocator, .{ .paragraph = .{ .runs = runs } });
    }
}

const onOffValue = styles.onOffValue;

// Make classifyStyleId accessible from styles module
pub const classifyStyleId = styles.classifyStyleId;

// =============================================================================
// Public API
// =============================================================================

/// An entry's data, owned by `allocator`, which need not be the archive's.
fn extractWith(allocator: std.mem.Allocator, archive: *zip.ZipArchive, entry: *const zip.Entry) ![]u8 {
    const data = try archive.extract(entry);
    const same = archive.allocator.ptr == allocator.ptr and archive.allocator.vtable == allocator.vtable;
    if (same) return data;
    defer archive.allocator.free(data);
    return allocator.dupe(u8, data);
}

/// The part called `path` as UTF-8, or null when the archive has none.
/// Caller frees.
pub fn readPart(allocator: std.mem.Allocator, archive: *zip.ZipArchive, path: []const u8) !?[]u8 {
    const entry = archive.findEntry(path) orelse return null;
    return try xml.toUtf8(allocator, try extractWith(allocator, archive, entry));
}

/// The document in `archive`. One that is damaged, breaks off or passes a
/// limit is an error, never a shorter document; only a picture that cannot be
/// read is left out of `media`, while the text still refers to it.
pub fn parseDocument(allocator: std.mem.Allocator, archive: *zip.ZipArchive) !Document {
    // 1. Parse relationships
    var relationships: []const rels.Relationship = &[_]rels.Relationship{};
    errdefer freeRels(allocator, relationships);
    if (try readPart(allocator, archive, "word/_rels/document.xml.rels")) |rels_xml| {
        defer allocator.free(rels_xml);
        relationships = try rels.parseRelationships(allocator, rels_xml);
    }

    // 2. Parse styles (optional)
    var style_map: []const styles.StyleInfo = &[_]styles.StyleInfo{};
    errdefer styles.freeStyles(allocator, style_map);
    if (try readPart(allocator, archive, "word/styles.xml")) |styles_xml| {
        defer allocator.free(styles_xml);
        style_map = try styles.parseStyles(allocator, styles_xml);
    }

    // 3. Parse numbering (optional): which lists are numbered, and from where.
    var list_numbering: numbering.Numbering = .{};
    defer list_numbering.deinit(allocator);
    if (try readPart(allocator, archive, "word/numbering.xml")) |numbering_xml| {
        defer allocator.free(numbering_xml);
        list_numbering = try numbering.parseNumbering(allocator, numbering_xml);
    }

    // 4. Parse document.xml
    const doc_xml = try readPart(allocator, archive, "word/document.xml") orelse
        return error.InvalidDocx;
    defer allocator.free(doc_xml);

    var state = ParserState.init(allocator, relationships, style_map);
    state.numbering = list_numbering;
    defer state.deinit();
    state.rel_index = try rels.indexRels(allocator, relationships);
    state.style_index = try styles.indexStyles(allocator, style_map);
    var parser = xml.XmlParser.init(doc_xml);
    // A run holding only a space (`<w:t xml:space="preserve"> </w:t>`) is
    // common in Word output; skipping it would glue the words either side.
    parser.keep_whitespace = true;

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }
    try parser.finish();

    try appendNotes(allocator, archive, &state);

    // 5. Extract media files
    var media: std.ArrayListUnmanaged(MediaFile) = .empty;
    errdefer {
        freeMedia(allocator, media.items);
        media.deinit(allocator);
    }
    var media_bytes: usize = 0;
    for (archive.entries) |*entry| {
        if (std.mem.startsWith(u8, entry.filename, "word/media/")) {
            // M5 — bound the media set independently of the ZIP-level caps: a
            // document with tens of thousands of tiny images is cheap to build
            // and expensive to hold in the Document model that FFI consumers
            // then walk.
            if (media.items.len >= MAX_MEDIA_FILES) return error.TooLarge;

            // M7 — the ZIP entry name is attacker-controlled and ends up in the
            // public `Document.media[].name`, which FFI consumers (and the
            // images API) hand back to callers who may write it to disk.
            // Reduce it to a safe basename before it can become a zip-slip.
            const safe_name = sanitizeMediaName(entry.filename["word/".len..]) orelse continue;

            if (entry.uncompressed_size > MAX_MEDIA_TOTAL_BYTES - media_bytes) return error.TooLarge;
            const data = extractWith(allocator, archive, entry) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            errdefer allocator.free(data);
            media_bytes += data.len;
            const name = try allocator.dupe(u8, safe_name);
            errdefer allocator.free(name);
            try media.append(allocator, .{ .name = name, .data = data });
        }
    }

    const media_files = try media.toOwnedSlice(allocator);
    errdefer {
        freeMedia(allocator, media_files);
        allocator.free(media_files);
    }
    const elements = try state.elements.toOwnedSlice(allocator);
    defer state.rel_index = .empty;
    return .{
        .elements = elements,
        .media = media_files,
        .allocator = allocator,
        .relationships = relationships,
        .style_map = style_map,
        .rel_index = state.rel_index,
    };
}

/// Print document structure summary to a buffer
pub fn printDocumentInfo(allocator: std.mem.Allocator, doc: *const Document) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const writer = &aw.writer;

    var para_count: usize = 0;
    var table_count: usize = 0;
    var heading_count: usize = 0;
    var list_count: usize = 0;
    var image_count: usize = 0;

    for (doc.elements) |elem| {
        switch (elem) {
            .paragraph => |p| {
                para_count += 1;
                if (p.style == .heading1 or p.style == .heading2 or p.style == .heading3 or
                    p.style == .heading4 or p.style == .heading5 or p.style == .heading6 or
                    p.style == .title) heading_count += 1;
                if (p.is_list_item) list_count += 1;
                for (p.runs) |run| {
                    if (run.image_rel_id != null) image_count += 1;
                }
            },
            .table => table_count += 1,
        }
    }

    try writer.print("Document Structure:\n", .{});
    try writer.print("  Paragraphs: {d}\n", .{para_count});
    try writer.print("  Headings:   {d}\n", .{heading_count});
    try writer.print("  Tables:     {d}\n", .{table_count});
    try writer.print("  List items: {d}\n", .{list_count});
    try writer.print("  Images:     {d} (refs), {d} (media files)\n", .{ image_count, doc.media.len });

    try writer.print("\nContent outline:\n", .{});
    for (doc.elements) |elem| {
        switch (elem) {
            .paragraph => |p| {
                const prefix: []const u8 = switch (p.style) {
                    .heading1 => "# ",
                    .heading2 => "## ",
                    .heading3 => "### ",
                    .heading4 => "#### ",
                    .heading5 => "##### ",
                    .heading6 => "###### ",
                    .title => "[TITLE] ",
                    .subtitle => "[SUBTITLE] ",
                    .list_paragraph => "  - ",
                    else => if (p.is_list_item) "  - " else "  ",
                };
                if (p.list_number) |n| {
                    try writer.print("  {d}. ", .{n});
                } else {
                    try writer.print("{s}", .{prefix});
                }

                // Print first 80 chars of text
                var text_len: usize = 0;
                for (p.runs) |run| {
                    if (run.image_rel_id != null) {
                        try writer.print("[IMAGE] ", .{});
                        continue;
                    }
                    const remaining = 80 - @min(text_len, @as(usize, 80));
                    if (remaining == 0) break;
                    const show = run.text[0..@min(run.text.len, remaining)];
                    try writer.print("{s}", .{show});
                    text_len += show.len;
                }
                try writer.print("\n", .{});
            },
            .table => |t| {
                try writer.print("  [TABLE: {d} rows", .{t.rows.len});
                if (t.rows.len > 0) {
                    try writer.print(" x {d} cols", .{t.rows[0].cells.len});
                }
                try writer.print("]\n", .{});
            },
        }
    }

    return aw.toOwnedSlice();
}

// =============================================================================
// Tests
// =============================================================================

test {
    _ = xml;
    _ = rels;
    _ = styles;
    _ = numbering;
    _ = @import("deflate_state.zig");
    _ = @import("test_alloc.zig");
    _ = mdx;
    // Previously-dark test files: without an explicit reference here their
    // `test` blocks are never collected by `zig build test` (docx.zig is the
    // test root). Wire in the ZIP reader and FRA generator coverage.
    _ = zip;
    _ = fra;
    // The C ABI is the surface every embedder compiles against — its tests
    // belong in the same run as everything else.
    _ = ffi;
    _ = md_parser;
    _ = word_diff;
    _ = redline;
    _ = xlsx;
    // Tier-1 external anchors (LibreOffice-authored fixture, CPython-verified
    // CRCs/text, PKWARE APPNOTE + ECMA-376 structural constants).
    _ = @import("tier1_anchors.zig");
    _ = @import("attack_tests.zig");
}

test "runs count against the nodes a document may have" {
    var state = ParserState.init(std.testing.allocator, &.{}, &.{});
    defer state.deinit();
    state.nodes_left = 1;
    try state.handleElementStart(.{ .name = "p", .attrs = .{ .raw = "" }, .self_closing = false });
    for ([_]bool{ true, false }) |fits| {
        try state.handleElementStart(.{ .name = "r", .attrs = .{ .raw = "" }, .self_closing = false });
        try state.handleElementStart(.{ .name = "t", .attrs = .{ .raw = "" }, .self_closing = false });
        try state.handleText("a");
        try state.handleElementEnd("t");
        const end = state.handleElementEnd("r");
        if (fits) try end else try std.testing.expectError(error.TooLarge, end);
    }
}

test "parse minimal document XML" {
    // This tests the XML parser + state machine on raw XML (no ZIP needed)
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:p>
        \\      <w:pPr><w:pStyle w:val="Heading1"/></w:pPr>
        \\      <w:r><w:t>Hello World</w:t></w:r>
        \\    </w:p>
        \\    <w:p>
        \\      <w:r><w:rPr><w:b/></w:rPr><w:t>Bold text</w:t></w:r>
        \\      <w:r><w:t> and normal</w:t></w:r>
        \\    </w:p>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    try std.testing.expectEqual(@as(usize, 2), doc.elements.len);

    // First element: Heading1 paragraph
    const h1 = doc.elements[0].paragraph;
    try std.testing.expectEqual(StyleType.heading1, h1.style);
    try std.testing.expectEqual(@as(usize, 1), h1.runs.len);
    try std.testing.expectEqualStrings("Hello World", h1.runs[0].text);

    // Second element: paragraph with bold + normal runs
    const p2 = doc.elements[1].paragraph;
    try std.testing.expectEqual(@as(usize, 2), p2.runs.len);
    try std.testing.expect(p2.runs[0].bold);
    try std.testing.expectEqualStrings("Bold text", p2.runs[0].text);
    try std.testing.expect(!p2.runs[1].bold);
    try std.testing.expectEqualStrings(" and normal", p2.runs[1].text);
}

test "paragraph formatting - italic and underline" {
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:p>
        \\      <w:r><w:rPr><w:i/></w:rPr><w:t>Italic</w:t></w:r>
        \\      <w:r><w:rPr><w:u/></w:rPr><w:t>Underline</w:t></w:r>
        \\    </w:p>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    const para = doc.elements[0].paragraph;
    try std.testing.expectEqual(@as(usize, 2), para.runs.len);
    try std.testing.expect(para.runs[0].italic);
    try std.testing.expect(!para.runs[0].bold);
    try std.testing.expect(para.runs[1].underline);
}

test "table generation with cells and rows" {
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:tbl>
        \\      <w:tr>
        \\        <w:tc>
        \\          <w:p><w:r><w:t>Cell 1</w:t></w:r></w:p>
        \\        </w:tc>
        \\        <w:tc>
        \\          <w:p><w:r><w:t>Cell 2</w:t></w:r></w:p>
        \\        </w:tc>
        \\      </w:tr>
        \\      <w:tr>
        \\        <w:tc>
        \\          <w:p><w:r><w:t>Cell 3</w:t></w:r></w:p>
        \\        </w:tc>
        \\        <w:tc>
        \\          <w:p><w:r><w:t>Cell 4</w:t></w:r></w:p>
        \\        </w:tc>
        \\      </w:tr>
        \\    </w:tbl>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    try std.testing.expectEqual(@as(usize, 1), doc.elements.len);
    const table = doc.elements[0].table;
    try std.testing.expectEqual(@as(usize, 2), table.rows.len);
    try std.testing.expectEqual(@as(usize, 2), table.rows[0].cells.len);
    try std.testing.expectEqualStrings("Cell 1", table.rows[0].cells[0].paragraphs[0].runs[0].text);
    try std.testing.expectEqualStrings("Cell 4", table.rows[1].cells[1].paragraphs[0].runs[0].text);
}

test "list items with numbering level" {
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:p>
        \\      <w:pPr>
        \\        <w:numPr><w:ilvl w:val="0"/></w:numPr>
        \\      </w:pPr>
        \\      <w:r><w:t>Item 1</w:t></w:r>
        \\    </w:p>
        \\    <w:p>
        \\      <w:pPr>
        \\        <w:numPr><w:ilvl w:val="1"/></w:numPr>
        \\      </w:pPr>
        \\      <w:r><w:t>Item 1.1</w:t></w:r>
        \\    </w:p>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    try std.testing.expectEqual(@as(usize, 2), doc.elements.len);
    const p1 = doc.elements[0].paragraph;
    const p2 = doc.elements[1].paragraph;

    try std.testing.expect(p1.is_list_item);
    try std.testing.expectEqual(@as(u8, 0), p1.numbering_level);
    try std.testing.expect(p2.is_list_item);
    try std.testing.expectEqual(@as(u8, 1), p2.numbering_level);
}

test "numId: numbered items count on past a paragraph, restart below, and numId 0 is no list" {
    const allocator = std.testing.allocator;
    const numbering_xml =
        \\<w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:abstractNum w:abstractNumId="0">
        \\    <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/></w:lvl>
        \\    <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="lowerLetter"/></w:lvl>
        \\  </w:abstractNum>
        \\  <w:abstractNum w:abstractNumId="1">
        \\    <w:lvl w:ilvl="0"><w:numFmt w:val="bullet"/></w:lvl>
        \\  </w:abstractNum>
        \\  <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num>
        \\  <w:num w:numId="2"><w:abstractNumId w:val="1"/></w:num>
        \\</w:numbering>
    ;
    const item = struct {
        fn p(comptime num_id: []const u8, comptime ilvl: []const u8, comptime text: []const u8) []const u8 {
            return "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"" ++ ilvl ++ "\"/><w:numId w:val=\"" ++ num_id ++
                "\"/></w:numPr></w:pPr><w:r><w:t>" ++ text ++ "</w:t></w:r></w:p>";
        }
    }.p;
    const doc_xml = comptime "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>" ++
        item("1", "0", "One") ++ item("1", "1", "One a") ++ item("1", "1", "One b") ++
        item("1", "0", "Two") ++ item("1", "1", "Two a") ++
        "<w:p><w:r><w:t>Between</w:t></w:r></w:p>" ++
        item("1", "0", "Three") ++ item("2", "0", "Bullet") ++ item("0", "0", "Numbering off") ++
        "</w:body></w:document>";

    var list_numbering = try numbering.parseNumbering(allocator, numbering_xml);
    defer list_numbering.deinit(allocator);
    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    state.numbering = list_numbering;
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);
    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }
    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    const want = [_]struct { list: bool, number: ?u32 }{
        .{ .list = true, .number = 1 }, // One
        .{ .list = true, .number = 1 }, // One a
        .{ .list = true, .number = 2 }, // One b
        .{ .list = true, .number = 2 }, // Two
        .{ .list = true, .number = 1 }, // Two a: the sub-list restarts under a new item
        .{ .list = false, .number = null }, // Between
        .{ .list = true, .number = 3 }, // Three: the list carries on past the paragraph
        .{ .list = true, .number = null }, // Bullet
        .{ .list = false, .number = null }, // numId 0
    };
    try std.testing.expectEqual(want.len, doc.elements.len);
    for (want, doc.elements) |w, e| {
        try std.testing.expectEqual(w.list, e.paragraph.is_list_item);
        try std.testing.expectEqual(w.number, e.paragraph.list_number);
        try std.testing.expectEqual(w.number != null, e.paragraph.is_ordered);
    }
}

test "text extraction from generated document" {
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:p>
        \\      <w:r><w:t>Hello</w:t></w:r>
        \\      <w:r><w:t> World</w:t></w:r>
        \\    </w:p>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    const para = doc.elements[0].paragraph;
    try std.testing.expectEqual(@as(usize, 2), para.runs.len);
    try std.testing.expectEqualStrings("Hello", para.runs[0].text);
    try std.testing.expectEqualStrings(" World", para.runs[1].text);
}

test "cell colspan parsing" {
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:tbl>
        \\      <w:tr>
        \\        <w:tc>
        \\          <w:tcPr><w:gridSpan w:val="2"/></w:tcPr>
        \\          <w:p><w:r><w:t>Merged Cell</w:t></w:r></w:p>
        \\        </w:tc>
        \\      </w:tr>
        \\    </w:tbl>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    const table = doc.elements[0].table;
    try std.testing.expectEqual(@as(u16, 2), table.rows[0].cells[0].col_span);
}

test "space-only runs are kept; deleted text and field codes are not run text" {
    const allocator = std.testing.allocator;

    const doc_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        \\  <w:body>
        \\    <w:p>
        \\      <w:r><w:t>Dear</w:t></w:r>
        \\      <w:r><w:t xml:space="preserve"> </w:t></w:r>
        \\      <w:r><w:t>Ms</w:t></w:r>
        \\      <w:r><w:tab/><w:t>Mor</w:t></w:r>
        \\      <w:r><w:t>gan</w:t></w:r>
        \\      <w:del><w:r><w:delText>removed</w:delText></w:r></w:del>
        \\      <w:r><w:fldChar w:fldCharType="begin"/></w:r>
        \\      <w:r><w:instrText xml:space="preserve"> PAGE </w:instrText></w:r>
        \\    </w:p>
        \\  </w:body>
        \\</w:document>
    ;

    var state = ParserState.init(allocator, &[_]rels.Relationship{}, &[_]styles.StyleInfo{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);
    parser.keep_whitespace = true;

    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| try state.handleElementStart(es),
            .element_end => |name| try state.handleElementEnd(name),
            .text => |text| try state.handleText(text),
        }
    }

    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = @constCast(&[_]MediaFile{}),
        .allocator = allocator,
    };
    defer doc.deinit();

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (doc.elements[0].paragraph.runs) |r| try joined.appendSlice(allocator, r.text);
    try std.testing.expectEqualStrings("Dear Ms\tMorgan", joined.items);
}

test "strike, highlight, colour and shading are read from a run" {
    const allocator = std.testing.allocator;
    const doc_xml =
        \\<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p>
        \\<w:r><w:rPr><w:strike/><w:color w:val="a00000"/><w:shd w:val="clear" w:color="auto" w:fill="FDDADA"/></w:rPr><w:t>gone</w:t></w:r>
        \\<w:r><w:rPr><w:highlight w:val="yellow"/><w:color w:val="auto"/></w:rPr><w:t>look</w:t></w:r>
        \\<w:r><w:rPr><w:b w:val="false"/><w:strike w:val="0"/><w:dstrike/><w:highlight w:val="none"/></w:rPr><w:t>twice</w:t></w:r>
        \\<w:r><w:t>plain</w:t></w:r>
        \\</w:p></w:body></w:document>
    ;
    var state = ParserState.init(allocator, &.{}, &.{});
    defer state.deinit();
    var parser = xml.XmlParser.init(doc_xml);
    while (parser.next()) |ev| switch (ev) {
        .element_start => |es| try state.handleElementStart(es),
        .element_end => |name| try state.handleElementEnd(name),
        .text => |t| try state.handleText(t),
    };
    const runs = state.elements.items[0].paragraph.runs;
    try std.testing.expectEqual(@as(usize, 4), runs.len);
    try std.testing.expect(runs[0].strike);
    try std.testing.expectEqualStrings("A00000", &runs[0].fg.?);
    try std.testing.expectEqualStrings("FDDADA", &runs[0].bg.?);
    try std.testing.expect(runs[1].highlight and runs[1].fg == null and !runs[1].strike);
    try std.testing.expect(!runs[2].bold and runs[2].strike and !runs[2].highlight);
    try std.testing.expect(!runs[3].strike and !runs[3].highlight and runs[3].fg == null and runs[3].bg == null);
}

/// Parse a w:body fragment with no styles, numbering or relationships and
/// return its Markdown without the frontmatter. Caller frees.
fn bodyToMdx(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var state = ParserState.init(allocator, &.{}, &.{});
    defer state.deinit();
    var parser = xml.XmlParser.init(body);
    parser.keep_whitespace = true;
    while (parser.next()) |event| switch (event) {
        .element_start => |es| try state.handleElementStart(es),
        .element_end => |name| try state.handleElementEnd(name),
        .text => |text| try state.handleText(text),
    };
    var doc = Document{
        .elements = try state.elements.toOwnedSlice(allocator),
        .media = &.{},
        .allocator = allocator,
    };
    defer doc.deinit();
    var out = try mdx.generateMdx(allocator, &doc, .{ .image_mode = .placeholder });
    defer out.deinit();
    const start = std.mem.indexOf(u8, out.mdx, "---\n\n").? + 5;
    return allocator.dupe(u8, std.mem.trim(u8, out.mdx[start..], "\n"));
}

test "alternate content is read once: the fallback only when the choice gave nothing" {
    const cases = [_][2][]const u8{
        .{ "<w:p><w:r><mc:AlternateContent><mc:Choice><w:t>new</w:t></mc:Choice><mc:Fallback><w:t>old</w:t></mc:Fallback></mc:AlternateContent></w:r></w:p>", "new" },
        .{ "<w:p><w:r><mc:AlternateContent><mc:Choice><w:drawing><c:chart/></w:drawing></mc:Choice><mc:Fallback><w:drawing><a:blip r:embed=\"r1\"/></w:drawing></mc:Fallback></mc:AlternateContent></w:r></w:p>", "![Image 1]()" },
        .{ "<w:p><w:del><w:r><w:del/><w:t>x</w:t></w:r></w:del><w:r><w:t>kept</w:t></w:r></w:p>", "kept" },
    };
    for (cases) |c| {
        const got = try bodyToMdx(std.testing.allocator, c[0]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test "formatting stays in force across a picture in the middle of a run" {
    const got = try bodyToMdx(std.testing.allocator, "<w:p><w:r><w:rPr><w:b/></w:rPr><w:t>one</w:t><w:drawing><a:blip r:embed=\"r1\"/></w:drawing><w:t>two</w:t></w:r><w:r><w:t>three</w:t></w:r></w:p>");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("**one**![Image 1]()**two**three", got);
}

test "hostile spans and nesting stay bounded" {
    const a = std.testing.allocator;
    const got = try bodyToMdx(a, "<w:tbl><w:tr><w:trPr><w:gridBefore w:val=\"65535\"/></w:trPr><w:tc><w:tcPr><w:gridSpan w:val=\"65535\"/></w:tcPr><w:p><w:r><w:t>x</w:t></w:r></w:p></w:tc></w:tr></w:tbl>");
    defer a.free(got);
    try std.testing.expectEqual(@as(usize, 2 * max_table_columns + 1), std.mem.count(u8, got[0..std.mem.indexOfScalar(u8, got, '\n').?], "|"));
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(a);
    for (0..300) |_| try deep.appendSlice(a, "<w:tbl><w:tr><w:tc><mc:AlternateContent><w:p><w:r><w:txbxContent>");
    try deep.appendSlice(a, "<w:p><w:r><w:t>core</w:t></w:r></w:p>");
    for (0..300) |_| try deep.appendSlice(a, "</w:txbxContent></w:r></w:p></mc:AlternateContent></w:tc></w:tr></w:tbl>");
    const core = try bodyToMdx(a, deep.items);
    defer a.free(core);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, core, "core"));
}
