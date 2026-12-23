//! Proposal Document Renderer
//!
//! Generates branded proposals (solar installations, heat pumps, batteries, etc.)
//! with auto-layout, mixed section types, and page break management.
//!
//! Section types:
//! - text: Heading + body text with word wrap and bullet support
//! - metrics: Horizontal row of colored callout cards (label + value)
//! - table: Itemized table with header, alternating rows, totals, optional notes
//!
//! Architecture follows contract.zig (auto-layout with checkPageBreak) but
//! with richer section types and Beacon Renewables branding support.
//!
//! Supports property_image_base64 for satellite/solar API imagery.

const std = @import("std");
const warnings = @import("warnings.zig");
const jv = @import("jv.zig");
const document = @import("document.zig");
const invoice = @import("invoice.zig");
const image = @import("image.zig");
const qrcode = @import("qrcode.zig");
const types = @import("types.zig");
const crypto_receipt = @import("crypto_receipt.zig");

// =============================================================================
// Text the standard fonts can draw
// =============================================================================

/// U+2713 CHECK MARK. `drawableText` keeps it (and folds the other tick
/// characters into it); `drawPrepared` strokes it as a vector tick, since
/// WinAnsiEncoding has no tick glyph.
const tick = "\u{2713}";

/// `text` (UTF-8) rewritten so that every code point is one the
/// WinAnsiEncoding standard fonts draw (ContentStream.drawText encodes it),
/// except U+2713, which `drawPrepared` draws as a vector tick. Tick
/// characters become U+2713; common characters outside WinAnsi become their
/// nearest drawable form (arrows "->", "≥" ">=", "₂" "2", "−" "-", "●" "•",
/// typographic spaces " "); any other code point, and any byte that is not
/// valid UTF-8, is dropped, so nothing is ever drawn as "?". Caller frees.
pub fn drawableText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + n > text.len) break;
        const seq = text[i .. i + n];
        i += n;
        const cp = std.unicode.utf8Decode(seq) catch continue;
        const stand_in = substitute(cp);
        if (stand_in.len > 0) {
            try out.appendSlice(allocator, stand_in);
        } else if (cp < 0x80 or winAnsiDraws(seq)) {
            try out.appendSlice(allocator, seq);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// True when the encoder maps this one-code-point sequence to a real glyph.
fn winAnsiDraws(seq: []const u8) bool {
    if (document.invisibleLen(seq, 0) != null) return false;
    var pos: usize = 0;
    return document.utf8ToWinAnsi(seq, &pos) != '?';
}

/// The drawable stand-in for a code point WinAnsiEncoding lacks, or "" when
/// there is none here.
fn substitute(cp: u21) []const u8 {
    return switch (cp) {
        0x2713, 0x2714, 0x2705, 0x2611, 0x1F5F8 => tick,
        0x2717, 0x2718, 0x2715, 0x2716, 0x274C => "\u{00D7}", // ×
        0x2023, 0x2043, 0x2219, 0x25AA, 0x25A0, 0x25CF, 0x25E6, 0x25B8, 0x25BA => "\u{2022}", // •
        0x2192, 0x27A1, 0x2794 => "->",
        0x2190 => "<-",
        0x2194 => "<->",
        0x21D2 => "=>",
        0x2264 => "<=",
        0x2265 => ">=",
        0x2260 => "!=",
        0x2248 => "~",
        0x2212, 0x2010, 0x2011 => "-",
        0x2012 => "\u{2013}", // –
        0x2015 => "\u{2014}", // —
        0x2032, 0x201B => "'",
        0x2033, 0x201F => "\"",
        0x2044 => "/",
        0x2605, 0x2606 => "*",
        0x2103 => "\u{00B0}C",
        0x2109 => "\u{00B0}F",
        0x2116 => "No.",
        0x2070 => "0",
        0x2074 => "4",
        0x2075 => "5",
        0x2076 => "6",
        0x2077 => "7",
        0x2078 => "8",
        0x2079 => "9",
        0x2080 => "0",
        0x2081 => "1",
        0x2082 => "2",
        0x2083 => "3",
        0x2084 => "4",
        0x2085 => "5",
        0x2086 => "6",
        0x2087 => "7",
        0x2088 => "8",
        0x2089 => "9",
        0x2002...0x200A, 0x202F, 0x205F, 0x3000 => " ",
        else => "",
    };
}

/// A check mark stroked into the glyph box [x, x + w] on baseline `y`, sized
/// for `size`-point text.
fn drawTick(content: *document.ContentStream, x: f32, y: f32, w: f32, size: f32, color: document.Color) !void {
    try content.saveState();
    try content.setStrokeColor(color);
    try content.setLineWidth(size * 0.11);
    try content.buffer.appendSlice(content.allocator, "1 J 1 j\n");
    try content.moveTo(x + w * 0.10, y + size * 0.33);
    try content.lineTo(x + w * 0.40, y + size * 0.05);
    try content.lineTo(x + w * 0.95, y + size * 0.68);
    try content.stroke();
    try content.restoreState();
}

/// `text` cut to at most `max` bytes without splitting a UTF-8 sequence.
fn cutUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
    return text[0..n];
}

// =============================================================================
// Data Structures
// =============================================================================

pub const MetricItem = struct {
    label: []const u8 = "",
    value: []const u8 = "",
};

pub const TableItem = struct {
    description: []const u8 = "",
    quantity: f64 = 0,
    unit_price: f64 = 0,
    total: f64 = 0,
};

pub const FooterInfo = struct {
    phone: []const u8 = "",
    email: []const u8 = "",
    website: []const u8 = "",
    dashboard_text: []const u8 = "",
    /// URL encoded into a QR code on the proposal (e.g. dashboard link for this quote)
    dashboard_url: []const u8 = "",
};

pub const SectionType = enum {
    text,
    metrics,
    table,
    chart,
};

/// Chart segment for pie/donut charts in PDF sections
pub const ChartSegment = struct {
    label: []const u8 = "",
    value: f64 = 0,
    color: ?[]const u8 = null, // hex color
};

/// Chart bar for bar charts in PDF sections
pub const ChartBarSeries = struct {
    name: []const u8 = "",
    values: []const f64 = &[_]f64{},
};

/// Embedded chart configuration for proposal sections
pub const ChartSpec = struct {
    chart_type: []const u8 = "pie", // pie, donut, bar, progress
    segments: []const ChartSegment = &[_]ChartSegment{},
    categories: []const []const u8 = &[_][]const u8{},
    series: []const ChartBarSeries = &[_]ChartBarSeries{},
    width: f64 = 500,
    height: f64 = 250,
};

pub const ProposalSection = struct {
    section_type: SectionType = .text,
    heading: []const u8 = "",
    // text fields
    content: []const u8 = "",
    // metrics fields
    metric_items: []const MetricItem = &[_]MetricItem{},
    // table fields
    table_items: []const TableItem = &[_]TableItem{},
    subtotal: f64 = 0,
    tax_rate: f64 = 0,
    total: f64 = 0,
    notes: ?[]const u8 = null,
    // chart fields
    chart_spec: ?ChartSpec = null,
};

/// Fixed drawn labels for the minimalist (clean-quote) template. Every field
/// defaults to the current English string so existing payloads render
/// byte-identically; a `labels` object in the JSON overrides any subset for
/// other languages (e.g. "FACTURA", "Descripción", "IVA"). Defined here
/// because clean_quote.zig shares this data struct and imports this module.
pub const QuoteLabels = struct {
    // Header document-type words, keyed off the reference prefix
    doc_type_quote: []const u8 = "QUOTE", // QTE- / default
    doc_type_invoice: []const u8 = "INVOICE", // INV-
    doc_type_handover: []const u8 = "HANDOVER", // HND-
    doc_type_inspection: []const u8 = "INSPECTION", // INS-
    // Header fallback when company_name is empty
    company_fallback: []const u8 = "COMPANY",
    // Prepared-for / dates block
    prepared_for: []const u8 = "PREPARED FOR",
    date: []const u8 = "DATE",
    valid_until: []const u8 = "VALID UNTIL",
    // Special-cased section label
    whats_included: []const u8 = "WHAT'S INCLUDED",
    // Pricing table
    description: []const u8 = "Description",
    amount: []const u8 = "Amount",
    subtotal: []const u8 = "Subtotal",
    vat_prefix: []const u8 = "VAT", // rendered as "VAT (20%)"
    total: []const u8 = "Total",
    // QR captions, keyed off the reference prefix (dashboard_text overrides)
    scan_to_pay: []const u8 = "Scan to pay", // INV-
    scan_for_details: []const u8 = "Scan for details", // HND-
    scan_for_report: []const u8 = "Scan for report", // INS-
    scan_to_view: []const u8 = "Scan to view", // default
};

/// The clean-quote template's look. `plain` is the hairline-ruled white page;
/// `glass` lays the invoice's Liquid Glass materials over it (glass.zig). The
/// proposal template has its own look and ignores this.
pub const CleanTheme = enum { plain, glass };

