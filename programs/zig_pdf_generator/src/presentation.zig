//! Presentation/Canvas Document Renderer
//!
//! Generates freeform documents like pitch decks, presentations, and
//! canvas-style layouts where elements are positioned absolutely.
//!
//! Features:
//! - Multiple pages with custom backgrounds
//! - Positioned text elements with font, size, color, alignment
//! - Tables with headers, styling, borders
//! - Images with positioning and sizing
//! - Shapes (rectangles, circles, lines)
//! - Bullet lists
//!
//! JSON Schema:
//! {
//!   "page_size": { "width": 1920, "height": 1080 },
//!   "pages": [
//!     {
//!       "page_size": { "width": 1080, "height": 1920 },   // this page only; optional
//!       "background_color": "#1a1a2e",
//!       "elements": [
//!         { "type": "text", "content": "Title", "x": 100, "y": 100, ... },
//!         { "type": "table", "x": 100, "y": 200, "columns": [...], "rows": [...] },
//!         { "type": "image", "base64": "...", "x": 500, "y": 100, ... },
//!         { "type": "shape", "shape": "rectangle", "x": 50, "y": 50, ... },
//!         { "type": "text_field", "name": "ze", "x": 50, "y": 300, "width": 80, "height": 18 },
//!         { "type": "checkbox", "name": "rcd_ok", "x": 150, "y": 300, "checked": false }
//!       ]
//!     }
//!   ]
//! }

const std = @import("std");
const warnings = @import("warnings.zig");
const jv = @import("jv.zig");
const document = @import("document.zig");
const image_mod = @import("image.zig");
const types = @import("types.zig");

// =============================================================================
// Data Structures
// =============================================================================

pub const PageSize = struct {
    width: f32 = 1920, // Default to 1080p landscape
    height: f32 = 1080,

    pub const hd_landscape = PageSize{ .width = 1920, .height = 1080 };
    pub const hd_portrait = PageSize{ .width = 1080, .height = 1920 };
    pub const a4_landscape = PageSize{ .width = document.A4_HEIGHT, .height = document.A4_WIDTH };
    pub const a4_portrait = PageSize{ .width = document.A4_WIDTH, .height = document.A4_HEIGHT };
    pub const letter_landscape = PageSize{ .width = document.LETTER_HEIGHT, .height = document.LETTER_WIDTH };
    pub const letter_portrait = PageSize{ .width = document.LETTER_WIDTH, .height = document.LETTER_HEIGHT };
};

pub const TextAlign = enum {
    left,
    center,
    right,
};

pub const FontWeight = enum {
    normal,
    bold,
};

pub const FontStyle = enum {
    normal,
    italic,
};

pub const TextElement = struct {
    content: []const u8 = "",
    x: f32 = 0,
    y: f32 = 0,
    font_size: f32 = 24,
    font_weight: FontWeight = .normal,
    font_style: FontStyle = .normal,
    color: []const u8 = "#000000",
    text_align: TextAlign = .left,
    max_width: ?f32 = null, // For text wrapping
    line_height: f32 = 1.4,
};

pub const BulletList = struct {
    items: []const []const u8 = &[_][]const u8{},
    x: f32 = 0,
    y: f32 = 0,
    font_size: f32 = 18,
    color: []const u8 = "#000000",
    bullet_color: []const u8 = "#2563eb",
    line_spacing: f32 = 8,
    indent: f32 = 20,
};

pub const TableCell = struct {
    content: []const u8 = "",
    text_align: TextAlign = .left,
    color: ?[]const u8 = null, // Override cell color
    bg_color: ?[]const u8 = null, // Cell background
};

pub const TableElement = struct {
    x: f32 = 0,
    y: f32 = 0,
    columns: []const []const u8 = &[_][]const u8{}, // Column headers
    rows: []const []const TableCell = &[_][]const TableCell{}, // Row data
    column_widths: ?[]const f32 = null, // Optional fixed widths
    header_bg_color: []const u8 = "#2563eb",
    header_text_color: []const u8 = "#ffffff",
    row_bg_color: []const u8 = "#ffffff",
    alt_row_bg_color: ?[]const u8 = "#f8f9fa",
    text_color: []const u8 = "#000000",
    border_color: []const u8 = "#e0e0e0",
    border_width: f32 = 1,
    font_size: f32 = 14,
    header_font_size: f32 = 14,
    padding: f32 = 10,
    row_height: f32 = 36,
    header_height: f32 = 40,
};

pub const ImageElement = struct {
    base64: []const u8 = "",
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 100,
    height: f32 = 100,
    // If only one dimension specified, maintain aspect ratio
    maintain_aspect: bool = true,
};

pub const ShapeType = enum {
    rectangle,
    rounded_rectangle,
    circle,
    ellipse,
    line,
};

pub const ShapeElement = struct {
    shape: ShapeType = .rectangle,
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 100,
    height: f32 = 100,
    // For circles: x,y is center, width is radius
    // For lines: x,y is start, width,height is end point offset
    fill_color: ?[]const u8 = null,
    stroke_color: ?[]const u8 = "#000000",
    stroke_width: f32 = 1,
    corner_radius: f32 = 0, // For rounded_rectangle
    opacity: f32 = 1.0,
};

