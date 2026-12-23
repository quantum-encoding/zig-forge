//! What counts as a readable amount, in every template that prints one.
//!
//! The rule (jv.amount): a finite JSON number, or text holding one plain
//! number. Absent, null and blank mean "not given". Anything else is refused
//! with the field named, because the alternative is a document showing 0.00.

const std = @import("std");
const jv = @import("jv.zig");
const lib = @import("lib.zig");
const testing = std.testing;

fn valueOf(arena: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "v", try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}));
    return object;
}

test "readable, not given, and refused" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const readable = [_]struct { []const u8, f64 }{
        .{ "12.5", 12.5 },            .{ "\"12.50\"", 12.5 }, .{ "\" 12.50\\n\"", 12.5 }, .{ "-3", -3 },
        .{ "\"-3\"", -3 },            .{ "\"+3\"", 3 },       .{ "\".5\"", 0.5 },          .{ "\"1e3\"", 1000 },
        .{ "0", 0 },                  .{ "\"0.00\"", 0 },     .{ "10000000000000", 1e13 },  .{ "\"007\"", 7 },
    };
    for (readable) |c| try testing.expectEqual(@as(?f64, c[1]), try jv.amount(try valueOf(a, c[0]), "", null, "v"));

    for ([_][]const u8{ "null", "\"\"", "\"  \"" }) |t| {
        try testing.expectEqual(@as(?f64, null), try jv.amount(try valueOf(a, t), "", null, "v"));
    }
    try testing.expectEqual(@as(?f64, null), try jv.amount(try valueOf(a, "1"), "", null, "absent"));

    const refused = [_][]const u8{
        "\"\u{a3}12\"", "\"12 GBP\"",   "\"$5\"",       "\"20%\"",      "\"1,234\"",    "\"1,234.50\"",
        "\"1.234,50\"",  "\"1 234\"",    "\"TBC\"",      "\"N/A\"",      "\"{{total}}\"", "\"-\"",
        "\".\"",         "\"1.2.3\"",    "\"nan\"",      "\"inf\"",      "\"0x10\"",     "\"1_000\"",
        "\"1e999\"",     "1e300",        "10000000000001", "true",         "[1]",          "{\"a\":1}",
        "\"\u{662}\"", // an Arabic-Indic digit
    };
    for (refused) |t| try testing.expectError(error.UnreadableAmount, jv.amount(try valueOf(a, t), "", null, "v"));
}

test "the message names the field, quotes a safe piece of the value and says what to send" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const cases = [_][2][]const u8{
        .{ "\"\u{a3}12\"", "items[3].v is \"\u{a3}12\"; send a plain number, like 12.5 or \"12.50\"" },
        .{ "\"a\\nb\"", "items[3].v is \"a b\"; send" },
        .{ "\"0123456789012345678901\u{a3}\u{a3}tail\"", "\"0123456789012345678901\u{a3}...\"" },
        .{ "\"01234567890123456789012\u{a3}tail\"", "\"01234567890123456789012...\"" }, // never half a character
        .{ "true", "items[3].v is true or false; send" },
        .{ "1e300", "items[3].v is too large; send" },
    };
    for (cases) |c| {
        try testing.expectError(error.UnreadableAmount, jv.amount(try valueOf(a, c[0]), "items", 3, "v"));
        const text = jv.describe(error.UnreadableAmount);
        errdefer std.debug.print("got: {s}\n", .{text});
        try testing.expect(std.mem.indexOf(u8, text, c[1]) != null);
        try testing.expect(std.unicode.utf8ValidateSlice(text));
    }
}

const Generator = *const fn (std.mem.Allocator, []const u8) anyerror![]const u8;

