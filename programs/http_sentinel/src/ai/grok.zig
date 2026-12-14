// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! X.AI Grok client — Responses API
//! Text generation, tool calling, and server-side agentic tools
//!
//! API Documentation: https://docs.x.ai/api
//!
//! Supports:
//!   - Client-side function tools (local execution via function_call/function_call_output)
//!   - Server-side tools: web_search, x_search, code_interpreter (auto-executed by xAI)
//!   - Mixed tool requests (server-side + client-side in same tools array)
//!   - Multi-turn via previous_response_id and store parameter
//!   - server_max_turns to limit server-side agentic loop turns
//!
//! Key constraint: `instructions` parameter is NOT supported —
//! system prompts must use {"role":"system","content":"..."} in the input array.

const std = @import("std");

/// Pure Zig timer using Io.Timestamp (no libc)
const Timer = struct {
    start_ts: std.Io.Timestamp,
    io: std.Io,

    pub fn start(io: std.Io) Timer {
        return .{ .start_ts = std.Io.Timestamp.now(io, .awake), .io = io };
    }

    pub fn read(self: *const Timer) u64 {
        const elapsed = self.start_ts.untilNow(self.io, .awake);
        const ns = elapsed.toNanoseconds();
        return if (ns > 0) @intCast(ns) else 0;
    }
};

/// Get current Unix timestamp in seconds (pure Zig via Io)
fn getCurrentTimestamp(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");

/// One Responses API function tool. `input_schema` is caller JSON text,
/// re-emitted as an object (findings.md M5).
fn writeFunctionTool(allocator: std.mem.Allocator, jw: *std.json.Stringify, tool: common.ToolDefinition) !void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("function");
    try jw.objectField("name");
    try jw.write(tool.name);
    try jw.objectField("description");
    try jw.write(tool.description);
    try jw.objectField("parameters");
    try common.writeJsonObject(allocator, jw, tool.input_schema);
    try jw.endObject();
}
const multipart = @import("../multipart.zig");

