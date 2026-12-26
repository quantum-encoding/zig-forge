// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! What the image services have in common: files in a JSON reply, taken out and saved.

const std = @import("std");
const base64 = @import("http-sentinel").encoding.base64;
const reply = @import("../../reply.zig");
const download = @import("../../download.zig");
const storage = @import("../storage.zig");
const types = @import("../types.zig");
const Timer = @import("../../timer.zig").Timer;

const Allocator = std.mem.Allocator;

pub const Pictures = struct {
    allocator: Allocator,
    files: std.ArrayListUnmanaged([]const u8) = .empty,
    revised_prompt: ?[]const u8 = null,

    pub fn deinit(self: *Pictures) void {
        for (self.files.items) |f| self.allocator.free(f);
        self.files.deinit(self.allocator);
        if (self.revised_prompt) |p| self.allocator.free(p);
    }

    fn add(self: *Pictures, file: []const u8) !void {
        errdefer self.allocator.free(file);
        if (file.len == 0) return error.InvalidResponse;
        try self.files.append(self.allocator, file);
    }

    /// Saves them. `timer` is the one started before the request.
    pub fn save(
        self: *Pictures,
        provider: types.ImageProvider,
        prompt: []const u8,
        model: []const u8,
        timer: *Timer,
        config: types.MediaConfig,
        output_path: ?[]const u8,
    ) !types.ImageResponse {
        const a = self.allocator;
        const job_id = try storage.generateJobId(a);
        errdefer a.free(job_id);
        const original = try a.dupe(u8, prompt);
        errdefer a.free(original);
        const model_used = try a.dupe(u8, model);
        errdefer a.free(model_used);
        const resolved = try storage.resolveStorageConfig(a, config, output_path);
        defer a.free(resolved.store_path_owned);
        defer a.free(resolved.local_path_owned);

        var result: types.ImageResponse = .{
            .job_id = job_id,
            .provider = provider,
            .original_prompt = original,
            .revised_prompt = self.revised_prompt,
            .images = &.{},
            .processing_time_ms = timer.read() / std.time.ns_per_ms,
            .model_used = model_used,
            .allocator = a,
        };
        try storage.saveImages(a, &result, self.files.items, .png, resolved.config);
        self.revised_prompt = null; // the result's
        return result;
    }
};

pub fn saveVideo(
    a: Allocator,
    provider: types.VideoProvider,
    prompt: []const u8,
    model: []const u8,
    file: []const u8,
    timer: *Timer,
    config: types.MediaConfig,
    output_path: ?[]const u8,
) !types.VideoResponse {
    if (file.len == 0) return error.NoVideosGenerated;
    const job_id = try storage.generateJobId(a);
    errdefer a.free(job_id);
    const original = try a.dupe(u8, prompt);
    errdefer a.free(original);
    const model_used = try a.dupe(u8, model);
    errdefer a.free(model_used);
    const resolved = try storage.resolveStorageConfig(a, config, output_path);
    defer a.free(resolved.store_path_owned);
    defer a.free(resolved.local_path_owned);

    var result: types.VideoResponse = .{
        .job_id = job_id,
        .provider = provider,
        .original_prompt = original,
        .videos = &.{},
        .processing_time_ms = timer.read() / std.time.ns_per_ms,
        .model_used = model_used,
        .allocator = a,
    };
    try storage.saveVideo(a, &result, file, .mp4, resolved.config);
    return result;
}

/// `{"data": [{"b64_json": ".."}, {"url": ".."}]}`. An address is asked only if there is a key
/// for it.
pub fn fromData(allocator: Allocator, body: []const u8, key: ?download.Key) !Pictures {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    var out: Pictures = .{ .allocator = allocator };
    errdefer out.deinit();
    for (reply.list(parsed.value, .{"data"})) |item| {
        if (reply.text(item, .{"b64_json"})) |data| {
            try out.add(try base64.decode(allocator, data));
        } else if (key != null and reply.text(item, .{"url"}) != null) {
            try out.add(try download.fetch(allocator, reply.text(item, .{"url"}).?, key.?));
        } else continue;
        if (out.revised_prompt == null) {
            if (reply.text(item, .{"revised_prompt"})) |p| out.revised_prompt = try allocator.dupe(u8, p);
        }
    }
    if (out.files.items.len == 0) return error.NoImagesGenerated;
    return out;
}

/// `{"candidates": [{"content": {"parts": [{"inlineData": {"data": ".."}}]}}]}`
pub fn fromCandidates(allocator: Allocator, body: []const u8) !Pictures {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    var out: Pictures = .{ .allocator = allocator };
    errdefer out.deinit();
    for (reply.list(parsed.value, .{"candidates"})) |candidate| {
        for (reply.list(candidate, .{ "content", "parts" })) |part| {
            const data = reply.text(part, .{ "inlineData", "data" }) orelse continue;
            try out.add(try base64.decode(allocator, data));
        }
    }
    if (out.files.items.len == 0) return error.NoImagesGenerated;
    return out;
}

test "pictures in a reply" {
    const a = std.testing.allocator;
    var got = try fromData(a, "{\"data\":[7,{\"b64_json\":\"aGk=\",\"revised_prompt\":5},{\"b64_json\":\"aG8=\",\"revised_prompt\":\"r\"},{\"url\":\"x\"}]}", null);
    defer got.deinit();
    try std.testing.expectEqual(2, got.files.items.len);
    try std.testing.expectEqualStrings("ho", got.files.items[1]);
    try std.testing.expectEqualStrings("r", got.revised_prompt.?);

    var other = try fromCandidates(a, "{\"candidates\":[null,{\"content\":{\"parts\":[{\"text\":\"t\"},{\"inlineData\":{\"data\":\"aGk=\"}}]}}]}");
    defer other.deinit();
    try std.testing.expectEqualStrings("hi", other.files.items[0]);
}

test "a reply without a picture is an error" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "7",                                                                  "[]",                                    "{}",                  "{\"data\":7}",         "{\"data\":[]}",
        "{\"data\":[{\"b64_json\":7}]}",                                      "{\"data\":[{\"url\":\"https://x/\"}]}", "{\"candidates\":{}}", "{\"candidates\":[7]}", "{\"candidates\":[{\"content\":7}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"inlineData\":[]}]}}]}",
    }) |body| {
        try std.testing.expectError(error.NoImagesGenerated, fromData(a, body, null));
        try std.testing.expectError(error.NoImagesGenerated, fromCandidates(a, body));
    }
    // One picture that is none: nothing is saved of the others.
    try std.testing.expectError(error.InvalidPadding, fromData(a, "{\"data\":[{\"b64_json\":\"aGk=\"},{\"b64_json\":\"a\"}]}", null));
    try std.testing.expectError(error.InvalidResponse, fromData(a, "{\"data\":[{\"b64_json\":\"\"}]}", null));
}
