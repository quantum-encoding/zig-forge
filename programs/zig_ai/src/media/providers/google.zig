// Google Image Generation Providers
// Supports: Imagen (GenAI), Imagen (Vertex), Gemini Flash, Gemini Pro

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const storage = @import("../storage.zig");
const Timer = @import("../../timer.zig").Timer;
const ImageRequest = types.ImageRequest;
const ImageResponse = types.ImageResponse;
const MediaConfig = types.MediaConfig;
const MediaFormat = types.MediaFormat;

const http_sentinel = @import("http-sentinel");
const HttpClient = http_sentinel.HttpClient;
const base64 = http_sentinel.encoding.base64;

// ============================================================================
// API Constants
// ============================================================================

const Defaults = @import("../../config.zig").Defaults;

const GEMINI_FLASH_URL = "https://generativelanguage.googleapis.com/v1beta/models/" ++ Defaults.gemini_flash_image ++ ":generateContent";
const GEMINI_PRO_URL = "https://generativelanguage.googleapis.com/v1beta/models/" ++ Defaults.gemini_pro_image ++ ":generateContent";

// ============================================================================
// Gemini Flash (Image Generation)
// ============================================================================

pub fn generateGeminiFlash(
    allocator: Allocator,
    request: ImageRequest,
    config: MediaConfig,
) !ImageResponse {
    return generateGeminiInternal(allocator, request, config, GEMINI_FLASH_URL, Defaults.gemini_flash_image, .gemini_flash);
}

// ============================================================================
// Gemini Pro (Image Generation)
// ============================================================================

pub fn generateGeminiPro(
    allocator: Allocator,
    request: ImageRequest,
    config: MediaConfig,
) !ImageResponse {
    return generateGeminiInternal(allocator, request, config, GEMINI_PRO_URL, Defaults.gemini_pro_image, .gemini_pro);
}

fn generateGeminiInternal(
    allocator: Allocator,
    request: ImageRequest,
    config: MediaConfig,
    base_url: []const u8,
    model_name: []const u8,
    provider: types.ImageProvider,
) !ImageResponse {
    const api_key = config.genai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    const url = try std.fmt.allocPrint(allocator, "{s}?key={s}", .{ base_url, api_key });
    defer allocator.free(url);

    // Build JSON payload via structured Stringify.
    var prompt_buf: std.Io.Writer.Allocating = .init(allocator);
    defer prompt_buf.deinit();
    try prompt_buf.writer.writeAll("Generate an image: ");
    try prompt_buf.writer.writeAll(request.prompt);

    var payload_buf: std.Io.Writer.Allocating = .init(allocator);
    defer payload_buf.deinit();
    var jw: std.json.Stringify = .{ .writer = &payload_buf.writer, .options = .{} };
    try jw.beginObject();
    try jw.objectField("contents");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("parts");
    try jw.beginArray();
    try jw.write(.{ .text = prompt_buf.written() });
    try jw.endArray();
    try jw.endObject();
    try jw.endArray();
    try jw.objectField("generationConfig");
    try jw.beginObject();
    try jw.objectField("responseModalities");
    try jw.beginArray();
    try jw.write("IMAGE");
    try jw.write("TEXT");
    try jw.endArray();
    if (request.aspect_ratio) |ar| {
        try jw.objectField("aspectRatio");
        try jw.write(ar);
    }
    try jw.endObject();
    try jw.endObject();
    const payload = payload_buf.written();

    // Make HTTP request
    var client = try HttpClient.init(allocator);
    defer client.deinit();

    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };

    var http_response = try client.post(url, &headers, payload);
    defer http_response.deinit();

    if (http_response.status != .ok) {
        std.debug.print("Gemini API error ({any}): {s}\n", .{ http_response.status, http_response.body });
        return error.ApiError;
    }

    // Parse response
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, http_response.body, .{
        .allocate = .alloc_always,
    });
    defer parsed.deinit();

    const root = parsed.value.object;
    const candidates = root.get("candidates") orelse return error.InvalidResponse;

    var image_data_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (image_data_list.items) |data| {
            allocator.free(data);
        }
        image_data_list.deinit(allocator);
    }

    // Extract images from Gemini response
    for (candidates.array.items) |candidate| {
        const content = candidate.object.get("content") orelse continue;
        const parts = content.object.get("parts") orelse continue;

        for (parts.array.items) |part| {
            if (part.object.get("inlineData")) |inline_data| {
                const data = inline_data.object.get("data") orelse continue;
                const decoded = try base64.decode(allocator, data.string);
                try image_data_list.append(allocator, decoded);
            }
        }
    }

    if (image_data_list.items.len == 0) {
        return error.NoImagesGenerated;
    }

    const job_id = try storage.generateJobId(allocator);
    const elapsed_ns = timer.read();

    var result = ImageResponse{
        .job_id = job_id,
        .provider = provider,
        .original_prompt = try allocator.dupe(u8, request.prompt),
        .revised_prompt = null,
        .images = &.{},
        .processing_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
        .model_used = try allocator.dupe(u8, model_name),
        .allocator = allocator,
    };

    const resolved = try storage.resolveStorageConfig(allocator, config, request.output_path);
    defer allocator.free(resolved.store_path_owned);
    defer allocator.free(resolved.local_path_owned);

    try storage.saveImages(allocator, &result, image_data_list.items, .png, resolved.config);

    return result;
}

// ============================================================================
// Helpers
// ============================================================================
