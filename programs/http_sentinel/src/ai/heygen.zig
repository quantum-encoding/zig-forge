// Copyright (c) 2025 QUANTUM ENCODING LTD
//! HeyGen avatar video client, API v3.
//!
//! v1 and v2 passed their sunset on 31 October 2026:
//! https://developers.heygen.com/docs/endpoint-version-comparison
//! Auth: x-api-key header with HEYGEN_API_KEY env var.

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");

pub const HeyGenClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    allocator: std.mem.Allocator,
    base_url: []const u8 = DEFAULT_BASE_URL,

    pub const DEFAULT_BASE_URL = "https://api.heygen.com";
    const POLL_INTERVAL_MS: u64 = 5000;
    /// 30 minutes.
    const MAX_POLLS: u32 = 360;

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !HeyGenClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = api_key,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *HeyGenClient) void {
        self.http_client.deinit();
    }

    /// Send one request and return the parsed `data` envelope.
    fn call(self: *HeyGenClient, method: std.http.Method, path: []const u8, payload: ?[]const u8) !std.json.Parsed(std.json.Value) {
        const url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ self.base_url, path });
        defer self.allocator.free(url);
        var response = try self.http_client.request(method, url, &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-api-key", .value = self.api_key },
        }, payload, .{});
        defer response.deinit();
        if (response.status != .ok) return exchange.failure(&self.http_client, response.status, response.body);
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, response.body, .{ .allocate = .alloc_always }) catch
            return common.AIError.InvalidResponse;
        errdefer parsed.deinit();
        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        if (common.jsonGetObject(root, "data") == null) return common.AIError.InvalidResponse;
        return parsed;
    }

    fn dataString(self: *HeyGenClient, parsed: std.json.Parsed(std.json.Value), key: []const u8) ![]u8 {
        const data = common.jsonGetObject(parsed.value.object, "data").?;
        return self.allocator.dupe(u8, common.jsonGetString(data, key) orelse return common.AIError.InvalidResponse);
    }

    /// Video Agent: a finished, edited video from a prompt. Returns the
    /// session id (caller frees); see `waitForAgentVideo`.
    pub fn generateVideoAgent(self: *HeyGenClient, prompt: []const u8) ![]u8 {
        const payload = try exchange.jsonText(self.allocator, .{ .prompt = prompt, .mode = "generate" });
        defer self.allocator.free(payload);
        const parsed = try self.call(.POST, "/v3/video-agents", payload);
        defer parsed.deinit();
        return self.dataString(parsed, "session_id");
    }

    pub const AvatarVideo = struct {
        avatar_id: []const u8,
        script: []const u8,
        /// Null uses the avatar's own voice.
        voice_id: ?[]const u8 = null,
        /// 16:9, 9:16, 4:5, 5:4, 1:1 or auto.
        aspect_ratio: []const u8 = "16:9",
        resolution: []const u8 = "1080p",
    };

    /// An avatar speaking a script. Returns the video id (caller frees); see
    /// `pollVideo`.
    pub fn generateAvatarVideo(self: *HeyGenClient, video: AvatarVideo) ![]u8 {
        const payload = try std.json.Stringify.valueAlloc(self.allocator, .{
            .type = "avatar",
            .avatar_id = video.avatar_id,
            .script = video.script,
            .voice_id = video.voice_id,
            .aspect_ratio = video.aspect_ratio,
            .resolution = video.resolution,
        }, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(payload);
        const parsed = try self.call(.POST, "/v3/videos", payload);
        defer parsed.deinit();
        return self.dataString(parsed, "video_id");
    }

    const Resource = enum { session, video };

    fn resourcePath(allocator: std.mem.Allocator, resource: Resource, id: []const u8) ![]u8 {
        // An id comes back from HeyGen and lands in a URL path.
        try common.validateIdentifier(id);
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ switch (resource) {
            .session => "/v3/video-agents",
            .video => "/v3/videos",
        }, id });
    }

    /// Wait until `resource` has a string `key`, or fails.
    fn waitFor(self: *HeyGenClient, resource: Resource, id: []const u8, key: []const u8) ![]u8 {
        const path = try resourcePath(self.allocator, resource, id);
        defer self.allocator.free(path);
        for (0..MAX_POLLS) |_| {
            {
                const parsed = try self.call(.GET, path, null);
                defer parsed.deinit();
                const data = common.jsonGetObject(parsed.value.object, "data").?;
                if (common.jsonGetString(data, key)) |found| return self.allocator.dupe(u8, found);
                const status = common.jsonGetString(data, "status") orelse return common.AIError.InvalidResponse;
                const failed = std.mem.eql(u8, status, "failed");
                if (failed or std.mem.eql(u8, status, "completed")) {
                    const reason = try exchange.jsonText(self.allocator, parsed.value);
                    defer self.allocator.free(reason);
                    self.http_client.captureError(reason);
                    return if (failed) common.AIError.ApiRequestFailed else common.AIError.InvalidResponse;
                }
            }
            try self.http_client.io().sleep(.fromMilliseconds(POLL_INTERVAL_MS), .awake);
        }
        return common.AIError.RequestTimeout;
    }

    /// Wait for a Video Agent session to start its video; returns the video
    /// id (caller frees).
    pub fn waitForAgentVideo(self: *HeyGenClient, session_id: []const u8) ![]u8 {
        return self.waitFor(.session, session_id, "video_id");
    }

    /// Wait for a video to finish; returns its download URL (caller frees).
    pub fn pollVideo(self: *HeyGenClient, video_id: []const u8) ![]u8 {
        return self.waitFor(.video, video_id, "video_url");
    }

    /// The first page of avatars, as JSON (caller frees).
    pub fn listAvatars(self: *HeyGenClient) ![]u8 {
        return self.getRaw("/v3/avatars");
    }

    /// The first page of voices, as JSON (caller frees).
    pub fn listVoices(self: *HeyGenClient) ![]u8 {
        return self.getRaw("/v3/models/audio/voices");
    }

    fn getRaw(self: *HeyGenClient, path: []const u8) ![]u8 {
        const url = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ self.base_url, path });
        defer self.allocator.free(url);
        var response = try self.http_client.get(url, &.{.{ .name = "x-api-key", .value = self.api_key }});
        if (response.status == .ok) return response.body;
        defer response.deinit();
        return exchange.failure(&self.http_client, response.status, response.body);
    }
};

test "HeyGen H2: an id cannot change the path or add a query" {
    const allocator = std.testing.allocator;
    const path = try HeyGenClient.resourcePath(allocator, .video, "8f3c2a1b9d");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/v3/videos/8f3c2a1b9d", path);
    const hostile = [_][]const u8{ "x&callback_url=https://evil", "x#", "../v2/user", "x y", "" };
    for (hostile) |id| try std.testing.expectError(common.AIError.InvalidRequest, HeyGenClient.resourcePath(allocator, .session, id));
}
