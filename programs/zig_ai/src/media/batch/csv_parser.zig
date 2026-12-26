// CSV parser for image batch processing
// Parses CSV files into ImageBatchRequest arrays
// Supports both batch mode (prompt only) and per-prompt mode (provider + settings per row)

const std = @import("std");
const types = @import("types.zig");
const media_types = @import("../types.zig");
const storage = @import("../storage.zig");
const csv = @import("../../csv.zig");

const ImageProvider = media_types.ImageProvider;
const Quality = media_types.Quality;
const Style = media_types.Style;
const Background = media_types.Background;

/// Parse a CSV file from disk into ImageBatchRequest array
pub fn parseFile(allocator: std.mem.Allocator, file_path: []const u8) ![]types.ImageBatchRequest {
    const content = try storage.readFile(allocator, file_path);
    defer allocator.free(content);
    return parseContent(allocator, content);
}

/// Parse CSV content string into ImageBatchRequest array
pub fn parseContent(allocator: std.mem.Allocator, content: []const u8) ![]types.ImageBatchRequest {
    var requests: std.ArrayList(types.ImageBatchRequest) = .empty;
    errdefer {
        for (requests.items) |*req| req.deinit();
        requests.deinit(allocator);
    }

    var rows: csv.Reader = .init(content);
    const names = try rows.next(allocator) orelse return error.EmptyFile;
    defer csv.free(allocator, names);
    if (column(names, "prompt") == null) {
        std.debug.print("Error: CSV must have a 'prompt' column\n", .{});
        return error.InvalidHeader;
    }

    // Counted with the rows that are left out: --start-from names a row of the file.
    var id: u32 = 0;
    while (try rows.next(allocator)) |fields| {
        defer csv.free(allocator, fields);
        id += 1;
        const request = parseRow(allocator, fields, names, id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.debug.print("Warning: Skipping row {d}: {t}\n", .{ id, err });
                continue;
            },
        };
        try requests.append(allocator, request);
    }

    if (requests.items.len == 0) {
        std.debug.print("Error: No valid requests found in CSV\n", .{});
        return error.NoValidRequests;
    }
    return requests.toOwnedSlice(allocator);
}

/// Whether the provider is the command line's to say: the file has no column for it
pub fn isBatchMode(allocator: std.mem.Allocator, content: []const u8) bool {
    var rows: csv.Reader = .init(content);
    const names = (rows.next(allocator) catch return true) orelse return true;
    defer csv.free(allocator, names);
    return column(names, "provider") == null;
}

fn column(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

/// A row may leave out the columns at its end.
fn parseRow(allocator: std.mem.Allocator, fields: []const []const u8, names: []const []const u8, id: u32) !types.ImageBatchRequest {
    const row: struct {
        fields: []const []const u8,
        names: []const []const u8,

        fn get(self: @This(), name: []const u8) ?[]const u8 {
            const i = column(self.names, name) orelse return null;
            return if (i < self.fields.len and self.fields[i].len > 0) self.fields[i] else null;
        }
    } = .{ .fields = fields, .names = names };

    const prompt = row.get("prompt") orelse return error.MissingPrompt;
    const provider = if (row.get("provider")) |v| ImageProvider.fromString(v) orelse return error.InvalidProvider else null;
    const count = if (row.get("count")) |v| std.fmt.parseInt(u8, v, 10) catch return error.InvalidCount else 0;
    if (row.get("filename")) |v| {
        // The name of a folder in the output folder.
        if (std.mem.indexOfAny(u8, v, "/\\\x00") != null or std.mem.eql(u8, v, ".") or std.mem.eql(u8, v, "..")) return error.InvalidFilename;
    }

    var request: types.ImageBatchRequest = .{
        .id = id,
        .prompt = try allocator.dupe(u8, prompt),
        .provider = provider,
        .count = count,
        .quality = if (row.get("quality")) |v| Quality.fromString(v) else null,
        .style = if (row.get("style")) |v| Style.fromString(v) else null,
        .allocator = allocator,
    };
    errdefer request.deinit();
    if (row.get("size")) |v| request.size = try allocator.dupe(u8, v);
    if (row.get("aspect_ratio")) |v| request.aspect_ratio = try allocator.dupe(u8, v);
    if (row.get("template")) |v| request.template = try allocator.dupe(u8, v);
    if (row.get("filename")) |v| request.filename = try allocator.dupe(u8, v);
    if (row.get("background")) |v| {
        if (std.mem.eql(u8, v, "transparent")) request.background = .transparent;
        if (std.mem.eql(u8, v, "opaque")) request.background = .@"opaque";
    }
    return request;
}

// ============================================================================
// Tests
// ============================================================================

test "parse minimal batch CSV" {
    const allocator = std.testing.allocator;

    const text =
        \\prompt
        \\a cosmic duck floating in space
        \\quantum computer visualization
    ;

    const requests = try parseContent(allocator, text);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqualStrings("a cosmic duck floating in space", requests[0].prompt);
    try std.testing.expectEqualStrings("quantum computer visualization", requests[1].prompt);
    try std.testing.expect(requests[0].provider == null);
}

test "parse filename+prompt CSV (harvesting-engine format)" {
    const allocator = std.testing.allocator;

    const text =
        \\filename,prompt
        \\cosmic-duck,"a cosmic duck floating in space"
        \\quantum-viz,"quantum computer visualization"
    ;

    const requests = try parseContent(allocator, text);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqualStrings("a cosmic duck floating in space", requests[0].prompt);
    try std.testing.expectEqualStrings("cosmic-duck", requests[0].filename.?);
    try std.testing.expect(requests[0].provider == null);
}

test "parse per-prompt CSV with provider" {
    const allocator = std.testing.allocator;

    const text =
        \\prompt,provider,quality,size
        \\cosmic duck,gpt-image-15,high,1024x1024
        \\quantum viz,dalle3,hd,
    ;

    const requests = try parseContent(allocator, text);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqual(ImageProvider.gpt_image_15, requests[0].provider.?);
    try std.testing.expectEqual(Quality.high, requests[0].quality.?);
    try std.testing.expectEqualStrings("1024x1024", requests[0].size.?);
    try std.testing.expectEqual(ImageProvider.dalle3, requests[1].provider.?);
    try std.testing.expectEqual(Quality.hd, requests[1].quality.?);
    try std.testing.expect(requests[1].size == null);
}

test "isBatchMode detection" {
    try std.testing.expect(isBatchMode(std.testing.allocator, "prompt\ntest\n"));
    try std.testing.expect(isBatchMode(std.testing.allocator, "filename,prompt\ntest,test\n"));
    try std.testing.expect(!isBatchMode(std.testing.allocator, "prompt,provider\ntest,dalle3\n"));
}

test "parse CSV with quoted fields containing commas" {
    const allocator = std.testing.allocator;

    const text =
        \\prompt,provider
        \\"a duck, flying in space",gpt-image-15
    ;

    const requests = try parseContent(allocator, text);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqualStrings("a duck, flying in space", requests[0].prompt);
}

test "a row of an image batch that is wrong is left out" {
    const a = std.testing.allocator;
    const requests = try parseContent(a,
        \\prompt,provider,filename,count
        \\one,nosuch,,
        \\two,gpt-image,../x,
        \\three,gpt-image,..,
        \\four,gpt-image,,many
        \\"five
        \\lines",gpt-image,duck,2
    );
    defer {
        for (requests) |*r| r.deinit();
        a.free(requests);
    }
    try std.testing.expectEqual(1, requests.len);
    try std.testing.expectEqual(5, requests[0].id);
    try std.testing.expectEqualStrings("five\nlines", requests[0].prompt);
}
