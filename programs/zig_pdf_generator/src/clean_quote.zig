// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Clean Quote Document Renderer — Minimalist consultant-style template.
//!
//! A premium white-paper layout with a single accent colour used sparingly.
//! Document type (QUOTE/INVOICE/HANDOVER/INSPECTION) is derived from the
//! reference prefix (QTE/INV/HND/INS).
//!
//! Shared JSON schema with proposal.zig so TS callers can swap between
//! brand-heavy and minimalist templates by changing the FFI function name.
//!
//! Semantic colour role mapping (Style panel → template element):
//!
//!   Role        JSON field      Style panel   Elements
//!   ─────────   ──────────────  ──────────    ────────────────────────────────
//!   title       title_color     Title         Document type word (QUOTE/INVOICE)
//!   accent      primary_color   Primary       Hairline separator, bullet dots
//!   heading     (fixed)         —             INK_BLACK, section headings
//!   body        (fixed)         —             INK_BLACK, prose text
//!   label       (fixed)         —             SUBTLE_GREY, uppercase labels
//!   muted       (fixed)         —             MUTED_GREY, secondary text
//!   border      (fixed)         —             BORDER_GREY, table rules
//!   card_bg     (fixed)         —             CARD_BG, metrics card fill
//!
//! If title_color is empty, falls back to primary_color → #DC2626.
//! Fixed roles use the neutral palette constants below.
//!
//! `"theme": "glass"` adds the invoice's Liquid Glass materials (glass.zig):
//! a primary-tinted wash on every page, a frosted panel behind the header,
//! each table in a frosted card under a tinted header band, and a frosted
//! TOTAL chip. Panels go into a per-page background layer composited beneath
//! the content. Without a theme the output is unchanged.

const std = @import("std");
const warnings = @import("warnings.zig");
const jv = @import("jv.zig");
const invoice = @import("invoice.zig");
const document = @import("document.zig");
const glass = @import("glass.zig");
const proposal = @import("proposal.zig");
const qrcode = @import("qrcode.zig");
const image = @import("image.zig");

// Reuse types from proposal.zig — same JSON contract
pub const MetricItem = proposal.MetricItem;
pub const TableItem = proposal.TableItem;
pub const FooterInfo = proposal.FooterInfo;
pub const ProposalSection = proposal.ProposalSection;
pub const ProposalData = proposal.ProposalData;
pub const QuoteLabels = proposal.QuoteLabels;

// =============================================================================
// Colour Palette
// =============================================================================

const INK_BLACK = document.Color{ .r = 0.039, .g = 0.039, .b = 0.039 }; // #0a0a0a
const MUTED_GREY = document.Color{ .r = 0.322, .g = 0.322, .b = 0.357 }; // #52525b
const SUBTLE_GREY = document.Color{ .r = 0.443, .g = 0.443, .b = 0.478 }; // #71717a
const BORDER_GREY = document.Color{ .r = 0.894, .g = 0.894, .b = 0.906 }; // #e4e4e7
const CARD_BG = document.Color{ .r = 0.961, .g = 0.961, .b = 0.949 }; // #f5f5f4
const ACCENT_RED = document.Color{ .r = 0.863, .g = 0.149, .b = 0.149 }; // #DC2626
const WHITE = document.Color{ .r = 1.0, .g = 1.0, .b = 1.0 };

// =============================================================================
// Document Type Derivation
// =============================================================================

/// Map reference prefix to document type word (labels default to English:
/// QTE→QUOTE, INV→INVOICE, HND→HANDOVER, INS→INSPECTION, else QUOTE).
fn deriveDocTypeWord(labels: QuoteLabels, reference: []const u8) []const u8 {
    if (reference.len >= 3) {
        const p = reference[0..3];
        if (std.ascii.eqlIgnoreCase(p, "QTE")) return labels.doc_type_quote;
        if (std.ascii.eqlIgnoreCase(p, "INV")) return labels.doc_type_invoice;
        if (std.ascii.eqlIgnoreCase(p, "HND")) return labels.doc_type_handover;
        if (std.ascii.eqlIgnoreCase(p, "INS")) return labels.doc_type_inspection;
    }
    return labels.doc_type_quote;
}

/// Default QR caption based on document type. Used when dashboard_text isn't set.
fn deriveQrCaption(labels: QuoteLabels, reference: []const u8) []const u8 {
    if (reference.len >= 3) {
        const p = reference[0..3];
        if (std.ascii.eqlIgnoreCase(p, "INV")) return labels.scan_to_pay;
        if (std.ascii.eqlIgnoreCase(p, "HND")) return labels.scan_for_details;
        if (std.ascii.eqlIgnoreCase(p, "INS")) return labels.scan_for_report;
    }
    return labels.scan_to_view;
}

// =============================================================================
// Clean Quote Renderer
// =============================================================================

