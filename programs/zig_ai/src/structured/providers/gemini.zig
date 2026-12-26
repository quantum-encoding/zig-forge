// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Gemini structured output provider
//!
//! Uses generateContent API with:
//! - responseMimeType: "application/json"
//! - responseJsonSchema: { ... }
//!
//! API: POST https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent

const std = @import("std");
const reply = @import("../../reply.zig");
const types = @import("../types.zig");
const common = @import("common.zig");

pub fn generate(allocator: std.mem.Allocator, api_key: []const u8, request: types.StructuredRequest) !types.StructuredResponse {
    const model = request.model orelse types.Provider.gemini.getDefaultModel();
    const payload = try buildPayload(allocator, model, request);
    defer allocator.free(payload);
    const url = try std.fmt.allocPrint(allocator, "https://generativelanguage.googleapis.com/v1beta/models/{s}:generateContent", .{model});
    defer allocator.free(url);
    return common.generate(allocator, "Gemini", url, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-goog-api-key", .value = api_key },
    }, payload, usage, findText);
}

const usage: common.Usage = .{ .object = "usageMetadata", .input = "promptTokenCount", .output = "candidatesTokenCount" };

const Part = struct { text: []const u8 };
const Content = struct { parts: []const Part };

fn buildPayload(allocator: std.mem.Allocator, _: []const u8, request: types.StructuredRequest) ![]u8 {
    return common.payload(allocator, .{
        .contents = &[_]Content{.{ .parts = &.{.{ .text = request.prompt }} }},
        .systemInstruction = @as(?Content, if (request.system_prompt) |s| .{ .parts = &.{.{ .text = s }} } else null),
        .generationConfig = .{
            .responseMimeType = "application/json",
            .responseJsonSchema = common.Raw{ .json = request.schema.schema_json },
            .maxOutputTokens = request.max_tokens,
        },
    });
}

fn findText(root: std.json.Value) types.StructuredError![]const u8 {
    if (reply.text(root, .{ "candidates", 0, "finishReason" })) |reason| {
        if (std.mem.eql(u8, reason, "MAX_TOKENS")) return error.MaxTokensExceeded;
    }
    for (reply.list(root, .{ "candidates", 0, "content", "parts" })) |part| {
        if (!reply.isTrue(part, .{"thought"})) return reply.text(part, .{"text"}) orelse continue;
    }
    return error.InvalidResponse;
}

test "the payload keeps the strings it was given" {
    const p = try common.oddPayload(buildPayload);
    defer p.deinit();
    try common.expectText(p.value, .{ "contents", 0, "parts", 0, "text" }, common.odd);
    try common.expectText(p.value, .{ "systemInstruction", "parts", 0, "text" }, common.odd);
    try common.expectText(p.value, .{ "generationConfig", "responseJsonSchema", "type" }, "object");
}

test "a thought is not the text" {
    const a = std.testing.allocator;
    var ok = try common.parse(a,
        \\{"candidates":[{"content":{"parts":[{"thought":true,"text":"7"},{"text":"{}"}]}}],"usageMetadata":{"promptTokenCount":2}}
    , usage, findText);
    defer ok.deinit();
    try std.testing.expectEqualStrings("{}", ok.json_output);
    try std.testing.expectEqual(2, ok.usage.?.total_tokens);
}
