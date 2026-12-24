//! Every generator on a thread with the stack an app's background work gets.
//!
//! Apple's secondary threads have 512 KB, and an app's own calls use some of
//! it. A renderer that keeps a large table or buffer in its frame passes every
//! test on the main thread and crashes there, so each document is drawn on a
//! small thread. A frame too big is a crash of this test, not a failed check.

const std = @import("std");
const builtin = @import("builtin");
const lib = @import("lib.zig");
const testing = std.testing;

/// What drawing may use. Optimised frames get half of an Apple thread. A Debug
/// build holds a copy of most temporaries (up to 740 KB on x86_64 with LLVM), so
/// it gets more; the engine is never shipped as one.
const drawing_size = if (is_debug) 1024 * 1024 else 256 * 1024;

/// By name: Zig 0.16 spells the mode Debug and 0.17 debug.
const is_debug = std.ascii.eqlIgnoreCase(@tagName(builtin.mode), "debug");

/// std.Thread gives each thread it starts a signal stack in thread-local
/// storage, 256 KB by default. glibc takes that storage out of the thread's
/// stack; musl and Apple keep it apart. ffi.zig turns it off for the library, but
/// this test's root is not ffi.zig.
const signal_size = if (builtin.link_libc and builtin.target.isGnuLibC()) std.options.signal_stack_size orelse 0 else 0;
const stack_size = drawing_size + signal_size;

const Job = struct {
    file: []const u8,
    draw: *const fn (std.mem.Allocator, []const u8) anyerror!usize,
};

fn sized(comptime f: anytype) *const fn (std.mem.Allocator, []const u8) anyerror!usize {
    return struct {
        fn draw(a: std.mem.Allocator, text: []const u8) anyerror!usize {
            const pdf = try f(a, text);
            defer a.free(pdf);
            return pdf.len;
        }
    }.draw;
}

fn drawInvoice(a: std.mem.Allocator, text: []const u8) anyerror!usize {
    const data = try lib.json.parseInvoiceJson(a, text);
    defer lib.json.freeInvoiceData(a, &data);
    const pdf = try lib.generateInvoice(a, data);
    defer a.free(pdf);
    return pdf.len;
}

const invoice =
    \\{"company_name":"E","items":[{"description":"a","quantity":1,"unit_price":10}],"qr_mode":"crypto","crypto_payment":{"network":"bitcoin","to_address":"bc1qexample","amount":"0.5"}}
;
const sections =
    \\{"company_name":"E","sections":[{"type":"table","table_items":[{"description":"a","total":10}]}]}
;

const inline_jobs = [_]Job{
    .{ .file = invoice, .draw = drawInvoice },
    .{ .file = sections, .draw = sized(lib.generateCleanQuoteFromJson) },
    .{ .file = sections, .draw = sized(lib.generateProposalFromJson) },
    .{ .file = "{\"company\":{\"name\":\"E\"},\"pages\":[{\"type\":\"itemized\",\"total\":5}]}", .draw = sized(lib.generateLetterQuoteFromJson) },
    .{ .file = "{\"pages\":[{\"elements\":[{\"type\":\"text\",\"text\":\"a\",\"x\":1,\"y\":1}]}]}", .draw = sized(lib.generatePresentationFromJson) },
    .{ .file = "{\"body_markdown\":\"# a\\n\\n- b\\n\\n| c |\\n|---|\\n| d |\"}", .draw = sized(lib.generateLetterFromJson) },
};

const file_jobs = [_]Job{
    .{ .file = "templates/legal/share-certificate.json", .draw = sized(lib.generateShareCertificateFromJson) },
    .{ .file = "templates/legal/contract.json", .draw = sized(lib.generateContractFromJson) },
    .{ .file = "templates/legal/dividend-voucher.json", .draw = sized(lib.generateDividendVoucherFromJson) },
    .{ .file = "templates/legal/stock-transfer.json", .draw = sized(lib.generateStockTransferFromJson) },
    .{ .file = "templates/legal/board-resolution.json", .draw = sized(lib.generateBoardResolutionFromJson) },
    .{ .file = "templates/legal/written-resolution.json", .draw = sized(lib.generateWrittenResolutionFromJson) },
    .{ .file = "templates/legal/director-consent.json", .draw = sized(lib.generateDirectorConsentFromJson) },
    .{ .file = "templates/legal/director-appointment.json", .draw = sized(lib.generateDirectorAppointmentFromJson) },
    .{ .file = "templates/legal/director-resignation.json", .draw = sized(lib.generateDirectorResignationFromJson) },
};

fn onSmallThread(job: Job, text: []const u8) !void {
    const Run = struct {
        fn run(j: Job, t: []const u8, out: *anyerror!usize) void {
            out.* = j.draw(std.heap.page_allocator, t);
        }
    };
    var result: anyerror!usize = error.NeverRan;
    const thread = try std.Thread.spawn(.{ .stack_size = stack_size }, Run.run, .{ job, text, &result });
    thread.join();
    errdefer std.debug.print("{s}\n", .{job.file});
    try testing.expect(try result > 500);
}

test "every document draws on a small thread" {
    for (inline_jobs) |job| try onSmallThread(job, job.file);
    for (file_jobs) |job| {
        const io = std.Io.Threaded.global_single_threaded.io();
        const text = try std.Io.Dir.cwd().readFileAlloc(io, job.file, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        try onSmallThread(job, text);
    }
}
