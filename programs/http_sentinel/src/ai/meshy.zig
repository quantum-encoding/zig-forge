// Copyright (c) 2025 QUANTUM ENCODING LTD
//! Meshy 3D model generation API client.
//!
//! Supports: text-to-3D, image-to-3D, remesh, retexture, rig, animate.
//! All operations are async — submit job, poll status, get result URLs.
//! Auth: Authorization: Bearer with MESHY_API_KEY env var.

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");

const API_BASE = "https://api.meshy.ai/openapi";

pub const Models = struct {
    pub const MESHY_6 = "meshy-6";
    pub const MESHY_5 = "meshy-5";
    pub const LATEST = "latest";
};

pub const TaskStatus = enum {
    pending,
    in_progress,
    succeeded,
    failed,
    canceled,

    pub fn fromString(s: []const u8) TaskStatus {
        if (std.mem.eql(u8, s, "PENDING")) return .pending;
        if (std.mem.eql(u8, s, "IN_PROGRESS")) return .in_progress;
        if (std.mem.eql(u8, s, "SUCCEEDED")) return .succeeded;
        if (std.mem.eql(u8, s, "FAILED")) return .failed;
        if (std.mem.eql(u8, s, "CANCELED")) return .canceled;
        return .pending;
    }

    pub fn isTerminal(self: TaskStatus) bool {
        return self == .succeeded or self == .failed or self == .canceled;
    }
};

/// Result from a 3D generation task.
pub const TaskResult = struct {
    id: []const u8,
    status: TaskStatus,
    progress: u8,
    model_urls: ?ModelUrls,
    thumbnail_url: ?[]const u8,
    error_message: ?[]const u8,
};

pub const ModelUrls = struct {
    glb: ?[]const u8 = null,
    fbx: ?[]const u8 = null,
    obj: ?[]const u8 = null,
    usdz: ?[]const u8 = null,
};

/// The task endpoints `pollTask` may address: the ones this client submits to.
const task_endpoints = [_][]const u8{ "/v2/text-to-3d", "/v1/image-to-3d", "/v1/remesh", "/v1/retexture" };

/// URL of one task. `endpoint_path` must be one of `task_endpoints`, and
/// `task_id` (returned by Meshy) a single path segment.
fn taskUrl(allocator: std.mem.Allocator, endpoint_path: []const u8, task_id: []const u8) ![]u8 {
    for (task_endpoints) |known| {
        if (std.mem.eql(u8, endpoint_path, known)) break;
    } else return common.AIError.InvalidRequest;
    try common.validateIdentifier(task_id);
    return std.fmt.allocPrint(allocator, API_BASE ++ "{s}/{s}", .{ endpoint_path, task_id });
}

/// The `{"result": "<task id>"}` every submit endpoint returns.
fn resultTaskId(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    const root = common.jsonObject(value) orelse return common.AIError.InvalidResponse;
    const id = common.jsonGetString(root, "result") orelse return common.AIError.InvalidResponse;
    return allocator.dupe(u8, id);
}