/// A fillable form field: a box a reader types into (`text_field`) or ticks
/// (`checkbox`) in any PDF viewer. `x`, `y` is the top-left corner, like every
/// other element. See document.FormField for what each entry writes.
pub const FormFieldElement = struct {
    name: []const u8 = "",
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 120,
    height: f32 = 18,
    value: []const u8 = "",
    checked: bool = false,
    font_size: f32 = 10,
    text_color: []const u8 = "#000000",
    text_align: TextAlign = .left,
    multiline: bool = false,
    max_length: u32 = 0,
    border_color: ?[]const u8 = "#666666",
    border_width: f32 = 1,
    background_color: ?[]const u8 = null,
    tooltip: []const u8 = "",
    read_only: bool = false,
    required: bool = false,
};

pub const ElementType = enum {
    text,
    bullet_list,
    table,
    image,
    shape,
    text_field,
    checkbox,
};

pub const Element = union(ElementType) {
    text: TextElement,
    bullet_list: BulletList,
    table: TableElement,
    image: ImageElement,
    shape: ShapeElement,
    text_field: FormFieldElement,
    checkbox: FormFieldElement,
};

pub const Page = struct {
    /// This page's size; null takes the presentation's.
    page_size: ?PageSize = null,
    background_color: ?[]const u8 = null,
    elements: []const Element = &[_]Element{},
};

pub const PresentationData = struct {
    page_size: PageSize = .{},
    pages: []const Page = &[_]Page{},
    // Global styling defaults
    default_font_size: f32 = 24,
    default_text_color: []const u8 = "#000000",
    default_background: []const u8 = "#ffffff",
    crypto_payment: ?types.CryptoPaymentBlock = null,
};

// =============================================================================
// Presentation Renderer
// =============================================================================