pub const GrokClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    base_url: []const u8,
    allocator: std.mem.Allocator,

    pub const DEFAULT_BASE_URL = "https://api.x.ai/v1";
    const MAX_TURNS = 100;

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// Available Grok models
    pub const Models = struct {
        pub const FAST = "grok-4-1-fast-non-reasoning";
        pub const REASONING = "grok-4-1-fast-reasoning";
        pub const GROK_4 = "grok-4-0709";
        pub const CODE = "grok-code-fast-1";
        pub const IMAGE_PRO = "grok-imagine-image-pro";
        pub const IMAGE = "grok-imagine-image";
        pub const VIDEO = "grok-imagine-video";
        // Legacy aliases
        pub const CODE_FAST_1 = FAST;
        pub const CODE_DEEP_1 = REASONING;
    };

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !GrokClient {
        return initWithConfig(allocator, .{ .api_key = api_key });
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !GrokClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = config.api_key,
            .base_url = config.base_url,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GrokClient) void {
        self.http_client.deinit();
    }

    /// Send a single message
    pub fn sendMessage(
        self: *GrokClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.sendMessageWithContext(prompt, &[_]common.AIMessage{}, config);
    }

    /// Send a streaming message — calls callback for each text chunk
    pub fn sendMessageStreaming(
        self: *GrokClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        context: ?*anyopaque,
    ) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);
        try jw.objectField("stream");
        try jw.write(true);
        try jw.objectField("input");
        try jw.beginArray();
        if (config.system_prompt) |system| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("system");
            try jw.objectField("content");
            try jw.write(system);
            try jw.endObject();
        }
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write("user");
        try jw.objectField("content");
        try jw.write(prompt);
        try jw.endObject();
        try jw.endArray();
        try jw.endObject();

        // Make streaming request
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{self.base_url});
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
        };

        var stream = try self.http_client.postStreaming(endpoint, &headers, aw.written());
        defer stream.deinit();

        if (@intFromEnum(stream.status) >= 400) {
            self.http_client.captureError(stream.body);
            return common.AIError.ApiRequestFailed;
        }

        // Parse SSE events — xAI Responses API format:
        // data: {"type":"response.output_text.delta","delta":"..."}
        // data: {"type":"response.completed",...}
        while (stream.next()) |event| {
            if (event.done) break;

            const parsed = std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                event.data,
                .{},
            ) catch continue;
            defer parsed.deinit();

            const obj = common.jsonObject(parsed.value) orelse continue;
            const event_type = obj.get("type") orelse continue;
            if (event_type != .string) continue;

            if (std.mem.eql(u8, event_type.string, "response.output_text.delta")) {
                const delta = obj.get("delta") orelse continue;
                if (delta != .string) continue;

                if (!callback(delta.string, context)) break;
            } else if (std.mem.eql(u8, event_type.string, "response.completed")) {
                break;
            }
        }
    }

    /// Send a streaming message with full conversation history.
    /// xAI Responses API with structured `input` array — role boundaries preserved.
    pub fn sendMessageStreamingWithContext(
        self: *GrokClient,
        prompt: []const u8,
        history: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);
        try jw.objectField("stream");
        try jw.write(true);
        try jw.objectField("input");
        try jw.beginArray();

        if (config.system_prompt) |system| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("system");
            try jw.objectField("content");
            try jw.write(system);
            try jw.endObject();
        }

        for (history) |msg| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write(msg.role.toString());
            try jw.objectField("content");
            try jw.write(msg.content);
            try jw.endObject();
        }

        if (prompt.len > 0) {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("user");
            try jw.objectField("content");
            try jw.write(prompt);
            try jw.endObject();
        }

        try jw.endArray();
        try jw.endObject();

        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{self.base_url});
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
        };

        var stream = try self.http_client.postStreaming(endpoint, &headers, aw.written());
        defer stream.deinit();

        if (@intFromEnum(stream.status) >= 400) {
            self.http_client.captureError(stream.body);
            return common.AIError.ApiRequestFailed;
        }

        while (stream.next()) |event| {
            if (event.done) break;

            const parsed = std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                event.data,
                .{},
            ) catch continue;
            defer parsed.deinit();

            const obj = common.jsonObject(parsed.value) orelse continue;
            const event_type = obj.get("type") orelse continue;
            if (event_type != .string) continue;

            if (std.mem.eql(u8, event_type.string, "response.output_text.delta")) {
                const delta = obj.get("delta") orelse continue;
                if (delta != .string) continue;
                if (!callback(delta.string, cb_context)) break;
            } else if (std.mem.eql(u8, event_type.string, "response.completed")) {
                break;
            }
        }
    }

    /// Tool-aware streaming SSE handler for the xAI Responses API.
    /// Translates output_item.added / function_call_arguments.delta /
    /// function_call_arguments.done / output_text.delta / response.completed
    /// into the unified `common.StreamEvent` variants.
    const EventCtx = struct {
        user_callback: common.StreamEventCallback,
        user_context: ?*anyopaque,
    };

    fn eventStreamHandler(event: HttpClient.SseEvent, raw_ctx: ?*anyopaque) bool {
        const ctx: *EventCtx = @alignCast(@ptrCast(raw_ctx orelse return false));
        if (event.done) return false;

        // 128 KB — response.completed events for the xAI Responses API can
        // include the full response shell + usage and easily exceed 16 KB.
        var arena_buf: [128 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
        const a = fba.allocator();

        const parsed = std.json.parseFromSlice(std.json.Value, a, event.data, .{}) catch return true;
        defer parsed.deinit();

        const obj = common.jsonObject(parsed.value) orelse return true;
        const type_v = obj.get("type") orelse return true;
        if (type_v != .string) return true;
        const t = type_v.string;

        if (std.mem.eql(u8, t, "response.output_text.delta")) {
            const delta_v = obj.get("delta") orelse return true;
            if (delta_v != .string) return true;
            const idx = readU32(obj, "output_index") orelse 0;
            return ctx.user_callback(.{ .text_delta = .{ .index = idx, .text = delta_v.string } }, ctx.user_context);
        }

        if (std.mem.eql(u8, t, "response.output_item.added")) {
            const item = obj.get("item") orelse return true;
            if (item != .object) return true;
            const item_type = item.object.get("type") orelse return true;
            if (item_type != .string) return true;
            if (!std.mem.eql(u8, item_type.string, "function_call")) return true;

            const call_id_v = item.object.get("call_id") orelse return true;
            const name_v = item.object.get("name") orelse return true;
            if (call_id_v != .string or name_v != .string) return true;
            const idx = readU32(obj, "output_index") orelse 0;

            return ctx.user_callback(.{ .tool_use_start = .{
                .index = idx,
                .id = call_id_v.string,
                .name = name_v.string,
            } }, ctx.user_context);
        }

        if (std.mem.eql(u8, t, "response.function_call_arguments.delta")) {
            const delta_v = obj.get("delta") orelse return true;
            if (delta_v != .string) return true;
            const idx = readU32(obj, "output_index") orelse 0;
            return ctx.user_callback(.{ .tool_input_delta = .{ .index = idx, .partial_json = delta_v.string } }, ctx.user_context);
        }

        if (std.mem.eql(u8, t, "response.function_call_arguments.done")) {
            const idx = readU32(obj, "output_index") orelse 0;
            return ctx.user_callback(.{ .block_stop = .{ .index = idx } }, ctx.user_context);
        }

        if (std.mem.eql(u8, t, "response.completed")) {
            var sr: ?[]const u8 = null;
            var in_t: u32 = 0;
            var out_t: u32 = 0;
            if (common.jsonGetObject(obj, "response")) |r| {
                sr = common.jsonGetString(r, "status");
                if (common.jsonGetObject(r, "usage")) |u| {
                    in_t = common.jsonGetU32(u, "input_tokens") orelse 0;
                    out_t = common.jsonGetU32(u, "output_tokens") orelse 0;
                }
            }
            return ctx.user_callback(.{ .message_stop = .{
                .stop_reason = sr,
                .input_tokens = in_t,
                .output_tokens = out_t,
            } }, ctx.user_context);
        }

        return true;
    }

    fn readU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
        return common.jsonGetU32(obj, key);
    }

    /// Tool-aware streaming with full conversation history.
    /// Mirrors AnthropicClient.sendMessageStreamingWithEvents — emits structured
    /// events through `StreamEventCallback` so callers can drive an agent loop.
    pub fn sendMessageStreamingWithEvents(
        self: *GrokClient,
        prompt: []const u8,
        history: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);
        try jw.objectField("stream");
        try jw.write(true);

        try jw.objectField("input");
        try jw.beginArray();
        if (config.system_prompt) |system| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("system");
            try jw.objectField("content");
            try jw.write(system);
            try jw.endObject();
        }
        for (history) |msg| try self.writeResponsesApiItem(&jw, msg);
        if (prompt.len > 0) {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("user");
            try jw.objectField("content");
            try jw.write(prompt);
            try jw.endObject();
        }
        try jw.endArray();

        try jw.objectField("tools");
        try jw.beginArray();
        if (config.tools) |tool_defs| {
            for (tool_defs) |tool| {
                try writeFunctionTool(self.allocator, &jw, tool);
            }
        }
        try jw.endArray();

        try jw.objectField("max_output_tokens");
        try jw.write(config.max_tokens);
        try jw.endObject();

        const payload = aw.written();

        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{self.base_url});
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
        };

        var ev_ctx = EventCtx{
            .user_callback = callback,
            .user_context = cb_context,
        };

        const status = try self.http_client.postSseStream(
            endpoint,
            &headers,
            payload,
            eventStreamHandler,
            &ev_ctx,
        );

        if (@intFromEnum(status) >= 400) {
            return common.AIError.ApiRequestFailed;
        }
    }

    /// Send a message with conversation context
    /// Uses Responses API for all requests
    pub fn sendMessageWithContext(
        self: *GrokClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        // Delegate to tools path when any tools are present (client-side, server-side, MCP, or file attachments)
        if (config.tools != null or config.server_tools != null or config.mcp_tools != null or config.collection_ids != null or config.file_ids != null) {
            return self.sendMessageWithTools(prompt, context, config);
        }

        var timer = Timer.start(self.http_client.io());

        // Build the `input` array (Responses API) via streaming Stringify.
        var input_aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer input_aw.deinit();
        var input_jw: std.json.Stringify = .{ .writer = &input_aw.writer, .options = .{} };

        try input_jw.beginArray();

        if (config.system_prompt) |system| {
            try input_jw.beginObject();
            try input_jw.objectField("role");
            try input_jw.write("system");
            try input_jw.objectField("content");
            try input_jw.write(system);
            try input_jw.endObject();
        }

        for (context) |msg| try self.writeInputItem(&input_jw, msg);

        if (config.images != null or config.file_ids != null) {
            try input_jw.beginObject();
            try input_jw.objectField("role");
            try input_jw.write("user");
            try input_jw.objectField("content");
            try input_jw.beginArray();
            try input_jw.beginObject();
            try input_jw.objectField("type");
            try input_jw.write("input_text");
            try input_jw.objectField("text");
            try input_jw.write(prompt);
            try input_jw.endObject();
            if (config.images) |images| {
                for (images) |img| {
                    const img_url = try img.toImageUrl(self.allocator);
                    defer self.allocator.free(img_url);
                    try input_jw.beginObject();
                    try input_jw.objectField("type");
                    try input_jw.write("image_url");
                    try input_jw.objectField("image_url");
                    try input_jw.beginObject();
                    try input_jw.objectField("url");
                    try input_jw.write(img_url);
                    try input_jw.endObject();
                    try input_jw.endObject();
                }
            }
            if (config.file_ids) |fids| {
                for (fids) |fid| {
                    try input_jw.beginObject();
                    try input_jw.objectField("type");
                    try input_jw.write("input_file");
                    try input_jw.objectField("file_id");
                    try input_jw.write(fid);
                    try input_jw.endObject();
                }
            }
            try input_jw.endArray();
            try input_jw.endObject();
        } else {
            try input_jw.beginObject();
            try input_jw.objectField("role");
            try input_jw.write("user");
            try input_jw.objectField("content");
            try input_jw.write(prompt);
            try input_jw.endObject();
        }

        try input_jw.endArray();
        const input_json = input_aw.written();

        var turn_count: u32 = 0;
        var total_input_tokens: u32 = 0;
        var total_output_tokens: u32 = 0;

        // Agentic loop
        while (turn_count < config.max_turns) : (turn_count += 1) {
            const payload = try self.buildRequestPayload(input_json, config);
            defer self.allocator.free(payload);

            const response = try self.makeRequest(payload);
            defer self.allocator.free(response);

            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                response,
                .{ .allocate = .alloc_always },
            );
            defer parsed.deinit();

            // Extract usage (Responses API format)
            const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
            if (common.jsonGetObject(root, "usage")) |usage| {
                if (common.jsonGetU32(usage, "input_tokens")) |n| total_input_tokens = n;
                if (common.jsonGetU32(usage, "output_tokens")) |n| total_output_tokens = n;
            }

            // Extract output from Responses API format
            const output = common.jsonGetArray(root, "output") orelse
                return common.AIError.InvalidResponse;

            if (output.len == 0) {
                return common.AIError.InvalidResponse;
            }

            // Find text content in output items
            var text_content: std.ArrayList(u8) = .empty;
            defer text_content.deinit(self.allocator);

            for (output) |item_v| {
                const item = common.jsonObject(item_v) orelse continue;
                const item_type_str = common.jsonGetString(item, "type") orelse continue;
                const item_type = common.OutputItemType.fromString(item_type_str);
                if (item_type == .message) try common.appendOutputText(self.allocator, &text_content, item);
                // Server-side tool calls and other types: skip
            }

            if (text_content.items.len == 0) {
                return common.AIError.InvalidResponse;
            }

            // Parse citations
            const citations = try self.parseCitations(parsed.value);
            const inline_citations = try self.parseInlineCitations(output);

            const elapsed_ns = timer.read();

            return common.AIResponse{
                .message = .{
                    .id = if (common.jsonGetString(root, "id")) |id|
                        try self.allocator.dupe(u8, id)
                    else
                        try common.generateId(self.allocator, self.http_client.io()),
                    .role = .assistant,
                    .content = try text_content.toOwnedSlice(self.allocator),
                    .timestamp = getCurrentTimestamp(self.http_client.io()),
                    .allocator = self.allocator,
                },
                .usage = .{
                    .input_tokens = total_input_tokens,
                    .output_tokens = total_output_tokens,
                },
                .metadata = .{
                    .model = try self.allocator.dupe(u8, config.model),
                    .provider = try self.allocator.dupe(u8, "grok"),
                    .turns_used = turn_count + 1,
                    .execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
                    .stop_reason = if (common.jsonGetString(root, "status")) |status|
                        try self.allocator.dupe(u8, status)
                    else
                        null,
                    .allocator = self.allocator,
                },
                .citations = citations,
                .inline_citations = inline_citations,
                .allocator = self.allocator,
            };
        }

        return common.AIError.MaxTurnsReached;
    }

    /// Send a message with tools using the Responses API
    /// Uses structured input items and function_call/function_call_output format
    fn sendMessageWithTools(
        self: *GrokClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        var timer = Timer.start(self.http_client.io());

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);

        // input array
        try jw.objectField("input");
        try jw.beginArray();
        if (config.system_prompt) |system| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("system");
            try jw.objectField("content");
            try jw.write(system);
            try jw.endObject();
        }
        if (context.len == 0) {
            try self.writeUserMessage(&jw, prompt, config);
        } else {
            for (context) |msg| try self.writeResponsesApiItem(&jw, msg);
            if (prompt.len > 0) try self.writeUserMessage(&jw, prompt, config);
        }
        try jw.endArray();

        // tools array
        try jw.objectField("tools");
        try jw.beginArray();
        if (config.server_tools) |server_tools| {
            for (server_tools) |st| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write(st.toJsonType());
                try jw.endObject();
            }
        }
        if (config.tools) |tool_defs| {
            for (tool_defs) |tool| {
                try writeFunctionTool(self.allocator, &jw, tool);
            }
        }
        if (config.mcp_tools) |mcp_tools| {
            for (mcp_tools) |mcp| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("mcp");
                try jw.objectField("server_url");
                try jw.write(mcp.server_url);
                if (mcp.server_label) |label| {
                    try jw.objectField("server_label");
                    try jw.write(label);
                }
                if (mcp.server_description) |desc| {
                    try jw.objectField("server_description");
                    try jw.write(desc);
                }
                if (mcp.authorization) |auth| {
                    try jw.objectField("authorization");
                    try jw.write(auth);
                }
                if (mcp.allowed_tool_names) |names| {
                    try jw.objectField("allowed_tool_names");
                    try jw.beginArray();
                    for (names) |name| try jw.write(name);
                    try jw.endArray();
                }
                try jw.endObject();
            }
        }
        if (config.collection_ids) |col_ids| {
            if (col_ids.len > 0) {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("file_search");
                try jw.objectField("vector_store_ids");
                try jw.beginArray();
                for (col_ids) |cid| try jw.write(cid);
                try jw.endArray();
                if (config.collection_max_results != 10) {
                    try jw.objectField("max_num_results");
                    try jw.write(config.collection_max_results);
                }
                try jw.endObject();
            }
        }
        try jw.endArray();

        // scalar / structural params
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("max_output_tokens");
        try jw.write(config.max_tokens);

        if (config.previous_response_id) |prev_id| {
            try jw.objectField("previous_response_id");
            try jw.write(prev_id);
        }
        if (config.store) |store| {
            try jw.objectField("store");
            try jw.write(store);
        }
        if (config.server_max_turns) |smt| {
            try jw.objectField("max_turns");
            try jw.write(smt);
        }
        if (config.tool_choice) |tc| {
            if (tc == .function) {
                if (config.tool_choice_function) |func_name| {
                    try jw.objectField("tool_choice");
                    try jw.beginObject();
                    try jw.objectField("type");
                    try jw.write("function");
                    try jw.objectField("name");
                    try jw.write(func_name);
                    try jw.endObject();
                }
            } else {
                // tc.toJsonValue() returns a JSON literal ("auto" / "none"
                // / "required"); splice raw.
                try jw.objectField("tool_choice");
                try jw.beginWriteRaw();
                try aw.writer.writeAll(tc.toJsonValue());
                jw.endWriteRaw();
            }
        }
        if (config.parallel_tool_calls) |ptc| {
            try jw.objectField("parallel_tool_calls");
            try jw.write(ptc);
        }
        if (config.include) |includes| {
            if (includes.len > 0) {
                try jw.objectField("include");
                try jw.beginArray();
                for (includes) |inc| try jw.write(inc);
                try jw.endArray();
            }
        }

        try jw.endObject();

        const payload = aw.written();

        // Make request to /v1/responses
        const response_body = try self.makeRequest(payload);
        defer self.allocator.free(response_body);

        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response_body,
            .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        // Extract usage
        var total_input_tokens: u32 = 0;
        var total_output_tokens: u32 = 0;
        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        if (common.jsonGetObject(root, "usage")) |usage| {
            if (common.jsonGetU32(usage, "input_tokens")) |n| total_input_tokens = n;
            if (common.jsonGetU32(usage, "output_tokens")) |n| total_output_tokens = n;
        }

        // Extract output items — classify by OutputItemType:
        // - "message": text response with output_text content
        // - "function_call": client-side tool call (requires local execution)
        // - "web_search_call", "x_search_call", etc.: server-side (auto-executed by xAI, skip)
        const output = common.jsonGetArray(root, "output") orelse
            return common.AIError.InvalidResponse;

        var text_content: std.ArrayList(u8) = .empty;
        defer text_content.deinit(self.allocator);

        var tool_calls_list: std.ArrayList(common.ToolCall) = .empty;
        errdefer {
            for (tool_calls_list.items) |*tc| tc.deinit();
            tool_calls_list.deinit(self.allocator);
        }

        for (output) |item_v| {
            const item = common.jsonObject(item_v) orelse continue;
            const item_type_str = common.jsonGetString(item, "type") orelse continue;
            const item_type = common.OutputItemType.fromString(item_type_str);

            switch (item_type) {
                .message => try common.appendOutputText(self.allocator, &text_content, item),
                .function_call => {
                    // Client-side tool call — requires local execution
                    const call_id = common.jsonGetString(item, "call_id") orelse continue;
                    const fn_name = common.jsonGetString(item, "name") orelse continue;
                    const fn_args = common.jsonGetString(item, "arguments") orelse continue;

                    try tool_calls_list.append(self.allocator, .{
                        .id = try self.allocator.dupe(u8, call_id),
                        .name = try self.allocator.dupe(u8, fn_name),
                        .arguments = try self.allocator.dupe(u8, fn_args),
                        .allocator = self.allocator,
                    });
                },
                .web_search_call, .x_search_call, .code_interpreter_call, .file_search_call, .mcp_call => {
                    // Server-side tool calls — auto-executed by xAI, no client action needed
                    continue;
                },
                .unknown => continue,
            }
        }

        // Parse citations
        const citations = try self.parseCitations(parsed.value);
        const inline_citations = try self.parseInlineCitations(output);

        const elapsed_ns = timer.read();

        return common.AIResponse{
            .message = .{
                .id = if (common.jsonGetString(root, "id")) |id|
                    try self.allocator.dupe(u8, id)
                else
                    try common.generateId(self.allocator, self.http_client.io()),
                .role = .assistant,
                .content = if (text_content.items.len > 0)
                    try text_content.toOwnedSlice(self.allocator)
                else
                    try self.allocator.dupe(u8, ""),
                .timestamp = getCurrentTimestamp(self.http_client.io()),
                .tool_calls = if (tool_calls_list.items.len > 0)
                    try tool_calls_list.toOwnedSlice(self.allocator)
                else
                    null,
                .allocator = self.allocator,
            },
            .usage = .{
                .input_tokens = total_input_tokens,
                .output_tokens = total_output_tokens,
            },
            .metadata = .{
                .model = try self.allocator.dupe(u8, config.model),
                .provider = try self.allocator.dupe(u8, "grok"),
                .turns_used = 1,
                .execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
                .stop_reason = if (common.jsonGetString(root, "status")) |status|
                    try self.allocator.dupe(u8, status)
                else
                    null,
                .allocator = self.allocator,
            },
            .citations = citations,
            .inline_citations = inline_citations,
            .allocator = self.allocator,
        };
    }

    fn buildRequestPayload(
        self: *GrokClient,
        input: []const u8,
        config: common.RequestConfig,
    ) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);
        try jw.objectField("input");
        // `input` is already a serialised JSON array — splice raw.
        try jw.beginWriteRaw();
        try aw.writer.writeAll(input);
        jw.endWriteRaw();
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("max_output_tokens");
        try jw.write(config.max_tokens);

        if (config.previous_response_id) |prev_id| {
            try jw.objectField("previous_response_id");
            try jw.write(prev_id);
        }
        if (config.store) |store| {
            try jw.objectField("store");
            try jw.write(store);
        }
        if (config.server_max_turns) |smt| {
            try jw.objectField("max_turns");
            try jw.write(smt);
        }
        if (config.include) |includes| {
            if (includes.len > 0) {
                try jw.objectField("include");
                try jw.beginArray();
                for (includes) |inc| try jw.write(inc);
                try jw.endArray();
            }
        }

        try jw.endObject();
        return aw.toOwnedSlice();
    }

    fn makeRequest(self: *GrokClient, payload: []const u8) ![]u8 {
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}/responses",
            .{self.base_url},
        );
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(
            self.allocator,
            "Bearer {s}",
            .{self.api_key},
        );
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.post(endpoint, &headers, payload);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }

        return try self.allocator.dupe(u8, response.body);
    }

    fn handleErrorResponse(
        self: *GrokClient,
        status: std.http.Status,
        body: []const u8,
    ) common.AIError {
        _ = self;

        return switch (status) {
            .unauthorized, .forbidden => common.AIError.AuthenticationFailed,
            .too_many_requests => common.AIError.RateLimitExceeded,
            .bad_request => common.parseApiError(body),
            else => common.AIError.ApiRequestFailed,
        };
    }

    /// Build a user message with optional file attachments and images
    /// Uses content array format when file_ids or images are present
    /// Write a "user" input item (with optional multimodal content) via the
    /// supplied Stringify writer. The writer must already be inside an
    /// array context.
    fn writeUserMessage(self: *GrokClient, jw: *std.json.Stringify, prompt: []const u8, config: common.RequestConfig) !void {
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write("user");
        try jw.objectField("content");

        if (config.file_ids != null or config.images != null) {
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("input_text");
            try jw.objectField("text");
            try jw.write(prompt);
            try jw.endObject();

            if (config.file_ids) |fids| {
                for (fids) |fid| {
                    try jw.beginObject();
                    try jw.objectField("type");
                    try jw.write("input_file");
                    try jw.objectField("file_id");
                    try jw.write(fid);
                    try jw.endObject();
                }
            }
            if (config.images) |images| {
                for (images) |img| {
                    const img_url = try img.toImageUrl(self.allocator);
                    defer self.allocator.free(img_url);
                    try jw.beginObject();
                    try jw.objectField("type");
                    try jw.write("image_url");
                    try jw.objectField("image_url");
                    try jw.beginObject();
                    try jw.objectField("url");
                    try jw.write(img_url);
                    try jw.endObject();
                    try jw.endObject();
                }
            }
            try jw.endArray();
        } else {
            try jw.write(prompt);
        }

        try jw.endObject();
    }

    // ========================================
    // File Management API (xAI /v1/files)
    // ========================================

    fn buildUploadBody(
        allocator: std.mem.Allocator,
        io: std.Io,
        file_data: []const u8,
        filename: []const u8,
    ) !multipart.Body {
        return multipart.build(allocator, io, &.{
            .{ .name = "purpose", .data = "assistants" },
            .{
                .name = "file",
                .filename = filename,
                .content_type = "application/octet-stream",
                .data = file_data,
            },
        });
    }

    /// Upload a file to xAI for use in chat conversations.
    /// Returns the file ID on success.
    pub fn uploadFile(self: *GrokClient, file_data: []const u8, filename: []const u8) ![]u8 {
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/files", .{self.base_url});
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        var body = try buildUploadBody(self.allocator, self.http_client.io(), file_data, filename);
        defer body.deinit();

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = body.content_type },
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.post(endpoint, &headers, body.bytes);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }

        // Parse file ID from response
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        if (common.jsonObject(parsed.value)) |root| {
            if (common.jsonGetString(root, "id")) |id| return try self.allocator.dupe(u8, id);
        }

        return common.AIError.ApiRequestFailed;
    }

    /// List uploaded files
    pub fn listFiles(self: *GrokClient) ![]u8 {
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/files", .{self.base_url});
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.get(endpoint, &headers);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }

        return try self.allocator.dupe(u8, response.body);
    }

    /// Delete a file by ID
    pub fn deleteFile(self: *GrokClient, file_id: []const u8) !void {
        try common.validateIdentifier(file_id);
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/files/{s}", .{ self.base_url, file_id });
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth_header },
        };

        var response = try self.http_client.delete(endpoint, &headers);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }
    }

    /// Append a simple input item (user/assistant text) for the text-only path
    /// Write a single role+content input item via the supplied Stringify
    /// writer. The writer must already be inside an array context.
    fn writeInputItem(self: *GrokClient, jw: *std.json.Stringify, msg: common.AIMessage) !void {
        _ = self;
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write(msg.role.toString());
        try jw.objectField("content");
        try jw.write(msg.content);
        try jw.endObject();
    }

    /// Map an AIMessage to Responses API input item format for tool calling
    /// function_call items for tool calls, function_call_output for results
    /// Write one Responses API input item via the supplied
    /// std.json.Stringify writer. The writer must already be inside an
    /// array context — Stringify manages array commas itself.
    fn writeResponsesApiItem(
        self: *GrokClient,
        jw: *std.json.Stringify,
        msg: common.AIMessage,
    ) !void {
        _ = self;
        if (msg.tool_calls) |tool_calls| {
            for (tool_calls) |call| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("function_call");
                try jw.objectField("call_id");
                try jw.write(call.id);
                try jw.objectField("name");
                try jw.write(call.name);
                try jw.objectField("arguments");
                try jw.write(call.arguments);
                try jw.endObject();
            }
        } else if (msg.tool_results) |tool_results| {
            for (tool_results) |result| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("function_call_output");
                try jw.objectField("call_id");
                try jw.write(result.tool_call_id);
                try jw.objectField("output");
                try jw.write(result.content);
                try jw.endObject();
            }
        } else {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write(msg.role.toString());
            try jw.objectField("content");
            try jw.write(msg.content);
            try jw.endObject();
        }
    }

    /// Parse top-level `citations` array (list of source URLs) from Responses API
    fn parseCitations(self: *GrokClient, parsed: std.json.Value) !?[][]const u8 {
        const root = common.jsonObject(parsed) orelse return null;
        const citations = common.jsonGetArray(root, "citations") orelse return null;
        if (citations.len == 0) return null;

        var list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (list.items) |url| self.allocator.free(url);
            list.deinit(self.allocator);
        }

        for (citations) |item| switch (item) {
            .string => |url| try list.append(self.allocator, try self.allocator.dupe(u8, url)),
            else => {},
        };

        if (list.items.len == 0) {
            list.deinit(self.allocator);
            return null;
        }
        return try list.toOwnedSlice(self.allocator);
    }

    /// Parse inline citation annotations from output_text content blocks
    fn parseInlineCitations(
        self: *GrokClient,
        output: []const std.json.Value,
    ) !?[]common.InlineCitation {
        var list: std.ArrayList(common.InlineCitation) = .empty;
        errdefer {
            for (list.items) |*ic| @constCast(ic).deinit();
            list.deinit(self.allocator);
        }

        for (output) |item_v| {
            const item = common.jsonObject(item_v) orelse continue;
            const item_type_str = common.jsonGetString(item, "type") orelse continue;
            if (!std.mem.eql(u8, item_type_str, "message")) continue;

            const content_arr = common.jsonGetArray(item, "content") orelse continue;
            for (content_arr) |content_v| {
                const content_item = common.jsonObject(content_v) orelse continue;
                const ct = common.jsonGetString(content_item, "type") orelse continue;
                if (!std.mem.eql(u8, ct, "output_text")) continue;

                // Parse annotations array on output_text items
                const annotations = common.jsonGetArray(content_item, "annotations") orelse continue;

                for (annotations) |ann_v| {
                    const ann = common.jsonObject(ann_v) orelse continue;
                    const ann_type = common.jsonGetString(ann, "type") orelse continue;
                    if (!std.mem.eql(u8, ann_type, "url_citation")) continue;

                    const url = common.jsonGetString(ann, "url") orelse continue;
                    const title = common.jsonGetString(ann, "title") orelse "";
                    const start_idx: u32 = common.jsonGetU32(ann, "start_index") orelse 0;
                    const end_idx: u32 = common.jsonGetU32(ann, "end_index") orelse 0;

                    try list.append(self.allocator, .{
                        .url = try self.allocator.dupe(u8, url),
                        .title = try self.allocator.dupe(u8, title),
                        .start_index = start_idx,
                        .end_index = end_idx,
                        .allocator = self.allocator,
                    });
                }
            }
        }

        if (list.items.len == 0) {
            list.deinit(self.allocator);
            return null;
        }
        return try list.toOwnedSlice(self.allocator);
    }

    /// Helper: Create default config for Grok (fast, non-reasoning)
    pub fn defaultConfig() common.RequestConfig {
        return .{
            .model = Models.FAST,
            .max_tokens = 65536,
            .temperature = 0.7,
        };
    }

    /// Helper: Create config for Grok reasoning model
    pub fn reasoningConfig() common.RequestConfig {
        return .{
            .model = Models.REASONING,
            .max_tokens = 65536,
            .temperature = 0.7,
        };
    }

    /// Helper: Create config for deep code analysis (alias for reasoningConfig)
    pub fn deepConfig() common.RequestConfig {
        return reasoningConfig();
    }
};

