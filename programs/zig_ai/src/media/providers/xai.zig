// xAI image generation and editing: Grok Imagine

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const types = @import("../types.zig");
const Timer = @import("../../timer.zig").Timer;
const reply = @import("../../reply.zig");
const common = @import("common.zig");
const storage = @import("../storage.zig");
const base64 = @import("http-sentinel").encoding.base64;
const grok_image = @import("../../config.zig").Defaults.grok_image;

const XAI_API_URL = "https://api.grok.com/v1/images/generations";
const XAI_EDIT_API_URL = "https://api.grok.com/v1/images/edits";
const edit_model = "grok-imagine-image";

pub fn generateGrokImage(
    allocator: Allocator,
    request: types.ImageRequest,
    config: types.MediaConfig,
) !types.ImageResponse {
    const api_key = config.xai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .model = grok_image,
        .prompt = request.prompt,
        .n = @min(request.count, 10),
        .response_format = "b64_json",
    }, .{});
    defer allocator.free(payload);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    var response = try reply.ask(allocator, "xAI", XAI_API_URL, &headers, payload);
    defer response.deinit();
    var pictures = try common.fromData(allocator, response.body, null);
    defer pictures.deinit();
    return pictures.save(.grok, request.prompt, grok_image, &timer, config, request.output_path);
}

pub fn editGrokImage(
    allocator: Allocator,
    request: types.EditRequest,
    config: types.MediaConfig,
) !types.ImageResponse {
    const api_key = config.xai_api_key orelse return error.MissingApiKey;
    var timer = try Timer.start();

    if (request.image_paths.len != 1) {
        std.debug.print("Grok edits one image at a time\n", .{});
        return error.InvalidRequest;
    }
    const image_data_uri = try readFileAsDataUri(allocator, request.image_paths[0]);
    defer allocator.free(image_data_uri);

    const payload = try std.json.Stringify.valueAlloc(allocator, .{
        .model = edit_model,
        .prompt = request.prompt,
        .n = @min(request.count, 10),
        .response_format = "b64_json",
        .image = .{ .url = image_data_uri, .type = "image_url" },
    }, .{});
    defer allocator.free(payload);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);
    const headers = [_]http.Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept-Encoding", .value = "identity" },
    };
    var response = try reply.ask(allocator, "xAI", XAI_EDIT_API_URL, &headers, payload);
    defer response.deinit();
    var pictures = try common.fromData(allocator, response.body, .{
        .hosts = &.{"api.grok.com"},
        .header = .{ .name = "Authorization", .value = auth_header },
    });
    defer pictures.deinit();
    return pictures.save(.grok, request.prompt, edit_model, &timer, config, request.output_path);
}

/// A file as data:image/<type>;base64,<data>
fn readFileAsDataUri(allocator: Allocator, path: []const u8) ![]u8 {
    const mime_type: []const u8 = if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg"))
        "image/jpeg"
    else if (std.mem.endsWith(u8, path, ".webp"))
        "image/webp"
    else if (std.mem.endsWith(u8, path, ".gif"))
        "image/gif"
    else
        "image/png";

    const file = try storage.readFile(allocator, path);
    defer allocator.free(file);
    const encoded = try base64.encode(allocator, file);
    defer allocator.free(encoded);
    return std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ mime_type, encoded });
}