pub const MeshyClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    allocator: std.mem.Allocator,

    const POLL_INTERVAL_MS: u64 = 5000;
    const MAX_POLLS: u32 = 120; // 10 minutes

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !MeshyClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = api_key,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *MeshyClient) void {
        self.http_client.deinit();
    }

    /// Request headers whose Authorization value lives in `buf`, which
    /// must outlive them. Keys too long for the buffer are refused rather
    /// than truncated.
    fn authHeader(self: *MeshyClient, buf: *[512]u8) ![2]std.http.Header {
        const auth = std.fmt.bufPrint(buf, "Bearer {s}", .{self.api_key}) catch
            return common.AIError.InvalidApiKey;
        return .{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth },
        };
    }

    /// Text-to-3D: submit job, return task ID.
    pub fn textTo3D(
        self: *MeshyClient,
        prompt: []const u8,
        model: []const u8,
        mode: []const u8, // "preview" or "refine"
    ) ![]u8 {
        // Whole body via std.json.Stringify so identifier fields (mode,
        // ai_model) are escaped alongside the free-text prompt.
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{
            .mode = mode,
            .prompt = prompt,
            .ai_model = model,
            .topology = "triangle",
        }, .{});
        defer self.allocator.free(payload);

        var auth_buf: [512]u8 = undefined;
        const headers = try self.authHeader(&auth_buf);
        var response = try self.http_client.post(API_BASE ++ "/v2/text-to-3d", &headers, payload);
        defer response.deinit();
        if (response.status != .ok) return common.AIError.ApiRequestFailed;

        // Parse {"result": "task_id"}
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();
        return resultTaskId(self.allocator, parsed.value);
    }

    /// Image-to-3D: submit job with image URL.
    pub fn imageTo3D(self: *MeshyClient, image_url: []const u8, model: []const u8) ![]u8 {
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{
            .image_url = image_url,
            .ai_model = model,
            .should_texture = true,
            .topology = "triangle",
        }, .{});
        defer self.allocator.free(payload);

        var auth_buf: [512]u8 = undefined;
        const headers = try self.authHeader(&auth_buf);
        var response = try self.http_client.post(API_BASE ++ "/v1/image-to-3d", &headers, payload);
        defer response.deinit();
        if (response.status != .ok) return common.AIError.ApiRequestFailed;

        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();
        return resultTaskId(self.allocator, parsed.value);
    }

    /// Remesh: re-topology an existing 3D model.
    pub fn remesh(self: *MeshyClient, input_task_id: []const u8, target_polycount: u32) ![]u8 {
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{
            .input_task_id = input_task_id,
            .target_formats = [_][]const u8{ "glb", "fbx", "obj", "usdz" },
            .topology = "quad",
            .target_polycount = target_polycount,
        }, .{});
        defer self.allocator.free(payload);

        var auth_buf: [512]u8 = undefined;
        const headers = try self.authHeader(&auth_buf);
        var response = try self.http_client.post(API_BASE ++ "/v1/remesh", &headers, payload);
        defer response.deinit();
        if (response.status != .ok) return common.AIError.ApiRequestFailed;

        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();
        return resultTaskId(self.allocator, parsed.value);
    }

    /// Retexture: generate new textures for a 3D model.
    pub fn retexture(self: *MeshyClient, input_task_id: []const u8, style_prompt: []const u8) ![]u8 {
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{
            .input_task_id = input_task_id,
            .text_style_prompt = style_prompt,
            .ai_model = "meshy-6",
            .enable_pbr = true,
        }, .{});
        defer self.allocator.free(payload);

        var auth_buf: [512]u8 = undefined;
        const headers = try self.authHeader(&auth_buf);
        var response = try self.http_client.post(API_BASE ++ "/v1/retexture", &headers, payload);
        defer response.deinit();
        if (response.status != .ok) return common.AIError.ApiRequestFailed;

        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
        defer parsed.deinit();
        return resultTaskId(self.allocator, parsed.value);
    }

    /// Poll task status until terminal state. Returns raw JSON response.
    pub fn pollTask(self: *MeshyClient, endpoint_path: []const u8, task_id: []const u8) ![]u8 {
        const url = try taskUrl(self.allocator, endpoint_path, task_id);
        defer self.allocator.free(url);

        const auth_val = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_val);
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth_val },
        };

        var polls: u32 = 0;
        while (polls < MAX_POLLS) : (polls += 1) {
            var response = try self.http_client.get(url, &headers);
            defer response.deinit();

            if (response.status != .ok) return common.AIError.ApiRequestFailed;

            // Check if terminal
            const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{});
            defer parsed.deinit();

            const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
            if (common.jsonGetString(root, "status")) |status_text| {
                if (TaskStatus.fromString(status_text).isTerminal()) {
                    return try self.allocator.dupe(u8, response.body);
                }
            }

            // Sleep between polls (pure Zig via Io)
            self.http_client.io().sleep(std.Io.Duration.fromMilliseconds(POLL_INTERVAL_MS), .awake) catch {};
        }

        return common.AIError.RequestTimeout;
    }
};

test "Meshy H2: pollTask URL is limited to known endpoints and one task-id segment" {
    const allocator = std.testing.allocator;
    const url = try taskUrl(allocator, "/v2/text-to-3d", "018a210d-8ba4-705c-b111-1f1776f7f578");
    defer allocator.free(url);
    try std.testing.expectEqualStrings("https://api.meshy.ai/openapi/v2/text-to-3d/018a210d-8ba4-705c-b111-1f1776f7f578", url);

    try std.testing.expectError(common.AIError.InvalidRequest, taskUrl(allocator, "/v1/balance", "x"));
    try std.testing.expectError(common.AIError.InvalidRequest, taskUrl(allocator, "@evil.com", "x"));
    const hostile_ids = [_][]const u8{ "../../v1/balance", "x?y=1", "x#", "a/b", "" };
    for (hostile_ids) |id| try std.testing.expectError(common.AIError.InvalidRequest, taskUrl(allocator, "/v1/remesh", id));
}

test "Meshy authHeader keeps the key in the caller's buffer and refuses an oversized key" {
    const allocator = std.testing.allocator;
    var client = try MeshyClient.init(allocator, "msy_test_key");
    defer client.deinit();
    var buf: [512]u8 = undefined;
    const headers = try client.authHeader(&buf);
    try std.testing.expectEqualStrings("Bearer msy_test_key", headers[1].value);
    try std.testing.expect(headers[1].value.ptr == &buf);

    var long_client = try MeshyClient.init(allocator, &@as([600]u8, @splat('k')));
    defer long_client.deinit();
    try std.testing.expectError(common.AIError.InvalidApiKey, long_client.authHeader(&buf));
}
