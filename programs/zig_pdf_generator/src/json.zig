//! JSON Parser for Invoice Data
//!
//! Parses JSON input matching the frontend's invoiceData format:
//! ```json
//! {
//!   "document_type": "invoice",
//!   "company_name": "Acme Corp",
//!   "company_address": "123 Business St",
//!   "company_vat": "ESB12345678",
//!   "company_logo_base64": "data:image/png;base64,...",  // also accepts raw base64 OR a file path
//!   "client_name": "Client LLC",
//!   "client_address": "456 Client Ave",
//!   "client_vat": "ESB87654321",
//!   "invoice_number": "INV-2025-001",
//!   "invoice_date": "2025-11-29",
//!   "due_date": "2025-12-29",
//!   "display_mode": "itemized",
//!   "items": [
//!     {"description": "Service", "quantity": 10, "unit_price": 100, "total": 1000}
//!   ],
//!   "blackbox_description": "",
//!   "subtotal": 1000,
//!   "tax_rate": 0.21,
//!   "tax_amount": 210,
//!   "total": 1210,
//!   "verifactu_qr_base64": "data:image/png;base64,...",
//!   "notes": "Thank you",
//!   "payment_terms": "30 days",
//!   "primary_color": "#b39a7d",
//!   "secondary_color": "#2c3e50",
//!   "title_color": "#b39a7d",
//!   "company_name_color": "#1a1a1a",
//!   "font_family": "Helvetica"
//! }
//! ```

const std = @import("std");
const jv = @import("jv.zig");
const invoice = @import("invoice.zig");
const crypto_receipt = @import("crypto_receipt.zig");
const types = @import("types.zig");

pub const JsonError = error{
    InvalidJson,
    MissingField,
    InvalidType,
    OutOfMemory,
};

/// Hard cap on `items`. A line-item array is allocated to the length the
/// payload asks for, so an unbounded array is a cheap memory amplifier for a
/// caller (WASM/FFI) that imposes no length limit of its own. 500 items is
/// ~25 pages of invoice — far past any real document.
pub const MAX_LINE_ITEMS: usize = 500;

/// Hard cap on `adjustments`, bounded for the same reason as `items`.
pub const MAX_ADJUSTMENTS: usize = 50;

/// The defaults a `preset` expands to. Every field is optional: null means the
/// preset says nothing about it, so the field keeps its ordinary default. A
/// preset only ever supplies a *default* — an explicit key of the same name in
/// the payload still wins.
const PresetDefaults = struct {
    document_type: ?[]const u8 = null,
    show_tax: ?bool = null,
    show_branding: ?bool = null,
    theme: ?invoice.Theme = null,
    table_style: ?invoice.TableStyle = null,
    show_bank_details: ?bool = null,
};

/// Valid values of the `preset` key, in the order they are documented.
pub const preset_names = "quote, invoice, receipt, custom, classic, squircle, glass, minimal, letterhead";

/// Resolve a `preset` value to its defaults. Null for an unrecognised name —
/// the caller turns that into `error.UnknownPreset` rather than silently
/// rendering the house default, so a typo is visible at the call site.
fn presetDefaults(name: []const u8) ?PresetDefaults {
    // Document presets: what the document says.
    if (std.mem.eql(u8, name, "quote")) return .{
        .document_type = "quote",
        .show_bank_details = false,
    };
    if (std.mem.eql(u8, name, "invoice")) return .{
        .document_type = "invoice",
        .show_bank_details = true,
    };
    if (std.mem.eql(u8, name, "receipt")) return .{
        .document_type = "receipt",
        .show_tax = false,
        .show_branding = false,
        .show_bank_details = false,
    };
    if (std.mem.eql(u8, name, "custom")) return .{
        .document_type = "custom",
    };
    // Style presets: how it looks. "minimal" predates the minimal theme and
    // keeps its meaning (classic layout, rule-only table, no branding); the
    // Minimal theme itself is `style`/`theme: "minimal"`.
    if (std.mem.eql(u8, name, "classic")) return .{
        .theme = .classic,
    };
    if (std.mem.eql(u8, name, "letterhead")) return .{
        .theme = .letterhead,
    };
    if (std.mem.eql(u8, name, "squircle")) return .{
        .theme = .squircle,
        .table_style = .bands,
    };
    if (std.mem.eql(u8, name, "glass")) return .{
        .theme = .glass,
    };
    if (std.mem.eql(u8, name, "minimal")) return .{
        .table_style = .minimal,
        .show_branding = false,
    };
    return null;
}

/// Human-readable detail for the invoice parser's fail-fast schema errors, so
/// every caller surface (CLI stderr, zigpdf_get_error) names what to fix
/// instead of just the error tag. Null for errors with no extra detail.
pub fn describeInvoiceError(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnknownPreset => "unknown \"preset\" (valid: " ++ preset_names ++ ")",
        error.TooManyLineItems => std.fmt.comptimePrint("too many \"items\" (max {d})", .{MAX_LINE_ITEMS}),
        error.TooManyAdjustments => std.fmt.comptimePrint("too many \"adjustments\" (max {d})", .{MAX_ADJUSTMENTS}),
        error.InvalidItemTaxRate => "\"items[].tax_rate\" must be null or a number from 0 to 1 (0.2 = 20%)",
        error.InvalidTaxRate => "\"tax_rate\" must be from 0 to 1 when items carry their own tax_rate",
        error.TooManyTaxRates => std.fmt.comptimePrint("more than {d} distinct tax rates across the items and adjustments", .{invoice.MAX_TAX_RATES}),
        error.AmountOutOfRange => "an item total or adjustment is not a finite amount below 1e13",
        error.TaxAmountMismatch => "\"tax_amount\" is not the sum of the per-rate tax (omit it to derive it)",
        error.SubtotalMismatch => "\"subtotal\" is not the sum of the item totals (omit it to derive it)",
        error.TotalMismatch => "\"total\" is not subtotal + adjustments + tax_amount - irpf (omit it to derive it)",
        error.TooManyPaymentSummaryRows => std.fmt.comptimePrint("too many \"payment_summary.rows\" (max {d})", .{invoice.MAX_SUMMARY_ROWS}),
        error.InvalidPaymentSummary => std.fmt.comptimePrint("\"payment_summary\": \"title\"?: string, \"rows\": 1-{d} x {{\"label\": string, \"amount\": number, \"bold\"?: bool}}", .{invoice.MAX_SUMMARY_ROWS}),
        else => null,
    };
}

// =============================================================================
// JSON Parsing
// =============================================================================

/// Parse JSON string to InvoiceData
pub fn parseInvoiceJson(allocator: std.mem.Allocator, json_str: []const u8) !invoice.InvoiceData {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidJson;
    };
    defer parsed.deinit();

    var data: invoice.InvoiceData = undefined;
    try parseInvoiceFromValue(allocator, parsed.value, &data);
    return data;
}

/// Refuse a `payment_summary` that breaks its contract, before anything is
/// allocated. Absent or null is no summary. Otherwise it is an object with an
/// optional string (or null) `title` and `rows`, 1 to MAX_SUMMARY_ROWS
/// objects, each a string `label`, a number `amount` smaller in size than
/// MAX_TAX_MONEY and an optional boolean (or null) `bold`. More rows is
/// `TooManyPaymentSummaryRows`; anything else wrong is `InvalidPaymentSummary`.
fn checkPaymentSummary(obj: std.json.ObjectMap) !void {
    const v = obj.get("payment_summary") orelse return;
    if (v == .null) return;
    if (v != .object) return error.InvalidPaymentSummary;
    if (v.object.get("title")) |t| {
        if (t != .string and t != .null) return error.InvalidPaymentSummary;
    }
    const rows = v.object.get("rows") orelse return error.InvalidPaymentSummary;
    if (rows != .array or rows.array.items.len == 0) return error.InvalidPaymentSummary;
    if (rows.array.items.len > invoice.MAX_SUMMARY_ROWS) return error.TooManyPaymentSummaryRows;
    for (rows.array.items) |r| {
        if (r != .object) return error.InvalidPaymentSummary;
        const label = r.object.get("label") orelse return error.InvalidPaymentSummary;
        if (label != .string) return error.InvalidPaymentSummary;
        const amount = getJsonFloat(r.object, "amount") orelse return error.InvalidPaymentSummary;
        if (!(@abs(amount) < invoice.MAX_TAX_MONEY)) return error.InvalidPaymentSummary;
        if (r.object.get("bold")) |b| {
            if (b != .bool and b != .null) return error.InvalidPaymentSummary;
        }
    }
}

