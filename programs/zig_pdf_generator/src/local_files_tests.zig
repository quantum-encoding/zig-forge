//! `local_files.refuse()`: no field of any template reads a file any more,
//! whatever the path looks like and however deep it sits, while images sent in
//! the JSON still work. And without it, paths work as they always did.
//!
//! Fixtures go to $TMPDIR, outside the repository.

const std = @import("std");
const builtin = @import("builtin");
const local_files = @import("local_files.zig");
const jv = @import("jv.zig");
const lib = @import("lib.zig");
const testing = std.testing;

// A 1 x 1 opaque PNG written by Pillow.
const png_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC";

const Files = struct {
    dir: [:0]u8,
    png: [:0]u8,
    link: [:0]u8,
    fifo: [:0]u8,

    fn init(a: std.mem.Allocator) !Files {
        const base = std.mem.trimEnd(u8, if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp", "/");
        const dir = try std.fmt.allocPrintSentinel(a, "{s}/zigpdf-local-files-{d}", .{ base, std.c.getpid() }, 0);
        const f = Files{
            .dir = dir,
            .png = try std.fmt.allocPrintSentinel(a, "{s}/p.png", .{dir}, 0),
            .link = try std.fmt.allocPrintSentinel(a, "{s}/link", .{dir}, 0),
            .fifo = try std.fmt.allocPrintSentinel(a, "{s}/fifo", .{dir}, 0),
        };
        f.remove();
        if (std.c.mkdir(dir, 0o700) != 0) return error.MakeDirFailed;
        const bytes = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(png_base64));
        try std.base64.standard.Decoder.decode(bytes, png_base64);
        const io = std.Io.Threaded.global_single_threaded.io();
        const file = try std.Io.Dir.createFileAbsolute(io, f.png, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        if (std.c.symlink(f.png, f.link) != 0) return error.SymlinkFailed;
        if (mkfifo(f.fifo, 0o600) != 0) return error.FifoFailed;
        return f;
    }

    fn remove(f: Files) void {
        for ([_][:0]const u8{ f.png, f.link, f.fifo }) |p| _ = std.c.unlink(p);
        _ = std.c.rmdir(f.dir);
    }
};
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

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

fn legendPdf(a: std.mem.Allocator, text: []const u8) anyerror![]const u8 {
    var diag = lib.legend_letter.Diagnostic{};
    return lib.legend_letter.generate(a, text, &diag) catch |err| {
        // The reason travels in the diagnostic.
        if (std.mem.indexOf(u8, diag.text(), "refuses local files") != null) return error.LocalFileRefused;
        return err;
    };
}

/// A Word body with `text` as its letter frame.
fn docxPdf(a: std.mem.Allocator, text: []const u8) anyerror![]const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const docx = try std.Io.Dir.cwd().readFileAlloc(io, "../zig_docx/src/testdata/libreoffice_writer.docx", a, .limited(1 << 20));
    var diag = lib.docx_bridge.Diagnostic{};
    return lib.docx_bridge.docxToLetter(a, docx, text, &diag) catch |err| {
        if (std.mem.indexOf(u8, diag.text(), "refuses local files") != null) return error.LocalFileRefused;
        return err;
    };
}