pub const PresentationRenderer = struct {
    allocator: std.mem.Allocator,
    doc: document.PdfDocument,
    data: PresentationData,
    content: ?*document.ContentStream = null,

    // Coordinate system: y=0 is top of page (we convert to PDF coordinates internally)
    page_height: f32 = 1080,
    crypto_qr_pixels: ?[]u8 = null,
    // Decoded image bytes must outlive doc.build(): addImage stores a slice that
    // aliases these buffers (it does not copy). Freeing them per-renderImage (the
    // old `defer free`) left doc.images[*].data dangling → use-after-free segfault
    // at build time. Retain here; freed in deinit, which runs after render().
    image_bufs: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, data: PresentationData) PresentationRenderer {
        const doc = document.PdfDocument.init(allocator);

        return PresentationRenderer{
            .allocator = allocator,
            .doc = doc,
            .data = data,
            .page_height = data.page_size.height,
        };
    }

    pub fn deinit(self: *PresentationRenderer) void {
        // Free all allocated data from JSON parsing
        for (self.data.pages) |page| {
            for (page.elements) |elem| {
                switch (elem) {
                    .table => |table| {
                        if (table.columns.len > 0) {
                            self.allocator.free(@constCast(table.columns));
                        }
                        if (table.column_widths) |widths| {
                            if (widths.len > 0) {
                                self.allocator.free(@constCast(widths));
                            }
                        }
                        for (table.rows) |row| {
                            if (row.len > 0) {
                                self.allocator.free(@constCast(row));
                            }
                        }
                        if (table.rows.len > 0) {
                            self.allocator.free(@constCast(table.rows));
                        }
                    },
                    .bullet_list => |list| {
                        if (list.items.len > 0) {
                            self.allocator.free(@constCast(list.items));
                        }
                    },
                    else => {},
                }
            }
            if (page.elements.len > 0) {
                self.allocator.free(@constCast(page.elements));
            }
        }
        if (self.data.pages.len > 0) {
            self.allocator.free(@constCast(self.data.pages));
        }

        if (self.crypto_qr_pixels) |p| {
            self.allocator.free(p);
        }

        // Free retained decoded image buffers (kept alive for doc.build()).
        for (self.image_bufs.items) |buf| self.allocator.free(buf);
        self.image_bufs.deinit(self.allocator);

        self.doc.deinit();
    }

    fn renderCryptoPaymentPage(self: *PresentationRenderer) !void {
        const cp = self.data.crypto_payment orelse return;

        const network = cp.getNetwork();
        const network_color = document.Color.fromHex(network.color());
        const network_name = network.displayName();
        const symbol = if (cp.currency.len > 0) cp.currency else network.symbol();
        const wallet = cp.to_address;
        if (wallet.len == 0) return;

        const amount_str = if (cp.amount.len > 0) cp.amount else null;

        var content = document.ContentStream.init(self.allocator);
        defer content.deinit();

        // Dark background for a gorgeous pitch deck / presentation feel
        const bg_color = document.Color.fromHex("#0f172a"); // slate-900
        try content.drawRect(0, 0, self.data.page_size.width, self.data.page_size.height, bg_color, null);

        // Center card configuration
        const card_width: f32 = 800;
        const card_height: f32 = 500;
        const card_x = (self.data.page_size.width - card_width) / 2;
        const card_y = (self.data.page_size.height - card_height) / 2;

        // Draw card background (slate-800) with thin border (slate-700)
        try content.drawRect(card_x, card_y, card_width, card_height, document.Color.fromHex("#1e293b"), document.Color.fromHex("#334155"));

        // Content layout within the card
        const content_center_x = self.data.page_size.width / 2;
        var current_text_y = card_y + card_height - 60;

        // Title
        try self.drawTextCentred(&content, "Payment Details (Cryptocurrency)", content_center_x, current_text_y, .helvetica_bold, 28, document.Color.fromHex("#ffffff"));
        current_text_y -= 45;

        // Subtitle details
        var details_buf: [128]u8 = undefined;
        const details_text = if (amount_str) |amt|
            std.fmt.bufPrint(&details_buf, "Please scan or send exactly {s} {s} on {s} network", .{ amt, symbol, network_name }) catch return error.TextTooLong
        else
            std.fmt.bufPrint(&details_buf, "Please scan or send {s} on {s} network", .{ symbol, network_name }) catch return error.TextTooLong;

        try self.drawTextCentred(&content, details_text, content_center_x, current_text_y, .helvetica, 18, document.Color.fromHex("#94a3b8"));
        current_text_y -= 50;

        // To Address label
        try self.drawTextCentred(&content, "To Address:", content_center_x, current_text_y, .helvetica_bold, 14, document.Color.fromHex("#64748b"));
        current_text_y -= 25;

        // To Address value
        try self.drawTextCentred(&content, wallet, content_center_x, current_text_y, .helvetica, 15, network_color);
        current_text_y -= 40;

        if (cp.from_address.len > 0) {
            try self.drawTextCentred(&content, "From Address:", content_center_x, current_text_y, .helvetica_bold, 14, document.Color.fromHex("#64748b"));
            current_text_y -= 25;
            try self.drawTextCentred(&content, cp.from_address, content_center_x, current_text_y, .helvetica, 13, document.Color.fromHex("#cbd5e1"));
            current_text_y -= 40;
        }

        // QR code centered at the bottom of the card
        var uri_buf: [512]u8 = undefined;
        const uri = blk: {
            switch (network) {
                .bitcoin => {
                    if (amount_str) |amt| {
                        if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "bitcoin:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                    }
                    break :blk std.fmt.bufPrint(&uri_buf, "bitcoin:{s}", .{wallet}) catch return error.TextTooLong;
                },
                .ethereum, .polygon, .bnb => {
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
                .litecoin => {
                    if (amount_str) |amt| {
                        if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "litecoin:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                    }
                    break :blk std.fmt.bufPrint(&uri_buf, "litecoin:{s}", .{wallet}) catch return error.TextTooLong;
                },
                .dogecoin => {
                    if (amount_str) |amt| {
                        if (amt.len > 0) break :blk std.fmt.bufPrint(&uri_buf, "dogecoin:{s}?amount={s}", .{ wallet, amt }) catch return error.TextTooLong;
                    }
                    break :blk std.fmt.bufPrint(&uri_buf, "dogecoin:{s}", .{wallet}) catch return error.TextTooLong;
                },
                else => {
                    break :blk wallet;
                },
            }
        };

        // Generate native QR code
        const qrcode = @import("qrcode.zig");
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
                const qr_size: f32 = 180;
                const qr_x = content_center_x - (qr_size / 2);
                const qr_y = card_y + 30;
                try content.drawImage(qr_id, qr_x, qr_y, qr_size, qr_size);
            } else |_| {}
        } else |_| {}

        try self.doc.addPageWithSize(&content, self.data.page_size.width, self.data.page_size.height);
    }

    fn drawTextCentred(
        self: *PresentationRenderer,
        content: *document.ContentStream,
        text: []const u8,
        center_x: f32,
        y: f32,
        font: document.Font,
        font_size: f32,
        color: document.Color,
    ) !void {
        const font_id = self.doc.getFontId(font);
        const width = self.measureTextWidth(text, font, font_size);
        const x = center_x - (width / 2.0);
        try content.drawText(text, x, y, font_id, font_size, color);
    }

    /// Convert from top-down Y coordinate to PDF bottom-up coordinate
    fn toPdfY(self: *PresentationRenderer, y: f32) f32 {
        return self.page_height - y;
    }

    /// Render the presentation and return PDF bytes
    pub fn render(self: *PresentationRenderer) ![]const u8 {
        for (self.data.pages) |page| {
            try self.renderPage(page);
        }
        self.page_height = self.data.page_size.height;

        if (self.data.crypto_payment != null) {
            try self.renderCryptoPaymentPage();
        }

        return try self.doc.build();
    }

    fn renderPage(self: *PresentationRenderer, page: Page) !void {
        var content = document.ContentStream.init(self.allocator);
        defer content.deinit();

        const size = page.page_size orelse self.data.page_size;
        self.page_height = size.height; // toPdfY measures down from this page's top

        // Draw background
        const bg_color = page.background_color orelse self.data.default_background;
        const color = document.Color.fromHex(bg_color);
        try content.drawRect(0, 0, size.width, size.height, color, null);

        // Get font IDs we'll need
        const font_regular = self.doc.getFontId(.helvetica);
        const font_bold = self.doc.getFontId(.helvetica_bold);
        const font_italic = self.doc.getFontId(.helvetica_oblique);
        const font_bold_italic = self.doc.getFontId(.helvetica_bold_oblique);

        // Render elements in order (later elements draw on top)
        for (page.elements) |element| {
            switch (element) {
                .text => |text| try self.renderText(&content, text, font_regular, font_bold, font_italic, font_bold_italic),
                .bullet_list => |list| try self.renderBulletList(&content, list, font_regular),
                .table => |table| try self.renderTable(&content, table, font_regular, font_bold),
                .image => |img| try self.renderImage(&content, img),
                .shape => |shape| try self.renderShape(&content, shape),
                .text_field => |f| try self.addFormField(f, .text),
                .checkbox => |f| try self.addFormField(f, .checkbox),
            }
        }

        try self.doc.addPageWithSize(&content, size.width, size.height);
    }

    /// Record a form field on the page being rendered (it is added to the
    /// document after its elements, so its index is the current page count).
    fn addFormField(self: *PresentationRenderer, f: FormFieldElement, kind: document.FormField.Kind) !void {
        try self.doc.addFormField(.{
            .kind = kind,
            .name = f.name,
            .page = self.doc.page_count,
            .x = f.x,
            .y = self.toPdfY(f.y) - f.height,
            .width = f.width,
            .height = f.height,
            .value = f.value,
            .checked = f.checked,
            .font_size = f.font_size,
            .text_color = document.Color.fromHex(f.text_color),
            .text_align = switch (f.text_align) {
                .left => .left,
                .center => .center,
                .right => .right,
            },
            .multiline = f.multiline,
            .max_length = f.max_length,
            .border_color = if (f.border_color) |c| document.Color.fromHex(c) else null,
            .border_width = f.border_width,
            .background_color = if (f.background_color) |c| document.Color.fromHex(c) else null,
            .tooltip = f.tooltip,
            .read_only = f.read_only,
            .required = f.required,
        });
    }

    fn renderText(
        self: *PresentationRenderer,
        content: *document.ContentStream,
        text: TextElement,
        font_regular: []const u8,
        font_bold: []const u8,
        font_italic: []const u8,
        font_bold_italic: []const u8,
    ) !void {
        const color = document.Color.fromHex(text.color);

        const font_id = switch (text.font_weight) {
            .bold => switch (text.font_style) {
                .italic => font_bold_italic,
                .normal => font_bold,
            },
            .normal => switch (text.font_style) {
                .italic => font_italic,
                .normal => font_regular,
            },
        };

        const font_enum: document.Font = switch (text.font_weight) {
            .bold => switch (text.font_style) {
                .italic => .helvetica_bold_oblique,
                .normal => .helvetica_bold,
            },
            .normal => switch (text.font_style) {
                .italic => .helvetica_oblique,
                .normal => .helvetica,
            },
        };

        // Y coordinate represents the text baseline position
        // (decorative lines placed below Y will appear below the text)
        const pdf_y = self.toPdfY(text.y);

        if (text.max_width) |max_w| {
            // Word-wrapped text
            try self.renderWrappedText(content, text.content, text.x, pdf_y, max_w, text.font_size, text.line_height, text.text_align, font_enum, font_id, color);
        } else {
            // Single line - handle alignment
            var x = text.x;
            if (text.text_align != .left) {
                const width = self.measureTextWidth(text.content, font_enum, text.font_size);
                switch (text.text_align) {
                    .center => x = text.x - width / 2,
                    .right => x = text.x - width,
                    .left => {},
                }
            }
            try content.drawText(text.content, x, pdf_y, font_id, text.font_size, color);
        }
    }

    fn renderWrappedText(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        text_content: []const u8,
        x: f32,
        start_y: f32,
        max_width: f32,
        font_size: f32,
        line_height: f32,
        text_align_param: TextAlign,
        font: document.Font,
        font_id: []const u8,
        color: document.Color,
    ) !void {
        var y = start_y;
        const line_spacing = font_size * line_height;

        // Simple word wrapping
        var line_start: usize = 0;
        var last_space: usize = 0;
        var current_width: f32 = 0;

        for (text_content, 0..) |char, i| {
            if (char == ' ') {
                last_space = i;
            }
            if (char == '\n') {
                // Explicit line break
                const line = text_content[line_start..i];
                try self.drawAlignedLine(stream, line, x, y, max_width, text_align_param, font, font_id, font_size, color);
                y -= line_spacing;
                line_start = i + 1;
                current_width = 0;
                continue;
            }

            current_width += @as(f32, @floatFromInt(font.charWidth(char))) * font_size / 1000.0;

            if (current_width > max_width and last_space > line_start) {
                // Wrap at last space
                const line = text_content[line_start..last_space];
                try self.drawAlignedLine(stream, line, x, y, max_width, text_align_param, font, font_id, font_size, color);
                y -= line_spacing;
                line_start = last_space + 1;
                current_width = self.measureTextWidth(text_content[line_start .. i + 1], font, font_size);
            }
        }

        // Draw remaining text
        if (line_start < text_content.len) {
            const line = text_content[line_start..];
            try self.drawAlignedLine(stream, line, x, y, max_width, text_align_param, font, font_id, font_size, color);
        }
    }

    fn drawAlignedLine(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        line: []const u8,
        x: f32,
        y: f32,
        max_width: f32,
        text_align_param: TextAlign,
        font: document.Font,
        font_id: []const u8,
        font_size: f32,
        color: document.Color,
    ) !void {
        const width = self.measureTextWidth(line, font, font_size);
        const draw_x = switch (text_align_param) {
            .left => x,
            .center => x + (max_width - width) / 2,
            .right => x + max_width - width,
        };
        try stream.drawText(line, draw_x, y, font_id, font_size, color);
    }

    fn measureTextWidth(self: *PresentationRenderer, text: []const u8, font: document.Font, size: f32) f32 {
        _ = self;
        var width: f32 = 0;
        for (text) |char| {
            width += @as(f32, @floatFromInt(font.charWidth(char))) * size / 1000.0;
        }
        return width;
    }

    fn renderBulletList(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        list: BulletList,
        font_id: []const u8,
    ) !void {
        // Y is baseline position for first item
        var y = self.toPdfY(list.y);

        for (list.items) |item| {
            // Draw bullet
            const bullet_color = document.Color.fromHex(list.bullet_color);
            try stream.drawText("\xe2\x80\xa2", list.x, y, font_id, list.font_size, bullet_color); // UTF-8 bullet

            // Draw text
            const text_color = document.Color.fromHex(list.color);
            try stream.drawText(item, list.x + list.indent, y, font_id, list.font_size, text_color);

            y -= list.font_size + list.line_spacing;
        }
    }

    fn renderTable(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        table: TableElement,
        font_regular: []const u8,
        font_bold: []const u8,
    ) !void {
        const num_cols = table.columns.len;
        if (num_cols == 0) return;

        // Column widths: as given, 150 for a column without one
        const col_widths = try self.allocator.alloc(f32, num_cols);
        defer self.allocator.free(col_widths);
        const contents = try self.allocator.alloc([]const u8, num_cols);
        defer self.allocator.free(contents);
        const given: []const f32 = table.column_widths orelse &.{};
        var total_width: f32 = 0;
        for (col_widths, 0..) |*w, i| {
            w.* = if (i < given.len) given[i] else 150;
            total_width += w.*;
        }

        var y = self.toPdfY(table.y);

        // Draw header row
        try self.renderTableRow(
            stream,
            table,
            table.columns,
            col_widths,
            table.x,
            y,
            table.header_height,
            table.header_bg_color,
            table.header_text_color,
            table.header_font_size,
            font_bold,
        );
        y -= table.header_height;

        // Draw data rows
        for (table.rows, 0..) |row, row_idx| {
            const bg_color = if (table.alt_row_bg_color) |alt| blk: {
                break :blk if (row_idx % 2 == 1) alt else table.row_bg_color;
            } else table.row_bg_color;

            // Extract cell contents
            for (row, 0..) |cell, i| {
                if (i >= num_cols) break;
                contents[i] = cell.content;
            }

            try self.renderTableRow(
                stream,
                table,
                contents[0..@min(row.len, num_cols)],
                col_widths,
                table.x,
                y,
                table.row_height,
                bg_color,
                table.text_color,
                table.font_size,
                font_regular,
            );
            y -= table.row_height;
        }

        // Draw outer border
        const border_color = document.Color.fromHex(table.border_color);
        const table_height = table.header_height + @as(f32, @floatFromInt(table.rows.len)) * table.row_height;
        try stream.drawRect(table.x, self.toPdfY(table.y) - table_height, total_width, table_height, null, border_color);
    }

    fn renderTableRow(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        table: TableElement,
        cells: []const []const u8,
        col_widths: []const f32,
        x: f32,
        y: f32,
        height: f32,
        bg_color: []const u8,
        text_color: []const u8,
        font_size: f32,
        font_id: []const u8,
    ) !void {
        _ = self;
        var cell_x = x;

        for (cells, 0..) |cell_content, i| {
            const width = col_widths[i];

            // Draw cell background
            const bg = document.Color.fromHex(bg_color);
            try stream.drawRect(cell_x, y - height, width, height, bg, null);

            // Draw cell border
            const border = document.Color.fromHex(table.border_color);
            try stream.drawRect(cell_x, y - height, width, height, null, border);

            // Draw cell text
            const text_c = document.Color.fromHex(text_color);
            const text_y = y - height / 2 - font_size / 3;
            try stream.drawText(cell_content, cell_x + table.padding, text_y, font_id, font_size, text_c);

            cell_x += width;
        }
    }

    fn renderImage(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        img: ImageElement,
    ) !void {
        if (img.base64.len == 0) return;

        // Decode base64 and load image
        const result = image_mod.loadImageFromBase64(self.allocator, img.base64) catch return warnings.leftOut(.picture);

        // addImage stores a slice aliasing result.decoded_bytes without copying,
        // so the buffer must live until doc.build(). Retain it (freed in deinit);
        // do NOT free here or doc.images[*].data dangles → use-after-free.
        self.image_bufs.append(self.allocator, result.decoded_bytes) catch {
            self.allocator.free(result.decoded_bytes);
            return;
        };

        // Add image to document and get ID
        const image_id = self.doc.addImage(result.image) catch return warnings.leftOut(.picture);

        const pdf_y = self.toPdfY(img.y) - img.height;
        try stream.drawImage(image_id, img.x, pdf_y, img.width, img.height);
    }

    fn renderShape(
        self: *PresentationRenderer,
        stream: *document.ContentStream,
        shape: ShapeElement,
    ) !void {
        const fill_color: ?document.Color = if (shape.fill_color) |fill| document.Color.fromHex(fill) else null;
        const stroke_color: ?document.Color = if (shape.stroke_color) |stroke| document.Color.fromHex(stroke) else null;

        const pdf_y = self.toPdfY(shape.y);

        switch (shape.shape) {
            .rectangle => {
                try stream.drawRect(shape.x, pdf_y - shape.height, shape.width, shape.height, fill_color, stroke_color);
            },
            .rounded_rectangle => {
                // The "squircle card" primitive from document.zig. A zero/negative
                // radius degrades to a plain rect rather than emitting a bad path.
                if (shape.corner_radius > 0) {
                    try stream.drawRoundedRectEx(
                        shape.x,
                        pdf_y - shape.height,
                        shape.width,
                        shape.height,
                        shape.corner_radius,
                        fill_color,
                        stroke_color,
                        shape.stroke_width,
                    );
                } else {
                    try stream.drawRect(shape.x, pdf_y - shape.height, shape.width, shape.height, fill_color, stroke_color);
                }
            },
            .circle => {
                // x,y is center, width is diameter
                const radius = shape.width / 2;
                try stream.drawCircle(shape.x, pdf_y, radius, fill_color, stroke_color);
            },
            .ellipse => {
                // Approximate ellipse with rectangle for now
                try stream.drawRect(shape.x, pdf_y - shape.height, shape.width, shape.height, fill_color, stroke_color);
            },
            .line => {
                // x,y is start, width/height is end offset
                if (stroke_color) |sc| {
                    try stream.drawLine(shape.x, pdf_y, shape.x + shape.width, pdf_y - shape.height, sc, shape.stroke_width);
                }
            },
        }
    }
};

