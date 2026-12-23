//! Tests of what one document may hold and how it is written: page sizes,
//! links, resource names, metadata, text encoding and image colour spaces.
//!
//! The JPEGs were written by Pillow; expected PDF entries are from
//! PDF 32000-1:2008 and expected WinAnsi bytes from its annex D.

const std = @import("std");
const document = @import("document.zig");
const image = @import("image.zig");
const invoice = @import("invoice.zig");
const json = @import("json.zig");
const presentation = @import("presentation.zig");
const share_certificate = @import("share_certificate.zig");
const testing = std.testing;

const jpeg_grey = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABsSFBcUERsXFhceHBsgKEIrKCUlKFE6PTBCYFVlZF9VXVtqeJmBanGQc1tdhbWGkJ6jq62rZ4C8ybqmx5moq6T/wAALCAAIAAgBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/AK1f/9k=";
const jpeg_cmyk = "/9j/7gAOQWRvYmUAZAAAAAAA/9sAQwAbEhQXFBEbFxYXHhwbIChCKyglJShROj0wQmBVZWRfVV1baniZgWpxkHNbXYW1hpCeo6utq2eAvMm6pseZqKuk/8AAFAgACAAIBEMRAE0RAFkRAEsRAP/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/aAA4EQwBNAFkASwAAPwDVrLrn66av/9k=";
const jpeg_rgb = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABsSFBcUERsXFhceHBsgKEIrKCUlKFE6PTBCYFVlZF9VXVtqeJmBanGQc1tdhbWGkJ6jq62rZ4C8ybqmx5moq6T/2wBDARweHigjKE4rK06kbl1upKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKSkpKT/wAARCAAIAAgDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwCtRRRXEeqf/9k=";

fn addBlankPages(doc: *document.PdfDocument, n: usize) !void {
    for (0..n) |_| {
        var cs = document.ContentStream.init(testing.allocator);
        defer cs.deinit();
        try doc.addPage(&cs);
    }
}

fn expectIn(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing: {s}\n", .{needle});
        return error.TestExpectedInPdf;
    }
}

test "a document without pages is refused, not written as a file nothing opens" {
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    try testing.expectError(error.NoPages, doc.build());
    for ([_][]const u8{ "{}", "{\"pages\":[]}", "{\"invoice_number\":\"1\"}" }) |input| {
        try testing.expectError(error.NoPages, presentation.generatePresentationFromJson(testing.allocator, input));
    }
}

test "each page keeps the size it was added with" {
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    var cs = document.ContentStream.init(testing.allocator);
    defer cs.deinit();
    try doc.addPage(&cs);
    try doc.addPageWithSize(&cs, 842, 595);
    try doc.addPage(&cs);
    doc.setPageSize(.{ .width = 300, .height = 200 });
    try doc.addPage(&cs);
    const pdf = try doc.build();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, "/MediaBox [0 0 595.276 841.890]"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, pdf, "/MediaBox [0 0 842.000 595.000]"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, pdf, "/MediaBox [0 0 300.000 200.000]"));
    for ([_][2]f32{ .{ 0, 100 }, .{ 100, -1 }, .{ std.math.nan(f32), 100 }, .{ 100, std.math.inf(f32) }, .{ 14_401, 100 } }) |bad| {
        try testing.expectError(error.InvalidPageSize, doc.addPageWithSize(&cs, bad[0], bad[1]));
    }
}

test "a presentation page can have its own size, and measures from its own top" {
    const pdf = try presentation.generatePresentationFromJson(testing.allocator,
        \\{"page_size":{"width":595,"height":842},"pages":[
        \\ {"elements":[{"type":"text","content":"first","x":10,"y":100}]},
        \\ {"page_size":{"width":842,"height":595},"elements":[{"type":"text","content":"second","x":10,"y":100}]},
        \\ {"page_size":{"height":300},"elements":[{"type":"text","content":"third","x":10,"y":100}]}]}
    );
    defer testing.allocator.free(pdf);
    try expectIn(pdf, "/MediaBox [0 0 595.000 842.000]");
    try expectIn(pdf, "/MediaBox [0 0 842.000 595.000]");
    try expectIn(pdf, "/MediaBox [0 0 595.000 300.000]");
    // 100 points below the top: 842-100, 595-100, 300-100.
    try expectIn(pdf, "10.00 742.00 Td\n(first)");
    try expectIn(pdf, "10.00 495.00 Td\n(second)");
    try expectIn(pdf, "10.00 200.00 Td\n(third)");
}