/// Read a parsed JSON value into `data`. The caller owns the struct: a Debug
/// build gives every `try` in a function that returns one its own copy, over
/// 500 KB of stack here.
fn parseInvoiceFromValue(allocator: std.mem.Allocator, root: std.json.Value, data: *invoice.InvoiceData) !void {
    if (root != .object) return error.InvalidJson;

    const obj = root.object;

    // One-word `preset` shorthand, resolved before any other field is read so
    // the per-field defaults below can fall back to it. An unrecognised name is
    // refused rather than ignored.
    const preset: PresetDefaults = if (getJsonString(obj, "preset")) |name|
        presetDefaults(name) orelse return error.UnknownPreset
    else
        .{};

    // Bound `items` before anything is allocated. Nothing below unwinds its
    // allocations on error, so every refusal has to happen up here.
    if (obj.get("items")) |items_val| {
        if (items_val == .array and items_val.array.items.len > MAX_LINE_ITEMS) {
            return error.TooManyLineItems;
        }
    }
    if (obj.get("adjustments")) |adj_val| {
        if (adj_val == .array and adj_val.array.items.len > MAX_ADJUSTMENTS) {
            return error.TooManyAdjustments;
        }
    }
    // A line's own tax rate: absent or null uses the document rate; anything
    // else must be a number from 0 to 1.
    if (obj.get("items")) |items_val| {
        if (items_val == .array) {
            for (items_val.array.items) |item_val| {
                if (item_val != .object) continue;
                const v = item_val.object.get("tax_rate") orelse continue;
                if (v == .null) continue;
                const rate = getJsonFloat(item_val.object, "tax_rate") orelse return error.InvalidItemTaxRate;
                if (!(rate >= 0 and rate <= 1)) return error.InvalidItemTaxRate;
            }
        }
    }
    try checkPaymentSummary(obj);
    try jv.checkAmounts(obj, "", null, &.{ "subtotal", "tax_rate", "tax_amount", "total", "irpf_rate", "irpf_amount", "amount_paid", "crypto_amount" });
    try jv.checkListAmounts(obj, "items", &.{ "quantity", "unit_price", "discount", "total" });
    try jv.checkListAmounts(obj, "adjustments", &.{"amount"});
    try jv.checkCryptoAmount(obj);

    data.* = .{};

    // Parse string fields (always allocate, even defaults, so freeInvoiceData works correctly)
    data.document_type = try dupeJsonString(allocator, obj, "document_type") orelse
        try allocator.dupe(u8, preset.document_type orelse "invoice");
    data.custom_title = try dupeJsonString(allocator, obj, "title");
    data.number_label = try dupeJsonString(allocator, obj, "number_label");
    data.company_name = try dupeJsonString(allocator, obj, "company_name") orelse try allocator.dupe(u8, "");
    data.company_address = try dupeJsonString(allocator, obj, "company_address") orelse try allocator.dupe(u8, "");
    data.company_vat = try dupeJsonString(allocator, obj, "company_vat") orelse try allocator.dupe(u8, "");
    data.company_logo_base64 = try dupeJsonString(allocator, obj, "company_logo_base64");
    data.client_name = try dupeJsonString(allocator, obj, "client_name") orelse try allocator.dupe(u8, "");
    data.client_address = try dupeJsonString(allocator, obj, "client_address") orelse try allocator.dupe(u8, "");
    data.client_vat = try dupeJsonString(allocator, obj, "client_vat") orelse try allocator.dupe(u8, "");
    data.invoice_number = try dupeJsonString(allocator, obj, "invoice_number") orelse try allocator.dupe(u8, "");
    data.invoice_date = try dupeJsonString(allocator, obj, "invoice_date") orelse try allocator.dupe(u8, "");
    data.due_date = try dupeJsonString(allocator, obj, "due_date") orelse try allocator.dupe(u8, "");
    data.blackbox_description = try dupeJsonString(allocator, obj, "blackbox_description") orelse try allocator.dupe(u8, "");
    data.qr_base64 = try dupeJsonString(allocator, obj, "qr_base64");
    data.verifactu_qr_base64 = try dupeJsonString(allocator, obj, "verifactu_qr_base64");
    data.notes = try dupeJsonString(allocator, obj, "notes") orelse try allocator.dupe(u8, "");
    data.payment_terms = try dupeJsonString(allocator, obj, "payment_terms") orelse try allocator.dupe(u8, "");
    data.primary_color = try dupeJsonString(allocator, obj, "primary_color") orelse try allocator.dupe(u8, "#b39a7d");
    data.secondary_color = try dupeJsonString(allocator, obj, "secondary_color") orelse try allocator.dupe(u8, "#2c3e50");
    // The big title tracks the brand colour unless the payload names its own.
    // A bare payload that only sets primary_color gets a title in that colour
    // rather than the template's gold.
    data.title_color = try dupeJsonString(allocator, obj, "title_color") orelse
        try allocator.dupe(u8, data.primary_color);
    data.company_name_color = try dupeJsonString(allocator, obj, "company_name_color") orelse try allocator.dupe(u8, "#1a1a1a");
    data.font_family = try dupeJsonString(allocator, obj, "font_family") orelse try allocator.dupe(u8, "Helvetica");
    data.currency_symbol = try dupeJsonString(allocator, obj, "currency_symbol") orelse try allocator.dupe(u8, "");

    // Money number format: {"thousands": ",", "decimal": "."}. Each is at
    // most 4 bytes; an over-long or non-string value keeps the default.
    // "thousands" may be "" (no grouping); an empty "decimal" keeps ".".
    {
        const nf_obj: ?std.json.ObjectMap = if (obj.get("number_format")) |v| (if (v == .object) v.object else null) else null;
        const Sep = struct {
            fn pick(o: ?std.json.ObjectMap, key: []const u8, default: []const u8, allow_empty: bool) []const u8 {
                const m = o orelse return default;
                const v = getJsonString(m, key) orelse return default;
                if (v.len > 4 or (v.len == 0 and !allow_empty)) return default;
                return v;
            }
        };
        data.number_format = .{
            .thousands = try allocator.dupe(u8, Sep.pick(nf_obj, "thousands", ",", true)),
            .decimal = try allocator.dupe(u8, Sep.pick(nf_obj, "decimal", ".", false)),
        };
    }

    // Fixed drawn labels — optional "labels" object, each field falling back
    // to its English default. Every field is always heap-allocated (defaults
    // included) so freeInvoiceData can free them uniformly.
    {
        const labels_obj: ?std.json.ObjectMap = if (obj.get("labels")) |lv|
            (if (lv == .object) lv.object else null)
        else
            null;
        inline for (comptime fieldNamesOf(invoice.Labels)) |f_name| {
            const default_val = @field(data.labels, f_name);
            @field(data.labels, f_name) = if (labels_obj) |lo|
                try dupeJsonString(allocator, lo, f_name) orelse try allocator.dupe(u8, default_val)
            else
                try allocator.dupe(u8, default_val);
        }
    }

    // Encryption passwords (the binary `seed` is set programmatically, not via
    // JSON — never carry key/seed bytes in the document JSON).
    data.password = try dupeJsonString(allocator, obj, "password") orelse try allocator.dupe(u8, "");
    data.owner_password = try dupeJsonString(allocator, obj, "owner_password") orelse try allocator.dupe(u8, "");

    // Parse numeric fields
    data.subtotal = getJsonAmount(obj, "subtotal") orelse 0;
    data.tax_rate = getJsonAmount(obj, "tax_rate") orelse 0.21;
    data.tax_amount = getJsonAmount(obj, "tax_amount") orelse 0;
    data.total = getJsonAmount(obj, "total") orelse 0;

    // VAT/tax toggle. Explicit "show_tax" (alias "show_vat") always wins.
    // When omitted, default by document type: receipts suppress tax (a new,
    // non-VAT-registered business), everything else keeps the tax breakdown.
    const tax_default = preset.show_tax orelse !std.mem.eql(u8, data.document_type, "receipt");
    data.show_tax = getJsonBool(obj, "show_tax") orelse
        getJsonBool(obj, "show_vat") orelse tax_default;
    data.logo_x = @floatCast(getJsonFloat(obj, "logo_x") orelse 40);
    data.logo_y = @floatCast(getJsonFloat(obj, "logo_y") orelse 750);
    data.logo_width = @floatCast(getJsonFloat(obj, "logo_width") orelse 80);
    data.logo_height = @floatCast(getJsonFloat(obj, "logo_height") orelse 50);
    data.logo_required = try jv.logoRequired(obj);
    data.logo_inline = getJsonBool(obj, "logo_inline") orelse false;
    data.logo_banner = getJsonBool(obj, "logo_banner") orelse false;
    data.logo_link_url = try dupeJsonString(allocator, obj, "logo_link_url");

    // Parse display mode
    if (getJsonString(obj, "display_mode")) |mode| {
        if (std.mem.eql(u8, mode, "blackbox")) {
            data.display_mode = .blackbox;
        } else {
            data.display_mode = .itemized;
        }
    }

    // Parse template style
    if (getJsonString(obj, "template_style")) |style| {
        if (std.mem.eql(u8, style, "modern")) {
            data.template_style = .modern;
        } else if (std.mem.eql(u8, style, "classic")) {
            data.template_style = .classic;
        } else if (std.mem.eql(u8, style, "creative")) {
            data.template_style = .creative;
        } else {
            data.template_style = .professional;
        }
    }

    // Parse table style (bands | boxes | minimal)
    if (preset.table_style) |ts| data.table_style = ts;
    if (getJsonString(obj, "table_style")) |style| {
        if (std.mem.eql(u8, style, "boxes")) {
            data.table_style = .boxes;
        } else if (std.mem.eql(u8, style, "minimal")) {
            data.table_style = .minimal;
        } else {
            data.table_style = .bands;
        }
    }

    // Whole-document theme (classic | squircle | glass | minimal |
    // letterhead). `style` is a synonym and wins when both are present; an
    // unrecognised value renders classic.
    if (preset.theme) |th| data.theme = th;
    if (getJsonString(obj, "style") orelse getJsonString(obj, "theme")) |theme| {
        data.theme = parseTheme(theme);
    }

    // IRPF retention (Spanish freelancer invoices)
    data.irpf_rate = getJsonAmount(obj, "irpf_rate") orelse 0;
    data.irpf_amount = getJsonAmount(obj, "irpf_amount") orelse 0;

    // Parse QR code mode
    if (getJsonString(obj, "qr_mode")) |mode| {
        if (std.mem.eql(u8, mode, "verifactu")) {
            data.qr_mode = .verifactu;
        } else if (std.mem.eql(u8, mode, "payment_link") or std.mem.eql(u8, mode, "payment")) {
            data.qr_mode = .payment_link;
        } else if (std.mem.eql(u8, mode, "bank_details") or std.mem.eql(u8, mode, "bank")) {
            data.qr_mode = .bank_details;
        } else if (std.mem.eql(u8, mode, "verification") or std.mem.eql(u8, mode, "verify")) {
            data.qr_mode = .verification;
        } else if (std.mem.eql(u8, mode, "crypto") or std.mem.eql(u8, mode, "cryptocurrency")) {
            data.qr_mode = .crypto;
        } else {
            data.qr_mode = .none;
        }
    }

    // Parse custom QR label (overrides default label for the mode)
    data.qr_label = try dupeJsonString(allocator, obj, "qr_label");

    // Parse VeriFactu compliance fields (Spanish e-invoicing)
    data.verifactu_hash = try dupeJsonString(allocator, obj, "verifactu_hash");
    data.verifactu_series = try dupeJsonString(allocator, obj, "verifactu_series");
    data.verifactu_nif = try dupeJsonString(allocator, obj, "verifactu_nif");
    data.verifactu_timestamp = try dupeJsonString(allocator, obj, "verifactu_timestamp");

    // Parse crypto payment fields
    data.crypto_wallet = try dupeJsonString(allocator, obj, "crypto_wallet");
    data.crypto_sender_wallet = try dupeJsonString(allocator, obj, "crypto_sender_wallet");
    data.crypto_custom_symbol = try dupeJsonString(allocator, obj, "crypto_custom_symbol");
    data.crypto_amount = getJsonAmount(obj, "crypto_amount");

    // Parse nested crypto payment block
    if (obj.get("crypto_payment")) |cp_val| {
        if (cp_val == .object) {
            const cp_obj = cp_val.object;
            var block = types.CryptoPaymentBlock{};
            block.network = try dupeJsonString(allocator, cp_obj, "network") orelse "";
            block.to_address = try dupeJsonString(allocator, cp_obj, "to_address") orelse "";
            block.from_address = try dupeJsonString(allocator, cp_obj, "from_address") orelse "";
            
            if (cp_obj.get("amount")) |amt_val| {
                switch (amt_val) {
                    .string => {
                        block.amount = try allocator.dupe(u8, amt_val.string);
                    },
                    .integer => {
                        var buf: [64]u8 = undefined;
                        const formatted = std.fmt.bufPrint(&buf, "{d}", .{amt_val.integer}) catch "";
                        block.amount = try allocator.dupe(u8, formatted);
                    },
                    .float => {
                        var buf: [64]u8 = undefined;
                        const formatted = std.fmt.bufPrint(&buf, "{d:.8}", .{amt_val.float}) catch "";
                        block.amount = try allocator.dupe(u8, formatted);
                    },
                    else => {},
                }
            }
            
            block.currency = try dupeJsonString(allocator, cp_obj, "currency") orelse "";
            data.crypto_payment = block;
        }
    }

    // Parse crypto network
    if (getJsonString(obj, "crypto_network")) |network_str| {
        data.crypto_network = crypto_receipt.Network.fromString(network_str);
    }

    // Parse show_crypto_identicons boolean
    if (obj.get("show_crypto_identicons")) |val| {
        if (val == .bool) {
            data.show_crypto_identicons = val.bool;
        }
    }

    // Parse show_branding boolean (defaults to true)
    if (preset.show_branding) |sb| data.show_branding = sb;
    if (obj.get("show_branding")) |val| {
        if (val == .bool) {
            data.show_branding = val.bool;
        }
    }

    // Parse branding_url (optional custom URL)
    if (try dupeJsonString(allocator, obj, "branding_url")) |url| {
        data.branding_url = url;
    }

    // Parse payment button fields (clickable link in PDF)
    data.payment_button_url = try dupeJsonString(allocator, obj, "payment_button_url");
    data.payment_button_label = try dupeJsonString(allocator, obj, "payment_button_label") orelse try allocator.dupe(u8, "Pay Now");
    data.payment_button_color = try dupeJsonString(allocator, obj, "payment_button_color") orelse try allocator.dupe(u8, "#635BFF");
    data.payment_button_text_color = try dupeJsonString(allocator, obj, "payment_button_text_color") orelse try allocator.dupe(u8, "#FFFFFF");

    // Parse multiple payment buttons: [{ "label", "url", "color", "text_color" }]
    if (obj.get("payment_buttons")) |btns_val| {
        if (btns_val == .array) {
            const arr = btns_val.array;
            const btns = try allocator.alloc(invoice.PaymentButton, arr.items.len);
            for (arr.items, 0..) |bv, i| {
                // Every field is always heap-allocated (even for malformed
                // entries) so freeInvoiceData can free uniformly.
                const has_obj = bv == .object;
                const label = if (has_obj) try dupeJsonString(allocator, bv.object, "label") else null;
                const url = if (has_obj) try dupeJsonString(allocator, bv.object, "url") else null;
                const color = if (has_obj) try dupeJsonString(allocator, bv.object, "color") else null;
                const text_color = if (has_obj) try dupeJsonString(allocator, bv.object, "text_color") else null;
                btns[i] = .{
                    .label = label orelse try allocator.dupe(u8, "Pay Now"),
                    .url = url orelse try allocator.dupe(u8, ""),
                    .color = color orelse try allocator.dupe(u8, "#635BFF"),
                    .text_color = text_color orelse try allocator.dupe(u8, "#FFFFFF"),
                };
            }
            data.payment_buttons = btns;
        }
    }

    // Pay-now button under the totals. The URL is kept as given; the
    // renderer draws it only for an absolute http(s) URL.
    data.pay_now_url = try dupeJsonString(allocator, obj, "pay_now_url");
    data.pay_now_label = try dupeJsonString(allocator, obj, "pay_now_label") orelse try allocator.dupe(u8, "Pay now");
    data.pay_now_note = try dupeJsonString(allocator, obj, "pay_now_note") orelse "";

    // Parse line items
    if (obj.get("items")) |items_val| {
        if (items_val == .array) {
            const items_array = items_val.array;
            var items = try allocator.alloc(invoice.LineItem, items_array.items.len);

            for (items_array.items, 0..) |item_val, i| {
                // A non-object entry becomes an empty row (never left undefined:
                // freeInvoiceData walks every element).
                items[i] = .{ .description = "", .quantity = 0, .unit_price = 0, .total = 0 };
                if (item_val == .object) {
                    const item_obj = item_val.object;
                    const quantity = getJsonAmount(item_obj, "quantity") orelse 0;
                    const unit_price = getJsonAmount(item_obj, "unit_price") orelse 0;
                    const discount = getJsonAmount(item_obj, "discount") orelse 0;
                    items[i] = invoice.LineItem{
                        .description = try dupeJsonString(allocator, item_obj, "description") orelse "",
                        .quantity = quantity,
                        .unit_price = unit_price,
                        .total = getJsonAmount(item_obj, "total") orelse invoice.lineTotal(quantity, unit_price, discount),
                        .unit = try dupeJsonString(allocator, item_obj, "unit") orelse "",
                        .discount = discount,
                        .tax_rate = getJsonFloat(item_obj, "tax_rate"),
                    };
                }
            }

            data.items = items;
        }
    }

    // Adjustment rows: [{ "label", "amount" }]. Labels always heap-allocated.
    if (obj.get("adjustments")) |adj_val| {
        if (adj_val == .array and adj_val.array.items.len > 0) {
            const arr = adj_val.array;
            const adjs = try allocator.alloc(invoice.Adjustment, arr.items.len);
            for (arr.items, 0..) |av, i| {
                const has_obj = av == .object;
                const label = if (has_obj) try dupeJsonString(allocator, av.object, "label") else null;
                adjs[i] = .{
                    .label = label orelse try allocator.dupe(u8, ""),
                    .amount = if (has_obj) getJsonAmount(av.object, "amount") orelse 0 else 0,
                };
            }
            data.adjustments = adjs;
        }
    }

    // The totals are derived once every field is read (deriveTotals).

    // ---- Block toggles and document-system fields --------------------------
    data.show_client = getJsonBool(obj, "show_client") orelse true;
    data.show_qty_columns = getJsonBool(obj, "show_qty_columns") orelse true;
    data.due_date_label = try dupeJsonString(allocator, obj, "due_date_label");
    data.subject = try dupeJsonString(allocator, obj, "subject") orelse try allocator.dupe(u8, "");

    data.amount_paid = getJsonAmount(obj, "amount_paid");
    data.payment_date = try dupeJsonString(allocator, obj, "payment_date") orelse try allocator.dupe(u8, "");
    data.payment_method = try dupeJsonString(allocator, obj, "payment_method") orelse try allocator.dupe(u8, "");
    data.paid_stamp = getJsonBool(obj, "paid_stamp");

    // Payment summary, already checked by checkPaymentSummary. Its strings
    // are always heap-allocated.
    if (obj.get("payment_summary")) |ps_val| {
        if (ps_val == .object) {
            const arr = ps_val.object.get("rows").?.array;
            const rows = try allocator.alloc(invoice.SummaryRow, arr.items.len);
            for (arr.items, 0..) |rv, i| {
                rows[i] = .{
                    .label = try allocator.dupe(u8, rv.object.get("label").?.string),
                    .amount = getJsonFloat(rv.object, "amount").?,
                    .bold = getJsonBool(rv.object, "bold") orelse false,
                };
            }
            data.payment_summary = .{
                .title = try dupeJsonString(allocator, ps_val.object, "title") orelse try allocator.dupe(u8, ""),
                .rows = rows,
            };
        }
    }

    {
        const bd_obj: ?std.json.ObjectMap = if (obj.get("bank_details")) |bv|
            (if (bv == .object) bv.object else null)
        else
            null;
        inline for (comptime fieldNamesOf(invoice.BankDetails)) |f_name| {
            const key = f_name;
            @field(data.bank_details, key) = if (bd_obj) |bo|
                try dupeJsonString(allocator, bo, key) orelse
                    (if (comptime std.mem.eql(u8, key, "bic")) try dupeJsonString(allocator, bo, "swift") else null) orelse
                    try allocator.dupe(u8, "")
            else
                try allocator.dupe(u8, "");
        }
    }
    const is_quote = std.mem.eql(u8, data.document_type, "quote");
    const is_receipt = std.mem.eql(u8, data.document_type, "receipt");
    data.show_bank_details = getJsonBool(obj, "show_bank_details") orelse
        preset.show_bank_details orelse !(is_quote or is_receipt);

    data.show_signature = getJsonBool(obj, "show_signature") orelse false;
    data.signature_name = try dupeJsonString(allocator, obj, "signature_name") orelse try allocator.dupe(u8, "");
    data.signature_title = try dupeJsonString(allocator, obj, "signature_title") orelse try allocator.dupe(u8, "");
    data.signature_image_base64 = try dupeJsonString(allocator, obj, "signature_image_base64");

    deriveTotals(data, obj) catch |err| {
        freeInvoiceData(allocator, data);
        return err;
    };
}

