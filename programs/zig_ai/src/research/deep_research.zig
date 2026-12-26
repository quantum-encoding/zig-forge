// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Deep Research via Gemini Interactions API
//!
//! Starts an autonomous research agent that searches, reads, and synthesizes
//! a comprehensive report. Takes 5-20 minutes. Supports polling for completion.
//!
//! Start: POST https://generativelanguage.googleapis.com/v1beta/interactions
//! Poll:  GET  https://generativelanguage.googleapis.com/v1beta/interactions/{id}

const std = @import("std");
const HttpClient = @import("http-sentinel").HttpClient;
const reply = @import("../reply.zig");
const Sources = @import("../sources.zig").List;
const types = @import("types.zig");

extern "c" fn usleep(usec: c_uint) c_int;

const INTERACTIONS_API = "https://generativelanguage.googleapis.com/v1beta/interactions";
pub const DEEP_RESEARCH_AGENT = "deep-research-pro-preview-12-2025";

const POLL_INTERVAL_MS: u64 = 10_000; // 10 seconds
const MAX_POLL_ATTEMPTS: u32 = 180; // 30 minutes

pub fn research(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    request: types.ResearchRequest,
) !types.ResearchResponse {
    const agent = request.agent orelse DEEP_RESEARCH_AGENT;

    // Start the research interaction
    const interaction_id = try startResearch(allocator, api_key, request.query, agent);
    defer allocator.free(interaction_id);

    std.debug.print("Deep research started (ID: {f})\n", .{reply.line(interaction_id)});
    std.debug.print("This may take 5-20 minutes...\n\n", .{});

    // Poll for completion
    return pollForCompletion(allocator, api_key, interaction_id);
}

/// Start a deep research interaction. Returns the interaction ID.
pub fn startResearch(allocator: std.mem.Allocator, api_key: []const u8, query: []const u8, agent: []const u8) ![]u8 {
    const payload = try std.json.Stringify.valueAlloc(allocator, .{ .input = query, .agent = agent, .background = true }, .{});
    defer allocator.free(payload);
    var response = try ask(allocator, api_key, INTERACTIONS_API, payload);
    defer response.deinit();

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response.body, .{}) catch return types.ResearchError.ParseError;
    defer parsed.deinit();
    if (reply.at(parsed.value, .{"error"})) |e| if (e != .null) return types.ResearchError.InvalidRequest;
    const name = reply.text(parsed.value, .{"name"}) orelse return types.ResearchError.InvalidResponse;
    if (!reply.isName(name)) return types.ResearchError.InvalidResponse;
    return allocator.dupe(u8, name);
}

fn ask(allocator: std.mem.Allocator, api_key: []const u8, url: []const u8, payload: ?[]const u8) !HttpClient.Response {
    return reply.ask(allocator, "Gemini", url, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-goog-api-key", .value = api_key },
    }, payload);
}

/// Poll a deep research interaction until completion or timeout.
pub fn pollForCompletion(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    interaction_id: []const u8,
) !types.ResearchResponse {
    var attempt: u32 = 0;
    while (attempt < MAX_POLL_ATTEMPTS) : (attempt += 1) {
        // Sleep between polls
        if (attempt > 0) {
            _ = usleep(@intCast(POLL_INTERVAL_MS * 1000)); // ms to us
        }

        const elapsed_s = attempt * @as(u32, @intCast(POLL_INTERVAL_MS / 1000));
        if (elapsed_s > 0) {
            const mins = elapsed_s / 60;
            const secs = elapsed_s % 60;
            if (mins > 0) {
                std.debug.print("\rResearching... [{d}m {d}s]  ", .{ mins, secs });
            } else {
                std.debug.print("\rResearching... [{d}s]  ", .{secs});
            }
        }

        const result = try pollOnce(allocator, api_key, interaction_id);
        switch (result) {
            .completed => |resp| {
                std.debug.print("\rResearch complete!                    \n", .{});
                return resp;
            },
            .processing => continue,
            .failed => return types.ResearchError.ResearchFailed,
        }
    }

    std.debug.print("\n", .{});
    return types.ResearchError.ResearchTimeout;
}

const PollResult = union(enum) {
    completed: types.ResearchResponse,
    processing: void,
    failed: void,
};

/// Poll the interaction once. Returns the result state.
pub fn pollOnce(allocator: std.mem.Allocator, api_key: []const u8, interaction_id: []const u8) !PollResult {
    if (!reply.isName(interaction_id)) return types.ResearchError.InvalidRequest;
    // The name from the start can be a full one, "interactions/xxx".
    const prefix = "interactions/";
    const id = if (std.mem.startsWith(u8, interaction_id, prefix)) interaction_id[prefix.len..] else interaction_id;
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ INTERACTIONS_API, id });
    defer allocator.free(url);
    var response = try ask(allocator, api_key, url, null);
    defer response.deinit();

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response.body, .{}) catch return types.ResearchError.ParseError;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return types.ResearchError.InvalidResponse;
    if (reply.text(root, .{"status"})) |state| {
        if (std.ascii.eqlIgnoreCase(state, "PROCESSING")) return .processing;
        if (std.ascii.eqlIgnoreCase(state, "FAILED")) return .failed;
    }
    if (reply.at(root, .{"done"})) |done| if (done == .bool and !done.bool) return .processing;
    return .{ .completed = try extractReport(allocator, root) };
}

fn extractReport(allocator: std.mem.Allocator, root: std.json.Value) !types.ResearchResponse {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(allocator);
    // The first place that has some.
    try text.appendSlice(allocator, reply.text(root, .{ "output", "text" }) orelse "");
    if (text.items.len == 0) try text.appendSlice(allocator, reply.text(root, .{ "response", "text" }) orelse "");
    inline for (.{ .{ "content", "parts" }, .{ "candidates", 0, "content", "parts" } }) |path| {
        if (text.items.len == 0) for (reply.list(root, path)) |part| {
            try text.appendSlice(allocator, reply.text(part, .{"text"}) orelse "");
        };
    }
    if (text.items.len == 0) return types.ResearchError.InvalidResponse;

    var sources: Sources = .{};
    errdefer sources.deinit(allocator);
    inline for (.{ .{"groundingMetadata"}, .{ "output", "groundingMetadata" }, .{ "candidates", 0, "groundingMetadata" } }) |path| {
        if (sources.items.items.len == 0) try sources.addGrounding(allocator, reply.at(root, path));
    }
    const content = try text.toOwnedSlice(allocator);
    errdefer allocator.free(content);
    return .{ .content = content, .sources = try sources.items.toOwnedSlice(allocator), .allocator = allocator };
}

test "a report from each of its places" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "{\"output\":{\"text\":\"r\",\"groundingMetadata\":{\"groundingChunks\":[{\"web\":{\"uri\":\"u\"}}]}}}",
        "{\"output\":7,\"response\":{\"text\":\"r\"},\"groundingMetadata\":{\"groundingChunks\":[{\"web\":{\"uri\":\"u\"}}]}}",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"r\"}]},\"groundingMetadata\":{\"groundingChunks\":[{\"web\":{\"uri\":\"u\"}}]}}]}",
    }) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        var r = try extractReport(a, parsed.value);
        defer r.deinit();
        try std.testing.expectEqualStrings("r", r.content);
        try std.testing.expectEqual(1, r.sources.len);
    }
    try std.testing.expectError(error.InvalidResponse, extractReport(a, .null));
}
