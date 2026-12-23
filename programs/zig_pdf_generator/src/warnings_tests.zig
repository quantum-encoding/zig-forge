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

test "a contract says it draws no logo" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const shape = "{\"title\":\"T\",\"header\":{\"logo_base64\":\"$\"}@}";
    _ = try lib.generateContractFromJson(a, try fill(a, shape, good, ""));
    try testing.expectEqualStrings("contracts do not draw a company logo; the PDF was made without it", warnings.text());
    try testing.expectError(error.LogoNotDrawn, lib.generateContractFromJson(a, try fill(a, shape, good, ",\"logo_required\":true")));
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
