// xAI video generation and editing: Grok Imagine Video

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const Timer = @import("../../timer.zig").Timer;
const reply = @import("../../reply.zig");
const common = @import("common.zig");
const download = @import("../../download.zig");

const XAI_VIDEO_API = "https://api.grok.com/v1/videos/generations";
const XAI_VIDEO_EDIT_API = "https://api.grok.com/v1/videos/edits";
const XAI_VIDEO_STATUS_API = "https://api.grok.com/v1/videos";
const edit_model = "grok-imagine-video";

pub fn generateGrokVideo(
    allocator: Allocator,
    request: types.VideoRequest,
    config: types.MediaConfig,
) !types.VideoResponse {
    const api_key = config.xai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    const model = request.model orelse @import("../../config.zig").Defaults.grok_video;
    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .prompt = request.prompt,
        .model = model,
        .duration = request.duration orelse 6,
    }, .{});
    defer allocator.free(payload);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    std.debug.print("  Starting render job...\n", .{});
    var response = try reply.ask(allocator, "xAI Video", XAI_VIDEO_API, &headers, payload);
    defer response.deinit();
    return finish(allocator, response.body, auth_header, request.prompt, model, &timer, config, request.output_path);
}

/// Edit an existing video by URL + prompt
pub fn editGrokVideo(
    allocator: Allocator,
    prompt: []const u8,
    video_url: []const u8,
    config: types.MediaConfig,
) !types.VideoResponse {
    const api_key = config.xai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .prompt = prompt,
        .video = .{ .url = video_url },
        .model = edit_model,
    }, .{});
    defer allocator.free(payload);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    std.debug.print("  Starting video edit job...\n", .{});
    var response = try reply.ask(allocator, "xAI Video", XAI_VIDEO_EDIT_API, &headers, payload);
    defer response.deinit();
    return finish(allocator, response.body, auth_header, prompt, edit_model, &timer, config, null);
}

/// Waits for the video, and saves it. `timer` is the one started before the request.
fn finish(
    allocator: Allocator,
    started: []const u8,
    auth_header: []const u8,
    prompt: []const u8,
    model: []const u8,
    timer: *Timer,
    config: types.MediaConfig,
    output_path: ?[]const u8,
) !types.VideoResponse {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, started, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const request_id = reply.text(parsed.value, .{"request_id"}) orelse return error.InvalidResponse;
    if (!reply.isName(request_id)) return error.InvalidResponse;
    std.debug.print("  Request ID: {f}\n", .{reply.line(request_id)});

    const video_data = try pollForCompletion(allocator, auth_header, request_id);
    defer allocator.free(video_data);
    return common.saveVideo(allocator, .grok_video, prompt, model, video_data, timer, config, output_path);
}

fn pollForCompletion(allocator: Allocator, auth_header: []const u8, request_id: []const u8) ![]u8 {
    const status_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ XAI_VIDEO_STATUS_API, request_id });
    defer allocator.free(status_url);
    const headers = [_]http.Header{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };

    std.debug.print("  Polling for completion...\n", .{});
    const max_polls: u32 = 120; // 20 minutes
    for (0..max_polls) |poll| {
        var response = try reply.ask(allocator, "xAI Video", status_url, &headers, null);
        defer response.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.body, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return error.InvalidResponse;

        // A reply that is complete has the video, and no status.
        if (reply.text(root, .{ "video", "url" })) |url| {
            std.debug.print("\n  Render complete! Downloading video...\n", .{});
            return download.fetch(allocator, url, .{
                .hosts = &.{"api.grok.com"},
                .header = .{ .name = "Authorization", .value = auth_header },
            });
        }
        const status = reply.text(root, .{"status"}) orelse "";
        if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "error")) {
            const why = reply.text(root, .{"error"}) orelse reply.text(root, .{ "error", "message" }) orelse "no reason given";
            std.debug.print("\n  Render failed: {f}\n", .{reply.line(why)});
            return error.RenderFailed;
        }

        printProgress(@intCast(@min(poll * 100 / max_polls, 99)));
        const ts = std.c.timespec{ .sec = 10, .nsec = 0 };
        _ = std.c.nanosleep(&ts, null);
    }
    return error.Timeout;
}

fn printProgress(progress: u32) void {
    const bar_len: u32 = 30;
    const filled = (progress * bar_len) / 100;
    var bar: [30]u8 = undefined;
    for (0..bar_len) |i| {
        bar[i] = if (i < filled) '=' else '-';
    }
    std.debug.print("\r  Rendering: [{s}] {d}%  ", .{ bar[0..bar_len], progress });
}
