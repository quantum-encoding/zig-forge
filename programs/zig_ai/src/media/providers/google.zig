// Google Image Generation Providers
// Supports: Imagen (GenAI), Imagen (Vertex), Gemini Flash, Gemini Pro

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const Timer = @import("../../timer.zig").Timer;
const ImageRequest = types.ImageRequest;
const ImageResponse = types.ImageResponse;
const MediaConfig = types.MediaConfig;

const reply = @import("../../reply.zig");
const common = @import("common.zig");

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
    url: []const u8,
    model_name: []const u8,
    provider: types.ImageProvider,
) !ImageResponse {
    const api_key = config.genai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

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

    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-goog-api-key", .value = api_key },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    var response = try reply.ask(allocator, "Gemini", url, &headers, payload);
    defer response.deinit();
    var pictures = try common.fromCandidates(allocator, response.body);
    defer pictures.deinit();
    return pictures.save(provider, request.prompt, model_name, &timer, config, request.output_path);
}