pub const ProposalData = struct {
    company_name: []const u8 = "",
    company_address: []const u8 = "",
    company_logo_base64: ?[]const u8 = null,
    /// Fail instead of drawing the document without its logo.
    logo_required: bool = false,
    client_name: []const u8 = "",
    client_address: []const u8 = "",
    reference: []const u8 = "",
    date: []const u8 = "",
    valid_until: []const u8 = "",
    primary_color: []const u8 = "#16a34a",
    secondary_color: []const u8 = "#1e3a2f",
    title_color: []const u8 = "",
    sections: []const ProposalSection = &[_]ProposalSection{},
    footer: FooterInfo = .{},
    /// Base64-encoded property image (e.g. from solar API satellite view)
    property_image_base64: ?[]const u8 = null,
    crypto_payment: ?types.CryptoPaymentBlock = null,
    /// Fixed drawn labels — consumed by the clean-quote template; the
    /// brand-heavy proposal template keeps its own wording.
    labels: QuoteLabels = .{},
    /// Clean-quote look; JSON `"theme": "glass"`, anything else is plain.
    theme: CleanTheme = .plain,
};

// =============================================================================
// Proposal Renderer
// =============================================================================

pub const ProposalRenderer = struct {
    allocator: std.mem.Allocator,
    doc: document.PdfDocument,
    data: ProposalData,

    // Fonts
    font_regular: []const u8 = "F0",
    font_bold: []const u8 = "F1",
    font_oblique: []const u8 = "F2",

    // Layout state
    current_y: f32 = 0,
    page_number: u32 = 1,
    total_pages: u32 = 1,

    // Page dimensions
    margin_left: f32 = 50,
    margin_right: f32 = 50,
    margin_top: f32 = 50,
    margin_bottom: f32 = 65,
    page_width: f32 = document.A4_WIDTH,
    page_height: f32 = document.A4_HEIGHT,
    usable_width: f32 = 0,

    // Decoded images
    logo_decoded: ?[]u8 = null,
    logo_pixels: ?[]u8 = null,
    logo_id: ?[]const u8 = null,
    property_decoded: ?[]u8 = null,
    property_pixels: ?[]u8 = null,
    property_id: ?[]const u8 = null,
    qr_pixels: ?[]u8 = null,
    qr_id: ?[]const u8 = null,
    qr_size: u32 = 0,
    crypto_qr_pixels: ?[]u8 = null,

    // Content pages
    pages: std.ArrayListUnmanaged(document.ContentStream),

    pub fn init(allocator: std.mem.Allocator, data: ProposalData) ProposalRenderer {
        var renderer = ProposalRenderer{
            .allocator = allocator,
            .doc = document.PdfDocument.init(allocator),
            .data = data,
            .pages = .empty,
        };

        renderer.usable_width = renderer.page_width - renderer.margin_left - renderer.margin_right;

        renderer.font_regular = renderer.doc.getFontId(.helvetica);
        renderer.font_bold = renderer.doc.getFontId(.helvetica_bold);
        renderer.font_oblique = renderer.doc.getFontId(.helvetica_oblique);

        renderer.current_y = renderer.page_height - renderer.margin_top;

        return renderer;
    }

    pub fn deinit(self: *ProposalRenderer) void {
        if (self.logo_decoded) |d| self.allocator.free(d);
        if (self.property_decoded) |d| self.allocator.free(d);
        if (self.qr_pixels) |d| self.allocator.free(d);
        if (self.crypto_qr_pixels) |d| self.allocator.free(d);

        for (self.pages.items) |*page| {
            page.deinit();
        }
        self.pages.deinit(self.allocator);
        self.doc.deinit();
    }

    /// The measurable font behind one of the renderer's font ids.
    fn fontOf(self: *const ProposalRenderer, font_id: []const u8) document.Font {
        if (std.mem.eql(u8, font_id, self.font_bold)) return .helvetica_bold;
        if (std.mem.eql(u8, font_id, self.font_oblique)) return .helvetica_oblique;
        return .helvetica;
    }

    /// Draw caller text (UTF-8) at (x, y) through `drawableText`.
    fn drawStr(self: *ProposalRenderer, content: *document.ContentStream, text: []const u8, x: f32, y: f32, font_id: []const u8, size: f32, color: document.Color) !void {
        const t = try drawableText(self.allocator, text);
        defer self.allocator.free(t);
        try self.drawPrepared(content, t, x, y, font_id, size, color);
    }

    /// Draw text already passed through `drawableText`. Each U+2713 is a
    /// vector tick as wide as the measurer counts it, so wrapped and centred
    /// text lines up; text without one is a single text run.
    fn drawPrepared(self: *ProposalRenderer, content: *document.ContentStream, text: []const u8, x: f32, y: f32, font_id: []const u8, size: f32, color: document.Color) !void {
        if (std.mem.indexOf(u8, text, tick) == null) return content.drawText(text, x, y, font_id, size, color);
        const font = self.fontOf(font_id);
        const tick_w = font.measureText(tick, size);
        var cx = x;
        var rest = text;
        while (std.mem.indexOf(u8, rest, tick)) |at| {
            if (at > 0) {
                try content.drawText(rest[0..at], cx, y, font_id, size, color);
                cx += font.measureText(rest[0..at], size);
            }
            try drawTick(content, cx, y, tick_w, size, color);
            cx += tick_w;
            rest = rest[at + tick.len ..];
        }
        if (rest.len > 0) try content.drawText(rest, cx, y, font_id, size, color);
    }

    // ─── Page Management ─────────────────────────────────────────────────

    fn checkPageBreak(self: *ProposalRenderer, content: *document.ContentStream, needed_height: f32) !void {
        if (self.current_y - needed_height < self.margin_bottom) {
            try self.pages.append(self.allocator, content.*);
            content.* = document.ContentStream.init(self.allocator);
            self.page_number += 1;
            self.current_y = self.page_height - self.margin_top;
        }
    }

    // ─── Header (First Page) ─────────────────────────────────────────────

    fn drawFirstPageHeader(self: *ProposalRenderer, content: *document.ContentStream) !void {
        const primary = document.Color.fromHex(self.data.primary_color);
        const secondary = document.Color.fromHex(self.data.secondary_color);

        // Accent bar at top
        try content.drawRect(0, self.page_height - 8, self.page_width, 8, primary, null);

        // Company name
        var name_x: f32 = self.margin_left;
        if (self.logo_id) |lid| {
            try content.drawImage(lid, self.margin_left, self.page_height - 70, 50, 50);
            name_x = self.margin_left + 60;
        }

        try self.drawStr(content, self.data.company_name, name_x, self.page_height - 40, self.font_bold, 18, secondary);

        if (self.data.company_address.len > 0) {
            try self.drawStr(content, self.data.company_address, name_x, self.page_height - 55, self.font_regular, 9, document.Color.fromHex("#666666"));
        }

        // "PROPOSAL" label right-aligned
        const label = "PROPOSAL";
        const label_width = document.Font.helvetica_bold.measureText(label, 20);
        try content.drawText(label, self.page_width - self.margin_right - label_width, self.page_height - 40, self.font_bold, 20, primary);

        self.current_y = self.page_height - 80;

        // Separator line
        try content.drawLine(self.margin_left, self.current_y, self.page_width - self.margin_right, self.current_y, primary, 1.0);
        self.current_y -= 20;

        // Client info block (left) + Reference info (right)
        const info_start_y = self.current_y;

        // Left: Client
        try content.drawText("Prepared for:", self.margin_left, self.current_y, self.font_regular, 9, document.Color.fromHex("#888888"));
        self.current_y -= 14;
        try self.drawStr(content, self.data.client_name, self.margin_left, self.current_y, self.font_bold, 12, document.Color.black);
        self.current_y -= 16;

        if (self.data.client_address.len > 0) {
            var lines = std.mem.splitScalar(u8, self.data.client_address, '\n');
            while (lines.next()) |line| {
                try self.drawStr(content, line, self.margin_left, self.current_y, self.font_regular, 10, document.Color.black);
                self.current_y -= 14;
            }
        }

        // Right: Reference info boxes
        const right_x = self.page_width - self.margin_right - 160;
        var right_y = info_start_y;

        if (self.data.reference.len > 0) {
            try content.drawText("Reference:", right_x, right_y, self.font_regular, 9, document.Color.fromHex("#888888"));
            right_y -= 14;
            try self.drawStr(content, self.data.reference, right_x, right_y, self.font_bold, 10, document.Color.black);
            right_y -= 18;
        }

        if (self.data.date.len > 0) {
            try content.drawText("Date:", right_x, right_y, self.font_regular, 9, document.Color.fromHex("#888888"));
            right_y -= 14;
            try self.drawStr(content, self.data.date, right_x, right_y, self.font_regular, 10, document.Color.black);
            right_y -= 18;
        }

        if (self.data.valid_until.len > 0) {
            try content.drawText("Valid until:", right_x, right_y, self.font_regular, 9, document.Color.fromHex("#888888"));
            right_y -= 14;
            try self.drawStr(content, self.data.valid_until, right_x, right_y, self.font_regular, 10, document.Color.black);
        }

        // Take the lower of the two columns
        self.current_y = @min(self.current_y, right_y) - 20;

        // Property image (satellite/solar API view) — if provided
        if (self.property_id) |pid| {
            try self.checkPageBreak(content, 180);
            // Centered, with a light border
            const img_width: f32 = 280;
            const img_height: f32 = 160;
            const img_x = self.margin_left + (self.usable_width - img_width) / 2;
            const img_y = self.current_y - img_height;

            // Light gray border around image
            try content.drawRect(img_x - 2, img_y - 2, img_width + 4, img_height + 4, null, document.Color.fromHex("#cccccc"));
            try content.drawImage(pid, img_x, img_y, img_width, img_height);

            // Caption below image
            const caption = "Your property - satellite view";
            const caption_font = document.Font.helvetica_oblique;
            const caption_w = caption_font.measureText(caption, 8);
            try content.drawText(caption, img_x + (img_width - caption_w) / 2, img_y - 12, self.font_oblique, 8, document.Color.fromHex("#888888"));

            self.current_y = img_y - 25;
        } else {
            self.current_y -= 5;
        }
    }

    // ─── Text Section ────────────────────────────────────────────────────

    fn drawTextSection(self: *ProposalRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        const primary = document.Color.fromHex(self.data.primary_color);
        const font = document.Font.helvetica;

        // Heading
        if (section.heading.len > 0) {
            try self.checkPageBreak(content, 30);
            try self.drawStr(content, section.heading, self.margin_left, self.current_y, self.font_bold, 14, primary);
            self.current_y -= 21;
        }

        // Content with word wrap and bullets: a paragraph opening "- " or
        // "• " is a bullet item, one opening with a tick a checklist item.
        if (section.content.len > 0) {
            const prepared = try drawableText(self.allocator, section.content);
            defer self.allocator.free(prepared);

            var paragraphs = std.mem.splitScalar(u8, prepared, '\n');
            while (paragraphs.next()) |paragraph| {
                if (paragraph.len == 0) {
                    self.current_y -= 5;
                    continue;
                }

                const marker: ?[]const u8 = for ([_][]const u8{ "- ", "\u{2022} ", tick ++ " " }) |m| {
                    if (paragraph.len > m.len and std.mem.startsWith(u8, paragraph, m)) break m;
                } else null;
                const text_content = if (marker) |m| paragraph[m.len..] else paragraph;
                const indent: f32 = if (marker != null) 15 else 0;

                var wrapped = try document.wrapText(self.allocator, text_content, font, 10.5, self.usable_width - indent);
                defer wrapped.deinit();

                for (wrapped.lines, 0..) |line, line_idx| {
                    try self.checkPageBreak(content, 15);

                    if (marker) |m| {
                        if (line_idx == 0) {
                            const glyph = if (std.mem.eql(u8, m, tick ++ " ")) tick else "\u{2022}";
                            try self.drawPrepared(content, glyph, self.margin_left, self.current_y, self.font_regular, 10, document.Color.black);
                        }
                    }

                    try self.drawPrepared(content, line, self.margin_left + indent, self.current_y, self.font_regular, 10.5, document.Color.black);
                    self.current_y -= 15;
                }
            }

            self.current_y -= 10;
        }
    }

    // ─── Metrics Section (Callout Cards) ─────────────────────────────────

    fn drawMetricsSection(self: *ProposalRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        const primary = document.Color.fromHex(self.data.primary_color);
        const n = section.metric_items.len;
        if (n == 0) return;

        // Heading
        if (section.heading.len > 0) {
            try self.checkPageBreak(content, 110);
            try self.drawStr(content, section.heading, self.margin_left, self.current_y, self.font_bold, 14, primary);
            self.current_y -= 22;
        } else {
            try self.checkPageBreak(content, 90);
        }

        // Card layout
        const gap: f32 = 10;
        const n_f: f32 = @floatFromInt(n);
        const card_width = (self.usable_width - gap * (n_f - 1)) / n_f;
        const card_height: f32 = 75;

        var card_x = self.margin_left;
        const card_y = self.current_y - card_height;

        for (section.metric_items, 0..) |item, i| {
            // Shade: darken progressively for visual distinction
            const shade: f32 = 1.0 - @as(f32, @floatFromInt(i)) * 0.08;
            const card_color = document.Color{
                .r = primary.r * shade,
                .g = primary.g * shade,
                .b = primary.b * shade,
            };

            // Draw rounded rect card
            try content.drawRoundedRect(card_x, card_y, card_width, card_height, 6, card_color);

            // Label (small, near top of card)
            try self.drawStr(content, item.label, card_x + 12, card_y + card_height - 22, self.font_regular, 9, document.Color.white);

            // Value (large, lower in card) — auto-scale if text is too wide
            const max_text_width = card_width - 24;
            const value_font = document.Font.helvetica_bold;
            var value_size: f32 = 20;
            const value = try drawableText(self.allocator, item.value);
            defer self.allocator.free(value);
            // Scale down if needed to fit the card
            while (value_size > 12) {
                const w = value_font.measureText(value, value_size);
                if (w <= max_text_width) break;
                value_size -= 1;
            }
            try self.drawPrepared(content, value, card_x + 12, card_y + 16, self.font_bold, value_size, document.Color.white);

            card_x += card_width + gap;
        }

        self.current_y = card_y - 16;
    }

    // ─── Table Section ───────────────────────────────────────────────────

    fn drawTableSection(self: *ProposalRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        const primary = document.Color.fromHex(self.data.primary_color);
        const secondary = document.Color.fromHex(self.data.secondary_color);

        const row_height: f32 = 24;

        // Estimate FULL table height so we don't split it across pages
        const heading_h: f32 = if (section.heading.len > 0) 21 else 0;
        const header_row_h = row_height;
        const data_rows_h = @as(f32, @floatFromInt(section.table_items.len)) * row_height;
        const totals_h: f32 = 12 + // separator
            (if (section.subtotal > 0) @as(f32, 20) else 0) +
            (if (section.tax_rate > 0) @as(f32, 20) else 0) +
            (if (section.total > 0) @as(f32, 34) else 0) +
            (if (section.notes != null) @as(f32, 16) else 0);
        const full_table_h = heading_h + header_row_h + data_rows_h + totals_h + 20;

        // If the whole table fits on the current page, keep it together.
        // If it doesn't fit on a fresh page either (very large table), just
        // start it here and let individual rows break normally.
        const space_left = self.current_y - self.margin_bottom;
        const fresh_page_space = self.page_height - self.margin_top - self.margin_bottom;
        if (full_table_h <= fresh_page_space and full_table_h > space_left) {
            // Table fits on a page but not THIS page — force page break
            try self.checkPageBreak(content, fresh_page_space + 1);
        }

        // Heading
        if (section.heading.len > 0) {
            try self.checkPageBreak(content, 60);
            try self.drawStr(content, section.heading, self.margin_left, self.current_y, self.font_bold, 14, primary);
            self.current_y -= 21;
        } else {
            try self.checkPageBreak(content, 40);
        }

        // Column layout: Description (flex) | Qty | Unit Price | Total
        const col_qty_w: f32 = 50;
        const col_price_w: f32 = 85;
        const col_total_w: f32 = 85;
        const col_desc_w = self.usable_width - col_qty_w - col_price_w - col_total_w;
        const padding: f32 = 8;

        const col_desc_x = self.margin_left;
        const col_qty_x = col_desc_x + col_desc_w;
        const col_price_x = col_qty_x + col_qty_w;
        const col_total_x = col_price_x + col_price_w;

        // Header row
        try content.drawRect(self.margin_left, self.current_y - row_height, self.usable_width, row_height, secondary, null);
        const header_text_y = self.current_y - row_height + 7;
        try content.drawText("Description", col_desc_x + padding, header_text_y, self.font_bold, 9, document.Color.white);
        try content.drawText("Qty", col_qty_x + padding, header_text_y, self.font_bold, 9, document.Color.white);
        try content.drawText("Unit Price", col_price_x + padding, header_text_y, self.font_bold, 9, document.Color.white);
        try content.drawText("Total", col_total_x + padding, header_text_y, self.font_bold, 9, document.Color.white);
        self.current_y -= row_height;

        // Data rows
        const alt_bg = document.Color.fromHex("#f5f5f5");
        for (section.table_items, 0..) |item, i| {
            try self.checkPageBreak(content, row_height);

            if (i % 2 == 0) {
                try content.drawRect(self.margin_left, self.current_y - row_height, self.usable_width, row_height, alt_bg, null);
            }

            const text_y = self.current_y - row_height + 7;

            // Description, cut to 50 bytes on a character boundary
            const desc = try drawableText(self.allocator, item.description);
            defer self.allocator.free(desc);
            try self.drawPrepared(content, cutUtf8(desc, 50), col_desc_x + padding, text_y, self.font_regular, 9, document.Color.black);

            // Quantity
            var qty_buf: [32]u8 = undefined;
            const qty_str = invoice.fmtQty(&qty_buf, item.quantity);
            try content.drawText(qty_str, col_qty_x + padding, text_y, self.font_regular, 9, document.Color.black);

            var price_buf: [32]u8 = undefined;
            const price_str = formatCurrency(&price_buf, item.unit_price);
            try content.drawText(price_str, col_price_x + padding, text_y, self.font_regular, 9, document.Color.black);

            var total_buf: [32]u8 = undefined;
            const total_str = formatCurrency(&total_buf, item.total);
            try content.drawText(total_str, col_total_x + padding, text_y, self.font_regular, 9, document.Color.black);

            self.current_y -= row_height;
        }

        // Separator line below table rows
        try content.drawLine(self.margin_left, self.current_y, self.page_width - self.margin_right, self.current_y, document.Color.fromHex("#cccccc"), 0.5);
        self.current_y -= 12;

        // Totals block (right-aligned) — with proper spacing
        const totals_x = col_price_x;
        const totals_val_x = col_total_x + padding;

        // Subtotal
        if (section.subtotal > 0) {
            try self.checkPageBreak(content, 20);
            try content.drawText("Subtotal:", totals_x, self.current_y, self.font_regular, 10, document.Color.black);
            var sub_buf: [32]u8 = undefined;
            const sub_str = formatCurrency(&sub_buf, section.subtotal);
            try content.drawText(sub_str, totals_val_x, self.current_y, self.font_regular, 10, document.Color.black);
            self.current_y -= 20;
        }

        // Tax
        if (section.tax_rate > 0) {
            try self.checkPageBreak(content, 20);
            var tax_label_buf: [48]u8 = undefined;
            var pct_buf: [32]u8 = undefined;
            const tax_label = std.fmt.bufPrint(&tax_label_buf, "VAT ({s}%):", .{invoice.fmtQty(&pct_buf, section.tax_rate * 100)}) catch return error.TextTooLong;
            try content.drawText(tax_label, totals_x, self.current_y, self.font_regular, 10, document.Color.black);
            var tax_buf: [32]u8 = undefined;
            const tax_amount = section.subtotal * section.tax_rate;
            const tax_str = formatCurrency(&tax_buf, tax_amount);
            try content.drawText(tax_str, totals_val_x, self.current_y, self.font_regular, 10, document.Color.black);
            self.current_y -= 20;
        }

        // Total line with separator
        if (section.total > 0) {
            try self.checkPageBreak(content, 30);
            try content.drawLine(totals_x, self.current_y + 2, self.page_width - self.margin_right, self.current_y + 2, document.Color.black, 0.5);
            self.current_y -= 12;
            // Shift total label and value slightly left to align £ with column above
            try content.drawText("Total:", totals_x - 3, self.current_y, self.font_bold, 12, document.Color.black);
            var tot_buf: [32]u8 = undefined;
            const tot_str = formatCurrency(&tot_buf, section.total);
            try content.drawText(tot_str, totals_val_x - 3, self.current_y, self.font_bold, 12, primary);
            self.current_y -= 22;
        }

        // Notes (optional, small gray italic text below totals)
        if (section.notes) |notes| {
            if (notes.len > 0) {
                try self.checkPageBreak(content, 16);
                self.current_y -= 2;
                try self.drawStr(content, notes, self.margin_left, self.current_y, self.font_oblique, 8, document.Color.fromHex("#888888"));
                self.current_y -= 14;
            }
        }

        self.current_y -= 10;
    }

    // ─── Chart Section ──────────────────────────────────────────────────

    /// Default palette for charts (matching zig_charts) — RGB values to avoid comptime branch limit
    const chart_palette = [_]document.Color{
        .{ .r = 0.231, .g = 0.510, .b = 0.965 }, // #3B82F6 blue
        .{ .r = 0.937, .g = 0.267, .b = 0.267 }, // #EF4444 red
        .{ .r = 0.063, .g = 0.725, .b = 0.506 }, // #10B981 green
        .{ .r = 0.961, .g = 0.620, .b = 0.043 }, // #F59E0B amber
        .{ .r = 0.545, .g = 0.361, .b = 0.965 }, // #8B5CF6 violet
        .{ .r = 0.925, .g = 0.286, .b = 0.600 }, // #EC4899 pink
        .{ .r = 0.024, .g = 0.714, .b = 0.831 }, // #06B6D4 cyan
        .{ .r = 0.976, .g = 0.451, .b = 0.086 }, // #F97316 orange
    };

    fn drawChartSection(self: *ProposalRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        const primary = document.Color.fromHex(self.data.primary_color);
        const spec = section.chart_spec orelse return;

        // Estimate full section height so heading + chart stay together
        const heading_h: f32 = if (section.heading.len > 0) 21 else 0;
        const chart_type = spec.chart_type;
        const pie_legend_h: f32 = @as(f32, @floatFromInt(spec.segments.len)) * 16 + 10;
        const chart_body_h: f32 = if (std.mem.eql(u8, chart_type, "pie") or std.mem.eql(u8, chart_type, "donut"))
            80 * 2 + pie_legend_h + 30 // radius*2 + legend + margins
        else if (std.mem.eql(u8, chart_type, "bar"))
            @as(f32, @floatCast(spec.height)) + 80 // extra room for negative bars + legend
        else if (std.mem.eql(u8, chart_type, "progress"))
            @as(f32, @floatFromInt(spec.segments.len)) * 22 + 30
        else
            200;
        const full_section_h = heading_h + chart_body_h;

        // Keep heading + chart together: if it fits on a fresh page but not
        // this one, force a page break before drawing anything.
        const space_left = self.current_y - self.margin_bottom;
        const fresh_page_space = self.page_height - self.margin_top - self.margin_bottom;
        if (full_section_h <= fresh_page_space and full_section_h > space_left) {
            try self.checkPageBreak(content, fresh_page_space + 1);
        }

        // Heading
        if (section.heading.len > 0) {
            try self.checkPageBreak(content, 40);
            try self.drawStr(content, section.heading, self.margin_left, self.current_y, self.font_bold, 14, primary);
            self.current_y -= 21;
        }

        if (std.mem.eql(u8, chart_type, "pie") or std.mem.eql(u8, chart_type, "donut")) {
            try self.drawPieChart(content, spec);
        } else if (std.mem.eql(u8, chart_type, "bar")) {
            try self.drawBarChart(content, spec);
        } else if (std.mem.eql(u8, chart_type, "progress")) {
            try self.drawProgressChart(content, spec);
        }

        self.current_y -= 10;
    }

    fn drawPieChart(self: *ProposalRenderer, content: *document.ContentStream, spec: ChartSpec) !void {
        const segments = spec.segments;
        if (segments.len == 0) return;

        // Calculate total
        var total: f64 = 0;
        for (segments) |seg| total += seg.value;
        if (total == 0) return;

        const radius: f32 = 80;
        const legend_h: f32 = @as(f32, @floatFromInt(segments.len)) * 16 + 10;
        const chart_h: f32 = radius * 2 + legend_h + 20;
        try self.checkPageBreak(content, chart_h);

        // Pie dimensions — center offset down by radius so pie sits below current_y
        const is_donut = std.mem.eql(u8, spec.chart_type, "donut");
        const cx = self.margin_left + 130;
        const cy = self.current_y - radius - 10;
        const inner_r: f32 = if (is_donut) radius * 0.5 else 0;
        _ = inner_r; // TODO: donut path

        // Draw pie segments
        var current_angle: f32 = -std.math.pi / 2.0; // Start from top
        for (segments, 0..) |seg, i| {
            const sweep: f32 = @floatCast((seg.value / total) * 2.0 * std.math.pi);
            const color = if (seg.color) |hex| document.Color.fromHex(hex) else chart_palette[i % chart_palette.len];

            // Draw pie segment using line approximation
            try content.setFillColor(color);
            try content.moveTo(cx, cy);

            const steps: u32 = 24;
            const step_angle = sweep / @as(f32, @floatFromInt(steps));
            var angle = current_angle;
            const sx = cx + @cos(angle) * radius;
            const sy = cy + @sin(angle) * radius;
            try content.lineTo(sx, sy);

            var s: u32 = 0;
            while (s <= steps) : (s += 1) {
                angle += step_angle;
                try content.lineTo(cx + @cos(angle) * radius, cy + @sin(angle) * radius);
            }

            try content.closePath();
            try content.fill();

            current_angle += sweep;
        }

        // White segment borders
        current_angle = -std.math.pi / 2.0;
        try content.setStrokeColor(.{ .r = 1, .g = 1, .b = 1 });
        try content.setLineWidth(1.5);
        for (segments) |seg| {
            const sweep: f32 = @floatCast((seg.value / total) * 2.0 * std.math.pi);
            try content.moveTo(cx, cy);
            try content.lineTo(cx + @cos(current_angle) * radius, cy + @sin(current_angle) * radius);
            try content.stroke();
            current_angle += sweep;
        }

        // Legend table (right side of pie, vertically centered)
        const legend_x = cx + radius + 30;
        const legend_total_h = @as(f32, @floatFromInt(segments.len)) * 16;
        var legend_y = cy + legend_total_h / 2 - 8; // Center legend vertically with pie
        const gray = document.Color{ .r = 0.25, .g = 0.25, .b = 0.25 };

        for (segments, 0..) |seg, i| {
            const color = if (seg.color) |hex| document.Color.fromHex(hex) else chart_palette[i % chart_palette.len];
            const pct: f32 = @floatCast((seg.value / total) * 100.0);

            // Color dot
            try content.drawRect(legend_x, legend_y - 7, 8, 8, color, null);

            // Label + percentage
            var label_buf: [128]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "{s}  {d:.1}%", .{ seg.label, pct }) catch seg.label;
            try self.drawStr(content, label, legend_x + 14, legend_y, self.font_regular, 9, gray);

            legend_y -= 16;
        }

        // Advance Y past the pie + legend
        self.current_y = cy - radius - 20;
    }

    fn drawBarChart(self: *ProposalRenderer, content: *document.ContentStream, spec: ChartSpec) !void {
        const categories = spec.categories;
        const series_list = spec.series;
        if (categories.len == 0 or series_list.len == 0) return;

        const chart_h: f32 = @floatCast(spec.height);

        // Find max and min values across all series
        var max_val: f64 = 0;
        var min_val: f64 = 0;
        for (series_list) |s| {
            for (s.values) |v| {
                if (v > max_val) max_val = v;
                if (v < min_val) min_val = v;
            }
        }
        if (max_val == 0) max_val = 1;
        const has_negative = min_val < 0;
        const range = max_val - min_val;

        // Allocate vertical space: positive bars above baseline, negative below
        // Baseline position is proportional to how much of the range is positive
        const pos_ratio: f32 = @floatCast(max_val / range);
        const neg_ratio: f32 = @floatCast(@abs(min_val) / range);
        const draw_h = chart_h - 50; // Space for bars (excluding labels/legend)
        const pos_h = if (has_negative) draw_h * pos_ratio else draw_h;
        const neg_h = if (has_negative) draw_h * neg_ratio else 0;

        // Extra space needed for negative bars + labels below
        const extra_neg_space: f32 = if (has_negative) neg_h + 10 else 0;
        try self.checkPageBreak(content, chart_h + extra_neg_space + 50);

        const chart_left = self.margin_left + 40;
        const chart_right = self.page_width - self.margin_right;
        const chart_w = chart_right - chart_left;
        const chart_top = self.current_y - 5;

        // Baseline Y: sits below the positive bar area
        const baseline_y = chart_top - pos_h - 5;

        // Draw bars
        const num_cats: f32 = @floatFromInt(categories.len);
        const num_series: f32 = @floatFromInt(series_list.len);
        const group_w = chart_w / num_cats;
        const bar_w = (group_w * 0.7) / num_series;
        const gap = group_w * 0.15;

        const gray = document.Color{ .r = 0.25, .g = 0.25, .b = 0.25 };
        const light_gray = document.Color{ .r = 0.85, .g = 0.85, .b = 0.85 };

        // Baseline
        try content.drawLine(chart_left, baseline_y, chart_right, baseline_y, light_gray, if (has_negative) @as(f32, 1.0) else 0.5);

        for (categories, 0..) |cat, ci| {
            const cat_x = chart_left + @as(f32, @floatFromInt(ci)) * group_w;

            // Category label — below negative bars (or below baseline if no negatives)
            const label_y = baseline_y - neg_h - 14;
            try self.drawStr(content, cat, cat_x + group_w / 2 - 10, label_y, self.font_regular, 8, gray);

            for (series_list, 0..) |s, si| {
                if (ci >= s.values.len) continue;
                const val = s.values[ci];
                const color = chart_palette[si % chart_palette.len];
                const bx = cat_x + gap + @as(f32, @floatFromInt(si)) * bar_w;

                if (val > 0) {
                    const bar_h: f32 = @floatCast((val / max_val) * pos_h);
                    try content.drawRect(bx, baseline_y, bar_w - 1, bar_h, color, null);
                } else if (val < 0) {
                    const bar_h: f32 = @floatCast((@abs(val) / @abs(min_val)) * neg_h);
                    try content.drawRect(bx, baseline_y - bar_h, bar_w - 1, bar_h, color, null);
                }
            }
        }

        // Legend below everything
        var lx = chart_left;
        const ly = baseline_y - neg_h - 30;
        for (series_list, 0..) |s, si| {
            const color = chart_palette[si % chart_palette.len];
            try content.drawRect(lx, ly - 7, 8, 8, color, null);
            try self.drawStr(content, s.name, lx + 14, ly, self.font_regular, 9, gray);
            lx += 100;
        }

        self.current_y = ly - 20;
    }

    fn drawProgressChart(self: *ProposalRenderer, content: *document.ContentStream, spec: ChartSpec) !void {
        const segments = spec.segments;
        if (segments.len == 0) return;

        try self.checkPageBreak(content, @as(f32, @floatFromInt(segments.len)) * 24 + 20);

        const bar_left = self.margin_left + 120;
        const bar_right = self.page_width - self.margin_right - 40;
        const bar_w = bar_right - bar_left;
        const gray = document.Color{ .r = 0.25, .g = 0.25, .b = 0.25 };
        const bg = document.Color{ .r = 0.93, .g = 0.93, .b = 0.93 };

        for (segments, 0..) |seg, i| {
            const y = self.current_y - @as(f32, @floatFromInt(i)) * 22;
            const pct: f32 = @floatCast(@min(seg.value / 100.0, 1.0));
            const color = if (seg.color) |hex| document.Color.fromHex(hex) else chart_palette[i % chart_palette.len];

            // Label
            try self.drawStr(content, seg.label, self.margin_left, y, self.font_regular, 9, gray);

            // Background bar
            try content.drawRect(bar_left, y - 8, bar_w, 12, bg, null);

            // Filled bar
            if (pct > 0) {
                try content.drawRect(bar_left, y - 8, bar_w * pct, 12, color, null);
            }

            // Percentage text
            var pct_buf: [16]u8 = undefined;
            const pct_str = std.fmt.bufPrint(&pct_buf, "{d:.0}%", .{seg.value}) catch return error.TextTooLong;
            try content.drawText(pct_str, bar_right + 6, y, self.font_regular, 9, gray);
        }

        self.current_y -= @as(f32, @floatFromInt(segments.len)) * 22 + 10;
    }

    // ─── Footer ──────────────────────────────────────────────────────────

    fn drawFooter(self: *ProposalRenderer, content: *document.ContentStream) !void {
        const primary = document.Color.fromHex(self.data.primary_color);
        const footer = self.data.footer;

        // Colored bar at bottom
        try content.drawRect(0, 0, self.page_width, 30, primary, null);

        // Footer text centered in bar
        var buf: [256]u8 = undefined;
        const footer_text = std.fmt.bufPrint(&buf, "{s}  |  {s}  |  {s}", .{
            footer.phone,
            footer.email,
            footer.website,
        }) catch return error.TextTooLong;

        if (footer_text.len > 0) {
            const prepared = try drawableText(self.allocator, footer_text);
            defer self.allocator.free(prepared);
            const font = document.Font.helvetica;
            const text_width = font.measureText(prepared, 8);
            const text_x = (self.page_width - text_width) / 2;
            try self.drawPrepared(content, prepared, text_x, 10, self.font_regular, 8, document.Color.white);
        }

        // QR code + dashboard text area (above footer bar)
        const has_qr = self.qr_id != null;
        const qr_display_size: f32 = 55;

        if (has_qr and footer.dashboard_text.len > 0) {
            // QR code on the right, dashboard text on the left
            const qr_x = self.page_width - self.margin_right - qr_display_size;
            const qr_y: f32 = 33;
            try content.drawImage(self.qr_id.?, qr_x, qr_y, qr_display_size, qr_display_size);

            // "Scan to view your quote" label under QR
            const scan_label = "Scan to view your quote";
            const scan_font = document.Font.helvetica;
            const scan_w = scan_font.measureText(scan_label, 6);
            try content.drawText(scan_label, qr_x + (qr_display_size - scan_w) / 2, qr_y - 8, self.font_regular, 6, document.Color.fromHex("#888888"));

            // Dashboard text to the left of QR
            const prepared = try drawableText(self.allocator, footer.dashboard_text);
            defer self.allocator.free(prepared);
            const text_area_width = qr_x - self.margin_left - 15;
            var wrapped = try document.wrapText(self.allocator, prepared, document.Font.helvetica_oblique, 7.5, text_area_width);
            defer wrapped.deinit();
            var text_y: f32 = 62;
            for (wrapped.lines) |line| {
                try self.drawPrepared(content, line, self.margin_left, text_y, self.font_oblique, 7.5, document.Color.fromHex("#666666"));
                text_y -= 10;
            }
        } else if (has_qr) {
            // QR code only, centered above footer
            const qr_x = (self.page_width - qr_display_size) / 2;
            const qr_y: f32 = 35;
            try content.drawImage(self.qr_id.?, qr_x, qr_y, qr_display_size, qr_display_size);

            const scan_label = "Scan to view your quote";
            const scan_font = document.Font.helvetica;
            const scan_w = scan_font.measureText(scan_label, 6);
            try content.drawText(scan_label, qr_x + (qr_display_size - scan_w) / 2, qr_y - 8, self.font_regular, 6, document.Color.fromHex("#888888"));
        } else if (footer.dashboard_text.len > 0) {
            // Dashboard text only, centered
            const dash_font = document.Font.helvetica_oblique;
            const prepared = try drawableText(self.allocator, footer.dashboard_text);
            defer self.allocator.free(prepared);
            const dash_width = dash_font.measureText(prepared, 7);
            const dash_x = (self.page_width - dash_width) / 2;
            try self.drawPrepared(content, prepared, dash_x, 35, self.font_oblique, 7, document.Color.fromHex("#888888"));
        }

        // Page number (right-aligned above QR/dashboard area)
        var page_buf: [32]u8 = undefined;
        const page_text = std.fmt.bufPrint(&page_buf, "Page {d} of {d}", .{ self.page_number, self.total_pages }) catch return error.TextTooLong;
        const page_font = document.Font.helvetica;
        const page_width = page_font.measureText(page_text, 7);
        const page_y: f32 = if (has_qr) 92 else 46;
        try content.drawText(page_text, self.page_width - self.margin_right - page_width, page_y, self.font_regular, 7, document.Color.fromHex("#999999"));
    }

    // ─── Render ──────────────────────────────────────────────────────────

    pub fn render(self: *ProposalRenderer) ![]const u8 {
        var content = document.ContentStream.init(self.allocator);
        errdefer content.deinit();

        // Load logo if provided
        if (self.data.company_logo_base64) |logo_b64| {
            if (logo_b64.len > 0) {
                const result = try image.loadOptionalImage(self.allocator, logo_b64);
                if (result) |r| {
                    self.logo_decoded = r.decoded_bytes;
                    if (r.image.format != .jpeg) {
                        self.logo_pixels = @constCast(r.image.data);
                    }
                    self.logo_id = self.doc.addImage(r.image) catch null;
                }
            }
        }
        if (self.logo_id == null) try warnings.noLogo(warnings.given(self.data.company_logo_base64), self.data.logo_required);

        // Load property image if provided
        if (self.data.property_image_base64) |prop_b64| {
            if (prop_b64.len > 0) {
                const result = try image.loadOptionalImage(self.allocator, prop_b64);
                if (result) |r| {
                    self.property_decoded = r.decoded_bytes;
                    if (r.image.format != .jpeg) {
                        self.property_pixels = @constCast(r.image.data);
                    }
                    self.property_id = self.doc.addImage(r.image) catch null;
                }
                if (self.property_id == null) warnings.leftOut(.property);
            }
        }

        // Generate QR code for dashboard URL
        if (self.data.footer.dashboard_url.len > 0) {
            var qr_img = qrcode.encodeAndRender(self.allocator, self.data.footer.dashboard_url, 4, .{ .ec_level = .M, .quiet_zone = 2 }) catch null;
            if (qr_img) |*qi| {
                self.qr_pixels = qi.pixels;
                self.qr_size = qi.width;
                const qr_image = document.Image{
                    .width = qi.width,
                    .height = qi.height,
                    .format = .raw_rgb,
                    .data = qi.pixels,
                };
                self.qr_id = self.doc.addImage(qr_image) catch null;
                // Increase bottom margin to accommodate QR code + label above footer bar
                self.margin_bottom = 100;
            }
        }

        // First page header
        try self.drawFirstPageHeader(&content);

        // Render sections
        for (self.data.sections, 0..) |section, i| {
            // Inter-section spacing — visual breathing room between components
            if (i > 0) {
                self.current_y -= 28;
            }

            switch (section.section_type) {
                .text => try self.drawTextSection(&content, section),
                .metrics => try self.drawMetricsSection(&content, section),
                .table => try self.drawTableSection(&content, section),
                .chart => try self.drawChartSection(&content, section),
            }
        }

        if (self.data.crypto_payment != null) {
            try self.drawCryptoPaymentSection(&content);
        }

        // Save final page — ownership transfers to pages array
        try self.pages.append(self.allocator, content);
        content.buffer = .empty;

        // Update total pages
        self.total_pages = @intCast(self.pages.items.len);

        // Render footers and add all pages
        for (self.pages.items, 0..) |*page, page_idx| {
            self.page_number = @intCast(page_idx + 1);
            try self.drawFooter(page);
            try self.doc.addPage(page);
        }

        return self.doc.build();
    }

    fn buildCryptoUri(self: *ProposalRenderer, wallet: []const u8, network: crypto_receipt.Network, symbol: []const u8, amount_str: ?[]const u8) ![]u8 {
        var uri_buf: [512]u8 = undefined;

        const uri_str: []const u8 = switch (network) {
            .bitcoin => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "bitcoin:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "bitcoin:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .ethereum, .polygon, .bnb => blk: {
                const chain_id: u32 = switch (network) {
                    .ethereum => 1,
                    .polygon => 137,
                    .bnb => 56,
                    else => 1,
                };
                if (amount_str) |amt| {
                    var wei_buf: [128]u8 = undefined;
                    if (types.weiDigits(&wei_buf, amt)) |wei| {
                        break :blk std.fmt.bufPrint(&uri_buf, "ethereum:{s}@{d}?value={s}", .{ wallet, chain_id, wei }) catch return error.TextTooLong;
                    }
                }
                break :blk std.fmt.bufPrint(&uri_buf, "ethereum:{s}@{d}", .{ wallet, chain_id }) catch return error.TextTooLong;
            },
            .litecoin => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "litecoin:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "litecoin:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .dogecoin => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "dogecoin:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "dogecoin:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .bitcoin_cash => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "bitcoincash:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "bitcoincash:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .solana => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "solana:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "solana:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .tron => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "tron:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "tron:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .xrp => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "xrpl:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "xrpl:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .cardano => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "web+cardano:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "web+cardano:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .usdt, .usdc => blk: {
                break :blk std.fmt.bufPrint(&uri_buf, "ethereum:{s}?token={s}", .{ wallet, symbol }) catch return error.TextTooLong;
            },
            .lightning => blk: {
                break :blk std.fmt.bufPrint(&uri_buf, "lightning:{s}", .{wallet}) catch return error.TextTooLong;
            },
            .custom => blk: {
                if (amount_str) |amt| {
                    if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "{s}:{s}?amount={s}", .{ symbol, wallet, amt }) catch return error.TextTooLong;
                }
                break :blk std.fmt.bufPrint(&uri_buf, "{s}:{s}", .{ symbol, wallet }) catch return error.TextTooLong;
            },
        };

        return try self.allocator.dupe(u8, uri_str);
    }

    fn drawCryptoPaymentSection(self: *ProposalRenderer, content: *document.ContentStream) !void {
        const cp = self.data.crypto_payment orelse return;

        const network = cp.getNetwork();
        const network_color = document.Color.fromHex(network.color());
        const network_name = network.displayName();
        const symbol = if (cp.currency.len > 0) cp.currency else network.symbol();
        const wallet = cp.to_address;
        if (wallet.len == 0) return;

        const amount_str = if (cp.amount.len > 0) cp.amount else null;

        // Visual layout checks
        try self.checkPageBreak(content, 140);
        self.current_y -= 15;

        // Draw a light background border box for premium feel
        const box_height: f32 = 100;
        const box_width = self.usable_width;
        try content.drawRect(self.margin_left, self.current_y - box_height, box_width, box_height, document.Color.fromHex("#f8fafc"), document.Color.fromHex("#e2e8f0"));

        // Left section: Text info
        const text_x = self.margin_left + 15;
        var text_y = self.current_y - 20;

        try content.drawText("Payment Details (Cryptocurrency)", text_x, text_y, self.font_bold, 11, document.Color.fromHex("#1e293b"));
        text_y -= 15;

        var details_buf: [128]u8 = undefined;
        const details_text = if (amount_str) |amt|
            std.fmt.bufPrint(&details_buf, "Pay {s} {s} on {s} network", .{ amt, symbol, network_name }) catch return error.TextTooLong
        else
            std.fmt.bufPrint(&details_buf, "Pay {s} on {s} network", .{ symbol, network_name }) catch return error.TextTooLong;

        try self.drawStr(content, details_text, text_x, text_y, self.font_regular, 9.5, document.Color.fromHex("#475569"));
        text_y -= 18;

        // To Address
        try content.drawText("To Address:", text_x, text_y, self.font_bold, 8.5, document.Color.fromHex("#64748b"));
        text_y -= 12;

        try self.drawStr(content, wallet, text_x, text_y, self.font_regular, 8, network_color);
        text_y -= 15;

        if (cp.from_address.len > 0) {
            try content.drawText("From Address:", text_x, text_y, self.font_bold, 8.5, document.Color.fromHex("#64748b"));
            text_y -= 12;
            try self.drawStr(content, cp.from_address, text_x, text_y, self.font_regular, 8, document.Color.fromHex("#475569"));
        }

        // Right section: QR code
        const uri = try self.buildCryptoUri(wallet, network, symbol, amount_str);
        defer self.allocator.free(uri);

        // Generate native QR code
        const qr_config = qrcode.QrConfig{
            .ec_level = .M,
            .min_version = 1,
            .max_version = 10,
        };

        if (qrcode.encodeAndRender(self.allocator, uri, 4, qr_config)) |qr_img| {
            self.crypto_qr_pixels = qr_img.pixels;
            const img = document.Image{
                .width = qr_img.width,
                .height = qr_img.height,
                .data = qr_img.pixels,
                .format = .raw_rgb,
            };
            if (self.doc.addImage(img)) |qr_id| {
                const qr_draw_size: f32 = 70;
                const qr_x = self.margin_left + box_width - qr_draw_size - 15;
                const qr_y = self.current_y - box_height + 15;
                try content.drawImage(qr_id, qr_x, qr_y, qr_draw_size, qr_draw_size);
            } else |_| {}
        } else |_| {}

        self.current_y -= box_height + 15;
    }
};

