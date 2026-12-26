// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Claude structured output provider
//!
//! Uses Messages API with output_config.format:
//! - output_config.format.type: "json_schema"
//! - output_config.format.schema: { ... }
//!
//! API: POST https://api.anthropic.com/v1/messages

const std = @import("std");
const reply = @import("../../reply.zig");
const types = @import("../types.zig");
const common = @import("common.zig");

pub fn generate(allocator: std.mem.Allocator, api_key: []const u8, request: types.StructuredRequest) !types.StructuredResponse {
    const payload = try buildPayload(allocator, request.model orelse types.Provider.claude.getDefaultModel(), request);
    defer allocator.free(payload);
    return common.generate(allocator, "Claude", "https://api.anthropic.com/v1/messages", &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "x-api-key", .value = api_key },
        .{ .name = "anthropic-version", .value = "2023-06-01" },
    }, payload, usage, findText);
}

const usage: common.Usage = .{ .object = "usage", .input = "input_tokens", .output = "output_tokens" };

fn buildPayload(allocator: std.mem.Allocator, model: []const u8, request: types.StructuredRequest) ![]u8 {
    return common.payload(allocator, .{
        .model = model,
        .max_tokens = request.max_tokens,
        .system = request.system_prompt,
        .messages = &[_]common.Message{.{ .role = "user", .content = request.prompt }},
        .output_config = .{ .format = .{ .type = "json_schema", .schema = common.Raw{ .json = request.schema.schema_json } } },
    });
}

/// The first text block; thinking blocks can come before it.
fn findText(root: std.json.Value) types.StructuredError![]const u8 {
    if (reply.text(root, .{"stop_reason"})) |stop| {
        if (std.mem.eql(u8, stop, "refusal")) return error.RefusalError;
        // The reply did not match the schema; its text must not be used.
        if (std.mem.eql(u8, stop, "schema_enforcement_failed")) return error.InvalidResponse;
        if (std.mem.eql(u8, stop, "model_context_window_exceeded") or std.mem.eql(u8, stop, "max_tokens")) return error.MaxTokensExceeded;
    }
    for (reply.list(root, .{"content"})) |block| {
        if (std.mem.eql(u8, reply.text(block, .{"type"}) orelse "", "text")) return reply.text(block, .{"text"}) orelse continue;
    }
    return error.InvalidResponse;
}

test "the text block is found after a thinking block, and a reply that broke the schema is refused" {
    const a = std.testing.allocator;
    var ok = try common.parse(a,
        \\{"content":[{"type":"thinking","thinking":"","signature":"s"},{"type":"text","text":"{\"n\":1}"}],"stop_reason":"end_turn"}
    , usage, findText);
    defer ok.deinit();
    try std.testing.expectEqualStrings("{\"n\":1}", ok.json_output);
    try std.testing.expectError(error.InvalidResponse, common.parse(a,
        \\{"content":[{"type":"text","text":"{}"}],"stop_reason":"schema_enforcement_failed"}
    , usage, findText));
}

test "the payload keeps the strings it was given" {
    const p = try common.oddPayload(buildPayload);
    defer p.deinit();
    try common.expectText(p.value, .{"model"}, common.odd);
    try common.expectText(p.value, .{"system"}, common.odd);
    try common.expectText(p.value, .{ "output_config", "format", "schema", "type" }, "object");
    try common.expectText(p.value, .{ "messages", 0, "content" }, common.odd);
}
