// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Grok Search — Web Search and X Search via xAI Responses API
//!
//! Endpoint: POST https://api.grok.com/v1/responses
//! Auth: Bearer token via XAI_API_KEY
//!
//! Web Search: tools: [{"type": "web_search", ...}]
//! X Search:   tools: [{"type": "x_search", ...}]
//!
//! Server-side tool call output types (Responses API):
//!   "web_search_call"       — server handled web search
//!   "x_search_call"         — server handled X search
//!   "code_interpreter_call" — server handled code execution
//!   "file_search_call"      — server handled collections search
//!   "mcp_call"              — server handled MCP tool
//!   "function_call"         — client-side tool (requires local execution)
//!
//! Note: `instructions` parameter is NOT supported by xAI.
//! System prompts go as {"role":"system","content":"..."} in the input array.

const std = @import("std");
const reply = @import("../reply.zig");
const types = @import("types.zig");
const Sources = @import("../sources.zig").List;

const XAI_RESPONSES_API = "https://api.grok.com/v1/responses";
const DEFAULT_MODEL = @import("../config.zig").Defaults.xai_default;

pub fn search(allocator: std.mem.Allocator, api_key: []const u8, request: types.SearchRequest) !types.SearchResponse {
    const payload = try buildPayload(allocator, request);
    defer allocator.free(payload);
    const bearer = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(bearer);

    var response = try reply.ask(allocator, "Grok", XAI_RESPONSES_API, &.{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = bearer },
    }, payload);
    defer response.deinit();
    return parseResponse(allocator, response.body);
}

const Message = struct { role: []const u8, content: []const u8 };

fn buildPayload(allocator: std.mem.Allocator, request: types.SearchRequest) ![]u8 {
    // xAI does not support `instructions`: a system prompt goes in the input.
    const input = [_]Message{
        .{ .role = "system", .content = request.instructions orelse "" },
        .{ .role = "user", .content = request.query },
    };
    const web = request.mode == .web_search;
    const x = request.mode == .x_search;
    return std.json.Stringify.valueAlloc(allocator, .{
        .model = request.model orelse DEFAULT_MODEL,
        .input = @as([]const Message, if (request.instructions == null) input[1..] else &input),
        .tools = .{.{
            .type = request.mode.toolType(),
            .allowed_domains = if (web) request.allowed_domains else null,
            .excluded_domains = if (web) request.excluded_domains else null,
            .allowed_x_handles = if (x) request.allowed_x_handles else null,
            .excluded_x_handles = if (x) request.excluded_x_handles else null,
            .from_date = if (x) request.from_date else null,
            .to_date = if (x) request.to_date else null,
            .enable_image_understanding = request.enable_image_understanding,
            .enable_video_understanding = if (x) @as(?bool, request.enable_video_understanding) else null,
        }},
        .max_output_tokens = request.max_output_tokens,
        .max_turns = request.max_turns,
    }, .{ .emit_null_optional_fields = false });
}

fn parseResponse(allocator: std.mem.Allocator, body: []const u8) !types.SearchResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return types.SearchError.ParseError;
    defer parsed.deinit();
    const root = parsed.value;
    if (reply.at(root, .{"error"})) |e| if (e != .null) return types.SearchError.InvalidRequest;

    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(allocator);
    var sources: Sources = .{};
    errdefer sources.deinit(allocator);
    for (reply.list(root, .{"output"})) |item| {
        // Calls of the server's own tools are items too, without text.
        if (is(item, "output_text")) try text.appendSlice(allocator, reply.text(item, .{"text"}) orelse "");
        for (reply.list(item, .{"content"})) |part| {
            if (is(part, "output_text")) {
                try text.appendSlice(allocator, reply.text(part, .{"text"}) orelse "");
                for (reply.list(part, .{"annotations"})) |note| if (is(note, "url_citation")) {
                    try sources.add(allocator, reply.text(note, .{"title"}), reply.text(note, .{"url"}));
                };
            }
            if (is(part, "url_citation")) try sources.add(allocator, reply.text(part, .{"title"}), reply.text(part, .{"url"}));
        }
    }
    if (text.items.len == 0) return types.SearchError.InvalidResponse;

    const response_id: ?[]u8 = if (reply.text(root, .{"id"})) |id| try allocator.dupe(u8, id) else null;
    errdefer if (response_id) |id| allocator.free(id);
    const content = try text.toOwnedSlice(allocator);
    errdefer allocator.free(content);
    const tools = reply.at(root, .{"server_side_tool_usage"}) orelse .null;
    return .{
        .content = content,
        .sources = try sources.items.toOwnedSlice(allocator),
        .input_tokens = reply.count(root, .{ "usage", "input_tokens" }),
        .output_tokens = reply.count(root, .{ "usage", "output_tokens" }),
        .reasoning_tokens = reply.count(root, .{ "usage", "reasoning_tokens" }),
        .cached_tokens = reply.count(root, .{ "usage", "cached_prompt_text_tokens" }),
        .tool_usage = .{
            .web_search_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_WEB_SEARCH"}),
            .x_search_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_X_SEARCH"}),
            .code_execution_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_CODE_EXECUTION"}),
            .view_image_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_VIEW_IMAGE"}),
            .view_x_video_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_VIEW_X_VIDEO"}),
            .collections_search_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_COLLECTIONS_SEARCH"}),
            .mcp_calls = reply.count(tools, .{"SERVER_SIDE_TOOL_MCP"}),
        },
        .response_id = response_id,
        .allocator = allocator,
    };
}

fn is(item: std.json.Value, kind: []const u8) bool {
    return std.mem.eql(u8, reply.text(item, .{"type"}) orelse return false, kind);
}

test "the search payload keeps the strings it was given" {
    const a = std.testing.allocator;
    const odd = "a\"b\\c\nd";
    const payload = try buildPayload(a, .{ .query = odd, .model = odd, .instructions = odd, .mode = .x_search, .from_date = odd, .to_date = odd });
    defer a.free(payload);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(odd, root.get("model").?.string);
    for (root.get("input").?.array.items) |m| try std.testing.expectEqualStrings(odd, m.object.get("content").?.string);
    const tool = root.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings(odd, tool.get("from_date").?.string);
    try std.testing.expectEqualStrings(odd, tool.get("to_date").?.string);
}

test "text, sources and numbers of a search" {
    const a = std.testing.allocator;
    var r = try parseResponse(a,
        \\{"id":7,"output":[{"type":"web_search_call"},3,{"type":"message","content":[{"type":"output_text","text":"one","annotations":[
        \\{"type":"url_citation","url":"https://a.example/","title":7},{"type":"url_citation"}]},{"type":"url_citation","url":"u","title":"t"}]}],
        \\"usage":{"input_tokens":-1,"output_tokens":5000000000},"server_side_tool_usage":{"SERVER_SIDE_TOOL_MCP":4294967295,"SERVER_SIDE_TOOL_X_SEARCH":2}}
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("one", r.content);
    try std.testing.expectEqual(2, r.sources.len);
    try std.testing.expectEqualStrings("https://a.example/", r.sources[0].uri);
    try std.testing.expectEqual(0, r.input_tokens);
    try std.testing.expectEqual(std.math.maxInt(u32), r.output_tokens);
    try std.testing.expectEqual(std.math.maxInt(u32), r.tool_usage.total());
    for ([_][]const u8{ "[]", "7", "{}", "{\"output\":{}}" }) |body| try std.testing.expectError(error.InvalidResponse, parseResponse(a, body));
}
