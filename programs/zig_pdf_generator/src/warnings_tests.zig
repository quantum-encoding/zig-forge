//! A document whose image cannot be read is made without it and says so, and
//! one that requires its logo is not made without it.

const std = @import("std");
const testing = std.testing;
const lib = @import("lib.zig");
const warnings = lib.warnings;

const Generator = *const fn (std.mem.Allocator, []const u8) anyerror![]const u8;

fn wrap(comptime f: anytype) Generator {
    return &struct {
        fn call(a: std.mem.Allocator, text: []const u8) anyerror![]const u8 {
            return f(a, text);
        }
    }.call;
}

fn invoicePdf(a: std.mem.Allocator, text: []const u8) anyerror![]const u8 {
    const data = try lib.json.parseInvoiceJson(a, text);
    defer lib.json.freeInvoiceData(a, &data);
    return lib.generateInvoice(a, data);
}

/// 1x1 PNG.
const good = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
/// The same PNG with one changed byte in its pixels, so its checksum fails.
const damaged = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9RDwADhgGAWjR9awAAAABJRU5ErkJggg==";

const logo_line = "the company logo could not be read; the PDF was made without it";

/// `$` is where the image goes.
const Case = struct { Generator, []const u8, []const u8 };
const logos = [_]Case{
    .{ &invoicePdf, "{\"items\":[],\"company_logo_base64\":\"$\"@}", logo_line },
    .{ wrap(lib.generateProposalFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"company_logo_base64\":\"$\"@}", logo_line },
    .{ wrap(lib.generateCleanQuoteFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"company_logo_base64\":\"$\"@}", logo_line },
    .{ wrap(lib.generateShareCertificateFromJson), "{\"custom\":{},\"company\":{\"name\":\"E\",\"logo\":{\"data\":\"$\"}}@}", logo_line },
    .{ wrap(lib.generateContractFromJson), "{\"title\":\"T\",\"header\":{\"logo_base64\":\"$\"}@}", logo_line },
};
const others = [_]Case{
    .{ &invoicePdf, "{\"items\":[],\"qr_mode\":\"payment_link\",\"qr_base64\":\"$\"}", "the QR code image could" },
    .{ &invoicePdf, "{\"items\":[],\"show_signature\":true,\"signature_image_base64\":\"$\"}", "a signature image could" },
    .{ wrap(lib.generateProposalFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"property_image_base64\":\"$\"}", "the property image could" },
    .{ wrap(lib.generateLetterFromJson), "{\"body_markdown\":\"x\",\"background_image\":\"$\"}", "the background image could" },
    .{ wrap(lib.generateLetterFromJson), "{\"body_markdown\":\"x\",\"closing\":\"y\",\"signature_image\":\"$\"}", "a signature image could" },
    .{ wrap(lib.generateShareCertificateFromJson), "{\"custom\":{},\"signatories\":[{\"name\":\"A\",\"signature\":{\"data\":\"$\"}}]}", "a signature image could" },
    .{ wrap(lib.generateLetterQuoteFromJson), "{\"company\":{\"name\":\"E\"},\"pages\":[{\"type\":\"itemized\"}],\"style\":{\"watermark_image\":\"data:image/png;base64,$\"}}", "the watermark image could" },
    .{ wrap(lib.generateTemplateCardFromJson), "{\"example_image_base64\":\"$\"}", "the example image could" },
    .{ wrap(lib.generatePresentationFromJson), "{\"pages\":[{\"elements\":[{\"type\":\"image\",\"x\":0,\"y\":0,\"width\":10,\"height\":10,\"base64\":\"$\"}]}]}", "a picture could" },
};

fn fill(a: std.mem.Allocator, shape: []const u8, image: []const u8, extra: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, shape, "$", image), "@", extra);
}

test "an image that cannot be read is named, and a good one is not" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for (logos ++ others) |c| {
        errdefer std.debug.print("{s}\n  warnings: {s}\n", .{ c[1], warnings.text() });
        const without = try c[0](a, try fill(a, c[1], damaged, ""));
        try testing.expect(std.mem.startsWith(u8, warnings.text(), c[2]));
        const with = try c[0](a, try fill(a, c[1], good, ""));
        try testing.expectEqualStrings("", warnings.text());
        // A template card always holds its own QR code as well.
        const image = "/Subtype /Image";
        try testing.expect(std.mem.count(u8, with, image) > std.mem.count(u8, without, image));
    }
}

test "logo_required makes no document without the logo" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    for (logos) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        const on = ",\"logo_required\":true";
        try testing.expectError(error.LogoUnreadable, c[0](a, try fill(a, c[1], damaged, on)));
        _ = try c[0](a, try fill(a, c[1], good, on));
        for ([_][]const u8{ ",\"logo_required\":false", ",\"logo_required\":null" }) |off| {
            _ = try c[0](a, try fill(a, c[1], damaged, off));
            try testing.expectEqualStrings(logo_line, warnings.text());
        }
        try testing.expectError(error.WrongJsonType, c[0](a, try fill(a, c[1], good, ",\"logo_required\":\"true\"")));
    }
    try testing.expectError(error.LogoMissing, invoicePdf(a, "{\"items\":[],\"company_logo_base64\":\"\",\"logo_required\":true}"));
    try testing.expectError(error.LogoMissing, invoicePdf(a, "{\"items\":[],\"logo_required\":true}"));
}

