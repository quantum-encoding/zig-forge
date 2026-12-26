// Google Veo video generation, by the Gemini API

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const Timer = @import("../../timer.zig").Timer;
const reply = @import("../../reply.zig");
const common = @import("common.zig");
const download = @import("../../download.zig");

const VEO_MODEL = "veo-3.1-generate-001";
const VEO_API_BASE = "https://generativelanguage.googleapis.com/v1beta";

pub fn generateVeo(
    allocator: Allocator,
    request: types.VideoRequest,
    config: types.MediaConfig,
) !types.VideoResponse {
    const api_key = config.genai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .instances = .{.{ .prompt = request.prompt }},
        .parameters = .{
            .aspectRatio = request.aspect_ratio orelse "16:9",
            .durationSeconds = request.duration orelse 8,
            .resolution = request.resolution orelse "720p",
        },
    }, .{});
    defer allocator.free(payload);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-goog-api-key", .value = api_key },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };

    std.debug.print("  Starting video generation...\n", .{});
    var response = try reply.ask(allocator, "Veo", VEO_API_BASE ++ "/models/" ++ VEO_MODEL ++ ":predictLongRunning", &headers, payload);
    defer response.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const operation = reply.text(parsed.value, .{"name"}) orelse return error.InvalidResponse;
    if (!reply.isName(operation)) return error.InvalidResponse;
    std.debug.print("  Operation: {f}\n", .{reply.line(operation)});

    const video_data = try pollForCompletion(allocator, api_key, operation);
    defer allocator.free(video_data);
    return common.saveVideo(allocator, .veo, request.prompt, VEO_MODEL, video_data, &timer, config, request.output_path);
}

fn pollForCompletion(allocator: Allocator, api_key: []const u8, operation: []const u8) ![]u8 {
    const status_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ VEO_API_BASE, operation });
    defer allocator.free(status_url);
    const headers = [_]http.Header{
        .{ .name = "x-goog-api-key", .value = api_key },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };

    std.debug.print("  Polling for completion...\n", .{});
    for (0..60) |poll| { // 10 minutes
        var response = try reply.ask(allocator, "Veo", status_url, &headers, null);
        defer response.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return error.InvalidResponse;

        if (reply.isTrue(root, .{"done"})) {
            if (reply.at(root, .{"error"}) != null) {
                std.debug.print("\n  Generation failed: {f}\n", .{reply.line(reply.text(root, .{ "error", "message" }) orelse "no reason given")});
                return error.RenderFailed;
            }
            const uri = reply.text(root, .{ "response", "generateVideoResponse", "generatedSamples", 0, "video", "uri" }) orelse
                return error.NoVideosGenerated;
            std.debug.print("\n  Generation complete! Downloading video...\n", .{});
            return download.fetch(allocator, uri, .{
                .hosts = &.{"generativelanguage.googleapis.com"},
                .header = .{ .name = "x-goog-api-key", .value = api_key },
            });
        }

        printProgress(@intCast(poll));
        const ts = std.c.timespec{ .sec = 10, .nsec = 0 };
        _ = std.c.nanosleep(&ts, null);
    }
    return error.Timeout;
}

fn printProgress(poll_count: u32) void {
    const progress = @min((poll_count * 100) / 60, 99);
    const bar_len: u32 = 30;
    const filled = (progress * bar_len) / 100;
    var bar: [30]u8 = undefined;
    for (0..bar_len) |i| {
        bar[i] = if (i < filled) '=' else '-';
    }
    std.debug.print("\r  Generating: [{s}] ~{d}%  ", .{ bar[0..bar_len], progress });
}