// =============================================================================
// Currency Formatting
// =============================================================================

/// "£1,234.50": pounds, grouped thousands, two decimals rounded half away
/// from zero, a leading minus for a negative figure (invoice.formatMoney).
fn formatCurrency(buf: *[32]u8, amount: f64) []const u8 {
    return invoice.formatMoney(buf, "\u{00A3}", amount, .{});
}

// =============================================================================
// JSON Parser
// =============================================================================

fn dupeJsonString(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    if (obj.get(key)) |v| {
        return switch (v) {
            .string => |s| try allocator.dupe(u8, s),
            else => null,
        };
    }
    return null;
}

fn dupeJsonStringDefault(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8, default: []const u8) ![]const u8 {
    return try dupeJsonString(allocator, obj, key) orelse try allocator.dupe(u8, default);
}

/// Refuse a proposal or clean quote holding a figure that cannot be read, in
/// its pricing tables or its charts.
pub fn checkSectionAmounts(root: std.json.ObjectMap) error{UnreadableAmount}!void {
    try jv.checkListAmounts(root, "sections", &.{ "subtotal", "tax_rate", "total" });
    const sections = root.get("sections") orelse return;
    if (sections != .array) return;
    for (sections.array.items) |section| {
        if (section != .object) continue;
        try jv.checkListAmounts(section.object, "table_items", &.{ "quantity", "unit_price", "total" });
        const chart = section.object.get("chart_spec") orelse continue;
        if (chart != .object) continue;
        try jv.checkListAmounts(chart.object, "segments", &.{"value"});
        const series = chart.object.get("series") orelse continue;
        if (series != .array) continue;
        for (series.array.items) |one| {
            if (one != .object) continue;
            const values = one.object.get("values") orelse continue;
            if (values != .array) continue;
            for (values.array.items) |v| _ = jv.number(v) catch return jv.refuseValue("values", v);
        }
    }
}