/// The text drawn and the images placed, page by page: the content streams as
/// the renderer wrote them.
fn contractStreams(a: std.mem.Allocator, header: []const u8, rest: []const u8) ![]const []const u8 {
    const text = try std.fmt.allocPrint(a, "{{\"title\":\"T\",\"header\":{{{s}}},{s}\"signatures\":[{{\"role\":\"R\",\"name_line\":\"N\",\"date_line\":\"D\"}}]}}", .{ header, rest });
    const pdf = try lib.generateContractFromJson(a, text);
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, pdf, at, "stream\n")) |start| {
        const end = std.mem.indexOfPos(u8, pdf, start, "endstream") orelse break;
        at = end + "endstream".len;
        if (std.mem.indexOf(u8, pdf[start..end], " Tf") != null) try out.append(a, pdf[start..end]);
    }
    return out.items;
}

fn withoutImages(a: std.mem.Allocator, stream: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = stream;
    while (std.mem.indexOf(u8, rest, " Do\n")) |do| {
        const from = std.mem.lastIndexOf(u8, rest[0..do], "q\n") orelse break;
        try out.appendSlice(a, rest[0..from]);
        const to = std.mem.indexOfPos(u8, rest, do, "Q\n") orelse break;
        rest = rest[to + 2 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

test "a contract's logo is drawn in its header, on the pages that have one, and moves nothing" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const logo = "\"logo_base64\":\"" ++ good ++ "\"";
    const long = try std.fmt.allocPrint(a, "\"sections\":[{{\"heading\":\"H\",\"content\":\"{s}\"}}],", .{try std.mem.replaceOwned(u8, a, &@as([1500]u8, @splat('x')), "x", "word ")});
    for ([_][]const u8{ "\"company_name\":\"Acme\"", "\"company_name\":\"Acme\",\"show_on_all_pages\":false", "\"company_name\":\"\"" }, 0..) |header, i| {
        const plain = try contractStreams(a, header, long);
        const with = try contractStreams(a, try std.fmt.allocPrint(a, "{s},{s}", .{ header, logo }), long);
        try testing.expectEqualStrings("", warnings.text());
        try testing.expect(plain.len > 1);
        try testing.expectEqual(plain.len, with.len);
        for (plain, with, 0..) |p, w, page| {
            try testing.expectEqual(@as(usize, if (page == 0 or i != 1) 1 else 0), std.mem.count(u8, w, " Do\n"));
            try testing.expectEqualStrings(p, try withoutImages(a, w));
        }
    }
}

test "a contract's logo keeps its shape and clear of the company name" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const logo = ",\"logo_base64\":\"" ++ good ++ "\"";
    // 495 points between the margins; a W in 12 point Helvetica Bold is 11.3.
    const fits = (try contractStreams(a, "\"company_name\":\"" ++ @as([41]u8, @splat('W')) ++ "\"" ++ logo, ""))[0];
    try testing.expectEqual(1, std.mem.count(u8, fits, " Do\n"));
    const at = std.mem.indexOf(u8, fits, " cm\n") orelse return error.TestUnexpectedResult;
    const line = fits[(std.mem.lastIndexOfScalar(u8, fits[0..at], '\n') orelse 0) + 1 .. at];
    var n: [6]f32 = undefined;
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    for (&n) |*v| v.* = try std.fmt.parseFloat(f32, it.next() orelse return error.TestUnexpectedResult);
    try testing.expectEqual(n[0], n[3]); // the image is square
    try testing.expect(n[0] < 32 and n[4] >= 50 + 41 * 11.3 + 11);
    try testing.expectApproxEqAbs(595.28 - 50, n[4] + n[0], 0.02);

    const crowded = "\"company_name\":\"" ++ @as([60]u8, @splat('W')) ++ "\"" ++ logo;
    try testing.expectEqual(0, std.mem.count(u8, (try contractStreams(a, crowded, ""))[0], " Do\n"));
    try testing.expectEqualStrings("the company name leaves no room for the company logo; the PDF was made without it", warnings.text());
    try testing.expectError(error.LogoNotDrawn, contractStreams(a, crowded, "\"logo_required\":true,"));
}

test "a contract with a logo frees what it decoded" {
    const pdf = try lib.generateContractFromJson(testing.allocator, "{\"title\":\"T\",\"header\":{\"logo_base64\":\"" ++ good ++ "\"}}");
    testing.allocator.free(pdf);
}

extern fn zigpdf_generate_invoice(json_input: [*:0]const u8, output_len: *usize) ?[*]u8;
extern fn zigpdf_get_warnings() [*:0]const u8;
extern fn zigpdf_get_error() [*:0]const u8;
extern fn zigpdf_free(ptr: ?[*]u8, len: usize) void;

test "the C functions pass the warning and the refusal on, and forget them" {
    const bad = "{\"items\":[],\"company_logo_base64\":\"" ++ damaged ++ "\"";
    var len: usize = 0;
    const pdf = zigpdf_generate_invoice(bad ++ "}", &len);
    try testing.expect(pdf != null);
    zigpdf_free(pdf, len);
    try testing.expectEqualStrings(logo_line, std.mem.span(zigpdf_get_warnings()));

    try testing.expectEqual(null, zigpdf_generate_invoice(bad ++ ",\"logo_required\":true}", &len));
    try testing.expectEqualStrings("PDF generation error: the company logo could not be read, and \"logo_required\" is true", std.mem.span(zigpdf_get_error()));
    try testing.expectEqualStrings("", std.mem.span(zigpdf_get_warnings()));

    const again = zigpdf_generate_invoice(bad ++ "}", &len);
    zigpdf_free(again, len);
    // A document refused before drawing starts does not leave the last one's warnings.
    try testing.expectEqual(null, zigpdf_generate_invoice("not json", &len));
    try testing.expectEqualStrings("", std.mem.span(zigpdf_get_warnings()));
}