pub const CleanQuoteRenderer = struct {
    allocator: std.mem.Allocator,
    doc: document.PdfDocument,
    data: ProposalData,

    font_regular: []const u8 = "F0",
    font_bold: []const u8 = "F1",
    font_oblique: []const u8 = "F2",

    current_y: f32 = 0,
    page_number: u32 = 1,
    total_pages: u32 = 1,

    margin_left: f32 = 50,
    margin_right: f32 = 50,
    margin_top: f32 = 50,
    margin_bottom: f32 = 55,
    page_width: f32 = document.A4_WIDTH,
    page_height: f32 = document.A4_HEIGHT,
    usable_width: f32 = 0,

    pages: std.ArrayListUnmanaged(document.ContentStream),

    // Resolved colours — parsed from JSON, falling back to defaults.
    // These replace the hardcoded ACCENT_RED so the Style panel controls everything.
    //
    // Semantic role mapping:
    //   title_color   → document type word (QUOTE/INVOICE/etc.)
    //   accent_color  → hairline separator, bullet dots
    //   These default to ACCENT_RED if not specified in the JSON.
    title_color: document.Color = ACCENT_RED,
    accent_color: document.Color = ACCENT_RED,

    // QR code state — generated once if footer.dashboard_url is set
    qr_pixels: ?[]u8 = null,
    qr_size: u32 = 0,
    qr_id: ?[]const u8 = null,

    // Logo state — decoded from company_logo_base64 in render(), drawn as a
    // small left-lockup mark in the header. logo_w/logo_h are the on-page draw
    // size (points), aspect-preserved and clamped to the header's mark box.
    logo_decoded: ?[]u8 = null,
    logo_pixels: ?[]u8 = null,
    logo_id: ?[]const u8 = null,
    logo_w: f32 = 0,
    logo_h: f32 = 0,

    // Glass theme: the current page's background layer (wash + panels),
    // composited beneath its content when the page is committed. Null for the
    // plain theme, which therefore never writes one.
    bg: ?document.ContentStream = null,
    // Glass theme: top of the open table card on this page.
    table_top: f32 = 0,

    pub fn init(allocator: std.mem.Allocator, data: ProposalData) CleanQuoteRenderer {
        var r = CleanQuoteRenderer{
            .allocator = allocator,
            .doc = document.PdfDocument.init(allocator),
            .data = data,
            .pages = .empty,
        };
        r.usable_width = r.page_width - r.margin_left - r.margin_right;
        r.font_regular = r.doc.getFontId(.helvetica);
        r.font_bold = r.doc.getFontId(.helvetica_bold);
        r.font_oblique = r.doc.getFontId(.helvetica_oblique);
        r.current_y = r.page_height - r.margin_top;

        // Resolve colours from JSON fields → semantic roles.
        //   title_color   → document type word (QUOTE/INVOICE/etc.)
        //   primary_color → accent hairline, bullet dots
        // Falls back through: title_color → primary_color → hardcoded ACCENT_RED
        r.accent_color = resolveColor(data.primary_color, ACCENT_RED);
        r.title_color = if (data.title_color.len > 0)
            resolveColor(data.title_color, r.accent_color)
        else
            r.accent_color;

        return r;
    }

    /// Parse a hex colour string (#RRGGBB or RRGGBB) into a Color, or return fallback.
    fn resolveColor(hex: []const u8, fallback: document.Color) document.Color {
        if (hex.len == 0) return fallback;
        const parsed = document.Color.fromHex(hex);
        // fromHex returns black on failure — detect that by checking if input wasn't actually black
        if (parsed.r == 0 and parsed.g == 0 and parsed.b == 0) {
            // Could be genuine black or a parse failure. If the input looks like black, accept it.
            const is_black = std.mem.eql(u8, hex, "#000000") or
                std.mem.eql(u8, hex, "000000") or
                std.mem.eql(u8, hex, "#000") or
                std.mem.eql(u8, hex, "black");
            if (is_black) return parsed;
            // Otherwise assume parse failure only if input is clearly malformed
            // — but fromHex is fairly robust, so just trust it
        }
        return parsed;
    }

    pub fn deinit(self: *CleanQuoteRenderer) void {
        if (self.bg) |*bg| bg.deinit();
        if (self.qr_pixels) |px| self.allocator.free(px);
        if (self.logo_decoded) |d| self.allocator.free(d);
        for (self.pages.items) |*page| page.deinit();
        self.pages.deinit(self.allocator);
        self.doc.deinit();
    }

    // ─── Text helper (auto UTF-8 conversion) ─────────────────────

    /// Pass-through wrapper — document.showText already handles UTF-8 → WinAnsi.
    fn drawTextConverted(_: *CleanQuoteRenderer, content: *document.ContentStream, text: []const u8, x: f32, y: f32, font_id: []const u8, size: f32, color: document.Color) !void {
        try content.drawText(text, x, y, font_id, size, color);
    }

    fn measureText(_: *CleanQuoteRenderer, text: []const u8, font: document.Font, font_size: f32) f32 {
        return font.measureText(text, font_size);
    }

    // ─── Page management ────────────────────────────────────────

    fn checkPageBreak(self: *CleanQuoteRenderer, content: *document.ContentStream, needed_height: f32) !void {
        if (self.current_y - needed_height >= self.margin_bottom) return;
        try self.commitPage(content);
        content.* = document.ContentStream.init(self.allocator);
        self.current_y = self.page_height - self.margin_top;
        if (self.bg != null) try self.drawWash();
    }

    /// Keep the page: in glass, its background layer goes first and the
    /// content over it; plain pages are kept as they are. Takes ownership of
    /// `content`'s buffer.
    fn commitPage(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        if (self.bg) |*bg| {
            try bg.buffer.appendSlice(self.allocator, content.getContent());
            try self.pages.append(self.allocator, bg.*);
            bg.* = document.ContentStream.init(self.allocator);
            content.deinit();
        } else {
            try self.pages.append(self.allocator, content.*);
        }
    }

    // ─── Glass materials ────────────────────────────────────────

    fn glassPrimary(self: *CleanQuoteRenderer) document.Color {
        return resolveColor(self.data.primary_color, ACCENT_RED);
    }

    fn glassInk(self: *CleanQuoteRenderer) document.Color {
        return resolveColor(self.data.secondary_color, INK_BLACK);
    }

    fn drawWash(self: *CleanQuoteRenderer) !void {
        try glass.drawWash(&self.doc, &self.bg.?, self.page_width, self.page_height, self.glassPrimary());
    }

    /// A frosted white panel with the accent-tinted sheen and hairline border.
    fn drawFrostedPanel(self: *CleanQuoteRenderer, x: f32, y: f32, w: f32, h: f32, radius: f32, alpha: f32) !void {
        const primary = self.glassPrimary();
        try glass.drawPanel(&self.doc, &self.bg.?, x, y, w, h, radius, document.Color.white, alpha, glass.mix(document.Color.white, primary, 0.22), 0.50, glass.mix(document.Color.white, primary, 0.14), 1.0);
    }

    /// Table column titles on a tinted band. The card composited over the band
    /// washes it pale, so the titles use the dark ink, as the invoice's do.
    fn drawGlassTableHeader(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        const primary = self.glassPrimary();
        const ink = self.glassInk();
        const amount_x = self.page_width - self.margin_right;
        try glass.drawPanel(&self.doc, &self.bg.?, self.margin_left - 4, self.current_y - 5, self.usable_width + 8, 22, 7, primary, 0.90, primary, 0.50, null, 0);
        self.table_top = self.current_y + 17 + 8;
        try self.drawTextConverted(content, self.data.labels.description, self.margin_left, self.current_y, self.font_bold, 10, ink);
        const amt_hdr_width = document.Font.helvetica_bold.measureText(self.data.labels.amount, 10);
        try self.drawTextConverted(content, self.data.labels.amount, amount_x - amt_hdr_width, self.current_y, self.font_bold, 10, ink);
        self.current_y -= 28;
    }

    /// Close the frosted card around the table rows drawn since table_top.
    fn closeTableCard(self: *CleanQuoteRenderer, bottom_y: f32) !void {
        try self.drawFrostedPanel(self.margin_left - 8, bottom_y, self.usable_width + 16, self.table_top - bottom_y, 10, 0.70);
    }

    // ─── Header ─────────────────────────────────────────────────

    fn drawHeader(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        const top_y = self.current_y;
        const right_x = self.page_width - self.margin_right;
        const detail_size: f32 = 9.5;
        const detail_lh: f32 = 13;

        // ── Left block: company details grouped together ──────────
        var left_y = top_y - 16;

        // Optional logo mark — a small left-lockup. When present the company
        // text block indents to its right and the mark's top aligns with the
        // company-name cap line; absent, the header stays text-only as before.
        var text_x = self.margin_left;
        if (self.logo_id) |lid| {
            try content.drawImage(lid, self.margin_left, top_y - self.logo_h, self.logo_w, self.logo_h);
            text_x = self.margin_left + self.logo_w + 14;
        }

        // Company name — bold black, 18pt
        const company = if (self.data.company_name.len > 0) self.data.company_name else self.data.labels.company_fallback;
        try self.drawTextConverted(content, company, text_x, left_y, self.font_bold, 18, INK_BLACK);
        left_y -= 16;

        // Address (full, not truncated at first comma)
        if (self.data.company_address.len > 0) {
            try self.drawTextConverted(content, self.data.company_address, text_x, left_y, self.font_regular, detail_size, MUTED_GREY);
            left_y -= detail_lh;
        }

        // Phone · Email on one line
        const have_phone = self.data.footer.phone.len > 0;
        const have_email = self.data.footer.email.len > 0;
        if (have_phone or have_email) {
            var contact: std.ArrayListUnmanaged(u8) = .empty;
            defer contact.deinit(self.allocator);
            if (have_phone) try contact.appendSlice(self.allocator, self.data.footer.phone);
            if (have_phone and have_email) try contact.appendSlice(self.allocator, "  \u{00B7}  ");
            if (have_email) try contact.appendSlice(self.allocator, self.data.footer.email);
            try self.drawTextConverted(content, contact.items, text_x, left_y, self.font_regular, detail_size, MUTED_GREY);
            left_y -= detail_lh;
        }

        // Website
        if (self.data.footer.website.len > 0) {
            try self.drawTextConverted(content, self.data.footer.website, text_x, left_y, self.font_regular, detail_size, MUTED_GREY);
            left_y -= detail_lh;
        }

        // The mark can stand taller than the text lines beside it; keep the
        // header baseline below whichever is lower so the separator never
        // crosses the logo.
        if (self.logo_id != null) left_y = @min(left_y, top_y - self.logo_h);

        // ── Right block: document type word + reference ──────────
        const doc_type = deriveDocTypeWord(self.data.labels, self.data.reference);
        const doc_type_size: f32 = 28;
        const doc_type_width = document.Font.helvetica_bold.measureText(doc_type, doc_type_size);
        try self.drawTextConverted(content, doc_type, right_x - doc_type_width, top_y - 20, self.font_bold, doc_type_size, self.title_color);

        if (self.data.reference.len > 0) {
            const ref_width = document.Font.helvetica.measureText(self.data.reference, 10);
            try self.drawTextConverted(content, self.data.reference, right_x - ref_width, top_y - 36, self.font_regular, 10, MUTED_GREY);
        }

        // Bottom of header = whichever side went lower
        self.current_y = @min(left_y, top_y - 50) - 6;

        if (self.bg != null) {
            // Glass: a frosted masthead panel behind the header stands in for
            // the hairline.
            try self.drawFrostedPanel(self.margin_left - 8, self.current_y, self.usable_width + 16, top_y + 18 - self.current_y, 12, 0.72);
        } else {
            // Accent hairline separator
            try content.drawLine(self.margin_left, self.current_y, right_x, self.current_y, self.accent_color, 0.5);
        }
        self.current_y -= 22;

        // Prepared-for / dates two-column block
        try self.drawPreparedForDates(content);
    }

    fn drawPreparedForDates(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        const col_right_x = self.margin_left + self.usable_width / 2 + 40;
        const top_y = self.current_y;

        // Left: PREPARED FOR
        try self.drawUppercaseLabel(content, self.data.labels.prepared_for, self.margin_left, top_y);
        if (self.data.client_name.len > 0) {
            try self.drawTextConverted(content, self.data.client_name, self.margin_left, top_y - 16, self.font_bold, 13, INK_BLACK);
        }
        if (self.data.client_address.len > 0) {
            // Use only first line / first segment as email/contact info
            var addr_end: usize = self.data.client_address.len;
            for (self.data.client_address, 0..) |c, i| {
                if (c == '\n') { addr_end = i; break; }
            }
            const addr = self.data.client_address[0..addr_end];
            try self.drawTextConverted(content, addr, self.margin_left, top_y - 30, self.font_regular, 10.5, MUTED_GREY);
        }

        // Right: DATE + VALID UNTIL
        if (self.data.date.len > 0) {
            try self.drawUppercaseLabel(content, self.data.labels.date, col_right_x, top_y);
            try self.drawTextConverted(content, self.data.date, col_right_x, top_y - 16, self.font_regular, 11, INK_BLACK);
        }
        if (self.data.valid_until.len > 0) {
            try self.drawUppercaseLabel(content, self.data.labels.valid_until, col_right_x + 140, top_y);
            try self.drawTextConverted(content, self.data.valid_until, col_right_x + 140, top_y - 16, self.font_regular, 11, INK_BLACK);
        }

        self.current_y = top_y - 48;
    }

    fn drawUppercaseLabel(self: *CleanQuoteRenderer, content: *document.ContentStream, label: []const u8, x: f32, y: f32) !void {
        try self.drawTextConverted(content, label, x, y, self.font_bold, 8.5, SUBTLE_GREY);
    }

    // ─── QR block (subtle, last-page bottom-right) ──────────────

    /// Draw a small black QR code with a tiny grey caption below it.
    /// Placed bottom-right of the content area, above the footer line.
    /// Called once on the final page after sections are rendered.
    fn drawQrBlock(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        const qr_id = self.qr_id orelse return;

        // QR size in points — keep it small and unobtrusive
        const qr_size_pt: f32 = 68;
        const caption_gap: f32 = 6;
        const caption_h: f32 = 10;

        // Caption text (from dashboard_text, else derive from doc type)
        const caption_raw = if (self.data.footer.dashboard_text.len > 0)
            self.data.footer.dashboard_text
        else
            deriveQrCaption(self.data.labels, self.data.reference);

        // Right-align QR to the content right margin
        const qr_x = self.page_width - self.margin_right - qr_size_pt;
        // Sit the QR just above the footer line (margin_bottom is the footer zone)
        const qr_y = self.margin_bottom + 10;

        try content.drawImage(qr_id, qr_x, qr_y, qr_size_pt, qr_size_pt);

        // Caption centred under the QR, uppercase subtle grey
        const upper_caption = try std.ascii.allocUpperString(self.allocator, caption_raw);
        defer self.allocator.free(upper_caption);
        const caption_font_size: f32 = 8;
        const caption_width = document.Font.helvetica.measureText(upper_caption, caption_font_size);
        const caption_x = qr_x + (qr_size_pt - caption_width) / 2;
        const caption_y = qr_y - caption_gap - caption_h + 2;
        try content.drawText(upper_caption, caption_x, caption_y, self.font_regular, caption_font_size, SUBTLE_GREY);
    }

    // ─── Footer (minimal, single grey line) ─────────────────────

    fn drawFooter(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        const y = self.margin_bottom - 20;

        // Build single footer line: COMPANY · COMPANY NO · WEBSITE
        var line: std.ArrayListUnmanaged(u8) = .empty;
        defer line.deinit(self.allocator);

        if (self.data.company_name.len > 0) {
            const upper = try std.ascii.allocUpperString(self.allocator, self.data.company_name);
            defer self.allocator.free(upper);
            try line.appendSlice(self.allocator, upper);
        }

        // Extract company number if present in address (look for pattern "No. XXXXX" or "CO. NO. XXX")
        // For now, keep it simple — caller can put it in the website or add a future field

        if (self.data.footer.website.len > 0) {
            if (line.items.len > 0) try line.appendSlice(self.allocator, "  \u{00B7}  ");
            const upper_web = try std.ascii.allocUpperString(self.allocator, self.data.footer.website);
            defer self.allocator.free(upper_web);
            try line.appendSlice(self.allocator, upper_web);
        }

        if (line.items.len > 0) {
            const line_width = document.Font.helvetica.measureText(line.items, 9);
            const x = (self.page_width - line_width) / 2;
            try self.drawTextConverted(content, line.items, x, y, self.font_regular, 9, SUBTLE_GREY);
        }

        // Page number (only if multi-page)
        if (self.total_pages > 1) {
            var buf: [32]u8 = undefined;
            const pg = try std.fmt.bufPrint(&buf, "{d} / {d}", .{ self.page_number, self.total_pages });
            const pg_width = document.Font.helvetica.measureText(pg, 9);
            try self.drawTextConverted(content, pg, self.page_width - self.margin_right - pg_width, y, self.font_regular, 9, SUBTLE_GREY);
        }
    }

    // ─── Sections ───────────────────────────────────────────────

    fn drawSections(self: *CleanQuoteRenderer, content: *document.ContentStream) !void {
        for (self.data.sections, 0..) |section, idx| {
            if (idx > 0) self.current_y -= 20;
            switch (section.section_type) {
                .text => try self.drawTextSection(content, section),
                .metrics => try self.drawMetricsSection(content, section),
                .table => try self.drawTableSection(content, section),
                .chart => try self.drawTextSection(content, section), // degrade chart to text
            }
        }
    }

    // Text section — plain prose, optional tiny uppercase label instead of heading.
    // Detects "What's Included" / "Next Steps" for special treatment.
    fn drawTextSection(self: *CleanQuoteRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        try self.checkPageBreak(content, 40);

        const is_whats_included = isWhatsIncluded(section.heading);
        const is_next_steps = isNextSteps(section.heading);

        if (is_whats_included) {
            // WHAT'S INCLUDED — tiny uppercase grey label, bullets with red dots
            try self.drawUppercaseLabel(content, self.data.labels.whats_included, self.margin_left, self.current_y);
            self.current_y -= 18;
            try self.drawBulletList(content, section.content);
        } else if (is_next_steps) {
            // NEXT STEPS — uppercase label then prose
            const upper = try std.ascii.allocUpperString(self.allocator, section.heading);
            defer self.allocator.free(upper);
            try self.drawUppercaseLabel(content, upper, self.margin_left, self.current_y);
            self.current_y -= 18;
            try self.drawProse(content, section.content, self.margin_left, self.usable_width);
        } else if (section.heading.len > 0) {
            // Intro / other — small bold heading (not a giant banner)
            try self.drawTextConverted(content, section.heading, self.margin_left, self.current_y, self.font_bold, 13, INK_BLACK);
            self.current_y -= 20;
            try self.drawProse(content, section.content, self.margin_left, self.usable_width);
        } else {
            // No heading — just prose
            try self.drawProse(content, section.content, self.margin_left, self.usable_width);
        }
    }

    fn isWhatsIncluded(heading: []const u8) bool {
        var buf: [64]u8 = undefined;
        const n = @min(heading.len, buf.len);
        for (heading[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
        const lower = buf[0..n];
        return std.mem.indexOf(u8, lower, "included") != null or
            std.mem.indexOf(u8, lower, "includes") != null;
    }

    fn isNextSteps(heading: []const u8) bool {
        var buf: [64]u8 = undefined;
        const n = @min(heading.len, buf.len);
        for (heading[0..n], 0..) |c, i| buf[i] = std.ascii.toLower(c);
        const lower = buf[0..n];
        return std.mem.indexOf(u8, lower, "next step") != null or
            std.mem.indexOf(u8, lower, "notes") != null or
            std.mem.indexOf(u8, lower, "terms") != null;
    }

    fn drawProse(self: *CleanQuoteRenderer, content: *document.ContentStream, text: []const u8, x: f32, max_width: f32) !void {
        if (text.len == 0) return;
        // Split on newlines, wrap each paragraph
        var lines_iter = std.mem.splitScalar(u8, text, '\n');
        while (lines_iter.next()) |para_raw| {
            const para = std.mem.trim(u8, para_raw, " \t\r");
            if (para.len == 0) {
                self.current_y -= 6; // blank line spacing
                continue;
            }
            const wrapped = try document.wrapText(self.allocator, para, .helvetica, 11.5, max_width);
            defer self.allocator.free(wrapped.lines);
            for (wrapped.lines) |line| {
                try self.checkPageBreak(content, 16);
                try self.drawTextConverted(content, line, x, self.current_y, self.font_regular, 11.5, INK_BLACK);
                self.current_y -= 15;
            }
            self.current_y -= 4; // paragraph gap
        }
    }

    fn drawBulletList(self: *CleanQuoteRenderer, content: *document.ContentStream, text: []const u8) !void {
        var lines_iter = std.mem.splitScalar(u8, text, '\n');
        while (lines_iter.next()) |line_raw| {
            var line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0) continue;
            // Strip markdown-style bullet prefix
            if (std.mem.startsWith(u8, line, "- ")) line = line[2..];
            if (std.mem.startsWith(u8, line, "* ")) line = line[2..];
            if (line.len > 0 and line[0] == 0xE2) {
                // Skip UTF-8 bullet prefix if present (• = E2 80 A2)
                if (line.len > 3) line = std.mem.trimStart(u8, line[3..], " \t");
            }

            try self.checkPageBreak(content, 18);

            // Red dot bullet
            const bullet_x = self.margin_left + 4;
            const bullet_y = self.current_y + 4;
            try content.drawCircle(bullet_x, bullet_y, 1.6, self.accent_color, null);

            // Wrap text after indent
            const text_x = self.margin_left + 16;
            const text_w = self.usable_width - 16;
            const wrapped = try document.wrapText(self.allocator, line, .helvetica, 11, text_w);
            defer self.allocator.free(wrapped.lines);

            for (wrapped.lines, 0..) |wline, i| {
                if (i > 0) {
                    try self.checkPageBreak(content, 16);
                }
                try self.drawTextConverted(content, wline, text_x, self.current_y, self.font_regular, 11, INK_BLACK);
                self.current_y -= 15;
            }
            self.current_y -= 2;
        }
    }

    // Metrics section — single rounded grey card with 2-col key-value list.
    fn drawMetricsSection(self: *CleanQuoteRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        if (section.metric_items.len == 0) return;

        // Compute card dimensions
        const item_h: f32 = 22;
        const card_padding: f32 = 14;
        const card_h: f32 = @as(f32, @floatFromInt(section.metric_items.len)) * item_h + card_padding * 2 - 6;
        const label_h: f32 = if (section.heading.len > 0) 16 else 0;

        // The label and its card move to the next page together.
        try self.checkPageBreak(content, label_h + card_h + 10);

        // Label
        if (section.heading.len > 0) {
            const upper = try std.ascii.allocUpperString(self.allocator, section.heading);
            defer self.allocator.free(upper);
            try self.drawUppercaseLabel(content, upper, self.margin_left, self.current_y);
            self.current_y -= label_h;
        }

        const card_x = self.margin_left;
        const card_w = self.usable_width;
        const card_top_y = self.current_y;
        const card_bottom_y = card_top_y - card_h;

        // Card background — light grey with border
        try content.drawRoundedRect(card_x, card_bottom_y, card_w, card_h, 8, CARD_BG);
        // Border hairline on rounded rect (approx — draw a rounded outline not trivial,
        // use thin strokes along each edge for minimal look)
        try content.drawLine(card_x, card_top_y, card_x + card_w, card_top_y, BORDER_GREY, 0.5);
        try content.drawLine(card_x, card_bottom_y, card_x + card_w, card_bottom_y, BORDER_GREY, 0.5);

        // Items — label left (grey), value right-aligned (black)
        var y = card_top_y - card_padding;
        for (section.metric_items) |item| {
            try self.drawTextConverted(content, item.label, card_x + card_padding, y - 10, self.font_regular, 10.5, MUTED_GREY);
            const val_width = document.Font.helvetica_bold.measureText(item.value, 11);
            try self.drawTextConverted(content, item.value, card_x + card_w - card_padding - val_width, y - 10, self.font_bold, 11, INK_BLACK);
            y -= item_h;
        }

        self.current_y = card_bottom_y - 8;
    }

    // Table section — hairline-separated pricing table, no fills, total in bold black.
    fn drawTableSection(self: *CleanQuoteRenderer, content: *document.ContentStream, section: ProposalSection) !void {
        try self.checkPageBreak(content, 80);

        const glass_on = self.bg != null;

        // Section label
        if (section.heading.len > 0) {
            const upper = try std.ascii.allocUpperString(self.allocator, section.heading);
            defer self.allocator.free(upper);
            try self.drawUppercaseLabel(content, upper, self.margin_left, self.current_y);
            // Glass: the card's top sits 25pt above the band titles, so the
            // label needs more room to stay clear of it.
            self.current_y -= if (glass_on) 36 else 20;
        }

        const desc_x = self.margin_left;
        const amount_x = self.page_width - self.margin_right;
        if (glass_on) {
            try self.drawGlassTableHeader(content);
        } else {
            // Column header — bold text with grey underline
            try self.drawTextConverted(content, self.data.labels.description, desc_x, self.current_y, self.font_bold, 10, INK_BLACK);
            const amt_hdr_width = document.Font.helvetica_bold.measureText(self.data.labels.amount, 10);
            try self.drawTextConverted(content, self.data.labels.amount, amount_x - amt_hdr_width, self.current_y, self.font_bold, 10, INK_BLACK);
            self.current_y -= 6;
            try content.drawLine(desc_x, self.current_y, amount_x, self.current_y, BORDER_GREY, 0.5);
            self.current_y -= 12;
        }

        // Items — each with 1px hairline separator beneath (in glass, not the
        // last: the card's edge closes the table)
        for (section.table_items, 0..) |item, item_index| {
            if (glass_on and self.current_y - 30 < self.margin_bottom) {
                // The rows carry on overleaf: close this page's card and open
                // a new one under a fresh header band.
                try self.closeTableCard(self.current_y + 2);
                try self.checkPageBreak(content, 30);
                try self.drawGlassTableHeader(content);
            }
            try self.checkPageBreak(content, 30);

            // Wrap description if too long
            const desc_max_w = self.usable_width - 100;
            const wrapped = try document.wrapText(self.allocator, item.description, .helvetica, 11, desc_max_w);
            defer self.allocator.free(wrapped.lines);

            const row_top = self.current_y;
            for (wrapped.lines, 0..) |line, i| {
                try self.drawTextConverted(content, line, desc_x, self.current_y - @as(f32, @floatFromInt(i)) * 14, self.font_regular, 11, INK_BLACK);
            }

            // Amount right-aligned on first row
            var amt_buf: [32]u8 = undefined;
            const amt_str = try formatGbp(&amt_buf, item.total);
            const amt_w = document.Font.helvetica.measureText(amt_str, 11);
            try content.drawText(amt_str, amount_x - amt_w, row_top, self.font_regular, 11, INK_BLACK);

            const row_height: f32 = @as(f32, @floatFromInt(wrapped.lines.len)) * 14 + 6;
            self.current_y = row_top - row_height;

            // Hairline separator
            if (!glass_on or item_index + 1 < section.table_items.len) {
                try content.drawLine(desc_x, self.current_y, amount_x, self.current_y, BORDER_GREY, 0.4);
            }
            self.current_y -= 10;
        }

        if (glass_on) {
            try self.closeTableCard(self.current_y + 2);
            self.current_y -= 14;
        }

        // Subtotal / Tax / Total
        const label_x = self.page_width - self.margin_right - 160;

        if (section.subtotal > 0 or section.tax_rate > 0) {
            try self.drawTextConverted(content, self.data.labels.subtotal, label_x, self.current_y, self.font_regular, 11, MUTED_GREY);
            var sub_buf: [32]u8 = undefined;
            const sub_str = try formatGbp(&sub_buf, section.subtotal);
            const sub_w = document.Font.helvetica.measureText(sub_str, 11);
            try content.drawText(sub_str, amount_x - sub_w, self.current_y, self.font_regular, 11, MUTED_GREY);
            self.current_y -= 16;

            if (section.tax_rate > 0) {
                var vat_lbl_buf: [64]u8 = undefined;
                const vat_pct = section.tax_rate * 100.0;
                var pct_buf: [32]u8 = undefined;
                const vat_lbl = std.fmt.bufPrint(&vat_lbl_buf, "{s} ({s}%)", .{ self.data.labels.vat_prefix, invoice.fmtQty(&pct_buf, vat_pct) }) catch return error.TextTooLong;
                try self.drawTextConverted(content, vat_lbl, label_x, self.current_y, self.font_regular, 11, MUTED_GREY);
                const vat_amount = section.subtotal * section.tax_rate;
                var vat_buf: [32]u8 = undefined;
                const vat_str = try formatGbp(&vat_buf, vat_amount);
                const vat_w = document.Font.helvetica.measureText(vat_str, 11);
                try content.drawText(vat_str, amount_x - vat_w, self.current_y, self.font_regular, 11, MUTED_GREY);
                self.current_y -= 16;
            }

            if (glass_on) {
                self.current_y -= 6;
            } else {
                // Hairline above total
                try content.drawLine(label_x, self.current_y + 4, amount_x, self.current_y + 4, BORDER_GREY, 0.6);
                self.current_y -= 4;
            }
        }

        if (section.total > 0) {
            var total_color = INK_BLACK;
            if (glass_on) {
                // Frosted chip in a deeper tint of the accent; dark ink on it.
                const primary = self.glassPrimary();
                try glass.drawPanel(&self.doc, &self.bg.?, label_x - 10, self.current_y - 6, amount_x + 8 - (label_x - 10), 22, 7, glass.mix(document.Color.white, primary, 0.30), 0.85, glass.mix(document.Color.white, primary, 0.22), 0.50, glass.mix(document.Color.white, primary, 0.14), 1.0);
                total_color = self.glassInk();
            }
            try self.drawTextConverted(content, self.data.labels.total, label_x, self.current_y, self.font_bold, 12, total_color);
            var tot_buf: [32]u8 = undefined;
            const tot_str = try formatGbp(&tot_buf, section.total);
            const tot_w = document.Font.helvetica_bold.measureText(tot_str, 12);
            try content.drawText(tot_str, amount_x - tot_w, self.current_y, self.font_bold, 12, total_color);
            self.current_y -= if (glass_on) 26 else 20;
        }

        // Notes prose
        if (section.notes) |notes| {
            if (notes.len > 0) {
                self.current_y -= 6;
                try self.drawProse(content, notes, self.margin_left, self.usable_width);
            }
        }
    }

    // ─── Render entrypoint ──────────────────────────────────────

    pub fn render(self: *CleanQuoteRenderer) ![]const u8 {
        // Generate QR code if dashboard URL is provided.
        // Bump bottom margin so QR + caption sit above the footer line without overlap.
        if (self.data.footer.dashboard_url.len > 0) {
            var qr_img = qrcode.encodeAndRender(
                self.allocator,
                self.data.footer.dashboard_url,
                4,
                .{ .ec_level = .M, .quiet_zone = 2 },
            ) catch null;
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
                // Reserve space for QR (68pt) + caption (10pt) + gap/footer (~25pt)
                self.margin_bottom = 110;
            }
        }

        // Decode the company logo (if any) up front so the header can lay out
        // around it. Same memory contract as proposal.zig: keep the decoded
        // bytes alive until the document is built (freed in deinit); JPEG pixel
        // data aliases decoded_bytes, PNG data is a fresh buffer we own.
        if (self.data.company_logo_base64) |logo_b64| {
            if (logo_b64.len > 0) {
                const result = try image.loadOptionalImage(self.allocator, logo_b64);
                if (result) |r| {
                    self.logo_decoded = r.decoded_bytes;
                    if (r.image.format != .jpeg) {
                        self.logo_pixels = @constCast(r.image.data);
                    }
                    self.logo_id = self.doc.addImage(r.image) catch null;
                    if (self.logo_id != null and r.image.height > 0) {
                        // Fit the mark to a small header box (max 40pt tall,
                        // 120pt wide), preserving the source aspect ratio.
                        const max_h: f32 = 40;
                        const max_w: f32 = 120;
                        const iw: f32 = @floatFromInt(r.image.width);
                        const ih: f32 = @floatFromInt(r.image.height);
                        var w = max_h * (iw / ih);
                        var h = max_h;
                        if (w > max_w) {
                            w = max_w;
                            h = max_w * (ih / iw);
                        }
                        self.logo_w = w;
                        self.logo_h = h;
                    }
                }
            }
        }
        if (self.logo_id == null) try warnings.noLogo(warnings.given(self.data.company_logo_base64), self.data.logo_required);

        var content = document.ContentStream.init(self.allocator);
        errdefer content.deinit();

        if (self.data.theme == .glass) {
            self.bg = document.ContentStream.init(self.allocator);
            try self.drawWash();
        }

        try self.drawHeader(&content);
        try self.drawSections(&content);

        // QR goes on the final page only, bottom-right above footer
        if (self.qr_id != null) {
            try self.drawQrBlock(&content);
        }

        // Save final page
        try self.commitPage(&content);
        content.buffer = .empty;

        self.total_pages = @intCast(self.pages.items.len);

        // Render footers and add to document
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

/// Generate a clean quote PDF from pre-parsed data.
/// Returns a buffer owned by `allocator` (caller must free).
pub fn generateCleanQuote(allocator: std.mem.Allocator, data: ProposalData) ![]u8 {
    var renderer = CleanQuoteRenderer.init(allocator, data);
    defer renderer.deinit();
    const bytes = try renderer.render();
    return try allocator.dupe(u8, bytes);
}

/// Generate a clean quote PDF from JSON input. Same schema as proposal.
pub fn generateCleanQuoteFromJson(allocator: std.mem.Allocator, json_str: []const u8) ![]u8 {
    // Use an arena for all the transient JSON-derived allocations — the renderer
    // copies what it needs into the PDF output buffer, then we return a single
    // allocation owned by the caller's allocator.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const data = try parseProposalJsonLocal(arena_alloc, json_str);
    var renderer = CleanQuoteRenderer.init(arena_alloc, data);
    defer renderer.deinit();

    const pdf = try renderer.render();
    return try allocator.dupe(u8, pdf);
}

// Local JSON parser — mirrors proposal.zig's parseProposalJson but stays
// self-contained so this module has no dependency on proposal internals.
fn parseProposalJsonLocal(allocator: std.mem.Allocator, json_str: []const u8) !ProposalData {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_str, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    const root = parsed.value.object;

    // Strict schema validation — fail fast with a specific error instead of
    // rendering a blank page. A clean quote shares the proposal data shape and
    // is meaningless without the sender identity (`company_name`) and at least
    // one content section (`sections`).
    {
        const cn = root.get("company_name") orelse return error.MissingCompanyName;
        if (cn != .string or cn.string.len == 0) return error.MissingCompanyName;
        const secs = root.get("sections") orelse return error.MissingSections;
        if (secs != .array or secs.array.items.len == 0) return error.MissingSections;
    }

    try proposal.checkSectionAmounts(root);

    var data = ProposalData{};

    data.company_name = try dupeStr(allocator, root, "company_name", "");
    data.company_address = try dupeStr(allocator, root, "company_address", "");
    // Optional logo — raw base64, data: URL, or a file path (loadImageFlexible
    // resolves all three). Stays null when absent/empty so the header degrades
    // gracefully to text-only.
    data.company_logo_base64 = dupeOptStr(allocator, root, "company_logo_base64") catch null;
    data.logo_required = try jv.logoRequired(root);
    data.client_name = try dupeStr(allocator, root, "client_name", "");
    data.client_address = try dupeStr(allocator, root, "client_address", "");
    data.reference = try dupeStr(allocator, root, "reference", "");
    data.date = try dupeStr(allocator, root, "date", "");
    data.valid_until = try dupeStr(allocator, root, "valid_until", "");

    // Colour fields (hex strings). title_color falls back to primary_color.
    if (root.get("primary_color")) |v| {
        if (v == .string) data.primary_color = try allocator.dupe(u8, v.string);
    }
    if (root.get("secondary_color")) |v| {
        if (v == .string) data.secondary_color = try allocator.dupe(u8, v.string);
    }
    if (root.get("title_color")) |v| {
        if (v == .string) data.title_color = try allocator.dupe(u8, v.string);
    }
    if (root.get("theme")) |v| {
        if (v == .string and std.ascii.eqlIgnoreCase(v.string, "glass")) data.theme = .glass;
    }

    // Fixed drawn labels — optional "labels" object; any field present
    // overrides its English default (arena-allocated, freed with the arena).
    if (root.get("labels")) |lv| {
        if (lv == .object) {
            inline for (comptime fieldNamesOf(QuoteLabels)) |f_name| {
                if (lv.object.get(f_name)) |v| {
                    if (v == .string) @field(data.labels, f_name) = try allocator.dupe(u8, v.string);
                }
            }
        }
    }

    // Footer
    if (root.get("footer")) |f| {
        if (f == .object) {
            data.footer = .{
                .phone = try dupeStr(allocator, f.object, "phone", ""),
                .email = try dupeStr(allocator, f.object, "email", ""),
                .website = try dupeStr(allocator, f.object, "website", ""),
                .dashboard_text = try dupeStr(allocator, f.object, "dashboard_text", ""),
                .dashboard_url = try dupeStr(allocator, f.object, "dashboard_url", ""),
            };
        }
    }

    // Sections
    if (root.get("sections")) |s| {
        if (s == .array) {
            const arr = s.array.items;
            const sections_buf = try allocator.alloc(ProposalSection, arr.len);

            for (arr, 0..) |sec_val, i| {
                if (sec_val != .object) {
                    sections_buf[i] = .{};
                    continue;
                }
                const obj = sec_val.object;

                const type_str = try dupeStr(allocator, obj, "type", "text");
                const sec_type: proposal.SectionType = if (std.mem.eql(u8, type_str, "metrics"))
                    .metrics
                else if (std.mem.eql(u8, type_str, "table"))
                    .table
                else if (std.mem.eql(u8, type_str, "chart"))
                    .chart
                else
                    .text;

                var section = ProposalSection{
                    .section_type = sec_type,
                    .heading = try dupeStr(allocator, obj, "heading", ""),
                    .content = try dupeStr(allocator, obj, "content", ""),
                    .subtotal = getFloat(obj, "subtotal"),
                    .tax_rate = getFloat(obj, "tax_rate"),
                    .total = getFloat(obj, "total"),
                    .notes = dupeOptStr(allocator, obj, "notes") catch null,
                };

                // metric_items
                if (obj.get("metric_items")) |mi| {
                    if (mi == .array) {
                        const marr = mi.array.items;
                        const mbuf = try allocator.alloc(MetricItem, marr.len);
                        for (marr, 0..) |mv, j| {
                            if (mv == .object) {
                                mbuf[j] = .{
                                    .label = try dupeStr(allocator, mv.object, "label", ""),
                                    .value = try dupeStr(allocator, mv.object, "value", ""),
                                };
                            } else mbuf[j] = .{};
                        }
                        section.metric_items = mbuf;
                    }
                }

                // table_items
                if (obj.get("table_items")) |ti| {
                    if (ti == .array) {
                        const tarr = ti.array.items;
                        const tbuf = try allocator.alloc(TableItem, tarr.len);
                        for (tarr, 0..) |tv, j| {
                            if (tv == .object) {
                                tbuf[j] = .{
                                    .description = try dupeStr(allocator, tv.object, "description", ""),
                                    .quantity = getFloat(tv.object, "quantity"),
                                    .unit_price = getFloat(tv.object, "unit_price"),
                                    .total = getFloat(tv.object, "total"),
                                };
                            } else tbuf[j] = .{};
                        }
                        section.table_items = tbuf;
                    }
                }

                sections_buf[i] = section;
            }
            data.sections = sections_buf;
        }
    }

    return data;
}

fn dupeStr(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8, default: []const u8) ![]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return try allocator.dupe(u8, v.string);
    }
    return try allocator.dupe(u8, default);
}