// =============================================================================
// JSON Parsing
// =============================================================================

pub fn generatePresentationFromJson(gpa: std.mem.Allocator, json_str: []const u8) ![]const u8 {
    // The arena frees whatever was parsed when a later element is refused.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_str, .{});
    defer parsed.deinit();

    const root = parsed.value;
    const obj = try jv.obj(root);

    try jv.checkCryptoAmount(obj);

    // Parse page size
    const page_size = if (obj.get("page_size")) |ps| try parsePageSize(ps, .{}) else PageSize{};

    // Parse pages
    var pages: std.ArrayListUnmanaged(Page) = .empty;
    defer pages.deinit(allocator);

    if (obj.get("pages")) |pages_arr| {
        for (try jv.items(pages_arr)) |page_val| {
            const page = try parsePage(allocator, page_val, page_size);
            try pages.append(allocator, page);
        }
    }

    // Parse nested crypto payment block
    var crypto_payment: ?types.CryptoPaymentBlock = null;
    if (obj.get("crypto_payment")) |cp_val| {
        if (cp_val == .object) {
            const cp_obj = try jv.obj(cp_val);
            var block = types.CryptoPaymentBlock{};
            block.network = if (cp_obj.get("network")) |net| try allocator.dupe(u8, try jv.str(net)) else "";
            block.to_address = if (cp_obj.get("to_address")) |to| try allocator.dupe(u8, try jv.str(to)) else "";
            block.from_address = if (cp_obj.get("from_address")) |from| try allocator.dupe(u8, try jv.str(from)) else "";
            
            if (cp_obj.get("amount")) |amt_val| {
                switch (amt_val) {
                    .string => {
                        block.amount = try allocator.dupe(u8, try jv.str(amt_val));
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
            
            block.currency = if (cp_obj.get("currency")) |cur| try allocator.dupe(u8, try jv.str(cur)) else "";
            crypto_payment = block;
        } else return error.WrongJsonType;
    }

    const data = PresentationData{
        .page_size = page_size,
        .pages = try pages.toOwnedSlice(allocator),
        .crypto_payment = crypto_payment,
    };

    var renderer = PresentationRenderer.init(allocator, data);
    defer renderer.deinit();

    const pdf_bytes = try renderer.render();
    // Duplicate the bytes before renderer.deinit() frees the internal buffer
    return try gpa.dupe(u8, pdf_bytes);
}

/// `{ "width": …, "height": … }` in points; a side left out takes `default`'s.
fn parsePageSize(v: std.json.Value, default: PageSize) !PageSize {
    const obj = try jv.obj(v);
    var size = default;
    if (obj.get("width")) |w| size.width = @floatCast(try getNumber(w));
    if (obj.get("height")) |h| size.height = @floatCast(try getNumber(h));
    return size;
}

fn parsePage(allocator: std.mem.Allocator, page_val: std.json.Value, default_size: PageSize) !Page {
    const page_obj = try jv.obj(page_val);

    var background_color: ?[]const u8 = null;
    if (page_obj.get("background_color")) |bg| {
        background_color = try jv.str(bg);
    }

    var elements: std.ArrayListUnmanaged(Element) = .empty;
    defer elements.deinit(allocator);

    if (page_obj.get("elements")) |elem_arr| {
        for (try jv.items(elem_arr)) |elem_val| {
            if (try parseElement(allocator, elem_val)) |elem| {
                try elements.append(allocator, elem);
            }
        }
    }

    return Page{
        .page_size = if (page_obj.get("page_size")) |ps| try parsePageSize(ps, default_size) else null,
        .background_color = background_color,
        .elements = try elements.toOwnedSlice(allocator),
    };
}

fn parseElement(allocator: std.mem.Allocator, elem_val: std.json.Value) !?Element {
    const obj = try jv.obj(elem_val);

    const elem_type = obj.get("type") orelse return null;
    const type_str = try jv.str(elem_type);

    if (std.mem.eql(u8, type_str, "text")) {
        return Element{ .text = try parseTextElement(obj) };
    } else if (std.mem.eql(u8, type_str, "bullet_list")) {
        return Element{ .bullet_list = try parseBulletList(allocator, obj) };
    } else if (std.mem.eql(u8, type_str, "table")) {
        return Element{ .table = try parseTableElement(allocator, obj) };
    } else if (std.mem.eql(u8, type_str, "image")) {
        return Element{ .image = try parseImageElement(obj) };
    } else if (std.mem.eql(u8, type_str, "shape")) {
        return Element{ .shape = try parseShapeElement(obj) };
    } else if (std.mem.eql(u8, type_str, "text_field")) {
        return Element{ .text_field = try parseFormFieldElement(obj, false) };
    } else if (std.mem.eql(u8, type_str, "checkbox")) {
        return Element{ .checkbox = try parseFormFieldElement(obj, true) };
    }

    return null;
}

fn parseTextElement(obj: std.json.ObjectMap) !TextElement {
    var text = TextElement{};

    if (obj.get("content")) |c| text.content = try jv.str(c);
    if (obj.get("x")) |x| text.x = @floatCast(try getNumber(x));
    if (obj.get("y")) |y| text.y = @floatCast(try getNumber(y));
    if (obj.get("font_size")) |fs| text.font_size = @floatCast(try getNumber(fs));
    if (obj.get("color")) |c| text.color = try jv.str(c);
    if (obj.get("max_width")) |mw| text.max_width = @floatCast(try getNumber(mw));
    if (obj.get("line_height")) |lh| text.line_height = @floatCast(try getNumber(lh));

    if (obj.get("font_weight")) |fw| {
        if (std.mem.eql(u8, try jv.str(fw), "bold")) text.font_weight = .bold;
    }
    if (obj.get("font_style")) |fs| {
        if (std.mem.eql(u8, try jv.str(fs), "italic")) text.font_style = .italic;
    }
    if (obj.get("align")) |a| {
        if (std.mem.eql(u8, try jv.str(a), "center")) text.text_align = .center;
        if (std.mem.eql(u8, try jv.str(a), "right")) text.text_align = .right;
    }

    return text;
}

fn parseBulletList(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !BulletList {
    var list = BulletList{};

    if (obj.get("x")) |x| list.x = @floatCast(try getNumber(x));
    if (obj.get("y")) |y| list.y = @floatCast(try getNumber(y));
    if (obj.get("font_size")) |fs| list.font_size = @floatCast(try getNumber(fs));
    if (obj.get("color")) |c| list.color = try jv.str(c);
    if (obj.get("bullet_color")) |bc| list.bullet_color = try jv.str(bc);
    if (obj.get("line_spacing")) |ls| list.line_spacing = @floatCast(try getNumber(ls));
    if (obj.get("indent")) |i| list.indent = @floatCast(try getNumber(i));

    if (obj.get("items")) |items_arr| {
        var items: std.ArrayListUnmanaged([]const u8) = .empty;
        for (try jv.items(items_arr)) |item| {
            try items.append(allocator, try jv.str(item));
        }
        list.items = try items.toOwnedSlice(allocator);
    }

    return list;
}

fn parseTableElement(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !TableElement {
    var table = TableElement{};

    if (obj.get("x")) |x| table.x = @floatCast(try getNumber(x));
    if (obj.get("y")) |y| table.y = @floatCast(try getNumber(y));
    if (obj.get("font_size")) |fs| table.font_size = @floatCast(try getNumber(fs));
    if (obj.get("header_font_size")) |hfs| table.header_font_size = @floatCast(try getNumber(hfs));
    if (obj.get("header_bg_color")) |c| table.header_bg_color = try jv.str(c);
    if (obj.get("header_text_color")) |c| table.header_text_color = try jv.str(c);
    if (obj.get("row_bg_color")) |c| table.row_bg_color = try jv.str(c);
    if (obj.get("text_color")) |c| table.text_color = try jv.str(c);
    if (obj.get("border_color")) |c| table.border_color = try jv.str(c);
    if (obj.get("border_width")) |bw| table.border_width = @floatCast(try getNumber(bw));
    if (obj.get("padding")) |p| table.padding = @floatCast(try getNumber(p));
    if (obj.get("row_height")) |rh| table.row_height = @floatCast(try getNumber(rh));
    if (obj.get("header_height")) |hh| table.header_height = @floatCast(try getNumber(hh));

    if (obj.get("alt_row_bg_color")) |c| {
        table.alt_row_bg_color = try jv.str(c);
    }

    // Parse columns
    if (obj.get("columns")) |cols_arr| {
        var cols: std.ArrayListUnmanaged([]const u8) = .empty;
        for (try jv.items(cols_arr)) |col| {
            try cols.append(allocator, try jv.str(col));
        }
        table.columns = try cols.toOwnedSlice(allocator);
    }

    // Parse column widths
    if (obj.get("column_widths")) |widths_arr| {
        var widths: std.ArrayListUnmanaged(f32) = .empty;
        for (try jv.items(widths_arr)) |w| {
            try widths.append(allocator, @floatCast(try getNumber(w)));
        }
        table.column_widths = try widths.toOwnedSlice(allocator);
    }

    // Parse rows
    if (obj.get("rows")) |rows_arr| {
        var rows: std.ArrayListUnmanaged([]const TableCell) = .empty;
        for (try jv.items(rows_arr)) |row_val| {
            var cells: std.ArrayListUnmanaged(TableCell) = .empty;
            for (try jv.items(row_val)) |cell_val| {
                // Cell can be a string or an object
                switch (cell_val) {
                    .string => |s| try cells.append(allocator, TableCell{ .content = s }),
                    .object => |cell_obj| {
                        var cell = TableCell{};
                        if (cell_obj.get("content")) |c| cell.content = try jv.str(c);
                        if (cell_obj.get("color")) |c| cell.color = try jv.str(c);
                        if (cell_obj.get("bg_color")) |c| cell.bg_color = try jv.str(c);
                        if (cell_obj.get("align")) |a| {
                            if (std.mem.eql(u8, try jv.str(a), "center")) cell.text_align = .center;
                            if (std.mem.eql(u8, try jv.str(a), "right")) cell.text_align = .right;
                        }
                        try cells.append(allocator, cell);
                    },
                    else => {},
                }
            }
            try rows.append(allocator, try cells.toOwnedSlice(allocator));
        }
        table.rows = try rows.toOwnedSlice(allocator);
    }

    return table;
}

fn parseImageElement(obj: std.json.ObjectMap) !ImageElement {
    var img = ImageElement{};

    if (obj.get("base64")) |b| img.base64 = try jv.str(b);
    if (obj.get("x")) |x| img.x = @floatCast(try getNumber(x));
    if (obj.get("y")) |y| img.y = @floatCast(try getNumber(y));
    if (obj.get("width")) |w| img.width = @floatCast(try getNumber(w));
    if (obj.get("height")) |h| img.height = @floatCast(try getNumber(h));

    return img;
}

fn parseShapeElement(obj: std.json.ObjectMap) !ShapeElement {
    var shape = ShapeElement{};

    if (obj.get("x")) |x| shape.x = @floatCast(try getNumber(x));
    if (obj.get("y")) |y| shape.y = @floatCast(try getNumber(y));
    if (obj.get("width")) |w| shape.width = @floatCast(try getNumber(w));
    if (obj.get("height")) |h| shape.height = @floatCast(try getNumber(h));
    // Honour an explicit JSON null: "fill_color": null means no fill, and
    // "stroke_color": null means no stroke (overriding the struct defaults).
    // Reading `.string` unconditionally panicked on a null union value.
    if (obj.get("fill_color")) |c| shape.fill_color = if (c == .string) (try jv.str(c)) else null;
    if (obj.get("stroke_color")) |c| shape.stroke_color = if (c == .string) (try jv.str(c)) else null;
    if (obj.get("stroke_width")) |sw| shape.stroke_width = @floatCast(try getNumber(sw));
    if (obj.get("corner_radius")) |cr| shape.corner_radius = @floatCast(try getNumber(cr));
    if (obj.get("opacity")) |o| shape.opacity = @floatCast(try getNumber(o));

    if (obj.get("shape")) |s| {
        if (std.mem.eql(u8, try jv.str(s), "rectangle")) shape.shape = .rectangle;
        if (std.mem.eql(u8, try jv.str(s), "rounded_rectangle")) shape.shape = .rounded_rectangle;
        if (std.mem.eql(u8, try jv.str(s), "circle")) shape.shape = .circle;
        if (std.mem.eql(u8, try jv.str(s), "ellipse")) shape.shape = .ellipse;
        if (std.mem.eql(u8, try jv.str(s), "line")) shape.shape = .line;
    }

    return shape;
}

/// A `text_field` or `checkbox` element. Every entry is type-checked: a
/// wrong-typed value is refused with error.InvalidFormFieldElement rather than
/// read as something else. A checkbox defaults to a 12-point square.
fn parseFormFieldElement(obj: std.json.ObjectMap, is_checkbox: bool) !FormFieldElement {
    var f = FormFieldElement{};
    if (is_checkbox) {
        f.width = 12;
        f.height = 12;
    }
    f.name = (try optString(obj, "name")) orelse return error.FormFieldNameEmpty;
    if (try optNumber(obj, "x")) |v| f.x = v;
    if (try optNumber(obj, "y")) |v| f.y = v;
    if (try optNumber(obj, "width")) |v| f.width = v;
    if (try optNumber(obj, "height")) |v| f.height = v;
    if (try optString(obj, "value")) |v| f.value = v;
    if (try optBool(obj, "checked")) |v| f.checked = v;
    if (try optNumber(obj, "font_size")) |v| f.font_size = v;
    if (try optString(obj, "text_color")) |v| f.text_color = v;
    if (try optString(obj, "align")) |a| {
        if (std.mem.eql(u8, a, "left")) {
            f.text_align = .left;
        } else if (std.mem.eql(u8, a, "center")) {
            f.text_align = .center;
        } else if (std.mem.eql(u8, a, "right")) {
            f.text_align = .right;
        } else return error.InvalidFormFieldElement;
    }
    if (try optBool(obj, "multiline")) |v| f.multiline = v;
    if (try optNumber(obj, "max_length")) |v| {
        if (v < 0 or v > 1_000_000 or v != @floor(v)) return error.InvalidFormFieldElement;
        f.max_length = std.math.lossyCast(u32, v);
    }
    // An explicit null removes the outline / keeps the background clear.
    if (obj.get("border_color")) |c| f.border_color = switch (c) {
        .string => |s| s,
        .null => null,
        else => return error.InvalidFormFieldElement,
    };
    if (try optNumber(obj, "border_width")) |v| f.border_width = v;
    if (obj.get("background_color")) |c| f.background_color = switch (c) {
        .string => |s| s,
        .null => null,
        else => return error.InvalidFormFieldElement,
    };
    if (try optString(obj, "tooltip")) |v| f.tooltip = v;
    if (try optBool(obj, "read_only")) |v| f.read_only = v;
    if (try optBool(obj, "required")) |v| f.required = v;
    return f;
}

fn optString(obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        .null => null,
        else => error.InvalidFormFieldElement,
    };
}

fn optNumber(obj: std.json.ObjectMap, key: []const u8) !?f32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |x| std.math.lossyCast(f32, x),
        .null => null,
        else => error.InvalidFormFieldElement,
    };
}

fn optBool(obj: std.json.ObjectMap, key: []const u8) !?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        .null => null,
        else => error.InvalidFormFieldElement,
    };
}

/// The number, or 0 for JSON null. Everything here is a length, a position or
/// a factor, so anything past a million is refused: as an f32 it could become
/// infinite, which no PDF operator accepts.
fn getNumber(v: std.json.Value) jv.Error!f64 {
    const n = (try jv.number(v)) orelse 0;
    return if (@abs(n) <= 1_000_000) n else error.WrongJsonType;
}
