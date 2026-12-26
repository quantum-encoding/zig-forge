// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! OpenAI structured output provider
//!
//! Uses Responses API with:
//! - text.format.type: "json_schema"
//! - text.format.schema: { ... }
//! - text.format.strict: true
//!
//! API: POST https://api.openai.com/v1/responses

const std = @import("std");
const reply = @import("../../reply.zig");
const types = @import("../types.zig");
const common = @import("common.zig");

pub fn generate(allocator: std.mem.Allocator, api_key: []const u8, request: types.StructuredRequest) !types.StructuredResponse {
    const payload = try buildPayload(allocator, request.model orelse types.Provider.openai.getDefaultModel(), request);
    defer allocator.free(payload);
    const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth);
    return common.generate(allocator, "OpenAI", "https://api.openai.com/v1/responses", &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth },
    }, payload, usage, findText);
}

const usage: common.Usage = .{ .object = "usage", .input = "input_tokens", .output = "output_tokens" };

fn buildPayload(allocator: std.mem.Allocator, model: []const u8, request: types.StructuredRequest) ![]u8 {
    var buf: [2]common.Message = undefined;
    return common.payload(allocator, .{
        .model = model,
        .input = common.messages(&buf, request.system_prompt, request.prompt),
        .max_output_tokens = request.max_tokens,
        .text = .{ .format = .{ .type = "json_schema", .name = request.schema.name, .schema = common.Raw{ .json = request.schema.schema_json }, .strict = true } },
    });
}

/// The first text of a message; reasoning can come before it.
fn findText(root: std.json.Value) types.StructuredError![]const u8 {
    if (reply.text(root, .{"status"})) |status| if (std.mem.eql(u8, status, "incomplete")) {
        const reason = reply.text(root, .{ "incomplete_details", "reason" }) orelse "";
        return if (std.mem.eql(u8, reason, "max_output_tokens")) error.MaxTokensExceeded else error.InvalidResponse;
    };
    for (reply.list(root, .{"output"})) |item| for (reply.list(item, .{"content"})) |part| {
        const kind = reply.text(part, .{"type"}) orelse continue;
        if (std.mem.eql(u8, kind, "refusal")) return error.RefusalError;
        if (std.mem.eql(u8, kind, "output_text")) return reply.text(part, .{"text"}) orelse continue;
    };
    return error.InvalidResponse;
}

test "the payload keeps the strings it was given" {
    const p = try common.oddPayload(buildPayload);
    defer p.deinit();
    try common.expectText(p.value, .{"model"}, common.odd);
    try common.expectText(p.value, .{ "text", "format", "name" }, common.odd);
    try common.expectText(p.value, .{ "text", "format", "schema", "type" }, "object");
    try common.expectText(p.value, .{ "input", 0, "content" }, common.odd);
    try common.expectText(p.value, .{ "input", 1, "content" }, common.odd);
}

test "the text comes after reasoning" {
    const a = std.testing.allocator;
    var ok = try common.parse(a,
        \\{"status":"completed","error":null,"output":[{"type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"{}"}]}]}
    , usage, findText);
    defer ok.deinit();
    try std.testing.expectEqualStrings("{}", ok.json_output);
    try std.testing.expectError(error.RefusalError, common.parse(a,
        \\{"output":[{"content":[{"type":"refusal","refusal":"no"}]}]}
    , usage, findText));
}