fn dupeOptStr(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string and v.string.len > 0) return try allocator.dupe(u8, v.string);
    }
    return null;
}

fn getFloat(obj: std.json.ObjectMap, key: []const u8) f64 {
    if (obj.get(key)) |v| {
        return switch (v) {
            .float => v.float,
            .integer => @floatFromInt(v.integer),
            // An amount sent as "12.50" is that amount, not zero.
            else => (jv.number(v) catch null) orelse 0,
        };
    }
    return 0;
}

/// Field names of a struct or enum type. Zig 0.17 replaced `@typeInfo(T).@"struct".fields`
/// with `field_names`; this spelling compiles on 0.16 and 0.17.
fn fieldNamesOf(comptime T: type) []const [:0]const u8 {
    return comptime switch (@typeInfo(T)) {
        inline .@"struct", .@"enum" => |info| if (@hasField(@TypeOf(info), "field_names")) info.field_names else blk: {
            var names: [info.fields.len][:0]const u8 = undefined;
            for (&names, info.fields) |*n, f| n.* = f.name;
            const final = names;
            break :blk &final;
        },
        else => unreachable,
    };
}

/// "£1,234.50": pounds with thousands separators and two decimals.
fn formatGbp(buf: []u8, amount: f64) ![]const u8 {
    const total_pence: u64 = @intFromFloat(@round(@abs(amount) * 100.0));
    var digits_buf: [24]u8 = undefined;
    const digits = try std.fmt.bufPrint(&digits_buf, "{d}", .{total_pence / 100});
    const pound = "\u{00A3}";
    if (buf.len < 1 + pound.len + digits.len + digits.len / 3 + 3) return error.NoSpaceLeft;
    var w: usize = 0;
    if (amount < 0 and total_pence > 0) {
        buf[w] = '-';
        w += 1;
    }
    @memcpy(buf[w .. w + pound.len], pound);
    w += pound.len;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            buf[w] = ',';
            w += 1;
        }
        buf[w] = d;
        w += 1;
    }
    const frac = try std.fmt.bufPrint(buf[w..], ".{d:0>2}", .{total_pence % 100});
    return buf[0 .. w + frac.len];
}