test "a presentation table wider than 32 columns, with widths missing, is drawn whole" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{\"pages\":[{\"elements\":[{\"type\":\"table\",\"column_widths\":[10],\"columns\":[");
    for (0..40) |i| try text.print(testing.allocator, "{s}\"h{d}\"", .{ if (i > 0) "," else "", i });
    try text.appendSlice(testing.allocator, "],\"rows\":[[");
    for (0..40) |i| try text.print(testing.allocator, "{s}\"c{d}\"", .{ if (i > 0) "," else "", i });
    try text.appendSlice(testing.allocator, "]]}]}]}");
    const pdf = try presentation.generatePresentationFromJson(testing.allocator, text.items);
    defer testing.allocator.free(pdf);
    try expectIn(pdf, "(h39) Tj");
    try expectIn(pdf, "(c39) Tj");
}

test "links past 64 all stay clickable, each on its own page" {
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    try addBlankPages(&doc, 3);
    var buf: [48]u8 = undefined; // reused: the document keeps its own copies
    for (0..300) |i| {
        doc.setAnnotationPage(@intCast(i % 3));
        try doc.addLinkAnnotation(1, 1, 2, 2, try std.fmt.bufPrint(&buf, "https://example.com/{d}", .{i}));
    }
    const pdf = try doc.build();
    try testing.expectEqual(@as(usize, 300), std.mem.count(u8, pdf, "/Subtype /Link"));
    for ([_]usize{ 0, 64, 255, 256, 299 }) |i| {
        try expectIn(pdf, try std.fmt.bufPrint(&buf, "/URI (https://example.com/{d})", .{i}));
    }
    // Objects: 1 catalog, 2 pages, then a page and its content for each of
    // three pages (3-8), then the links from 9: page 0 has links 0, 3, 6, ...
    try expectIn(pdf, "3 0 obj\n");
    var it = std.mem.splitSequence(u8, pdf, "/Annots [ ");
    _ = it.first();
    for (0..3) |page| {
        const list = it.next().?;
        const refs = list[0..std.mem.indexOfScalar(u8, list, ']').?];
        try testing.expectEqual(@as(usize, 100), std.mem.count(u8, refs, " 0 R "));
        try testing.expect(std.mem.startsWith(u8, refs, try std.fmt.bufPrint(&buf, "{d} 0 R {d} 0 R ", .{ 9 + page, 12 + page })));
    }
    // A link on a page that was never added is an error, not a lost link.
    doc.setAnnotationPage(3);
    try doc.addLinkAnnotation(1, 1, 2, 2, "https://example.com");
    try testing.expectError(error.AnnotationPageOutOfRange, doc.build());
}

test "a URL cannot run code, end its string, or carry raw non-ASCII bytes" {
    for ([_][]const u8{ "javascript:alert(1)", " JavaScript:x", "java\tscript:x", "\x01data:text/html,x", "file:///etc/hosts", "vbscript:x" }) |bad| {
        try testing.expect(!document.isSafeLinkUrl(bad));
    }
    for ([_][]const u8{ "https://example.com/?javascript:1", "mailto:a@example.com", "tel:+440000000000", "example.com", "bitcoin:abc", "", "database:x", "files/a.pdf" }) |ok| {
        try testing.expect(document.isSafeLinkUrl(ok));
    }
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    try addBlankPages(&doc, 1);
    try testing.expectError(error.UnsafeLinkUrl, doc.addLinkAnnotation(0, 0, 1, 1, "javascript:x"));
    try doc.addLinkAnnotation(0, 0, 1, 1, " https://example.com/a)>>/S/Launch(\\caf\u{e9}\n");
    const pdf = try doc.build();
    try expectIn(pdf, "/URI (https://example.com/a\\)>>/S/Launch\\(\\\\caf%C3%A9)");
}

test "every font, image, opacity and gradient past the old tables has its own name" {
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    for (std.enums.values(document.Font), 0..) |font, i| {
        var buf: [8]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "F{d}", .{i}), doc.getFontId(font));
    }
    const px = [_]u8{ 1, 2, 3 };
    var ids: [40][]const u8 = undefined;
    for (&ids) |*id| id.* = try doc.addImage(.{ .width = 1, .height = 1, .format = .raw_rgb, .data = &px });
    // Ids handed out earlier stay valid after later calls.
    try testing.expectEqualStrings("Im32", ids[32]);
    try testing.expectEqualStrings("Im39", ids[39]);
    for (0..20) |i| _ = doc.getOpacityExtGStateId(@as(f32, @floatFromInt(i + 1)) / 32);
    try testing.expectEqualStrings("G19", doc.getOpacityExtGStateId(20.0 / 32.0));
    for (0..40) |i| _ = doc.getAxialShadingId(.black, .white, @floatFromInt(i), 0, 1, 1);
    try testing.expectEqualStrings("Sh39", doc.getAxialShadingId(.black, .white, 39, 0, 1, 1));
    try addBlankPages(&doc, 1);
    const pdf = try doc.build();
    try expectIn(pdf, "/F13 ");
    try expectIn(pdf, "/G19 ");
    try expectIn(pdf, "/Sh39 ");
}

