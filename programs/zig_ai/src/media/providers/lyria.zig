// Google Lyria Music Generation Provider
// Supports: Lyria 2 via Vertex AI (requires gcloud auth)

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const storage = @import("../storage.zig");
const Timer = @import("../../timer.zig").Timer;
const MusicRequest = types.MusicRequest;
const MusicResponse = types.MusicResponse;
const MediaConfig = types.MediaConfig;

const base64 = @import("http-sentinel").encoding.base64;
const reply = @import("../../reply.zig");

// ============================================================================
// API Constants
// ============================================================================

const LYRIA_MODEL = "lyria-002";
const VERTEX_LOCATION = "us-central1";

// ============================================================================
// Lyria Music Generation (Vertex AI)
// ============================================================================

pub fn generateLyria(
    allocator: Allocator,
    request: MusicRequest,
    config: MediaConfig,
) !MusicResponse {
    // Try to get project ID from config or gcloud
    const project_id = config.vertex_project_id orelse blk: {
        // Try gcloud config
        const gcloud_project = getGcloudProjectId(allocator) catch {
            std.debug.print("Error: VERTEX_PROJECT_ID not set and gcloud project not configured\n", .{});
            std.debug.print("Lyria requires Google Cloud Vertex AI authentication.\n", .{});
            std.debug.print("Set it with: export VERTEX_PROJECT_ID=your-project-id\n", .{});
            std.debug.print("Or configure gcloud: gcloud config set project YOUR_PROJECT\n", .{});
            return error.MissingProjectId;
        };
        break :blk gcloud_project;
    };
    defer if (config.vertex_project_id == null) allocator.free(project_id);

    var timer = try Timer.start();

    // Get access token from gcloud
    std.debug.print("  Getting gcloud access token...\n", .{});
    const access_token = getGcloudAccessToken(allocator) catch |err| {
        std.debug.print("Error: Failed to get gcloud access token: {any}\n", .{err});
        std.debug.print("Make sure gcloud CLI is installed and authenticated:\n", .{});
        std.debug.print("  gcloud auth login\n", .{});
        return error.AuthenticationFailed;
    };
    defer allocator.free(access_token);

    // Build JSON payload via structured Stringify.
    var payload_buf: std.Io.Writer.Allocating = .init(allocator);
    defer payload_buf.deinit();
    var jw: std.json.Stringify = .{ .writer = &payload_buf.writer, .options = .{} };
    try jw.beginObject();
    try jw.objectField("instances");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("prompt");
    try jw.write(request.prompt);
    if (request.negative_prompt) |neg| {
        try jw.objectField("negative_prompt");
        try jw.write(neg);
    }
    if (request.seed) |seed| {
        try jw.objectField("seed");
        try jw.write(seed);
    }
    try jw.endObject();
    try jw.endArray();
    if (request.seed == null and request.count > 1) {
        try jw.objectField("parameters");
        try jw.beginObject();
        try jw.objectField("sample_count");
        try jw.write(request.count);
        try jw.endObject();
    }
    try jw.endObject();
    const payload = payload_buf.written();

    // Build Vertex AI URL
    const url = try std.fmt.allocPrint(
        allocator,
        "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:predict",
        .{ VERTEX_LOCATION, project_id, VERTEX_LOCATION, LYRIA_MODEL },
    );
    defer allocator.free(url);

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{access_token});
    defer allocator.free(auth_header);

    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };

    std.debug.print("  Starting music generation...\n", .{});
    std.debug.print("  Model: {s}\n", .{LYRIA_MODEL});

    var response = try reply.ask(allocator, "Lyria", url, &headers, payload);
    defer response.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const encoded = reply.text(parsed.value, .{ "predictions", 0, "bytesBase64Encoded" }) orelse
        reply.text(parsed.value, .{ "predictions", 0, "audioContent" }) orelse return error.NoAudioGenerated;
    const audio_data = try base64.decode(allocator, encoded);
    defer allocator.free(audio_data);
    if (audio_data.len == 0) return error.NoAudioGenerated;

    const size_kb = @as(f64, @floatFromInt(audio_data.len)) / 1024.0;
    std.debug.print("  Audio decoded: {d:.1} KB\n", .{size_kb});

    // Generate job ID and build response
    const job_id = try storage.generateJobId(allocator);
    const elapsed_ns = timer.read();

    var result = MusicResponse{
        .job_id = job_id,
        .provider = request.provider,
        .original_prompt = try allocator.dupe(u8, request.prompt),
        .tracks = &.{},
        .processing_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
        .model_used = try allocator.dupe(u8, LYRIA_MODEL),
        .bpm = request.bpm,
        .allocator = allocator,
    };

    // Save audio
    const resolved = try storage.resolveStorageConfig(allocator, config, request.output_path);
    defer allocator.free(resolved.store_path_owned);
    defer allocator.free(resolved.local_path_owned);

    try storage.saveMusic(allocator, &result, audio_data, .wav, resolved.config);

    return result;
}

/// Get access token from gcloud CLI
fn getGcloudAccessToken(allocator: Allocator) ![]u8 {
    return firstLineOf(allocator, &.{ "gcloud", "auth", "print-access-token" });
}

/// Get project ID from gcloud config
fn getGcloudProjectId(allocator: Allocator) ![]u8 {
    return firstLineOf(allocator, &.{ "gcloud", "config", "get-value", "project" });
}

/// The first line a program prints; an error if it fails or prints none.
fn firstLineOf(allocator: Allocator, argv: []const []const u8) ![]u8 {
    var threaded: std.Io.Threaded = .init(allocator, .{
        .environ = .{ .block = .{ .slice = @ptrCast(std.mem.span(std.c.environ)) } },
    });
    defer threaded.deinit();
    const result = try std.process.run(allocator, threaded.io(), .{
        .argv = argv,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.CommandFailed,
        else => return error.CommandFailed,
    }
    const end = std.mem.indexOfAny(u8, result.stdout, "\r\n") orelse result.stdout.len;
    if (end == 0) return error.EmptyOutput;
    return allocator.dupe(u8, result.stdout[0..end]);
}

test "a program is run with its arguments as they are, and its first line is taken" {
    const a = std.testing.allocator;
    const line = try firstLineOf(a, &.{ "echo", "a;b $HOME `id`\nsecond" });
    defer a.free(line);
    try std.testing.expectEqualStrings("a;b $HOME `id`", line);
    try std.testing.expectError(error.EmptyOutput, firstLineOf(a, &.{"true"}));
    try std.testing.expectError(error.CommandFailed, firstLineOf(a, &.{"false"}));
    try std.testing.expectError(error.FileNotFound, firstLineOf(a, &.{"no-such-program-here"}));
}