fn wrap(comptime f: anytype) Generator {
    return struct {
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

/// `$` in `shape` is where the amount goes.
const Slot = struct { generate: Generator, shape: []const u8, field: []const u8 };

const invoice_top = [_][]const u8{ "subtotal", "tax_rate", "tax_amount", "total", "irpf_rate", "irpf_amount", "amount_paid", "crypto_amount" };

const slots = blk: {
    var list: []const Slot = &.{};
    for (invoice_top) |key| list = list ++ [_]Slot{.{ .generate = &invoicePdf, .shape = "{\"items\":[],\"" ++ key ++ "\":$}", .field = key }};
    for ([_][]const u8{ "quantity", "unit_price", "discount", "total" }) |key| {
        list = list ++ [_]Slot{.{ .generate = &invoicePdf, .shape = "{\"items\":[{},{\"" ++ key ++ "\":$}]}", .field = "items[1]." ++ key }};
    }
    list = list ++ [_]Slot{.{ .generate = &invoicePdf, .shape = "{\"items\":[],\"adjustments\":[{\"label\":\"x\",\"amount\":$}]}", .field = "adjustments[0].amount" }};
    for ([_]Generator{ wrap(lib.generateProposalFromJson), wrap(lib.generateCleanQuoteFromJson) }) |g| {
        for ([_][]const u8{ "subtotal", "tax_rate", "total" }) |key| {
            list = list ++ [_]Slot{.{ .generate = g, .shape = "{\"company_name\":\"E\",\"sections\":[{\"type\":\"table\",\"" ++ key ++ "\":$}]}", .field = "sections[0]." ++ key }};
        }
        for ([_][]const u8{ "quantity", "unit_price", "total" }) |key| {
            list = list ++ [_]Slot{.{ .generate = g, .shape = "{\"company_name\":\"E\",\"sections\":[{\"type\":\"table\",\"table_items\":[{\"" ++ key ++ "\":$}]}]}", .field = "table_items[0]." ++ key }};
        }
        list = list ++ [_]Slot{
            .{ .generate = g, .shape = "{\"company_name\":\"E\",\"sections\":[{\"type\":\"chart\",\"chart_spec\":{\"chart_type\":\"pie\",\"segments\":[{\"label\":\"a\",\"value\":$}]}}]}", .field = "segments[0].value" },
            .{ .generate = g, .shape = "{\"company_name\":\"E\",\"sections\":[{\"type\":\"chart\",\"chart_spec\":{\"chart_type\":\"bar\",\"categories\":[\"a\"],\"series\":[{\"name\":\"s\",\"values\":[$]}]}}]}", .field = "values" },
        };
    }
    for ([_][]const u8{ "subtotal", "tax_rate", "total" }) |key| {
        list = list ++ [_]Slot{.{ .generate = wrap(lib.generateLetterQuoteFromJson), .shape = "{\"company\":{\"name\":\"E\"},\"pages\":[{\"type\":\"itemized\",\"" ++ key ++ "\":$}]}", .field = "pages[0]." ++ key }};
    }
    for ([_][]const u8{ "rate_per_share", "gross_amount", "tax_credit", "dwt_rate", "dwt_withheld", "net_payable" }) |key| {
        list = list ++ [_]Slot{.{ .generate = wrap(lib.generateDividendVoucherFromJson), .shape = "{\"dividend\":{\"" ++ key ++ "\":$}}", .field = "dividend." ++ key }};
    }
    list = list ++ [_]Slot{
        .{ .generate = wrap(lib.generateStockTransferFromJson), .shape = "{\"shares\":{\"nominal_value\":$}}", .field = "shares.nominal_value" },
        .{ .generate = wrap(lib.generateStockTransferFromJson), .shape = "{\"consideration\":{\"amount\":$}}", .field = "consideration.amount" },
        .{ .generate = wrap(lib.generateShareCertificateFromJson), .shape = "{\"certificate\":{},\"company\":{},\"holder\":{},\"shares\":{\"nominal_value\":$}}", .field = "shares.nominal_value" },
    };
    break :blk list;
};

test "every amount in every template: readable forms draw, unreadable ones are named" {
    const a = testing.allocator;
    for (slots) |slot| {
        for ([_]struct { []const u8, bool }{
            .{ "0.5", true },  .{ "\"0.50\"", true },     .{ "null", true },      .{ "\"\"", true },
            .{ "\"\u{a3}5\"", false }, .{ "\"1,000\"", false }, .{ "\"TBC\"", false }, .{ "[]", false },
        }) |c| {
            const text = try std.mem.replaceOwned(u8, a, slot.shape, "$", c[0]);
            defer a.free(text);
            errdefer std.debug.print("{s}\n", .{text});
            if (slot.generate(a, text)) |pdf| {
                a.free(pdf);
                try testing.expect(c[1]);
            } else |err| {
                try testing.expect(!c[1]);
                try testing.expectEqual(error.UnreadableAmount, err);
                const message = jv.describe(err);
                errdefer std.debug.print("message: {s}\n", .{message});
                try testing.expect(std.mem.startsWith(u8, message, slot.field));
            }
        }
    }
}

test "amounts sent as text are printed; totals not given are derived" {
    const data = try lib.json.parseInvoiceJson(testing.allocator,
        \\{"items":[{"description":"a","quantity":"2","unit_price":"12.50"}],"tax_rate":"0.2","subtotal":null,"tax_amount":""}
    );
    defer lib.json.freeInvoiceData(testing.allocator, &data);
    try testing.expectEqual(@as(f64, 25), data.items[0].total);
    try testing.expectEqual(@as(f64, 25), data.subtotal);
    try testing.expectEqual(@as(f64, 5), data.tax_amount);
    try testing.expectEqual(@as(f64, 30), data.total);
}

test "a letter quote's own total text may stand beside a figure it replaces" {
    const a = testing.allocator;
    const pdf = try lib.generateLetterQuoteFromJson(a,
        \\{"company":{"name":"E"},"pages":[{"type":"itemized","subtotal":"4.250,00","tax_rate":0.21,"total":"5.142,50","subtotal_text":"4.250,00 EUR","tax_text":"892,50 EUR","total_text":"5.142,50 EUR"}]}
    );
    defer a.free(pdf);
    try testing.expect(std.mem.indexOf(u8, pdf, "(5.142,50 EUR) Tj") != null);
    // Without the text for the tax, that is worked out from the subtotal.
    try testing.expectError(error.UnreadableAmount, lib.generateLetterQuoteFromJson(a,
        \\{"company":{"name":"E"},"pages":[{"type":"itemized","subtotal":"4.250,00","subtotal_text":"4.250,00 EUR","total_text":"x"}]}
    ));
}

test "a payment block's amount must be usable in a payment link as written" {
    const a = testing.allocator;
    const shapes = [_]struct { Generator, []const u8 }{
        .{ &invoicePdf, "{\"items\":[],\"crypto_payment\":{\"network\":\"eth\",\"to_address\":\"0x0\",\"amount\":$}}" },
        .{ wrap(lib.generateProposalFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"crypto_payment\":{\"network\":\"eth\",\"to_address\":\"0x0\",\"amount\":$}}" },
        .{ wrap(lib.generatePresentationFromJson), "{\"pages\":[{}],\"crypto_payment\":{\"network\":\"eth\",\"to_address\":\"0x0\",\"amount\":$}}" },
        .{ wrap(lib.generateLetterQuoteFromJson), "{\"company\":{\"name\":\"E\"},\"pages\":[{\"type\":\"itemized\"}],\"crypto_payment\":{\"network\":\"eth\",\"to_address\":\"0x0\",\"amount\":$}}" },
    };
    for (shapes) |s| for ([_]struct { []const u8, bool }{
        .{ "\"0.5\"", true }, .{ "0.5", true }, .{ "20", true }, .{ "null", true }, .{ "\"\"", true },
        .{ "\"0.5 ETH\"", false }, .{ "\"1e-7\"", false }, .{ "\"-1\"", false }, .{ "-1", false }, .{ "\"1,5\"", false }, .{ "\".\"", false }, .{ "true", false },
    }) |c| {
        const text = try std.mem.replaceOwned(u8, a, s[1], "$", c[0]);
        defer a.free(text);
        errdefer std.debug.print("{s}\n", .{text});
        if (s[0](a, text)) |pdf| {
            a.free(pdf);
            try testing.expect(c[1]);
        } else |err| {
            try testing.expect(!c[1]);
            try testing.expectEqual(error.UnreadableAmount, err);
            try testing.expect(std.mem.startsWith(u8, jv.describe(err), "crypto_payment.amount is "));
        }
    };
}