test "formatGbp groups thousands and keeps pence" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\u{00A3}7,500.00", try formatGbp(&buf, 7500));
    try std.testing.expectEqualStrings("\u{00A3}24,500.00", try formatGbp(&buf, 24500));
    try std.testing.expectEqualStrings("\u{00A3}960.00", try formatGbp(&buf, 960));
    try std.testing.expectEqualStrings("\u{00A3}1,234,567.89", try formatGbp(&buf, 1234567.891));
    try std.testing.expectEqualStrings("-\u{00A3}660.00", try formatGbp(&buf, -660));
    try std.testing.expectEqualStrings("\u{00A3}0.00", try formatGbp(&buf, 0));
}

// ─── Glass theme ─────────────────────────────────────────────────────────────

const TestItem = struct { description: []const u8, quantity: f64 = 1, unit_price: f64, total: f64 };
const TestSection = struct {
    type: []const u8 = "table",
    heading: []const u8,
    table_items: []const TestItem,
    subtotal: f64,
    tax_rate: f64 = 0,
    total: f64,
};
const TestQuote = struct {
    company_name: []const u8 = "CRG Direct",
    primary_color: []const u8 = "#2f6b3a",
    secondary_color: []const u8 = "#1e3a2f",
    theme: ?[]const u8 = null,
    sections: []const TestSection,
};

