// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! DeepSeek structured output provider
//!
//! DeepSeek doesn't support strict schema enforcement, so we:
//! 1. Include the JSON schema in the system prompt with examples
//! 2. Use response_format: {"type": "json_object"}
//!
//! This relies on prompt engineering rather than constrained decoding.
//!
//! API: POST https://api.deepseek.com/chat/completions

const std = @import("std");
const types = @import("../types.zig");
const common = @import("common.zig");

pub fn generate(allocator: std.mem.Allocator, api_key: []const u8, request: types.StructuredRequest) !types.StructuredResponse {
    const payload = try buildPayload(allocator, request.model orelse types.Provider.deepseek.getDefaultModel(), request);
    defer allocator.free(payload);
    const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth);
    return common.generate(allocator, "DeepSeek", "https://api.deepseek.com/chat/completions", &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth },
    }, payload, common.chat_usage, common.chatText);
}

fn buildPayload(allocator: std.mem.Allocator, model: []const u8, request: types.StructuredRequest) ![]u8 {
    // Its JSON mode wants the word "json" and the form in the prompt.
    const about = request.schema.description;
    const system = try std.mem.concat(allocator, u8, &.{
        request.system_prompt orelse "",
        if (request.system_prompt == null) "" else "\n\n",
        "You must output valid JSON that matches this schema:\n",
        request.schema.schema_json,
        if (about == null) "" else "\n\nSchema description: ",
        about orelse "",
        "\n\nIMPORTANT: Output ONLY the JSON object, nothing else. No markdown, no explanation.",
    });
    defer allocator.free(system);
    var buf: [2]common.Message = undefined;
    return common.payload(allocator, .{
        .model = model,
        .messages = common.messages(&buf, system, request.prompt),
        .max_tokens = request.max_tokens,
        .response_format = .{ .type = "json_object" },
    });
}

test "the payload keeps the strings it was given" {
    const p = try common.oddPayload(buildPayload);
    defer p.deinit();
    try common.expectText(p.value, .{"model"}, common.odd);
    try common.expectText(p.value, .{ "messages", 0, "content" }, common.odd ++ "\n\nYou must output valid JSON that matches this schema:\n{\"type\":\"object\"}" ++
        "\n\nIMPORTANT: Output ONLY the JSON object, nothing else. No markdown, no explanation.");
    try common.expectText(p.value, .{ "messages", 1, "content" }, common.odd);
}
