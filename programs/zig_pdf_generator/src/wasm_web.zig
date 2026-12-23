//! Freestanding browser WASM entry point (no WASI, no libc).
//!
//! `src/wasm.zig` is the full edge/WASI build — it pulls in the PDF *extractor*
//! and `share_certificate`'s path-based image loading, both of which reference
//! `std.Io.Threaded` (posix `getrandom`/`IOV_MAX`) and therefore do NOT compile
//! for `wasm32-freestanding`. This root exports only the **pure, browser-safe
//! generators** — the ones that take JSON in and bytes out, decoding any images
//! from inline base64 (never the filesystem). The module imports nothing from
//! the host, so the page instantiates it with an empty import object (no WASI
//! shim needed).
//!
//! It also exports `zigpdf_read_form_fields` (PDF bytes in, JSON of the filled
//! form fields out), which uses only the extractor's object parser, not its
//! text pipeline, and so compiles here.
//!
//! Built by `zig build wasm-web` → `zig-out/lib/zigpdf_web.wasm`.
//!
//! ABI (same as wasm.zig):
//!   ptr = wasm_alloc(json_len)                       // write UTF-8 JSON here
//!   lenPtr = wasm_alloc(4)
//!   pdfPtr = zigpdf_generate_presentation(ptr, json_len, lenPtr)
//!   pdfLen = DataView(memory.buffer).getUint32(lenPtr, true)
//!   bytes  = Uint8Array(memory.buffer, pdfPtr, pdfLen).slice()
//!   zigpdf_free(ptr, json_len); zigpdf_free(pdfPtr, pdfLen); zigpdf_free(lenPtr, 4)
//! On failure the generate fns return 0; read zigpdf_get_error() for the reason.

const std = @import("std");
const warnings = @import("warnings.zig");
const jv = @import("jv.zig");

const invoice = @import("invoice.zig");
const json_parser = @import("json.zig");
const presentation = @import("presentation.zig");
const proposal = @import("proposal.zig");
const clean_quote = @import("clean_quote.zig");
const letter = @import("letter.zig");
const legend_letter = @import("legend_letter.zig");
const solar_letter = @import("solar_letter.zig");
const docx_bridge = @import("docx_bridge.zig");
const order_email = @import("order_email.zig");
const beacon_solar_report = @import("beacon_solar_report.zig");
const website_health_report = @import("website_health_report.zig");

// std.heap.wasm_allocator behind a guard against its shrink leak, so an
// instance the host keeps for many documents stays flat (see zig_docx/src/wasm_heap.zig).
const wasm_allocator = @import("zig_docx").wasm_heap.allocator;

// ---- memory management -----------------------------------------------------

export fn wasm_alloc(size: usize) usize {
    const slice = wasm_allocator.alloc(u8, size) catch return 0;
    return @intFromPtr(slice.ptr);
}

export fn wasm_free(ptr: usize, size: usize) void {
    if (ptr == 0) return;
    const slice_ptr: [*]u8 = @ptrFromInt(ptr);
    wasm_allocator.free(slice_ptr[0..size]);
}

export fn zigpdf_free(ptr: usize, size: usize) void {
    wasm_free(ptr, size);
}

// ---- error / version -------------------------------------------------------

var last_error: [256]u8 = @splat(0);

fn setLastError(msg: []const u8) void {
    warnings.clear();
    const copy_len = @min(msg.len, last_error.len - 1);
    @memcpy(last_error[0..copy_len], msg[0..copy_len]);
    last_error[copy_len] = 0;
}

export fn zigpdf_get_error() [*:0]const u8 {
    return @ptrCast(&last_error);
}

/// What the last PDF made on this thread was made without: one warning per
/// line, for images that were given but could not be read. Empty when nothing
/// was left out, and after a call that failed. Read it before the next call.
export fn zigpdf_get_warnings() [*:0]const u8 {
    return warnings.text().ptr;
}

export fn zigpdf_version() [*:0]const u8 {
    return "1.0.0-wasm-web";
}

// ---- form fields -----------------------------------------------------------

const pdf_form_reader = @import("pdf_form_reader.zig");