/// Totals the payload leaves out are derived; a key that is present — even
/// an explicit 0 — is drawn verbatim, and derived figures build on supplied
/// ones. A single-rate document (no item carries a tax_rate, or every line
/// and adjustment resolves to one rate) derives `subtotal` = sum of the line
/// totals (each already net of its discount), `tax_amount` = rate x
/// (subtotal + adjustments) rounded to cents, 0 when tax is not shown, and
/// `total` = subtotal + adjustments + tax - IRPF. A document taxed at more
/// than one rate is totalled per rate in whole cents
/// (invoice.computeTotalsByRate) and refused unless its subtotal, tax_amount
/// and total reconcile with the per-rate figures
/// (invoice.checkMixedRateTotals).
fn deriveTotals(data: *invoice.InvoiceData, obj: std.json.ObjectMap) !void {
    var rate = data.tax_rate;
    if (invoice.hasLineRates(data.items)) {
        const b = try invoice.taxBreakdown(data.items, data.adjustments, data.tax_rate);
        if (b.len > 1) return deriveMixedRateTotals(data, obj);
        if (b.len == 1) rate = b.buf[0].rate_given;
    }
    const derived = invoice.computeTotals(data.items, data.adjustments, rate, data.show_tax, data.irpf_amount);
    if (getJsonAmount(obj, "subtotal") == null) data.subtotal = derived.subtotal;
    const base = data.subtotal + derived.adjustments;
    if (getJsonAmount(obj, "tax_amount") == null) data.tax_amount = if (data.show_tax) invoice.roundCents(base * rate) else 0;
    if (getJsonAmount(obj, "total") == null) {
        const tax = if (data.show_tax) data.tax_amount else 0;
        data.total = invoice.roundCents(base + tax - @abs(data.irpf_amount));
    }
}