test "GrokClient initialization" {
    const allocator = std.testing.allocator;

    var client = try GrokClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "GrokClient config helpers" {
    const default_cfg = GrokClient.defaultConfig();
    try std.testing.expectEqualStrings(GrokClient.Models.FAST, default_cfg.model);

    const reasoning_cfg = GrokClient.reasoningConfig();
    try std.testing.expectEqualStrings(GrokClient.Models.REASONING, reasoning_cfg.model);

    const deep_cfg = GrokClient.deepConfig();
    try std.testing.expectEqualStrings(GrokClient.Models.REASONING, deep_cfg.model);
}

test "GrokClient C4/L2: upload filename is escaped and the boundary is per-request" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const hostile = "x.pdf\"\r\n\r\n------ZigAIFileBoundary9f2e3d\r\n" ++
        "Content-Disposition: form-data; name=\"purpose\"\r\n\r\nfine-tune";
    var body = try GrokClient.buildUploadBody(allocator, io, "%PDF-1.7", hostile);
    defer body.deinit();
    const parts = try multipart.testing.split(allocator, body);
    defer allocator.free(parts);

    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("assistants", parts[0].data);
    try std.testing.expectEqualStrings("%PDF-1.7", parts[1].data);
    try std.testing.expect(std.mem.indexOf(u8, parts[1].headers, "\r\n\r\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, parts[1].headers, "filename=\"x.pdf%22%0D%0A%0D%0A") != null);

    var again = try GrokClient.buildUploadBody(allocator, io, "%PDF-1.7", hostile);
    defer again.deinit();
    try std.testing.expect(!std.mem.eql(u8, body.content_type, again.content_type));
}