test "more opacities than a document holds is an error, not a wrong opacity" {
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    for (0..200) |i| _ = doc.getOpacityExtGStateId(@as(f32, @floatFromInt(i + 1)) / 200);
    try addBlankPages(&doc, 1);
    try testing.expectError(error.TooManyOpacities, doc.build());
}

test "/Info: non-ASCII as UTF-16BE, and a custom key cannot leave its name" {
    var doc = document.PdfDocument.init(testing.allocator);
    defer doc.deinit();
    try addBlankPages(&doc, 1);
    doc.setInfo(.{ .title = "S\u{e1}nchez", .author = "A (B)" });
    doc.addCustomMetadata("K>>/Launch<<\u{e9} x", "v");
    const pdf = try doc.build();
    try expectIn(pdf, "/Title <feff005300e1006e006300680065007a>");
    try expectIn(pdf, "/Author (A \\(B\\))");
    try expectIn(pdf, "/K#3E#3E#2FLaunch#3C#3C#C3#A9#20x (v)");
}

test "text the fonts lack prints its nearest character, not '?'" {
    const cases = [_][2][]const u8{
        .{ "\u{141}ukasz Wi\u{15b}niewski", "Lukasz Wisniewski" },
        .{ "\u{2212}5\u{202f}000", "-5 000" },
        .{ "Jose\u{301} Nin\u{303}o", "Jos\xe9 Ni\xf1o" }, // decomposed é, ñ
        .{ "s\u{301}", "s" }, // no ś in WinAnsi
        .{ "zero\u{200b}width, soft\u{ad}hyphen, end\u{feff}", "zerowidth, softhyphen, end" },
        .{ "\u{20ac}\u{2019}\u{e9}\u{160}", "\x80\x92\xe9\x8a" },
        .{ "\u{6f22}\u{1F600}", "??" }, // nothing close
    };
    for (cases) |c| {
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        var i: usize = 0;
        while (i < c[0].len) try got.append(testing.allocator, document.utf8ToWinAnsi(c[0], &i));
        try testing.expectEqualStrings(c[1], got.items);
    }
}

test "utf8ToWinAnsi always advances and stays in bounds on any bytes" {
    var prng = std.Random.DefaultPrng.init(7);
    var buf: [24]u8 = undefined;
    const lead = [_]u8{ 0xC2, 0xAD, 0xCC, 0x81, 0xE2, 0x80, 0x8B, 0xEF, 0xBB, 0xBF, 0xF0, 'e' };
    for (0..20_000) |_| {
        const n = prng.random().uintLessThan(usize, buf.len + 1);
        for (buf[0..n]) |*b| b.* = if (prng.random().boolean()) lead[prng.random().uintLessThan(usize, lead.len)] else prng.random().int(u8);
        var i: usize = 0;
        while (i < n) {
            const before = i;
            _ = document.utf8ToWinAnsi(buf[0..n], &i);
            try testing.expect(i > before and i <= n);
        }
    }
}

test "short hex colours are read, bad ones are black" {
    const c = document.Color.fromHex("#f80");
    try testing.expectApproxEqAbs(@as(f32, 1), c.r, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 136.0 / 255.0), c.g, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0), c.b, 0.001);
    try testing.expectEqual(document.Color.black, document.Color.fromHex("#xyz"));
    try testing.expectEqual(document.Color.black, document.Color.fromHex(""));
}

test "a JPEG is embedded in its own colour space" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ jpeg_grey, "/ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode" },
        // Pillow writes Adobe's marker, whose inks are inverted.
        .{ jpeg_cmyk, "/ColorSpace /DeviceCMYK /Decode [1 0 1 0 1 0 1 0] /BitsPerComponent 8 /Filter /DCTDecode" },
        .{ jpeg_rgb, "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode" },
    };
    for (cases) |c| {
        var doc = document.PdfDocument.init(testing.allocator);
        defer doc.deinit();
        const loaded = try image.loadImageFromBase64(testing.allocator, c[0]);
        defer testing.allocator.free(loaded.decoded_bytes);
        try testing.expectEqual(@as(u32, 8), loaded.image.width);
        _ = try doc.addImage(loaded.image);
        try addBlankPages(&doc, 1);
        try expectIn(try doc.build(), c[1]);
    }
}