/// deriveTotals for a document taxed at more than one rate. With neither
/// subtotal nor tax_amount supplied, the total is the whole-cent sum.
fn deriveMixedRateTotals(data: *invoice.InvoiceData, obj: std.json.ObjectMap) !void {
    const derived = try invoice.computeTotalsByRate(data.items, data.adjustments, data.tax_rate, data.show_tax, data.irpf_amount);
    const own_subtotal = getJsonAmount(obj, "subtotal") != null;
    const own_tax = getJsonAmount(obj, "tax_amount") != null;
    if (!own_subtotal) data.subtotal = derived.subtotal;
    if (!own_tax) data.tax_amount = derived.tax;
    if (getJsonAmount(obj, "total") == null) {
        const tax = if (data.show_tax) data.tax_amount else 0;
        data.total = if (own_subtotal or own_tax)
            invoice.roundCents(data.subtotal + derived.adjustments + tax - @abs(data.irpf_amount))
        else
            derived.total;
    }
    try invoice.checkMixedRateTotals(data.*);
}

fn parseTheme(name: []const u8) invoice.Theme {
    inline for (comptime fieldNamesOf(invoice.Theme)) |f_name| {
        if (std.mem.eql(u8, name, f_name)) return @field(invoice.Theme, f_name);
    }
    return .classic;
}

/// Get string value from JSON object
fn getJsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |val| {
        if (val == .string) {
            return val.string;
        }
    }
    return null;
}

/// Get float value from JSON object
fn getJsonFloat(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    if (obj.get(key)) |val| {
        switch (val) {
            .float => return val.float,
            .integer => return @floatFromInt(val.integer),
            else => return null,
        }
    }
    return null;
}

/// As getJsonFloat, for amounts and quantities: form builders often send them
/// as strings, and "12.50" is that amount, not a missing one. The ones that
/// cannot be read were refused before parsing began (jv.checkAmounts).
fn getJsonAmount(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    return jv.number(obj.get(key) orelse return null) catch null;
}

/// Duplicate a JSON string value (allocates memory)
fn dupeJsonString(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    if (getJsonString(obj, key)) |str| {
        return try allocator.dupe(u8, str);
    }
    return null;
}

/// Free InvoiceData allocated strings and items
pub fn freeInvoiceData(allocator: std.mem.Allocator, data: *const invoice.InvoiceData) void {
    // Free string fields
    if (data.document_type.len > 0) allocator.free(data.document_type);
    if (data.custom_title) |s| allocator.free(s);
    if (data.number_label) |s| allocator.free(s);
    if (data.company_name.len > 0) allocator.free(data.company_name);
    if (data.company_address.len > 0) allocator.free(data.company_address);
    if (data.company_vat.len > 0) allocator.free(data.company_vat);
    if (data.company_logo_base64) |s| allocator.free(s);
    if (data.logo_link_url) |s| allocator.free(s);
    if (data.client_name.len > 0) allocator.free(data.client_name);
    if (data.client_address.len > 0) allocator.free(data.client_address);
    if (data.client_vat.len > 0) allocator.free(data.client_vat);
    if (data.invoice_number.len > 0) allocator.free(data.invoice_number);
    if (data.invoice_date.len > 0) allocator.free(data.invoice_date);
    if (data.due_date.len > 0) allocator.free(data.due_date);
    if (data.blackbox_description.len > 0) allocator.free(data.blackbox_description);
    if (data.qr_base64) |s| allocator.free(s);
    if (data.qr_label) |s| allocator.free(s);
    if (data.verifactu_qr_base64) |s| allocator.free(s);
    if (data.verifactu_hash) |s| allocator.free(s);
    if (data.verifactu_series) |s| allocator.free(s);
    if (data.verifactu_nif) |s| allocator.free(s);
    if (data.verifactu_timestamp) |s| allocator.free(s);

    // Free crypto payment fields
    if (data.crypto_wallet) |s| allocator.free(s);
    if (data.crypto_sender_wallet) |s| allocator.free(s);
    if (data.crypto_custom_symbol) |s| allocator.free(s);
    if (data.crypto_payment) |cp| {
        var mutable_cp = cp;
        mutable_cp.deinit(allocator);
    }

    // Free payment button fields
    if (data.payment_button_url) |s| allocator.free(s);
    if (data.payment_button_label.len > 0) allocator.free(data.payment_button_label);
    if (data.payment_button_color.len > 0) allocator.free(data.payment_button_color);
    if (data.payment_button_text_color.len > 0) allocator.free(data.payment_button_text_color);

    // Free the multiple-payment-buttons array (each field is heap-allocated).
    for (data.payment_buttons) |b| {
        allocator.free(b.label);
        allocator.free(b.url);
        allocator.free(b.color);
        allocator.free(b.text_color);
    }
    if (data.payment_buttons.len > 0) allocator.free(data.payment_buttons);

    if (data.pay_now_url) |s| allocator.free(s);
    allocator.free(data.pay_now_label);
    if (data.pay_now_note.len > 0) allocator.free(data.pay_now_note);

    if (data.notes.len > 0) allocator.free(data.notes);
    if (data.payment_terms.len > 0) allocator.free(data.payment_terms);
    if (data.primary_color.len > 0) allocator.free(data.primary_color);
    if (data.secondary_color.len > 0) allocator.free(data.secondary_color);
    if (data.title_color.len > 0) allocator.free(data.title_color);
    if (data.company_name_color.len > 0) allocator.free(data.company_name_color);
    if (data.font_family.len > 0) allocator.free(data.font_family);
    if (data.currency_symbol.len > 0) allocator.free(data.currency_symbol);
    allocator.free(data.number_format.thousands);
    allocator.free(data.number_format.decimal);
    inline for (comptime fieldNamesOf(invoice.Labels)) |f_name| {
        const s = @field(data.labels, f_name);
        if (s.len > 0) allocator.free(s);
    }
    if (data.password.len > 0) allocator.free(data.password);
    if (data.owner_password.len > 0) allocator.free(data.owner_password);

    // Free items
    if (data.items.len > 0) {
        for (data.items) |item| {
            if (item.description.len > 0) allocator.free(item.description);
            if (item.unit.len > 0) allocator.free(item.unit);
        }
        allocator.free(data.items);
    }

    for (data.adjustments) |a| allocator.free(a.label);
    if (data.adjustments.len > 0) allocator.free(data.adjustments);
    if (data.payment_summary) |ps| {
        allocator.free(ps.title);
        for (ps.rows) |r| allocator.free(r.label);
        allocator.free(ps.rows);
    }
    if (data.due_date_label) |s| allocator.free(s);
    allocator.free(data.subject);
    allocator.free(data.payment_date);
    allocator.free(data.payment_method);
    inline for (comptime fieldNamesOf(invoice.BankDetails)) |f_name| {
        allocator.free(@field(data.bank_details, f_name));
    }
    allocator.free(data.signature_name);
    allocator.free(data.signature_title);
    if (data.signature_image_base64) |s| allocator.free(s);
}