/// `$` is where the image goes. Every slot that takes a path is here, found by
/// listing the callers of image.loadImageFlexible and local_files.read.
const slots = [_]struct { Generator, []const u8 }{
    .{ &invoicePdf, "{\"items\":[],\"company_logo_base64\":\"$\"}" },
    .{ &invoicePdf, "{\"items\":[],\"company_logo_base64\":\"$\",\"theme\":\"glass\",\"logo_inline\":true}" },
    .{ &invoicePdf, "{\"items\":[],\"qr_mode\":\"payment_link\",\"qr_base64\":\"$\"}" },
    .{ &invoicePdf, "{\"items\":[],\"show_signature\":true,\"signature_image_base64\":\"$\"}" },
    .{ wrap(lib.generateCleanQuoteFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"company_logo_base64\":\"$\"}" },
    .{ wrap(lib.generateProposalFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"company_logo_base64\":\"$\"}" },
    .{ wrap(lib.generateProposalFromJson), "{\"company_name\":\"E\",\"sections\":[{}],\"property_image_base64\":\"$\"}" },
    .{ wrap(lib.generateLetterFromJson), "{\"body_markdown\":\"x\",\"background_image\":\"$\"}" },
    .{ wrap(lib.generateLetterFromJson), "{\"body_markdown\":\"x\",\"closing\":\"y\",\"signature_image\":\"$\"}" },
    .{ &legendPdf, "{\"legend_toml\":\"[[var]]\\nname = \\\"X\\\"\\ntype = \\\"string\\\"\\nvalue = \\\"y\\\"\",\"template\":\"{X}\",\"letter\":{\"background_image\":\"$\"}}" },
    .{ &legendPdf, "{\"legend_toml\":\"[[var]]\\nname = \\\"X\\\"\\ntype = \\\"string\\\"\\nvalue = \\\"y\\\"\",\"template\":\"{X}\",\"letter\":{\"closing\":\"y\",\"signature_image\":\"$\"}}" },
    .{ &docxPdf, "{\"background_image\":\"$\"}" },
};

/// Slots that take only a path or a data: URL, never bare base64.
const path_only = [_]struct { Generator, []const u8 }{
    .{ wrap(lib.generateLetterQuoteFromJson), "{\"company\":{\"name\":\"E\"},\"pages\":[{\"type\":\"itemized\"}],\"style\":{\"watermark_image\":\"$\"}}" },
    .{ wrap(lib.generateShareCertificateFromJson), "{\"custom\":{},\"company\":{\"name\":\"E\",\"logo\":{\"path\":\"$\"}}}" },
    .{ wrap(lib.generateShareCertificateFromJson), "{\"custom\":{},\"signatories\":[{\"name\":\"A\"},{\"name\":\"B\",\"signature\":{\"path\":\"$\"}}]}" },
};

fn render(a: std.mem.Allocator, g: Generator, shape: []const u8, image: []const u8) ![]const u8 {
    const text = try std.mem.replaceOwned(u8, a, shape, "$", image);
    return g(a, text);
}

fn images(pdf: []const u8) usize {
    return std.mem.count(u8, pdf, "/Subtype /Image");
}

test "paths work by default, and no field reads one once they are refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const files = try Files.init(a);
    defer files.remove();
    defer local_files.allowAgainForTest();

    const all = slots ++ path_only;
    for (all) |s| for ([_][]const u8{ files.png, files.link }) |path| {
        errdefer std.debug.print("default: {s} with {s}\n", .{ s[1], path });
        try testing.expectEqual(@as(usize, 1), images(try render(a, s[0], s[1], path)));
    };

    local_files.refuse();
    try testing.expect(local_files.areRefused());
    const missing = try std.fmt.allocPrint(a, "{s}/missing.png", .{files.dir});
    const forms = [_][]const u8{
        files.png,
        files.link,
        try std.fmt.allocPrint(a, "file://{s}", .{files.png}),
        try std.fmt.allocPrint(a, "FILE://localhost{s}", .{files.png}),
        try std.fmt.allocPrint(a, "file:{s}", .{files.png}),
        try std.fmt.allocPrint(a, " {s}", .{files.png}),
        try std.fmt.allocPrint(a, "{s}/../{s}/p.png", .{ files.dir, std.fs.path.basename(files.dir) }),
        "templates/reformas_watermark.png", // relative, and there
        "./p.png",
        "~/p.png",
        "\\\\\\\\server\\\\share\\\\p.png",
        "/etc/hosts",
        "/dev/zero",
        missing,
        "logo", // letters only: valid base64 too, but of no image
    };
    for (all) |s| for (forms) |path| {
        errdefer std.debug.print("refused: {s} with {s}\n", .{ s[1], path });
        try testing.expectError(error.LocalFileRefused, render(a, s[0], s[1], path));
    };
    // The answer is the same whether the file exists or not.
    try testing.expectEqualStrings("an image is not base64 or a data: URL, and this process refuses local files", jv.describe(error.LocalFileRefused));

    // Images sent in the JSON are unaffected.
    const data_url = "data:image/png;base64," ++ png_base64;
    for (slots) |s| for ([_][]const u8{ png_base64, data_url }) |inline_image| {
        try testing.expectEqual(@as(usize, 1), images(try render(a, s[0], s[1], inline_image)));
    };
    try testing.expectEqual(@as(usize, 1), images(try render(a, path_only[0][0], path_only[0][1], data_url)));
}

test "a solar letter says which image was refused" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    const sample = try std.Io.Dir.cwd().readFileAlloc(io, "templates/solar-letter/price.json", a, .limited(1 << 22));
    var root = try std.json.parseFromSliceLeaky(std.json.Value, a, sample, .{});
    root.object.getPtr("installer").?.object.getPtr("logo").?.* = .{ .string = "templates/reformas_watermark.png" };
    const text = try std.json.Stringify.valueAlloc(a, root, .{});

    var diag = lib.solar_letter.Diagnostic{};
    _ = try lib.solar_letter.generate(a, text, &diag);
    local_files.refuse();
    defer local_files.allowAgainForTest();
    try testing.expect(std.meta.isError(lib.solar_letter.generate(a, text, &diag)));
    try testing.expect(std.mem.indexOf(u8, diag.text(), "is a local file, which this process refuses") != null);
}

test "a pipe or a device named as an image is left alone, not waited on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const files = try Files.init(a);
    defer files.remove();
    // Opening a pipe nobody writes to would block here for ever.
    for ([_][]const u8{ files.fifo, "/dev/zero", files.dir }) |path| {
        try testing.expectError(error.NotAFile, local_files.read(a, path));
        try testing.expectEqual(@as(usize, 0), images(try render(a, slots[0][0], slots[0][1], path)));
    }
}

test "text in a letter body never reads a file, refused or not" {
    const a = testing.allocator;
    const pdf = try lib.generateLetterFromJson(a, "{\"body_markdown\":\"![a](templates/reformas_watermark.png) and ![b](templates/reformas_watermark.png)\"}");
    defer a.free(pdf);
    try testing.expectEqual(@as(usize, 0), images(pdf));
}
