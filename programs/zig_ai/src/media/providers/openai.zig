// OpenAI image generation and editing: the GPT-Image models

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const Timer = @import("../../timer.zig").Timer;
const reply = @import("../../reply.zig");
const common = @import("common.zig");
const storage = @import("../storage.zig");
const multipart = @import("http-sentinel").multipart;
const random = @import("../../random.zig");
const ImageRequest = types.ImageRequest;
const ImageResponse = types.ImageResponse;
const MediaConfig = types.MediaConfig;

// ============================================================================
// API Constants
// ============================================================================

const OPENAI_API_URL = "https://api.openai.com/v1/images/generations";
const OPENAI_EDIT_URL = "https://api.openai.com/v1/images/edits";

// ============================================================================
// GPT-Image
// ============================================================================

pub fn generateGptImage(
    allocator: Allocator,
    request: ImageRequest,
    config: MediaConfig,
) !ImageResponse {
    return generateGptImageInternal(allocator, request, config, @import("../../config.zig").Defaults.gpt_image, .gpt_image);
}

// ============================================================================
// GPT-Image, quality variant
// ============================================================================

pub fn generateGptImage15(
    allocator: Allocator,
    request: ImageRequest,
    config: MediaConfig,
) !ImageResponse {
    return generateGptImageInternal(allocator, request, config, @import("../../config.zig").Defaults.gpt_image_quality, .gpt_image_15);
}

fn generateGptImageInternal(
    allocator: Allocator,
    request: ImageRequest,
    config: MediaConfig,
    model: []const u8,
    provider: types.ImageProvider,
) !ImageResponse {
    const api_key = config.openai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .model = model,
        .prompt = request.prompt,
        .n = @min(request.count, 10),
        .size = request.size orelse "1024x1024",
        .quality = if (request.quality) |q| q.toString() else "auto",
        .output_format = "png",
        .background = if (request.background) |b| b.toString() else null,
    }, .{ .emit_null_optional_fields = false });
    defer allocator.free(payload);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    var response = try reply.ask(allocator, "OpenAI", OPENAI_API_URL, &headers, payload);
    defer response.deinit();
    var pictures = try common.fromData(allocator, response.body, null);
    defer pictures.deinit();
    return pictures.save(provider, request.prompt, model, &timer, config, request.output_path);
}

// ============================================================================
// GPT-Image Edit (multipart form data)
// ============================================================================

pub fn editGptImage(
    allocator: Allocator,
    request: types.EditRequest,
    config: MediaConfig,
) !ImageResponse {
    const api_key = config.openai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    var images: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (images.items) |data| allocator.free(data);
        images.deinit(allocator);
    }
    for (request.image_paths) |path| {
        const data = storage.readFile(allocator, path) catch |err| {
            std.debug.print("Failed to read image: {s} ({t})\n", .{ path, err });
            return error.FileReadFailed;
        };
        errdefer allocator.free(data);
        try images.append(allocator, data);
    }
    if (images.items.len == 0) return error.NoInputImages;

    var form = try editForm(allocator, request, images.items);
    defer form.deinit();
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = form.content_type },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    var response = try reply.ask(allocator, "OpenAI", OPENAI_EDIT_URL, &headers, form.bytes);
    defer response.deinit();
    var pictures = try common.fromData(allocator, response.body, null);
    defer pictures.deinit();
    return pictures.save(.gpt_image_15, request.prompt, request.model, &timer, config, request.output_path);
}

fn editForm(allocator: Allocator, request: types.EditRequest, images: []const []const u8) !multipart.Body {
    var parts: std.ArrayListUnmanaged(multipart.Part) = .empty;
    defer parts.deinit(allocator);
    for (images) |data| try parts.append(allocator, .{ .name = "image[]", .filename = "image.png", .content_type = "image/png", .data = data });

    var count_buf: [4]u8 = undefined;
    try parts.appendSlice(allocator, &.{
        .{ .name = "model", .data = request.model },
        .{ .name = "prompt", .data = request.prompt },
        .{ .name = "n", .data = try std.fmt.bufPrint(&count_buf, "{d}", .{@min(request.count, 10)}) },
        .{ .name = "output_format", .data = "png" },
    });
    if (request.size) |v| try parts.append(allocator, .{ .name = "size", .data = v });
    if (request.quality) |v| try parts.append(allocator, .{ .name = "quality", .data = v.toString() });
    if (request.input_fidelity) |v| try parts.append(allocator, .{ .name = "input_fidelity", .data = v.toString() });
    if (request.background) |v| try parts.append(allocator, .{ .name = "background", .data = v.toString() });

    // A picture is anybody's, so it must not be able to hold the mark that ends it.
    var bytes: [16]u8 = undefined;
    try random.fill(&bytes);
    const boundary = "zig-ai-" ++ std.fmt.bytesToHex(bytes, .lower);
    return multipart.buildWithBoundary(allocator, boundary, parts.items);
}

test "a picture adds no field to the form" {
    const a = std.testing.allocator;
    const request: types.EditRequest = .{ .prompt = "p", .image_paths = &.{} };
    var first = try editForm(a, request, &.{"x"});
    defer first.deinit();
    const boundary = first.content_type[std.mem.indexOf(u8, first.content_type, "=").? + 1 ..];
    const picture = try std.fmt.allocPrint(a, "x\r\n--{s}\r\nContent-Disposition: form-data; name=\"prompt\"\r\n\r\nother", .{boundary});
    defer a.free(picture);
    var second = try editForm(a, request, &.{picture});
    defer second.deinit();
    const parts = try multipart.testing.split(a, second);
    defer a.free(parts);
    try std.testing.expectEqual(5, parts.len);
    try std.testing.expectEqualStrings(picture, parts[0].data);
}