// =============================================================================
// Crypto Receipt JSON Parsing
// =============================================================================

/// Parse JSON string to CryptoReceiptData
/// JSON format:
/// ```json
/// {
///   "tx_hash": "abc123...",
///   "from_address": "bc1q...",
///   "to_address": "bc1q...",
///   "amount": "1.23456789",
///   "symbol": "BTC",
///   "network": "bitcoin",
///   "timestamp": "2025-01-04T12:34:56Z",
///   "confirmations": 6,
///   "block_height": 823456,
///   "network_fee": "0.00012345",
///   "fiat_value": 45678.90,
///   "fiat_symbol": "USD",
///   "memo": "Payment for services",
///   "primary_color": "#f7931a",
///   "show_identicons": true
/// }
/// ```
pub fn parseCryptoReceiptJson(allocator: std.mem.Allocator, json_str: []const u8) !crypto_receipt.CryptoReceiptData {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidJson;
    };
    defer parsed.deinit();

    return parseCryptoReceiptFromValue(allocator, parsed.value);
}

/// Parse CryptoReceiptData from parsed JSON value
fn parseCryptoReceiptFromValue(allocator: std.mem.Allocator, root: std.json.Value) !crypto_receipt.CryptoReceiptData {
    if (root != .object) return error.InvalidJson;

    const obj = root.object;
    try jv.checkAmounts(obj, "", null, &.{ "fiat_value", "exchange_rate" });

    // Required fields
    const tx_hash = try dupeJsonString(allocator, obj, "tx_hash") orelse return error.MissingField;
    errdefer allocator.free(tx_hash);

    const from_address = try dupeJsonString(allocator, obj, "from_address") orelse return error.MissingField;
    errdefer allocator.free(from_address);

    const to_address = try dupeJsonString(allocator, obj, "to_address") orelse return error.MissingField;
    errdefer allocator.free(to_address);

    const amount = try dupeJsonString(allocator, obj, "amount") orelse return error.MissingField;
    errdefer allocator.free(amount);

    // Always allocate string fields so freeCryptoReceiptData can consistently free them
    const symbol = try dupeJsonString(allocator, obj, "symbol") orelse try allocator.dupe(u8, "BTC");
    errdefer allocator.free(symbol);

    const secondary_color = try dupeJsonString(allocator, obj, "secondary_color") orelse try allocator.dupe(u8, "#2c3e50");
    errdefer allocator.free(secondary_color);

    const fiat_symbol = try dupeJsonString(allocator, obj, "fiat_symbol") orelse try allocator.dupe(u8, "USD");
    errdefer allocator.free(fiat_symbol);

    var data = crypto_receipt.CryptoReceiptData{
        .tx_hash = tx_hash,
        .from_address = from_address,
        .to_address = to_address,
        .amount = amount,
        .symbol = symbol,
        .secondary_color = secondary_color,
        .fiat_symbol = fiat_symbol,
    };

    // Custom title (optional - defaults to document_type title)
    data.custom_title = try dupeJsonString(allocator, obj, "title");

    // Document type
    if (getJsonString(obj, "document_type")) |dt| {
        data.document_type = crypto_receipt.DocumentType.fromString(dt);
    }

    // Network parsing
    if (getJsonString(obj, "network")) |network_str| {
        data.network = crypto_receipt.Network.fromString(network_str);
    }

    data.timestamp = try dupeJsonString(allocator, obj, "timestamp");
    data.network_fee = try dupeJsonString(allocator, obj, "network_fee");
    data.fee_symbol = try dupeJsonString(allocator, obj, "fee_symbol");
    data.memo = try dupeJsonString(allocator, obj, "memo");
    data.qr_content = try dupeJsonString(allocator, obj, "qr_content");
    data.primary_color = try dupeJsonString(allocator, obj, "primary_color");
    data.footer_text = try dupeJsonString(allocator, obj, "footer_text");

    // Optional numeric fields
    if (getJsonInt(obj, "confirmations")) |c| {
        data.confirmations = @intCast(c);
    }

    if (getJsonInt(obj, "block_height")) |h| {
        data.block_height = @intCast(h);
    }

    data.fiat_value = getJsonAmount(obj, "fiat_value");
    data.exchange_rate = getJsonAmount(obj, "exchange_rate");

    // Boolean fields
    if (getJsonBool(obj, "show_identicons")) |b| {
        data.show_identicons = b;
    }

    return data;
}

/// Get integer value from JSON object
fn getJsonInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    if (obj.get(key)) |val| {
        if (val == .integer) {
            return val.integer;
        }
    }
    return null;
}

/// Get boolean value from JSON object
fn getJsonBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    if (obj.get(key)) |val| {
        if (val == .bool) {
            return val.bool;
        }
    }
    return null;
}

/// Free CryptoReceiptData allocated strings
/// Note: This only works for data created by parseCryptoReceiptJson,
/// which always allocates all string fields.
pub fn freeCryptoReceiptData(allocator: std.mem.Allocator, data: *const crypto_receipt.CryptoReceiptData) void {
    // Required fields (always allocated)
    allocator.free(data.tx_hash);
    allocator.free(data.from_address);
    allocator.free(data.to_address);
    allocator.free(data.amount);

    // Fields with defaults (always allocated by parser)
    allocator.free(data.symbol);
    allocator.free(data.secondary_color);
    allocator.free(data.fiat_symbol);

    // Optional fields
    if (data.custom_title) |s| allocator.free(s);
    if (data.timestamp) |s| allocator.free(s);
    if (data.network_fee) |s| allocator.free(s);
    if (data.fee_symbol) |s| allocator.free(s);
    if (data.memo) |s| allocator.free(s);
    if (data.qr_content) |s| allocator.free(s);
    if (data.primary_color) |s| allocator.free(s);
    if (data.footer_text) |s| allocator.free(s);
}

// =============================================================================
// Tests
// =============================================================================

test "parse simple invoice JSON" {
    const allocator = std.testing.allocator;

    const json =
        \\{
        \\  "document_type": "invoice",
        \\  "company_name": "Test Corp",
        \\  "company_vat": "ESB12345678",
        \\  "client_name": "Client Inc",
        \\  "invoice_number": "INV-001",
        \\  "invoice_date": "2025-11-29",
        \\  "items": [
        \\    {"description": "Service A", "quantity": 5, "unit_price": 100, "total": 500}
        \\  ],
        \\  "subtotal": 500,
        \\  "tax_rate": 0.21,
        \\  "tax_amount": 105,
        \\  "total": 605
        \\}
    ;

    const data = try parseInvoiceJson(allocator, json);
    defer freeInvoiceData(allocator, &data);

    try std.testing.expectEqualStrings("invoice", data.document_type);
    try std.testing.expectEqualStrings("Test Corp", data.company_name);
    try std.testing.expectEqualStrings("Client Inc", data.client_name);
    try std.testing.expectEqual(@as(usize, 1), data.items.len);
    try std.testing.expectEqualStrings("Service A", data.items[0].description);
    try std.testing.expectApproxEqAbs(@as(f64, 500), data.subtotal, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 605), data.total, 0.01);
}

test "show_tax defaults true for invoice, false for receipt" {
    const allocator = std.testing.allocator;

    // Invoice with no show_tax → defaults to true
    const inv = try parseInvoiceJson(allocator,
        \\{"document_type": "invoice", "company_name": "Co"}
    );
    defer freeInvoiceData(allocator, &inv);
    try std.testing.expect(inv.show_tax);

    // Receipt with no show_tax → defaults to false
    const rct = try parseInvoiceJson(allocator,
        \\{"document_type": "receipt", "company_name": "Lutuno Ltd"}
    );
    defer freeInvoiceData(allocator, &rct);
    try std.testing.expect(!rct.show_tax);
}

test "show_tax explicit value and show_vat alias override the default" {
    const allocator = std.testing.allocator;

    // Explicit false on an invoice overrides the true default
    const inv = try parseInvoiceJson(allocator,
        \\{"document_type": "invoice", "show_tax": false}
    );
    defer freeInvoiceData(allocator, &inv);
    try std.testing.expect(!inv.show_tax);

    // show_vat alias re-enables tax on a receipt
    const rct = try parseInvoiceJson(allocator,
        \\{"document_type": "receipt", "show_vat": true}
    );
    defer freeInvoiceData(allocator, &rct);
    try std.testing.expect(rct.show_tax);
}

