// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Grok structured output provider
//!
//! Uses OpenAI-compatible API with:
//! - response_format.type: "json_schema"
//! - response_format.json_schema: { name, schema, strict }
//!
//! API: POST https://api.grok.com/v1/chat/completions

const std = @import("std");
const types = @import("../types.zig");
const common = @import("common.zig");

pub fn generate(allocator: std.mem.Allocator, api_key: []const u8, request: types.StructuredRequest) !types.StructuredResponse {
    const payload = try buildPayload(allocator, request.model orelse types.Provider.grok.getDefaultModel(), request);
    defer allocator.free(payload);
    const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth);
    return common.generate(allocator, "Grok", "https://api.grok.com/v1/chat/completions", &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth },
    }, payload, common.chat_usage, common.chatText);
}

fn buildPayload(allocator: std.mem.Allocator, model: []const u8, request: types.StructuredRequest) ![]u8 {
    var buf: [2]common.Message = undefined;
    return common.payload(allocator, .{
        .model = model,
        .messages = common.messages(&buf, request.system_prompt, request.prompt),
        .max_tokens = request.max_tokens,
        .response_format = .{ .type = "json_schema", .json_schema = .{ .name = request.schema.name, .schema = common.Raw{ .json = request.schema.schema_json }, .strict = true } },
    });
}

test "the payload keeps the strings it was given" {
    const p = try common.oddPayload(buildPayload);
    defer p.deinit();
    try common.expectText(p.value, .{"model"}, common.odd);
    try common.expectText(p.value, .{ "response_format", "json_schema", "name" }, common.odd);
    try common.expectText(p.value, .{ "response_format", "json_schema", "schema", "type" }, "object");
    try common.expectText(p.value, .{ "messages", 0, "content" }, common.odd);
    try common.expectText(p.value, .{ "messages", 1, "content" }, common.odd);
}