fn getJsonFloat(v: std.json.Value) f64 {
    return switch (v) {
        .float => v.float,
        .integer => @floatFromInt(v.integer),
        // An amount sent as "12.50" is that amount, not zero.
        else => (jv.number(v) catch null) orelse 0,
    };
}

const ParsedProposal = struct {
    data: ProposalData,
    sections_buf: []ProposalSection,
    metric_bufs: [][]MetricItem,
    table_bufs: [][]TableItem,

    pub fn deinit(self: ParsedProposal, allocator: std.mem.Allocator) void {
        for (self.metric_bufs) |buf| allocator.free(buf);
        for (self.table_bufs) |buf| allocator.free(buf);
        allocator.free(self.metric_bufs);
        allocator.free(self.table_bufs);
        allocator.free(self.sections_buf);
    }
};

fn parseProposalJson(allocator: std.mem.Allocator, json_str: []const u8) !ParsedProposal {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_str, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidJson;
    const root = parsed.value.object;

    // Strict schema validation — fail fast with a specific error instead of
    // rendering a blank page. A proposal is meaningless without the sender
    // identity (`company_name`) and at least one content section (`sections`).
    {
        const cn = root.get("company_name") orelse return error.MissingCompanyName;
        if (cn != .string or cn.string.len == 0) return error.MissingCompanyName;
        const secs = root.get("sections") orelse return error.MissingSections;
        if (secs != .array or secs.array.items.len == 0) return error.MissingSections;
    }

    var data = ProposalData{};

    try checkSectionAmounts(root);
    try jv.checkCryptoAmount(root);

    data.company_name = try dupeJsonStringDefault(allocator, root, "company_name", "");
    data.company_address = try dupeJsonStringDefault(allocator, root, "company_address", "");
    data.company_logo_base64 = try dupeJsonString(allocator, root, "company_logo_base64");
    data.logo_required = try jv.logoRequired(root);
    data.property_image_base64 = try dupeJsonString(allocator, root, "property_image_base64");
    data.client_name = try dupeJsonStringDefault(allocator, root, "client_name", "");
    data.client_address = try dupeJsonStringDefault(allocator, root, "client_address", "");
    data.reference = try dupeJsonStringDefault(allocator, root, "reference", "");
    data.date = try dupeJsonStringDefault(allocator, root, "date", "");
    data.valid_until = try dupeJsonStringDefault(allocator, root, "valid_until", "");
    data.primary_color = try dupeJsonStringDefault(allocator, root, "primary_color", "#16a34a");
    data.secondary_color = try dupeJsonStringDefault(allocator, root, "secondary_color", "#1e3a2f");

    // Parse nested crypto payment block
    if (root.get("crypto_payment")) |cp_val| {
        if (cp_val == .object) {
            const cp_obj = cp_val.object;
            var block = types.CryptoPaymentBlock{};
            block.network = try dupeJsonStringDefault(allocator, cp_obj, "network", "");
            block.to_address = try dupeJsonStringDefault(allocator, cp_obj, "to_address", "");
            block.from_address = try dupeJsonStringDefault(allocator, cp_obj, "from_address", "");
            
            if (cp_obj.get("amount")) |amt_val| {
                switch (amt_val) {
                    .string => {
                        block.amount = try allocator.dupe(u8, amt_val.string);
                    },
                    .integer => {
                        var buf: [64]u8 = undefined;
                        const formatted = std.fmt.bufPrint(&buf, "{d}", .{amt_val.integer}) catch return error.TextTooLong;
                        block.amount = try allocator.dupe(u8, formatted);
                    },
                    .float => {
                        var buf: [64]u8 = undefined;
                        const formatted = std.fmt.bufPrint(&buf, "{d:.8}", .{amt_val.float}) catch return error.TextTooLong;
                        block.amount = try allocator.dupe(u8, formatted);
                    },
                    else => {},
                }
            }
            
            block.currency = try dupeJsonStringDefault(allocator, cp_obj, "currency", "");
            data.crypto_payment = block;
        }
    }

    // Footer
    if (root.get("footer")) |f| {
        if (f == .object) {
            data.footer = .{
                .phone = try dupeJsonStringDefault(allocator, f.object, "phone", ""),
                .email = try dupeJsonStringDefault(allocator, f.object, "email", ""),
                .website = try dupeJsonStringDefault(allocator, f.object, "website", ""),
                .dashboard_text = try dupeJsonStringDefault(allocator, f.object, "dashboard_text", ""),
                .dashboard_url = try dupeJsonStringDefault(allocator, f.object, "dashboard_url", ""),
            };
        }
    }

    // Sections
    var sections_buf: []ProposalSection = &[_]ProposalSection{};
    var metric_bufs: std.ArrayListUnmanaged([]MetricItem) = .empty;
    var table_bufs: std.ArrayListUnmanaged([]TableItem) = .empty;

    if (root.get("sections")) |s| {
        if (s == .array) {
            const arr = s.array.items;
            sections_buf = try allocator.alloc(ProposalSection, arr.len);

            for (arr, 0..) |sec_val, i| {
                if (sec_val != .object) {
                    sections_buf[i] = .{};
                    continue;
                }
                const obj = sec_val.object;

                const type_str = try dupeJsonStringDefault(allocator, obj, "type", "text");
                defer allocator.free(type_str);
                const sec_type: SectionType = if (std.mem.eql(u8, type_str, "metrics"))
                    .metrics
                else if (std.mem.eql(u8, type_str, "table"))
                    .table
                else if (std.mem.eql(u8, type_str, "chart"))
                    .chart
                else
                    .text;

                sections_buf[i] = .{
                    .section_type = sec_type,
                    .heading = try dupeJsonStringDefault(allocator, obj, "heading", ""),
                    .content = try dupeJsonStringDefault(allocator, obj, "content", ""),
                };

                if (obj.get("metric_items")) |mi| {
                    if (mi == .array) {
                        const m_arr = mi.array.items;
                        const items = try allocator.alloc(MetricItem, m_arr.len);
                        for (m_arr, 0..) |m_val, j| {
                            if (m_val == .object) {
                                items[j] = .{
                                    .label = try dupeJsonStringDefault(allocator, m_val.object, "label", ""),
                                    .value = try dupeJsonStringDefault(allocator, m_val.object, "value", ""),
                                };
                            } else {
                                items[j] = .{};
                            }
                        }
                        sections_buf[i].metric_items = items;
                        try metric_bufs.append(allocator, items);
                    }
                }

                if (obj.get("table_items")) |ti| {
                    if (ti == .array) {
                        const t_arr = ti.array.items;
                        const items = try allocator.alloc(TableItem, t_arr.len);
                        for (t_arr, 0..) |t_val, j| {
                            if (t_val == .object) {
                                items[j] = .{
                                    .description = try dupeJsonStringDefault(allocator, t_val.object, "description", ""),
                                    .quantity = if (t_val.object.get("quantity")) |q| getJsonFloat(q) else 0,
                                    .unit_price = if (t_val.object.get("unit_price")) |p| getJsonFloat(p) else 0,
                                    .total = if (t_val.object.get("total")) |t| getJsonFloat(t) else 0,
                                };
                            } else {
                                items[j] = .{};
                            }
                        }
                        sections_buf[i].table_items = items;
                        try table_bufs.append(allocator, items);
                    }
                }

                if (obj.get("subtotal")) |v| sections_buf[i].subtotal = getJsonFloat(v);
                if (obj.get("tax_rate")) |v| sections_buf[i].tax_rate = getJsonFloat(v);
                if (obj.get("total")) |v| sections_buf[i].total = getJsonFloat(v);
                sections_buf[i].notes = try dupeJsonString(allocator, obj, "notes");

                // Parse chart_spec for chart sections
                if (obj.get("chart_spec")) |cs| {
                    if (cs == .object) {
                        var chart = ChartSpec{};
                        // Duplicated: the parsed JSON is freed when this function returns.
                        if (cs.object.get("chart_type")) |ct| {
                            if (ct == .string) chart.chart_type = try allocator.dupe(u8, ct.string);
                        }
                        if (cs.object.get("width")) |w| chart.width = getJsonFloat(w);
                        if (cs.object.get("height")) |h| chart.height = getJsonFloat(h);

                        // Parse segments (pie, donut, progress)
                        if (cs.object.get("segments")) |segs| {
                            if (segs == .array) {
                                const seg_arr = segs.array.items;
                                const chart_segs = try allocator.alloc(ChartSegment, seg_arr.len);
                                for (seg_arr, 0..) |sv, si| {
                                    if (sv == .object) {
                                        chart_segs[si] = .{
                                            .label = try dupeJsonStringDefault(allocator, sv.object, "label", ""),
                                            .value = if (sv.object.get("value")) |v| getJsonFloat(v) else 0,
                                            .color = try dupeJsonString(allocator, sv.object, "color"),
                                        };
                                    } else {
                                        chart_segs[si] = .{};
                                    }
                                }
                                chart.segments = chart_segs;
                            }
                        }

                        // Parse categories (bar charts)
                        if (cs.object.get("categories")) |cats| {
                            if (cats == .array) {
                                const cat_arr = cats.array.items;
                                const cat_strs = try allocator.alloc([]const u8, cat_arr.len);
                                for (cat_arr, 0..) |cv, ci| {
                                    cat_strs[ci] = if (cv == .string) try allocator.dupe(u8, cv.string) else "";
                                }
                                chart.categories = cat_strs;
                            }
                        }

                        // Parse series (bar charts)
                        if (cs.object.get("series")) |ser| {
                            if (ser == .array) {
                                const ser_arr = ser.array.items;
                                const chart_series = try allocator.alloc(ChartBarSeries, ser_arr.len);
                                for (ser_arr, 0..) |sv, si| {
                                    if (sv == .object) {
                                        chart_series[si] = .{
                                            .name = try dupeJsonStringDefault(allocator, sv.object, "name", ""),
                                        };
                                        if (sv.object.get("values")) |vals| {
                                            if (vals == .array) {
                                                const v_arr = vals.array.items;
                                                const floats = try allocator.alloc(f64, v_arr.len);
                                                for (v_arr, 0..) |fv, fi| {
                                                    floats[fi] = switch (fv) {
                                                        .integer => |n| @floatFromInt(n),
                                                        .float => |f| f,
                                                        else => (jv.number(fv) catch null) orelse 0,
                                                    };
                                                }
                                                chart_series[si].values = floats;
                                            }
                                        }
                                    } else {
                                        chart_series[si] = .{};
                                    }
                                }
                                chart.series = chart_series;
                            }
                        }

                        sections_buf[i].chart_spec = chart;
                    }
                }
            }
            data.sections = sections_buf;
        }
    }

    return .{
        .data = data,
        .sections_buf = sections_buf,
        .metric_bufs = try metric_bufs.toOwnedSlice(allocator),
        .table_bufs = try table_bufs.toOwnedSlice(allocator),
    };
}

