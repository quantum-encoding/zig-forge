// Copyright (c) 2025 QUANTUM ENCODING LTD
//! Meshy 3D model generation client, API v2.
//!
//! Every operation creates a task; read it with `pollTask` until it ends.
//! https://docs.meshy.ai/api/v2/tasks (v1 stops on 15 March 2027)
//! Auth: Authorization: Bearer with MESHY_API_KEY env var.

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");

/// Geometry models (`ai_model`).
pub const Models = struct {
    pub const LATEST = "latest";
    pub const MESHY_7_5 = "meshy-7.5";
    /// Quad meshes for editing and rigging.
    pub const T3_PREVIEW = "meshy-t3-preview";
    /// Low-poly game assets.
    pub const SMART_TOPOLOGY = "meshy-smart-topology-latest";
};

/// Texture models (`texture_model`).
pub const TextureModels = struct {
    /// PBR maps, up to 8K, or a text prompt.
    pub const MESHY_7 = "meshy-7";
    /// Stylised colour from reference images only.
    pub const MESHY_N1 = "meshy-n1";
};

pub const TaskStatus = enum {
    pending,
    in_progress,
    succeeded,
    failed,
    canceled,

    /// A status this version does not know reads as pending, so polling goes
    /// on until its own limit.
    pub fn fromString(s: []const u8) TaskStatus {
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

pub const MeshyClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    allocator: std.mem.Allocator,
    base_url: []const u8 = DEFAULT_BASE_URL,

    pub const DEFAULT_BASE_URL = "https://api.meshy.ai/openapi/v2";
    /// "If the header is missing, wait 5 seconds."
    const DEFAULT_POLL_MS: u64 = 5000;
    const MAX_POLL_MS: u64 = 60_000;
    const MAX_POLLS: u32 = 360;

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

    /// Send one request; returns the body of any 2xx response (caller frees).
    fn call(self: *MeshyClient, method: std.http.Method, path: []const u8, payload: ?[]const u8) ![]u8 {
        const url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ self.base_url, path });
        defer self.allocator.free(url);
        const auth = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth);
        var response = try self.http_client.request(method, url, &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth },
        }, payload, .{});
        if (response.status.class() == .success) return response.body;
        defer response.deinit();
        return exchange.failure(&self.http_client, response.status, response.body);
    }

    /// Create a task and return its id (caller frees).
    fn create(self: *MeshyClient, path: []const u8, request: anytype) ![]u8 {
        const payload = try std.json.Stringify.valueAlloc(self.allocator, request, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(payload);
        const body = try self.call(.POST, path, payload);
        defer self.allocator.free(body);
        const parsed = try exchange.parseObject(self.allocator, body);
        defer parsed.deinit();
        return self.allocator.dupe(u8, common.jsonGetString(parsed.value.object, "id") orelse return common.AIError.InvalidResponse);
    }

    pub const Options = struct {
        ai_model: []const u8 = Models.LATEST,
        /// Null generates the mesh only.
        texture_model: ?[]const u8 = TextureModels.MESHY_7,
        target_polycount: ?u32 = null,
        /// Null uses the model's own default.
        target_formats: ?[]const []const u8 = null,
    };

    /// A 3D model from a text prompt.
    pub fn textTo3D(self: *MeshyClient, prompt: []const u8, options: Options) ![]u8 {
        return self.create("/text-to-3d", .{
            .prompt = prompt,
            .ai_model = options.ai_model,
            .should_texture = options.texture_model != null,
            .texture_model = options.texture_model,
            .target_polycount = options.target_polycount,
            .target_formats = options.target_formats,
        });
    }

    /// A 3D model from one picture: a public URL or a data URI.
    pub fn imageTo3D(self: *MeshyClient, image_url: []const u8, options: Options) ![]u8 {
        return self.create("/image-to-3d", .{
            .image_url = image_url,
            .ai_model = options.ai_model,
            .should_texture = options.texture_model != null,
            .texture_model = options.texture_model,
            .target_polycount = options.target_polycount,
            .target_formats = options.target_formats,
        });
    }

    /// Rebuild the mesh of a finished task as quads.
    pub fn remesh(self: *MeshyClient, input_task_id: []const u8, target_polycount: u32) ![]u8 {
        return self.create("/remesh", .{
            .input_task_id = input_task_id,
            .target_formats = [_][]const u8{ "glb", "fbx", "obj", "usdz" },
            .topology = "quad",
            .target_polycount = target_polycount,
        });
    }

    /// New textures for a finished task, from a text prompt.
    pub fn retexture(self: *MeshyClient, input_task_id: []const u8, texture_prompt: []const u8) ![]u8 {
        return self.create("/retexture", .{
            .input_task_id = input_task_id,
            .texture_prompt = texture_prompt,
            .texture_model = TextureModels.MESHY_7,
            .enable_pbr = true,
        });
    }

    fn taskPath(allocator: std.mem.Allocator, task_id: []const u8) ![]u8 {
        try common.validateIdentifier(task_id);
        return std.fmt.allocPrint(allocator, "/tasks/{s}", .{task_id});
    }

    /// Wait for a task to end and return the task object as JSON (caller
    /// frees), whether it succeeded or failed. Waits as long as each
    /// Retry-After asks.
    pub fn pollTask(self: *MeshyClient, task_id: []const u8) ![]u8 {
        const path = try taskPath(self.allocator, task_id);
        defer self.allocator.free(path);
        for (0..MAX_POLLS) |_| {
            const body = try self.call(.GET, path, null);
            const status = blk: {
                errdefer self.allocator.free(body);
                const parsed = try exchange.parseObject(self.allocator, body);
                defer parsed.deinit();
                break :blk TaskStatus.fromString(common.jsonGetString(parsed.value.object, "status") orelse return common.AIError.InvalidResponse);
            };
            if (status.isTerminal()) return body;
            self.allocator.free(body);
            const wait = @min(self.http_client.last_outcome.retry_after_ms orelse DEFAULT_POLL_MS, MAX_POLL_MS);
            try self.http_client.io().sleep(.fromMilliseconds(@intCast(wait)), .awake);
        }
        return common.AIError.RequestTimeout;
    }
};

test "Meshy H2: a task id is one path segment" {
    const allocator = std.testing.allocator;
    const path = try MeshyClient.taskPath(allocator, "018a210d-8ba4-705c-b111-1f1776f7f578");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/tasks/018a210d-8ba4-705c-b111-1f1776f7f578", path);
    const hostile_ids = [_][]const u8{ "../../v1/balance", "x?y=1", "x#", "a/b", "" };
    for (hostile_ids) |id| try std.testing.expectError(common.AIError.InvalidRequest, MeshyClient.taskPath(allocator, id));
}