test "preset expands to the house defaults" {
    const allocator = std.testing.allocator;

    const rct = try parseInvoiceJson(allocator, "{\"preset\": \"receipt\"}");
    defer freeInvoiceData(allocator, &rct);
    try std.testing.expectEqualStrings("receipt", rct.document_type);
    try std.testing.expect(!rct.show_tax);
    try std.testing.expect(!rct.show_branding);
    try std.testing.expectEqual(invoice.Theme.classic, rct.theme);

    const sq = try parseInvoiceJson(allocator, "{\"preset\": \"squircle\"}");
    defer freeInvoiceData(allocator, &sq);
    try std.testing.expectEqual(invoice.Theme.squircle, sq.theme);
    try std.testing.expectEqual(invoice.TableStyle.bands, sq.table_style);
    try std.testing.expectEqualStrings("invoice", sq.document_type);

    const gl = try parseInvoiceJson(allocator, "{\"preset\": \"glass\"}");
    defer freeInvoiceData(allocator, &gl);
    try std.testing.expectEqual(invoice.Theme.glass, gl.theme);

    const min = try parseInvoiceJson(allocator, "{\"preset\": \"minimal\"}");
    defer freeInvoiceData(allocator, &min);
    try std.testing.expectEqual(invoice.TableStyle.minimal, min.table_style);
    try std.testing.expect(!min.show_branding);
    try std.testing.expectEqual(invoice.Theme.classic, min.theme);
}

test "explicit keys override every field a preset would set" {
    const allocator = std.testing.allocator;

    const data = try parseInvoiceJson(allocator,
        \\{"preset": "receipt", "document_type": "invoice", "show_tax": true,
        \\ "show_branding": true, "theme": "glass", "table_style": "boxes"}
    );
    defer freeInvoiceData(allocator, &data);

    try std.testing.expectEqualStrings("invoice", data.document_type);
    try std.testing.expect(data.show_tax);
    try std.testing.expect(data.show_branding);
    try std.testing.expectEqual(invoice.Theme.glass, data.theme);
    try std.testing.expectEqual(invoice.TableStyle.boxes, data.table_style);
}

test "receipt preset keeps show_tax false even when document_type is overridden" {
    const allocator = std.testing.allocator;

    // The preset sets document_type AND show_tax; overriding one must not
    // silently restore the other's ordinary default.
    const data = try parseInvoiceJson(allocator,
        \\{"preset": "receipt", "document_type": "invoice"}
    );
    defer freeInvoiceData(allocator, &data);
    try std.testing.expect(!data.show_tax);
}

test "absent preset leaves every default untouched" {
    const allocator = std.testing.allocator;

    const data = try parseInvoiceJson(allocator, "{\"company_name\": \"Co\"}");
    defer freeInvoiceData(allocator, &data);

    try std.testing.expectEqualStrings("invoice", data.document_type);
    try std.testing.expect(data.show_tax);
    try std.testing.expect(data.show_branding);
    try std.testing.expectEqual(invoice.Theme.classic, data.theme);
    try std.testing.expectEqual(invoice.TableStyle.bands, data.table_style);
}

test "unknown preset is refused, not silently ignored" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.UnknownPreset, parseInvoiceJson(allocator,
        \\{"preset": "squircel", "company_name": "Co"}
    ));
    // The diagnostic names the valid set so the caller can fix the typo.
    const msg = describeInvoiceError(error.UnknownPreset).?;
    try std.testing.expect(std.mem.indexOf(u8, msg, "squircle") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "receipt") != null);
}

test "title_color falls back to primary_color, explicit key still wins" {
    const allocator = std.testing.allocator;

    const inherited = try parseInvoiceJson(allocator,
        \\{"company_name": "Co", "primary_color": "#3B30E0"}
    );
    defer freeInvoiceData(allocator, &inherited);
    try std.testing.expectEqualStrings("#3B30E0", inherited.title_color);

    const explicit = try parseInvoiceJson(allocator,
        \\{"company_name": "Co", "primary_color": "#3B30E0", "title_color": "#b39a7d"}
    );
    defer freeInvoiceData(allocator, &explicit);
    try std.testing.expectEqualStrings("#b39a7d", explicit.title_color);

    // A payload that sets neither keeps the template's own default.
    const bare = try parseInvoiceJson(allocator, "{\"company_name\": \"Co\"}");
    defer freeInvoiceData(allocator, &bare);
    try std.testing.expectEqualStrings("#b39a7d", bare.title_color);
}

test "line items are capped" {
    const allocator = std.testing.allocator;

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"items\":[");
    for (0..MAX_LINE_ITEMS) |i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.appendSlice(allocator, "{\"description\":\"x\",\"quantity\":1,\"unit_price\":1,\"total\":1}");
    }
    try buf.appendSlice(allocator, "]}");

    // Exactly at the cap parses.
    const at_cap = try parseInvoiceJson(allocator, buf.items);
    defer freeInvoiceData(allocator, &at_cap);
    try std.testing.expectEqual(MAX_LINE_ITEMS, at_cap.items.len);

    // One past it is refused before anything is allocated.
    try buf.replaceRange(allocator, buf.items.len - 2, 2, ",{\"description\":\"x\"}]}");
    try std.testing.expectError(error.TooManyLineItems, parseInvoiceJson(allocator, buf.items));
}

test "parse invoice with colors" {
    const allocator = std.testing.allocator;

    const json =
        \\{
        \\  "company_name": "Acme",
        \\  "primary_color": "#ff0000",
        \\  "secondary_color": "#00ff00",
        \\  "display_mode": "blackbox",
        \\  "blackbox_description": "Professional services"
        \\}
    ;

    const data = try parseInvoiceJson(allocator, json);
    defer freeInvoiceData(allocator, &data);

    try std.testing.expectEqualStrings("#ff0000", data.primary_color);
    try std.testing.expectEqualStrings("#00ff00", data.secondary_color);
    try std.testing.expectEqual(invoice.DisplayMode.blackbox, data.display_mode);
    try std.testing.expectEqualStrings("Professional services", data.blackbox_description);
}

test "parse crypto receipt JSON" {
    const allocator = std.testing.allocator;

    const json =
        \\{
        \\  "tx_hash": "abc123def456789012345678901234567890",
        \\  "from_address": "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq",
        \\  "to_address": "bc1qc7slrfxkknqcq2jevvvkdgvrt8080852dfjewde",
        \\  "amount": "0.12345678",
        \\  "symbol": "BTC",
        \\  "network": "bitcoin",
        \\  "timestamp": "2025-01-04 12:34:56 UTC",
        \\  "confirmations": 6,
        \\  "block_height": 823456,
        \\  "network_fee": "0.00001234",
        \\  "fiat_value": 5432.10,
        \\  "memo": "Payment for services"
        \\}
    ;

    const data = try parseCryptoReceiptJson(allocator, json);
    defer freeCryptoReceiptData(allocator, &data);

    try std.testing.expectEqualStrings("abc123def456789012345678901234567890", data.tx_hash);
    try std.testing.expectEqualStrings("bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq", data.from_address);
    try std.testing.expectEqualStrings("0.12345678", data.amount);
    try std.testing.expectEqual(crypto_receipt.Network.bitcoin, data.network);
    try std.testing.expectEqual(@as(?u32, 6), data.confirmations);
    try std.testing.expectEqual(@as(?u64, 823456), data.block_height);
    try std.testing.expectEqualStrings("Payment for services", data.memo.?);
}

test "parse crypto receipt missing required field" {
    const allocator = std.testing.allocator;

    const json =
        \\{
        \\  "from_address": "bc1q...",
        \\  "to_address": "bc1q...",
        \\  "amount": "1.0"
        \\}
    ;

    const result = parseCryptoReceiptJson(allocator, json);
    try std.testing.expectError(error.MissingField, result);
}

test "absent totals are derived from the items; explicit zeros are kept" {
    const allocator = std.testing.allocator;

    // No subtotal / tax_amount / total keys: all three derived.
    const derived = try parseInvoiceJson(allocator,
        \\{"preset": "glass", "tax_rate": 0.2, "items": [
        \\  {"description": "A", "quantity": 2, "unit_price": 450, "total": 900},
        \\  {"description": "B", "quantity": 1, "unit_price": 320, "total": 320}]}
    );
    defer freeInvoiceData(allocator, &derived);
    try std.testing.expectApproxEqAbs(@as(f64, 1220), derived.subtotal, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 244), derived.tax_amount, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1464), derived.total, 0.001);

    // Present keys win, even as 0.
    const explicit = try parseInvoiceJson(allocator,
        \\{"subtotal": 0, "tax_amount": 0, "total": 0,
        \\ "items": [{"description": "A", "quantity": 1, "unit_price": 10, "total": 10}]}
    );
    defer freeInvoiceData(allocator, &explicit);
    try std.testing.expectEqual(@as(f64, 0), explicit.subtotal);
    try std.testing.expectEqual(@as(f64, 0), explicit.tax_amount);
    try std.testing.expectEqual(@as(f64, 0), explicit.total);

    // Only the absent figure is derived, building on the supplied ones.
    const partial = try parseInvoiceJson(allocator,
        \\{"subtotal": 100, "tax_rate": 0.1,
        \\ "items": [{"description": "A", "quantity": 1, "unit_price": 10, "total": 10}]}
    );
    defer freeInvoiceData(allocator, &partial);
    try std.testing.expectApproxEqAbs(@as(f64, 10), partial.tax_amount, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 110), partial.total, 0.001);
}