// =============================================================================
// Public API
// =============================================================================

pub fn generateProposalFromJson(allocator: std.mem.Allocator, json_str: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const parsed = try parseProposalJson(arena_alloc, json_str);

    var renderer = ProposalRenderer.init(arena_alloc, parsed.data);
    defer renderer.deinit();

    const pdf_output = try renderer.render();
    return try allocator.dupe(u8, pdf_output);
}

/// Generate a demo proposal PDF — online quote context (no survey assumed)
pub fn generateDemoProposal(allocator: std.mem.Allocator) ![]u8 {
    const demo_json =
        \\{
        \\  "company_name": "Beacon Renewables",
        \\  "company_address": "Unit 7 Solent Business Park, Fareham, Hampshire PO15 7FH",
        \\  "client_name": "Mr & Mrs Johnson",
        \\  "client_address": "42 Oak Lane\nSouthampton\nSO16 3QR",
        \\  "reference": "Beacon-2026-00123",
        \\  "date": "8 February 2026",
        \\  "valid_until": "10 March 2026",
        \\  "primary_color": "#16a34a",
        \\  "secondary_color": "#1e3a2f",
        \\  "footer": {
        \\    "phone": "01329 800 123",
        \\    "email": "info@beacon-renewables.example",
        \\    "website": "www.beacon-renewables.example",
        \\    "dashboard_text": "Sign in to your Beacon Renewables dashboard at dashboard.beacon-renewables.example to view your quote, track progress and manage your installation.",
        \\    "dashboard_url": "https://dashboard.beacon-renewables.example/quotes/Beacon-2026-00123"
        \\  },
        \\  "sections": [
        \\    {
        \\      "type": "text",
        \\      "heading": "Your Personalised Quote",
        \\      "content": "Thank you for your interest in solar energy. Based on your property details and energy usage, we have prepared this personalised quote for a solar PV system tailored to your home.\n\nThis quote covers everything you need for a complete solar installation, from panels and inverter through to full electrical commissioning and ongoing monitoring. All prices are fully inclusive with no hidden extras."
        \\    },
        \\    {
        \\      "type": "metrics",
        \\      "heading": "Estimated System Performance",
        \\      "metric_items": [
        \\        { "label": "System Size", "value": "4.2 kWp" },
        \\        { "label": "Annual Generation", "value": "3,800 kWh" },
        \\        { "label": "Est. Annual Savings", "value": "\u00a31,140/yr" },
        \\        { "label": "CO2 Offset", "value": "0.88 tonnes" }
        \\      ]
        \\    },
        \\    {
        \\      "type": "table",
        \\      "heading": "System Pricing",
        \\      "table_items": [
        \\        { "description": "JA Solar 420W All-Black Mono PERC Panels", "quantity": 10, "unit_price": 185.00, "total": 1850.00 },
        \\        { "description": "GivEnergy 5.2kWh All-in-One Battery System", "quantity": 1, "unit_price": 2895.00, "total": 2895.00 },
        \\        { "description": "Full Electrical Installation & Commissioning", "quantity": 1, "unit_price": 1450.00, "total": 1450.00 },
        \\        { "description": "Scaffolding & Access Equipment", "quantity": 1, "unit_price": 385.00, "total": 385.00 }
        \\      ],
        \\      "subtotal": 6580.00,
        \\      "tax_rate": 0.0,
        \\      "total": 6580.00,
        \\      "notes": "Includes: MCS certification, 10-year workmanship warranty, system monitoring setup, DNO notification and G99 compliance"
        \\    },
        \\    {
        \\      "type": "text",
        \\      "heading": "About Your Solar Panels",
        \\      "content": "The JA Solar 420W All-Black panels specified in this quote are tier-1 rated modules with industry-leading efficiency of 21.3%. Key features:\n\n- Half-cut cell technology for improved shade tolerance and higher yield\n- All-black aesthetic design that blends with your roof\n- 25-year product warranty and 30-year linear performance guarantee\n- Rated for wind loads up to 2400Pa and snow loads up to 5400Pa\n- Anti-PID (Potential Induced Degradation) certified\n\nThese panels are manufactured by JA Solar, one of the world's largest and most trusted solar manufacturers, with over 100GW shipped globally."
        \\    },
        \\    {
        \\      "type": "text",
        \\      "heading": "About Your Battery Storage",
        \\      "content": "The GivEnergy 5.2kWh All-in-One system combines a hybrid inverter and battery in a single compact unit. This is what makes a real difference to your energy bills:\n\n- Store excess solar generation during the day for use in the evening peak hours\n- Intelligent time-of-use tariff support \u2014 charge overnight at cheap rates, use during expensive peak periods\n- Emergency Power Supply (EPS) \u2014 keeps essential circuits running during power cuts\n- Remote monitoring and control via the GivEnergy app on your phone\n- Expandable \u2014 add a second battery later to increase storage to 10.4kWh\n\nBased on typical usage, the battery increases your self-consumption rate from approximately 35% to 75%, meaning you use far more of the energy your panels generate rather than exporting it."
        \\    },
        \\    {
        \\      "type": "text",
        \\      "heading": "Why Choose Beacon Renewables?",
        \\      "content": "Beacon Renewables has been installing solar and renewable energy systems across Hampshire and the South Coast since 2018. Every installation is completed by MCS-certified engineers to the highest industry standards.\n\n- Over 1,200 residential solar installations completed\n- Average customer saves 65% on electricity bills in year one\n- All systems remotely monitored with proactive maintenance alerts\n- 10-year workmanship warranty backed by insurance-backed guarantee\n- Finance options available from 0% APR (subject to status)\n- Rated 4.9/5 on Trustpilot with over 400 verified reviews\n\nRecent case study: A 4-bedroom detached property in Eastleigh with a similar 4.2kWp system achieved 4,100 kWh generation in its first year, exceeding projected output by 8%. The homeowner reported electricity bills reduced from \u00a3180/month to \u00a362/month."
        \\    },
        \\    {
        \\      "type": "text",
        \\      "heading": "What Happens Next",
        \\      "content": "Getting started with your solar installation is simple:\n\n- Review this quote and choose your preferred system configuration\n- Accept your quote online via your Beacon Renewables dashboard\n- We arrange a technical site survey to confirm system design (free of charge)\n- We handle all DNO applications and approvals on your behalf (typically 4-6 weeks)\n- Installation completed in 1-2 days with minimal disruption to your home\n- Full commissioning, testing and handover including monitoring app setup\n\nYour quote is saved to your Beacon Renewables dashboard where you can review it at any time, ask questions, and track the progress of your installation once you proceed.\n\nQuestions? Call us on 01329 800 123 or email info@beacon-renewables.example. We are always happy to help."
        \\    }
        \\  ]
        \\}
    ;

    return generateProposalFromJson(allocator, demo_json);
}