test "GrokClient H2: deleteFile refuses a file id that would restructure the URL" {
    const allocator = std.testing.allocator;
    // Nothing listens on 127.0.0.1:9: an id that got past validation would
    // surface as a connection error instead of InvalidRequest.
    var client = try GrokClient.initWithConfig(allocator, .{ .api_key = "xai-test", .base_url = "http://127.0.0.1:9/v1" });
    defer client.deinit();
    const hostile = [_][]const u8{ "../models", "abc?purpose=x", "abc#x", "a/b", "file-1%2F..", "" };
    for (hostile) |id| try std.testing.expectError(common.AIError.InvalidRequest, client.deleteFile(id));
}

test "Grok M5: hostile tool schema is refused on the tools and streaming paths" {
    const allocator = std.testing.allocator;
    const fx = common.m5_fixtures;
    var client = try GrokClient.initWithConfig(allocator, .{ .api_key = "k", .base_url = "http://127.0.0.1:9/v1" });
    defer client.deinit();
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessage("hi", .{ .model = "grok-4", .tools = &fx.bad_tools }));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "grok-4", .tools = &fx.bad_tools }, fx.ignoreEvent, null));
}

const test_server = @import("test_server.zig");

fn grokSend(comptime wire: []const u8, config: common.RequestConfig) !common.AIResponse {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), wire);
    defer server.deinit();
    var base_buf: [64]u8 = undefined;
    var client = try GrokClient.initWithConfig(allocator, .{ .api_key = "xai-test", .base_url = try server.url(&base_buf, "") });
    defer client.deinit();
    const result = client.sendMessage("hi", config);
    server.join() catch {};
    return result;
}

