// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Web Search via Gemini generateContent with Google Search grounding
//!
//! Uses tools: [{ google_search: {} }] to enable real-time web search.
//! The model autonomously searches the web and returns grounded results
//! with citations from groundingMetadata.groundingChunks.
//!
//! API: POST https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");
const Sources = @import("../sources.zig").List;

const DEFAULT_MODEL = @import("../config.zig").Defaults.google_default;

pub fn search(allocator: std.mem.Allocator, api_key: []const u8, request: types.ResearchRequest) !types.ResearchResponse {
    const model = request.model orelse DEFAULT_MODEL;
    const payload = try buildPayload(allocator, model, request);
    defer allocator.free(payload);
    const url = try std.fmt.allocPrint(allocator, "https://generativelanguage.googleapis.com/v1beta/models/{s}:generateContent", .{model});
    defer allocator.free(url);
    var response = try reply.ask(allocator, "Gemini", url, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-goog-api-key", .value = api_key },
    }, payload);
    defer response.deinit();
    return parseResponse(allocator, response.body);
}

const Part = struct { text: []const u8 };
const Content = struct { parts: []const Part };
const Thinking = struct { thinkingBudget: ?i32 = null, thinkingLevel: ?[]const u8 = null };

fn buildPayload(allocator: std.mem.Allocator, model: []const u8, request: types.ResearchRequest) ![]u8 {
    // gemini-2.5-flash-lite takes a token budget; every later model a level.
    // https://ai.google.dev/gemini-api/docs/thinking
    const thinking: Thinking = if (std.mem.startsWith(u8, model, "gemini-2.5-flash-lite")) .{
        .thinkingBudget = switch (request.thinking) {
            .off => 0,
            .low => 1024,
            .medium => 8192,
            .high => -1, // dynamic
        },
    } else .{
        .thinkingLevel = switch (request.thinking) {
            // The Pro, Carbon and Neon models have no "minimal".
            .off => if (std.mem.indexOf(u8, model, "helium") != null or std.mem.indexOf(u8, model, "flash") != null) "minimal" else "low",
            .low => "low",
            .medium => "medium",
            .high => "high",
        },
    };
    return std.json.Stringify.valueAlloc(allocator, .{
        .contents = &[_]Content{.{ .parts = &.{.{ .text = request.query }} }},
        .tools = .{.{ .google_search = struct {}{} }},
        .generationConfig = .{ .maxOutputTokens = request.max_tokens, .thinkingConfig = thinking },
        .systemInstruction = @as(?Content, if (request.system_prompt) |s| .{ .parts = &.{.{ .text = s }} } else null),
    }, .{ .emit_null_optional_fields = false });
}

fn parseResponse(allocator: std.mem.Allocator, body: []const u8) !types.ResearchResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return types.ResearchError.ParseError;
    defer parsed.deinit();
    const root = parsed.value;
    if (reply.at(root, .{"error"})) |e| if (e != .null) return types.ResearchError.InvalidRequest;

    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(allocator);
    for (reply.list(root, .{ "candidates", 0, "content", "parts" })) |part| {
        if (!reply.isTrue(part, .{"thought"})) try text.appendSlice(allocator, reply.text(part, .{"text"}) orelse "");
    }
    if (text.items.len == 0) return types.ResearchError.InvalidResponse;

    var sources: Sources = .{};
    errdefer sources.deinit(allocator);
    try sources.addGrounding(allocator, reply.at(root, .{ "candidates", 0, "groundingMetadata" }));
    const content = try text.toOwnedSlice(allocator);
    errdefer allocator.free(content);
    return .{
        .content = content,
        .sources = try sources.items.toOwnedSlice(allocator),
        .input_tokens = reply.count(root, .{ "usageMetadata", "promptTokenCount" }),
        .output_tokens = reply.count(root, .{ "usageMetadata", "candidatesTokenCount" }),
        .allocator = allocator,
    };
}

test "thinking: a level for current models, a budget for gemini-2.5-flash-lite" {
    const a = std.testing.allocator;
    const Case = struct { model: []const u8, thinking: types.ThinkingLevel, want: []const u8 };
    for ([_]Case{
        .{ .model = "gemini-helium", .thinking = .off, .want = "{\"thinkingLevel\":\"minimal\"}" },
        .{ .model = "gemini-4-carbon", .thinking = .off, .want = "{\"thinkingLevel\":\"low\"}" },
        .{ .model = "gemini-4-carbon", .thinking = .medium, .want = "{\"thinkingLevel\":\"medium\"}" },
        .{ .model = "gemini-2.5-flash-lite", .thinking = .low, .want = "{\"thinkingBudget\":1024}" },
    }) |c| {
        const payload = try buildPayload(a, c.model, .{ .query = "q", .thinking = c.thinking });
        defer a.free(payload);
        try std.testing.expect(std.mem.indexOf(u8, payload, c.want) != null);
    }
}

test "text and sources of a grounded reply" {
    const a = std.testing.allocator;
    var r = try parseResponse(a,
        \\{"candidates":[{"content":{"parts":[{"text":"a"},4,{"text":"b"}]},"groundingMetadata":{"groundingChunks":[{"web":{"uri":"u"}},{"web":7},{"web":{"title":"t"}}]}}],
        \\"usageMetadata":{"promptTokenCount":-3}}
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("ab", r.content);
    try std.testing.expectEqual(1, r.sources.len);
    try std.testing.expectEqual(0, r.input_tokens);
}