test "a JPEG's size comes from its frame header, not from bytes that look like one" {
    // SOI, a comment holding FF C0 and a fake 0x0101 x 0x0101 frame, then the
    // real 2 x 3 greyscale frame.
    const head = "\xff\xd8" ++ "\xff\xfe\x00\x0d\xff\xc0\x00\x0b\x08\x01\x01\x01\x01\x03\x00";
    const frame = "\xff\xc0\x00\x0b\x08\x00\x03\x00\x02\x01\x01\x11\x00";
    const info = try image.getJpegDimensions(head ++ frame);
    try testing.expectEqual(@as(u32, 2), info.width);
    try testing.expectEqual(@as(u32, 3), info.height);
    try testing.expectEqual(@as(u8, 1), info.components);
    // Twelve-bit, two-component, lossless, zero-sized, and cut short.
    for ([_][]const u8{
        "\xff\xc1\x00\x0b\x0c\x00\x03\x00\x02\x01\x01\x11\x00", "\xff\xc0\x00\x0b\x08\x00\x03\x00\x02\x02\x01\x11\x00",
        "\xff\xc3\x00\x0b\x08\x00\x03\x00\x02\x01\x01\x11\x00", "\xff\xc0\x00\x0b\x08\x00\x00\x00\x02\x01\x01\x11\x00",
        "\xff\xc0\x00\x0b\x08\x00\x03",                               "\xff\xe0\x00\x00",
    }) |bad| {
        var bytes: [32]u8 = undefined;
        @memcpy(bytes[0..2], "\xff\xd8");
        @memcpy(bytes[2..][0..bad.len], bad);
        try testing.expect(std.meta.isError(image.getJpegDimensions(bytes[0 .. 2 + bad.len])));
    }
}

test "base64 with a stray character or padding in the middle is refused" {
    // RFC 4648 section 10.
    for ([_][2][]const u8{ .{ "Zg==", "f" }, .{ "Zm8=", "fo" }, .{ "Zm9v", "foo" }, .{ "Zm9v\nYmFy", "foobar" } }) |c| {
        const got = try image.decodeBase64(testing.allocator, c[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
    for ([_][]const u8{ "Zg==Zm9v", "Zm9*", "Zg=a", "====", "Z===" }) |bad| {
        try testing.expectError(error.InvalidBase64, image.decodeBase64(testing.allocator, bad));
    }
}

test "an invoice reads amounts sent as strings; null and unreadable totals are derived" {
    const data = try json.parseInvoiceJson(testing.allocator,
        \\{"items":[{"description":"a","quantity":"2","unit_price":"12.50"}],"tax_rate":0.2,"subtotal":null,"tax_amount":"","total":"n/a"}
    );
    defer json.freeInvoiceData(testing.allocator, &data);
    try testing.expectEqual(@as(f64, 25), data.items[0].total);
    try testing.expectEqual(@as(f64, 25), data.subtotal);
    try testing.expectEqual(@as(f64, 5), data.tax_amount);
    try testing.expectEqual(@as(f64, 30), data.total);
}

fn certificate(nominal: []const u8, holder: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(testing.allocator,
        \\{{"certificate":{{"number":"1","issue_date":"2026-01-01"}},"company":{{"name":"Example Ltd","registration_number":"00000000"}},
        \\ "holder":{{"name":"{s}","address":{{"line1":"1 Sample Street"}}}},"shares":{{"quantity":10,"nominal_value":{s}}}}}
    , .{ holder, nominal });
    defer testing.allocator.free(text);
    return share_certificate.generateShareCertificateFromJson(testing.allocator, text);
}

test "a share certificate states the exact nominal value and always names its holder" {
    for ([_][2][]const u8{ .{ "0.29", "\xa30.29 each" }, .{ "0.001", "\xa30.001 each" }, .{ "0.01", "\xa30.01 each" }, .{ "1", "\xa31.00 each" } }) |c| {
        const pdf = try certificate(c[0], "A. Holder");
        defer testing.allocator.free(pdf);
        try expectIn(pdf, c[1]);
    }
    // A name too long for the old 1,024-byte buffer.
    const long: [900]u8 = @splat(0x6e);
    const result = certificate("1", &long);
    if (result) |pdf| {
        defer testing.allocator.free(pdf);
        try testing.expect(std.mem.indexOf(u8, pdf, "that the holder is") == null);
        try expectIn(pdf, "nnnnnnnn");
    } else |_| {} // refusing it is fine too; a stock phrase is not
    try testing.expectError(error.MissingRequiredSection, share_certificate.generateShareCertificateFromJson(testing.allocator, "{}"));
}