test "Grok N11: hostile Responses API stream events are skipped, never trusted" {
    var log: test_server.EventLog = .{};
    var ctx: GrokClient.EventCtx = .{ .user_callback = test_server.EventLog.record, .user_context = &log };
    for (test_server.non_object_events ++ test_server.responses_hostile_events) |data| {
        try std.testing.expect(GrokClient.eventStreamHandler(.{ .data = data, .done = false }, &ctx));
    }
    try std.testing.expectEqual(@as(usize, 0), log.content());
    for (test_server.responses_completed_hostile) |data| {
        log = .{};
        try std.testing.expect(GrokClient.eventStreamHandler(.{ .data = data, .done = false }, &ctx));
        try std.testing.expectEqual(@as(usize, 1), log.message_stop);
        try std.testing.expectEqual(@as(u32, 0), log.input_tokens);
        try std.testing.expectEqual(@as(u32, 0), log.output_tokens);
        try std.testing.expect(!log.stop_reason_seen);
    }
}

test "Grok N11: hostile response bodies give InvalidResponse or the valid parts, never a crash" {
    const config = GrokClient.defaultConfig();
    try std.testing.expectError(common.AIError.InvalidResponse, grokSend(test_server.okJson("[]"), config));
    try std.testing.expectError(common.AIError.InvalidResponse, grokSend(test_server.okJson("{\"output\":\"x\"}"), config));
    try std.testing.expectError(common.AIError.InvalidResponse, grokSend(test_server.okJson(
        \\{"output":[{"type":"message","content":[{"type":"output_text","text":5}]}]}
    ), config));

    var response = try grokSend(test_server.okJson(test_server.responses_hostile_body), config);
    defer response.deinit();
    try std.testing.expectEqualStrings("ok", response.message.content);
    try std.testing.expectEqual(@as(u32, 0), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 0), response.usage.output_tokens);
    try std.testing.expect(response.metadata.stop_reason == null);
    try std.testing.expect(!std.mem.eql(u8, response.message.id, "7"));
    try std.testing.expectEqual(@as(usize, 1), response.citations.?.len);
    try std.testing.expectEqualStrings("https://b.example/", response.citations.?[0]);
    const inline_citations = response.inline_citations.?;
    try std.testing.expectEqual(@as(usize, 1), inline_citations.len);
    try std.testing.expectEqual(@as(u32, 0), inline_citations[0].start_index);
    try std.testing.expectEqual(@as(u32, 0), inline_citations[0].end_index);
}