test "line discount, adjustments and receipts feed the derived totals" {
    const allocator = std.testing.allocator;

    const data = try parseInvoiceJson(allocator,
        \\{"tax_rate": 0.2,
        \\ "items": [
        \\  {"description": "Hours", "quantity": 10, "unit": "hrs", "unit_price": 80, "discount": 10},
        \\  {"description": "Fixed", "quantity": 1, "unit_price": 300}],
        \\ "adjustments": [{"label": "Shipping", "amount": 50}, {"label": "Credit", "amount": -150}],
        \\ "amount_paid": 500, "payment_date": "2026-09-03", "payment_method": "Card"}
    );
    defer freeInvoiceData(allocator, &data);

    // 10 x 80 less 10% = 720; + 300 = 1020 subtotal.
    try std.testing.expectApproxEqAbs(@as(f64, 720), data.items[0].total, 0.001);
    try std.testing.expectEqualStrings("hrs", data.items[0].unit);
    try std.testing.expectApproxEqAbs(@as(f64, 10), data.items[0].discount, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1020), data.subtotal, 0.001);
    // Taxable base 1020 + 50 - 150 = 920 -> tax 184 -> total 1104.
    try std.testing.expectEqual(@as(usize, 2), data.adjustments.len);
    try std.testing.expectEqualStrings("Shipping", data.adjustments[0].label);
    try std.testing.expectApproxEqAbs(@as(f64, 184), data.tax_amount, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1104), data.total, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 604), invoice.balanceDue(data.total, data.amount_paid.?), 0.001);
    try std.testing.expectEqualStrings("Card", data.payment_method);

    // A receipt (tax hidden by default) derives an untaxed total.
    const rct = try parseInvoiceJson(allocator,
        \\{"preset": "receipt", "items": [{"description": "X", "quantity": 3, "unit_price": 20}],
        \\ "adjustments": [{"label": "Delivery", "amount": 5}], "amount_paid": 65}
    );
    defer freeInvoiceData(allocator, &rct);
    try std.testing.expectEqual(@as(f64, 0), rct.tax_amount);
    try std.testing.expectApproxEqAbs(@as(f64, 65), rct.total, 0.001);
    try std.testing.expectEqual(@as(f64, 0), invoice.balanceDue(rct.total, rct.amount_paid.?));
}

test "items[].tax_rate: per-line rates are read and the totals derived per rate" {
    const allocator = std.testing.allocator;
    const data = try parseInvoiceJson(allocator,
        \\{"tax_rate": 0.2, "items": [
        \\  {"description": "Panels", "quantity": 1, "unit_price": 4160, "tax_rate": 0},
        \\  {"description": "Battery", "quantity": 1, "unit_price": 3800, "tax_rate": 0},
        \\  {"description": "Charger", "quantity": 1, "unit_price": 1000, "tax_rate": 0.2},
        \\  {"description": "Survey", "quantity": 1, "unit_price": 20.70, "tax_rate": null},
        \\  {"description": "Insulation", "quantity": 1, "unit_price": 20.70, "tax_rate": 0.05}],
        \\ "adjustments": [{"label": "Delivery", "amount": 50}]}
    );
    defer freeInvoiceData(allocator, &data);
    try std.testing.expectEqual(@as(?f64, 0), data.items[0].tax_rate);
    try std.testing.expectEqual(@as(?f64, 0.2), data.items[2].tax_rate);
    try std.testing.expectEqual(@as(?f64, null), data.items[3].tax_rate);
    try std.testing.expectEqual(@as(?f64, 0.05), data.items[4].tax_rate);
    // 0%: 7960.00 -> 0. 5%: 20.70 -> 103.5p -> 1.04. 20%: 1000 + 20.70
    // (document rate) + 50 delivery = 1070.70 -> 214.14. Tax 215.18.
    try std.testing.expectApproxEqAbs(@as(f64, 9001.40), data.subtotal, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 215.18), data.tax_amount, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 9266.58), data.total, 1e-9);
}

test "items[].tax_rate: 123.50 at 5% beside a 0% line derives 6.18" {
    const allocator = std.testing.allocator;
    const data = try parseInvoiceJson(allocator,
        \\{"tax_rate": 0.2, "items": [{"description": "A", "quantity": 1, "unit_price": 123.50, "tax_rate": 0.05},
        \\  {"description": "B", "quantity": 1, "unit_price": 100, "tax_rate": 0}]}
    );
    defer freeInvoiceData(allocator, &data);
    try std.testing.expectEqual(@as(f64, 6.18), data.tax_amount);
    try std.testing.expectEqual(@as(f64, 229.68), data.total);
}

test "items[].tax_rate: lines at one rate derive the totals of a single-rate document" {
    const allocator = std.testing.allocator;
    // 20.70 at 5% is 1.04 on a mixed-rate document; at one rate it derives
    // exactly what the same document with only `"tax_rate": 0.05` derives.
    const rated = try parseInvoiceJson(allocator,
        \\{"items": [{"description": "A", "quantity": 1, "unit_price": 20.70, "tax_rate": 0.05}]}
    );
    defer freeInvoiceData(allocator, &rated);
    const plain = try parseInvoiceJson(allocator,
        \\{"tax_rate": 0.05, "items": [{"description": "A", "quantity": 1, "unit_price": 20.70}]}
    );
    defer freeInvoiceData(allocator, &plain);
    try std.testing.expectEqual(plain.subtotal, rated.subtotal);
    try std.testing.expectEqual(plain.tax_amount, rated.tax_amount);
    try std.testing.expectEqual(plain.total, rated.total);
}

test "items[].tax_rate: absent or null keeps the single-rate derivation" {
    const allocator = std.testing.allocator;
    const data = try parseInvoiceJson(allocator,
        \\{"tax_rate": 0.2, "items": [{"description": "A", "quantity": 1, "unit_price": 100, "tax_rate": null},
        \\  {"description": "B", "quantity": 1, "unit_price": 50}]}
    );
    defer freeInvoiceData(allocator, &data);
    try std.testing.expect(!invoice.hasLineRates(data.items));
    try std.testing.expectApproxEqAbs(@as(f64, 30), data.tax_amount, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 180), data.total, 1e-9);
}

test "items[].tax_rate: anything but null or a number from 0 to 1 is refused" {
    const allocator = std.testing.allocator;
    const bad = [_][]const u8{
        \\{"items": [{"description": "A", "unit_price": 1, "tax_rate": 1.5}]}
        ,
        \\{"items": [{"description": "A", "unit_price": 1, "tax_rate": -0.01}]}
        ,
        \\{"items": [{"description": "A", "unit_price": 1, "tax_rate": "0.2"}]}
        ,
        \\{"items": [{"description": "A", "unit_price": 1, "tax_rate": true}]}
        ,
        \\{"items": [{"description": "A", "unit_price": 1, "tax_rate": 20}]}
    };
    for (bad) |json| try std.testing.expectError(error.InvalidItemTaxRate, parseInvoiceJson(allocator, json));
    try std.testing.expect(describeInvoiceError(error.InvalidItemTaxRate) != null);

    // The bounds themselves are valid rates.
    const edges = try parseInvoiceJson(allocator,
        \\{"items": [{"description": "A", "unit_price": 1, "tax_rate": 0}, {"description": "B", "unit_price": 1, "tax_rate": 1}]}
    );
    defer freeInvoiceData(allocator, &edges);
    try std.testing.expectEqual(@as(?f64, 1), edges.items[1].tax_rate);
}

test "items[].tax_rate: a mixed-rate document's supplied totals must reconcile" {
    const allocator = std.testing.allocator;
    const items =
        \\"items": [{"description": "Panels", "quantity": 1, "unit_price": 7960, "tax_rate": 0},
        \\  {"description": "Charger", "quantity": 1, "unit_price": 1000, "tax_rate": 0.2}]
    ;
    // Every refusal frees what the parse allocated (std.testing.allocator
    // fails the test on a leak).
    try std.testing.expectError(error.TaxAmountMismatch, parseInvoiceJson(allocator, "{\"tax_rate\": 0.2, \"tax_amount\": 210, " ++ items ++ "}"));
    try std.testing.expectError(error.SubtotalMismatch, parseInvoiceJson(allocator, "{\"tax_rate\": 0.2, \"subtotal\": 9000, \"tax_amount\": 200, " ++ items ++ "}"));
    try std.testing.expectError(error.TotalMismatch, parseInvoiceJson(allocator, "{\"tax_rate\": 0.2, \"total\": 9999, " ++ items ++ "}"));
    for ([_]anyerror{ error.TaxAmountMismatch, error.SubtotalMismatch, error.TotalMismatch, error.TooManyTaxRates, error.InvalidTaxRate, error.AmountOutOfRange }) |e| {
        const msg = describeInvoiceError(e).?;
        // Fits the 128-byte "JSON parse error: <detail>" buffer of the C/WASM exports.
        try std.testing.expect(msg.len + "JSON parse error: ".len <= 128);
    }

    // Within half a penny of the per-rate sum is accepted and drawn as given.
    const close = try parseInvoiceJson(allocator, "{\"tax_rate\": 0.2, \"subtotal\": 8960, \"tax_amount\": 200.004, \"total\": 9160.004, " ++ items ++ "}");
    defer freeInvoiceData(allocator, &close);
    try std.testing.expectEqual(@as(f64, 200.004), close.tax_amount);

    // Tax hidden: no per-rate rows are drawn, so a stray tax_amount is kept.
    const hidden = try parseInvoiceJson(allocator, "{\"show_tax\": false, \"tax_amount\": 210, " ++ items ++ "}");
    defer freeInvoiceData(allocator, &hidden);
    try std.testing.expectApproxEqAbs(@as(f64, 8960), hidden.total, 1e-9);

    // A single rate (every line at 20%): supplied figures are drawn verbatim,
    // as on a document without line rates.
    const single = try parseInvoiceJson(allocator,
        \\{"tax_rate": 0.2, "tax_amount": 999, "items": [{"description": "A", "quantity": 1, "unit_price": 100, "tax_rate": 0.2}]}
    );
    defer freeInvoiceData(allocator, &single);
    try std.testing.expectEqual(@as(f64, 999), single.tax_amount);
    try std.testing.expectApproxEqAbs(@as(f64, 1099), single.total, 1e-9);
}