/// A clean quote with one table of `rows` lines, rendered to PDF bytes.
fn renderTestQuote(allocator: std.mem.Allocator, theme: ?[]const u8, rows: usize) ![]u8 {
    const items = try allocator.alloc(TestItem, rows);
    defer allocator.free(items);
    for (items) |*it| it.* = .{ .description = "Canadian Solar 455W panel", .unit_price = 75.6, .total = 75.6 };
    const sections = [_]TestSection{.{ .heading = "Components", .table_items = items, .subtotal = 75.6 * @as(f64, @floatFromInt(rows)), .total = 75.6 * @as(f64, @floatFromInt(rows)) }};
    const json = try std.json.Stringify.valueAlloc(allocator, TestQuote{ .theme = theme, .sections = &sections }, .{ .emit_null_optional_fields = false });
    defer allocator.free(json);
    return generateCleanQuoteFromJson(allocator, json);
}

test "glass is opt-in: only theme glass turns it on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "\"company_name\": \"A\", \"sections\": [{\"type\": \"text\", \"heading\": \"h\", \"content\": \"c\"}]";
    try std.testing.expectEqual(proposal.CleanTheme.glass, (try parseProposalJsonLocal(a, "{" ++ body ++ ", \"theme\": \"glass\"}")).theme);
    try std.testing.expectEqual(proposal.CleanTheme.glass, (try parseProposalJsonLocal(a, "{" ++ body ++ ", \"theme\": \"Glass\"}")).theme);
    try std.testing.expectEqual(proposal.CleanTheme.plain, (try parseProposalJsonLocal(a, "{" ++ body ++ "}")).theme);
    try std.testing.expectEqual(proposal.CleanTheme.plain, (try parseProposalJsonLocal(a, "{" ++ body ++ ", \"theme\": \"squircle\"}")).theme);
    try std.testing.expectEqual(proposal.CleanTheme.plain, (try parseProposalJsonLocal(a, "{" ++ body ++ ", \"theme\": 3}")).theme);
}