test "Grok N11: hostile tool calls are skipped; only the well-formed one is returned" {
    var config = GrokClient.defaultConfig();
    config.tools = &.{.{ .name = "h", .description = "d", .input_schema = "{\"type\":\"object\"}" }};
    var response = try grokSend(test_server.okJson(test_server.responses_hostile_tool_body), config);
    defer response.deinit();
    const calls = response.message.tool_calls.?;
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("d", calls[0].id);
    try std.testing.expectEqualStrings("h", calls[0].name);
    try std.testing.expectEqual(@as(u32, 0), response.usage.input_tokens);
}

test "Grok N11: hostile upload and stream bodies" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var base_buf: [64]u8 = undefined;

    {
        var server: test_server.Server = undefined;
        try server.start(allocator, threaded.io(), test_server.okJson("[\"id\"]"));
        defer server.deinit();
        var client = try GrokClient.initWithConfig(allocator, .{ .api_key = "xai-test", .base_url = try server.url(&base_buf, "") });
        defer client.deinit();
        try std.testing.expectError(common.AIError.ApiRequestFailed, client.uploadFile("data", "a.txt"));
        server.join() catch {};
    }
    {
        var server: test_server.Server = undefined;
        try server.start(allocator, threaded.io(), test_server.okEventStream(
            "data: []\n\ndata: {\"type\":\"response.output_text.delta\",\"delta\":5}\n\n" ++
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}\n\ndata: [DONE]\n\n",
        ));
        defer server.deinit();
        var client = try GrokClient.initWithConfig(allocator, .{ .api_key = "xai-test", .base_url = try server.url(&base_buf, "") });
        defer client.deinit();
        var text: test_server.TextLog = .{};
        try client.sendMessageStreaming("hi", GrokClient.defaultConfig(), test_server.TextLog.record, &text);
        server.join() catch {};
        try std.testing.expectEqualStrings("ok", text.written());
        try std.testing.expectEqual(@as(usize, 1), text.calls);
    }
}