test "items[].tax_rate: more than eight rates, or an unusable document rate, is refused" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"items\":[");
    for (0..9) |i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.print(allocator, "{{\"description\":\"x\",\"unit_price\":1,\"tax_rate\":0.0{d}}}", .{i});
    }
    try buf.appendSlice(allocator, "]}");
    try std.testing.expectError(error.TooManyTaxRates, parseInvoiceJson(allocator, buf.items));

    try std.testing.expectError(error.InvalidTaxRate, parseInvoiceJson(allocator,
        \\{"tax_rate": 20, "items": [{"description": "A", "unit_price": 1, "tax_rate": 0}, {"description": "B", "unit_price": 1}]}
    ));
}

test "block toggles default from the document type and preset" {
    const allocator = std.testing.allocator;

    const bare = try parseInvoiceJson(allocator, "{\"company_name\": \"Co\"}");
    defer freeInvoiceData(allocator, &bare);
    try std.testing.expect(bare.show_client);
    try std.testing.expect(bare.show_qty_columns);
    try std.testing.expect(bare.show_bank_details);
    try std.testing.expect(!bare.show_signature);
    try std.testing.expect(bare.due_date_label == null);
    try std.testing.expect(bare.amount_paid == null);
    try std.testing.expect(bare.paid_stamp == null);
    try std.testing.expect(bare.bank_details.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), bare.adjustments.len);

    const quote = try parseInvoiceJson(allocator, "{\"preset\": \"quote\"}");
    defer freeInvoiceData(allocator, &quote);
    try std.testing.expectEqualStrings("quote", quote.document_type);
    try std.testing.expect(!quote.show_bank_details);
    try std.testing.expect(quote.show_tax);

    const rct = try parseInvoiceJson(allocator, "{\"document_type\": \"receipt\"}");
    defer freeInvoiceData(allocator, &rct);
    try std.testing.expect(!rct.show_bank_details);

    const inv = try parseInvoiceJson(allocator, "{\"preset\": \"invoice\", \"show_bank_details\": false, \"show_client\": false, \"show_qty_columns\": false, \"show_signature\": true}");
    defer freeInvoiceData(allocator, &inv);
    try std.testing.expectEqualStrings("invoice", inv.document_type);
    try std.testing.expect(!inv.show_bank_details);
    try std.testing.expect(!inv.show_client);
    try std.testing.expect(!inv.show_qty_columns);
    try std.testing.expect(inv.show_signature);

    const custom = try parseInvoiceJson(allocator, "{\"preset\": \"custom\", \"title\": \"PURCHASE ORDER\", \"number_label\": \"PO #:\"}");
    defer freeInvoiceData(allocator, &custom);
    try std.testing.expectEqualStrings("custom", custom.document_type);
    try std.testing.expectEqualStrings("PURCHASE ORDER", custom.custom_title.?);
}

test "style and theme select every visual style; receipt is not forced classic" {
    const allocator = std.testing.allocator;

    const names = [_][]const u8{ "classic", "squircle", "glass", "minimal", "letterhead" };
    const themes = [_]invoice.Theme{ .classic, .squircle, .glass, .minimal, .letterhead };
    for (names, themes) |n, t| {
        const style_json = try std.json.Stringify.valueAlloc(allocator, .{ .style = n }, .{});
        defer allocator.free(style_json);
        const a = try parseInvoiceJson(allocator, style_json);
        defer freeInvoiceData(allocator, &a);
        try std.testing.expectEqual(t, a.theme);
        const theme_json = try std.json.Stringify.valueAlloc(allocator, .{ .theme = n }, .{});
        defer allocator.free(theme_json);
        const b = try parseInvoiceJson(allocator, theme_json);
        defer freeInvoiceData(allocator, &b);
        try std.testing.expectEqual(t, b.theme);
    }

    // `style` wins over `theme`; the letterhead preset sets the theme.
    const both = try parseInvoiceJson(allocator, "{\"theme\": \"glass\", \"style\": \"minimal\"}");
    defer freeInvoiceData(allocator, &both);
    try std.testing.expectEqual(invoice.Theme.minimal, both.theme);
    const lh = try parseInvoiceJson(allocator, "{\"preset\": \"letterhead\"}");
    defer freeInvoiceData(allocator, &lh);
    try std.testing.expectEqual(invoice.Theme.letterhead, lh.theme);

    const rct = try parseInvoiceJson(allocator, "{\"preset\": \"receipt\", \"style\": \"glass\"}");
    defer freeInvoiceData(allocator, &rct);
    try std.testing.expectEqual(invoice.Theme.glass, rct.theme);
    try std.testing.expectEqualStrings("receipt", rct.document_type);

    // The legacy "minimal" preset keeps its meaning: classic theme, rule-only table.
    const legacy = try parseInvoiceJson(allocator, "{\"preset\": \"minimal\"}");
    defer freeInvoiceData(allocator, &legacy);
    try std.testing.expectEqual(invoice.Theme.classic, legacy.theme);
    try std.testing.expectEqual(invoice.TableStyle.minimal, legacy.table_style);
}

test "bank details, signature and labels parse" {
    const allocator = std.testing.allocator;

    const data = try parseInvoiceJson(allocator,
        \\{"bank_details": {"account_name": "Example Ltd", "sort_code": "00-00-00",
        \\  "account_number": "00000000", "swift": "XMPLGB2L", "reference": "INV-1"},
        \\ "show_signature": true, "signature_name": "A. Person", "signature_title": "Director",
        \\ "due_date_label": "Pay by:", "subject": "Phase 1",
        \\ "labels": {"balance_due": "Saldo:"}}
    );
    defer freeInvoiceData(allocator, &data);
    try std.testing.expectEqualStrings("Example Ltd", data.bank_details.account_name);
    try std.testing.expectEqualStrings("XMPLGB2L", data.bank_details.bic);
    try std.testing.expectEqualStrings("", data.bank_details.iban);
    try std.testing.expect(!data.bank_details.isEmpty());
    try std.testing.expectEqualStrings("A. Person", data.signature_name);
    try std.testing.expectEqualStrings("Pay by:", data.due_date_label.?);
    try std.testing.expectEqualStrings("Phase 1", data.subject);
    try std.testing.expectEqualStrings("Saldo:", data.labels.balance_due);
    try std.testing.expectEqualStrings("Amount Paid:", data.labels.amount_paid);
}

test "adjustments are capped and non-object items are safe" {
    const allocator = std.testing.allocator;

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"adjustments\":[");
    for (0..MAX_ADJUSTMENTS + 1) |i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.appendSlice(allocator, "{\"label\":\"x\",\"amount\":1}");
    }
    try buf.appendSlice(allocator, "]}");
    try std.testing.expectError(error.TooManyAdjustments, parseInvoiceJson(allocator, buf.items));

    const odd = try parseInvoiceJson(allocator, "{\"items\": [1, \"x\", {\"description\": \"ok\", \"total\": 5}]}");
    defer freeInvoiceData(allocator, &odd);
    try std.testing.expectEqual(@as(usize, 3), odd.items.len);
    try std.testing.expectEqualStrings("", odd.items[0].description);
    try std.testing.expectApproxEqAbs(@as(f64, 5), odd.subtotal, 0.001);
}

test "number_format parses, defaults to UK marks and ignores bad values" {
    const allocator = std.testing.allocator;

    const def = try parseInvoiceJson(allocator, "{}");
    defer freeInvoiceData(allocator, &def);
    try std.testing.expectEqualStrings(",", def.number_format.thousands);
    try std.testing.expectEqualStrings(".", def.number_format.decimal);

    const es = try parseInvoiceJson(allocator, "{\"number_format\": {\"thousands\": \".\", \"decimal\": \",\"}}");
    defer freeInvoiceData(allocator, &es);
    try std.testing.expectEqualStrings(".", es.number_format.thousands);
    try std.testing.expectEqualStrings(",", es.number_format.decimal);

    const odd = try parseInvoiceJson(allocator, "{\"number_format\": {\"thousands\": \"\", \"decimal\": \"\"}}");
    defer freeInvoiceData(allocator, &odd);
    try std.testing.expectEqualStrings("", odd.number_format.thousands);
    try std.testing.expectEqualStrings(".", odd.number_format.decimal);

    const long = try parseInvoiceJson(allocator, "{\"number_format\": {\"thousands\": \"xxxxx\", \"decimal\": 3}}");
    defer freeInvoiceData(allocator, &long);
    try std.testing.expectEqualStrings(",", long.number_format.thousands);
    try std.testing.expectEqualStrings(".", long.number_format.decimal);
}

test "pay_now fields parse, default the label and free cleanly" {
    const allocator = std.testing.allocator;
    const with =
        \\{"items": [{"description": "A", "quantity": 1, "unit_price": 10}],
        \\ "pay_now_url": "https://pay.example.com/i/1", "pay_now_note": "Card, Apple Pay"}
    ;
    const data = try parseInvoiceJson(allocator, with);
    defer freeInvoiceData(allocator, &data);
    try std.testing.expectEqualStrings("https://pay.example.com/i/1", data.pay_now_url.?);
    try std.testing.expectEqualStrings("Pay now", data.pay_now_label);
    try std.testing.expectEqualStrings("Card, Apple Pay", data.pay_now_note);

    const without = try parseInvoiceJson(allocator, "{\"pay_now_label\": \"Pagar\"}");
    defer freeInvoiceData(allocator, &without);
    try std.testing.expect(without.pay_now_url == null);
    try std.testing.expectEqualStrings("Pagar", without.pay_now_label);
    try std.testing.expectEqualStrings("", without.pay_now_note);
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