/// Read the values in a PDF's fillable form as a JSON object of field name →
/// typed text / checkbox true-false (see pdf_form_reader.zig). Same ABI as the
/// generators: PDF bytes in, JSON bytes out (free with zigpdf_free), 0 on
/// error with zigpdf_get_error() saying why.
export fn zigpdf_read_form_fields(pdf_ptr: [*]const u8, pdf_len: usize, output_len: *usize) ?[*]u8 {
    const json = pdf_form_reader.readFormFieldsJson(wasm_allocator, pdf_ptr[0..pdf_len]) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Form field read error: {s}", .{jv.describe(err)}) catch "Form field read error");
        return null;
    };
    output_len.* = json.len;
    return json.ptr;
}

// ---- generators ------------------------------------------------------------

fn validateUtf8(json_slice: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(json_slice)) {
        setLastError("Invalid UTF-8 input");
        return false;
    }
    return true;
}

/// Canvas / presentation renderer — the Beacon solar proposal target.
export fn zigpdf_generate_presentation(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const pdf_bytes = presentation.generatePresentationFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Presentation error: {s}", .{jv.describe(err)}) catch "Presentation error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

/// Beacon Solar Proposal — 20-page report from a small CrgQuote JSON (the ~28
/// per-lead fields; missing fields fall back to the sample defaults). Brand
/// assets are embedded, so no images need to be supplied.
export fn zigpdf_generate_beacon_solar_report(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const pdf_bytes = beacon_solar_report.generateCrgSolarReportFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Beacon report error: {s}", .{jv.describe(err)}) catch "Beacon report error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

/// Website Health & Compliance Audit — baton-audit SiteHealthReport JSON in,
/// paginating branded PDF out (QE assets embedded).
export fn zigpdf_generate_health_report(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const pdf_bytes = website_health_report.generateWebsiteHealthReportFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Health report error: {s}", .{jv.describe(err)}) catch "Health report error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

/// Standard invoice / quote.
export fn zigpdf_generate_invoice(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const data = json_parser.parseInvoiceJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        const detail = json_parser.describeInvoiceError(err) orelse jv.describe(err);
        setLastError(std.fmt.bufPrint(&buf, "JSON parse error: {s}", .{detail}) catch "JSON parse error");
        return null;
    };
    defer json_parser.freeInvoiceData(wasm_allocator, &data);
    const pdf_bytes = invoice.generateInvoice(wasm_allocator, data) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "PDF generation error: {s}", .{jv.describe(err)}) catch "PDF generation error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

/// Branded pitch-deck proposal (legacy) — shares the clean_quote schema.
export fn zigpdf_generate_proposal(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const pdf_bytes = proposal.generateProposalFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Proposal error: {s}", .{jv.describe(err)}) catch "Proposal error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

/// Minimalist clean-quote (QUOTE/INVOICE/HANDOVER/INSPECTION by ref prefix).
export fn zigpdf_generate_clean_quote(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const pdf_bytes = clean_quote.generateCleanQuoteFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Clean quote error: {s}", .{jv.describe(err)}) catch "Clean quote error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

/// Flowing markdown letter (no encryption; open-text only in the browser build).
export fn zigpdf_generate_letter(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const pdf_bytes = letter.generateLetterFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Letter error: {s}", .{jv.describe(err)}) catch "Letter error");
        return null;
    };
    output_len.* = pdf_bytes.len;
    return @ptrCast(@constCast(pdf_bytes.ptr));
}

// =============================================================================
// Legend letter — zig_legend template + typed legend → letter PDF.
// Same (ptr, len, out_len) ABI; see src/legend_letter.zig for the input.
// =============================================================================

fn setLegendError(err: legend_letter.Error, diag: *const legend_letter.Diagnostic) void {
    var buf: [256]u8 = undefined;
    const detail = if (diag.len > 0) diag.text() else jv.describe(err);
    setLastError(std.fmt.bufPrint(&buf, "Legend letter: {s}", .{detail}) catch "Legend letter error");
}

fn setSolarLetterError(err: solar_letter.Error, diag: *const solar_letter.Diagnostic) void {
    var buf: [256]u8 = undefined;
    const detail = if (diag.len > 0) diag.text() else jv.describe(err);
    setLastError(std.fmt.bufPrint(&buf, "Solar letter: {s}", .{detail}) catch "Solar letter error");
}

/// One-page personalised solar letter. Null on error; zigpdf_get_error() names the field.
export fn zigpdf_generate_solar_letter(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    var diag = solar_letter.Diagnostic{};
    const pdf_bytes = solar_letter.generate(wasm_allocator, json_slice, &diag) catch |err| {
        setSolarLetterError(err, &diag);
        return null;
    };
    output_len.* = pdf_bytes.len;
    return pdf_bytes.ptr;
}

/// Letter PDF with a body rendered from {legend_toml, template, scenario?,
/// bindings?, letter?}. Null on error; zigpdf_get_error() names the cause.
export fn zigpdf_generate_legend_letter(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    var diag = legend_letter.Diagnostic{};
    const pdf_bytes = legend_letter.generate(wasm_allocator, json_slice, &diag) catch |err| {
        setLegendError(err, &diag);
        return null;
    };
    output_len.* = pdf_bytes.len;
    return pdf_bytes.ptr;
}

/// The rendered text as JSON {body_markdown, letter{...}} — no PDF.
export fn zigpdf_legend_render_text(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    var diag = legend_letter.Diagnostic{};
    const out = legend_letter.renderTextJson(wasm_allocator, json_slice, &diag) catch |err| {
        setLegendError(err, &diag);
        return null;
    };
    output_len.* = out.len;
    return out.ptr;
}

/// Variables and scenarios of {legend_toml, template?} as JSON, for forms.
export fn zigpdf_legend_describe(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    var diag = legend_letter.Diagnostic{};
    const out = legend_letter.describe(wasm_allocator, json_slice, &diag) catch |err| {
        setLegendError(err, &diag);
        return null;
    };
    output_len.* = out.len;
    return out.ptr;
}

// =============================================================================
// Word documents — zig_docx's C API (zig_docx_*, see include/zig_docx.h) and
// the letter bridges. Same (ptr, len, out_len) ABI; a NULL/0 letter frame
// pointer means none.
// =============================================================================

comptime {
    _ = @import("zig_docx").ffi;
}

fn setDocxError(err: docx_bridge.Error, diag: *const docx_bridge.Diagnostic) void {
    var buf: [256]u8 = undefined;
    const detail = if (diag.len > 0) diag.text() else jv.describe(err);
    setLastError(std.fmt.bufPrint(&buf, "DOCX: {s}", .{detail}) catch "DOCX error");
}

/// Word body laid out as a letter PDF, framed by the letter JSON (optional).
export fn zigpdf_docx_to_letter(docx_ptr: [*]const u8, docx_len: usize, json_ptr: ?[*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const frame: []const u8 = if (json_ptr) |p| p[0..json_len] else "";
    var diag = docx_bridge.Diagnostic{};
    const pdf = docx_bridge.docxToLetter(wasm_allocator, docx_ptr[0..docx_len], frame, &diag) catch |err| {
        setDocxError(err, &diag);
        return null;
    };
    output_len.* = pdf.len;
    return pdf.ptr;
}

/// Word document → zig_legend template JSON {template, placeholders, legend_toml, images}.
export fn zigpdf_docx_to_legend_template(docx_ptr: [*]const u8, docx_len: usize, output_len: *usize) ?[*]u8 {
    var diag = docx_bridge.Diagnostic{};
    const out = docx_bridge.docxToLegendTemplateJson(wasm_allocator, docx_ptr[0..docx_len], &diag) catch |err| {
        setDocxError(err, &diag);
        return null;
    };
    output_len.* = out.len;
    return out.ptr;
}

/// Legend letter input → editable .docx bytes.
export fn zigpdf_legend_letter_to_docx(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    var diag = docx_bridge.Diagnostic{};
    const out = docx_bridge.legendLetterToDocx(wasm_allocator, json_ptr[0..json_len], &diag) catch |err| {
        setDocxError(err, &diag);
        return null;
    };
    output_len.* = out.len;
    return out.ptr;
}

/// Stripe order-confirmation email (returns the HTML/text envelope bytes).
export fn zigpdf_generate_order_email(json_ptr: [*]const u8, json_len: usize, output_len: *usize) ?[*]u8 {
    const json_slice = json_ptr[0..json_len];
    if (!validateUtf8(json_slice)) return null;
    const envelope = order_email.generateFromJson(wasm_allocator, json_slice) catch |err| {
        var buf: [256]u8 = undefined;
        setLastError(std.fmt.bufPrint(&buf, "Order email error: {s}", .{jv.describe(err)}) catch "Order email error");
        return null;
    };
    output_len.* = envelope.len;
    return @ptrCast(@constCast(envelope.ptr));
}