test "a plain clean quote paints no glass, whatever unknown theme it names" {
    const allocator = std.testing.allocator;
    const plain = try renderTestQuote(allocator, null, 5);
    defer allocator.free(plain);
    const unknown = try renderTestQuote(allocator, "squircle", 5);
    defer allocator.free(unknown);
    try std.testing.expectEqualSlices(u8, plain, unknown);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain, " sh\n"));
}

test "glass washes every page and gives each page of rows its own card" {
    const allocator = std.testing.allocator;
    // Enough rows to run the table over several pages.
    const pdf = try renderTestQuote(allocator, "glass", 90);
    defer allocator.free(pdf);

    const pages = std.mem.count(u8, pdf, "/Type /Page /Parent");
    try std.testing.expect(pages >= 3);

    // The wash is the only shading painted inside a full-page clip.
    var clip = document.ContentStream.init(allocator);
    defer clip.deinit();
    try clip.clipRect(0, 0, document.A4_WIDTH, document.A4_HEIGHT);
    try std.testing.expectEqual(pages, std.mem.count(u8, pdf, clip.getContent()));

    // Sheens: one per glass panel. Page 1 has the masthead, every page a
    // header band and a table card, and the last page the TOTAL chip.
    const sheens = std.mem.count(u8, pdf, " sh\n") - pages;
    try std.testing.expectEqual(1 + 2 * pages + 1, sheens);
}
