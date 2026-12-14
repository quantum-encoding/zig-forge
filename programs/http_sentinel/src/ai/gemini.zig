// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Google Gemini AI client
//! Direct access to Gemini API using API key authentication
//!
//! API Documentation: https://ai.google.dev/docs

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
const http_client_mod = @import("../http_client.zig");
const HttpClient = http_client_mod.HttpClient;
const common = @import("common.zig");

/// One `functionDeclarations` entry. `input_schema` is caller JSON text,
/// re-emitted as an object (findings.md M5).
fn writeFunctionDeclaration(allocator: std.mem.Allocator, jw: *std.json.Stringify, tool: common.ToolDefinition) !void {
    try jw.beginObject();
    try jw.objectField("name");
    try jw.write(tool.name);
    try jw.objectField("description");
    try jw.write(tool.description);
    try jw.objectField("parameters");
    try common.writeJsonObject(allocator, jw, tool.input_schema);
    try jw.endObject();
}

pub const GeminiClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    base_url: []const u8,
    allocator: std.mem.Allocator,

    pub const DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta";
    const MAX_TURNS = 100;

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// Available Gemini models
    pub const Models = struct {
        pub const PRO_2_5 = "gemini-2.5-pro";
        pub const FLASH_2_5 = "gemini-2.5-flash";
        pub const FLASH_LITE_2_5 = "gemini-2.5-flash-lite";
    };

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !GeminiClient {
        return initWithConfig(allocator, .{ .api_key = api_key });
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !GeminiClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = config.api_key,
            .base_url = config.base_url,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *GeminiClient) void {
        self.http_client.deinit();
    }

    /// Build the standard `[Content-Type, x-goog-api-key]` header pair
    /// used by every Gemini REST endpoint. The api_key never enters
    /// the URL — query-string keys leak to:
    ///   * any forward / reverse proxy logging request lines
    ///   * the TLS SNI / Host record on every probe
    ///   * `std.debug.print` of `endpoint` strings
    ///   * server-side access logs that don't strip query strings
    /// `x-goog-api-key` is documented by Google as the supported header
    /// for the generativelanguage / Vertex public surface.
    inline fn jsonAuthHeaders(self: *const GeminiClient) [2]std.http.Header {
        return .{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };
    }

    /// Send a single message
    pub fn sendMessage(
        self: *GeminiClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.sendMessageWithContext(prompt, &[_]common.AIMessage{}, config);
    }

    /// Send a streaming message — calls callback for each text chunk
    pub fn sendMessageStreaming(
        self: *GeminiClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        context: ?*anyopaque,
    ) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("contents");
        try jw.beginArray();
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write("user");
        try jw.objectField("parts");
        try jw.beginArray();
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(prompt);
        try jw.endObject();
        try jw.endArray();
        try jw.endObject();
        try jw.endArray();

        if (config.system_prompt) |system| {
            try jw.objectField("systemInstruction");
            try jw.beginObject();
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(system);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }

        try jw.objectField("generationConfig");
        try jw.beginObject();
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("maxOutputTokens");
        try jw.write(config.max_tokens);
        try jw.endObject();

        try jw.endObject();

        // Streaming endpoint: streamGenerateContent with alt=sse.
        // Model is caller-controlled and lands in the URL path — validate
        // before interpolation (see common.validateModelName).
        try common.validateModelName(config.model);
        const endpoint = try std.fmt.allocPrint(self.allocator,
            "{s}/models/{s}:streamGenerateContent?alt=sse",
            .{ self.base_url, config.model },
        );
        defer self.allocator.free(endpoint);

        const headers = self.jsonAuthHeaders();

        var stream = try self.http_client.postStreaming(endpoint, &headers, aw.written());
        defer stream.deinit();

        if (@intFromEnum(stream.status) >= 400) {
            self.http_client.captureError(stream.body);
            return common.AIError.ApiRequestFailed;
        }

        // Parse SSE events — Gemini format:
        // data: {"candidates":[{"content":{"parts":[{"text":"..."}]}}]}
        while (stream.next()) |event| {
            if (event.done) break;

            const parsed = std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                event.data,
                .{},
            ) catch continue;
            defer parsed.deinit();

            const candidate = firstCandidate(parsed.value) orelse continue;
            for (candidateParts(candidate)) |part_v| {
                const part = common.jsonObject(part_v) orelse continue;
                const text = common.jsonGetString(part, "text") orelse continue;
                if (!callback(text, context)) return;
            }
        }
    }

    /// Send a streaming message with full conversation history.
    /// Builds a `contents` array (Gemini's canonical multi-turn shape) and points at
    /// `:streamGenerateContent?alt=sse` so deltas arrive as SSE.
    pub fn sendMessageStreamingWithContext(
        self: *GeminiClient,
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
        try jw.objectField("contents");
        try jw.beginArray();
        for (history) |msg| try self.writeMessage(&jw, msg);
        if (prompt.len > 0) {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("user");
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(prompt);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        if (config.system_prompt) |system| {
            try jw.objectField("systemInstruction");
            try jw.beginObject();
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(system);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }

        try jw.objectField("generationConfig");
        try jw.beginObject();
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("maxOutputTokens");
        try jw.write(config.max_tokens);
        try jw.endObject();
        try jw.endObject();

        try common.validateModelName(config.model);
        const endpoint = try std.fmt.allocPrint(self.allocator,
            "{s}/models/{s}:streamGenerateContent?alt=sse",
            .{ self.base_url, config.model },
        );
        defer self.allocator.free(endpoint);

        const headers = self.jsonAuthHeaders();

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

            const candidate = firstCandidate(parsed.value) orelse continue;
            for (candidateParts(candidate)) |part_v| {
                const part = common.jsonObject(part_v) orelse continue;
                const text = common.jsonGetString(part, "text") orelse continue;
                if (!callback(text, cb_context)) return;
            }
        }
    }

    /// Tool-aware streaming SSE handler for Gemini.
    /// Each event delivers `candidates[].content.parts[]` plus an optional
    /// `finishReason`. Text parts emit text_delta (always at index 0). Each
    /// functionCall part gets a fresh content-block index, with the args
    /// re-serialized and emitted as one tool_input_delta + block_stop.
    /// `finishReason` (or last event) → message_stop.
    const EventCtx = struct {
        gpa: std.mem.Allocator,
        user_callback: common.StreamEventCallback,
        user_context: ?*anyopaque,
        next_tool_index: u32 = 1,
    };

    fn eventStreamHandler(event: HttpClient.SseEvent, raw_ctx: ?*anyopaque) bool {
        const ctx: *EventCtx = @alignCast(@ptrCast(raw_ctx orelse return false));
        if (event.done) return false;

        var arena_buf: [16 * 1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
        const a = fba.allocator();

        const parsed = std.json.parseFromSlice(std.json.Value, a, event.data, .{}) catch return true;
        defer parsed.deinit();

        const candidate = firstCandidate(parsed.value) orelse return true;
        for (candidateParts(candidate)) |part_v| {
            const part = common.jsonObject(part_v) orelse continue;
            if (part.get("text")) |t| {
                if (t == .string) {
                    if (!ctx.user_callback(.{ .text_delta = .{
                        .index = 0,
                        .text = t.string,
                    } }, ctx.user_context)) return false;
                }
            } else if (common.jsonGetObject(part, "functionCall")) |fc| {
                const name = common.jsonGetString(fc, "name") orelse continue;
                const args_v = fc.get("args") orelse continue;

                const idx = ctx.next_tool_index;
                ctx.next_tool_index += 1;

                // Synthesize a stable id — Gemini doesn't return one.
                const synth_id = std.fmt.allocPrint(ctx.gpa, "gem-{d}", .{idx}) catch continue;
                defer ctx.gpa.free(synth_id);

                if (!ctx.user_callback(.{ .tool_use_start = .{
                    .index = idx,
                    .id = synth_id,
                    .name = name,
                } }, ctx.user_context)) return false;

                // Serialize args back to a JSON string for the agent loop.
                var args_buf: std.Io.Writer.Allocating = .init(ctx.gpa);
                defer args_buf.deinit();
                var stringify: std.json.Stringify = .{
                    .writer = &args_buf.writer,
                    .options = .{},
                };
                stringify.write(args_v) catch continue;

                if (!ctx.user_callback(.{ .tool_input_delta = .{
                    .index = idx,
                    .partial_json = args_buf.written(),
                } }, ctx.user_context)) return false;

                if (!ctx.user_callback(.{ .block_stop = .{ .index = idx } }, ctx.user_context)) return false;
            }
        }

        if (common.jsonGetString(candidate, "finishReason")) |fr| {
            var in_t: u32 = 0;
            var out_t: u32 = 0;
            if (common.jsonObject(parsed.value)) |root| if (common.jsonGetObject(root, "usageMetadata")) |um| {
                in_t = common.jsonGetU32(um, "promptTokenCount") orelse 0;
                out_t = common.jsonGetU32(um, "candidatesTokenCount") orelse 0;
            };
            _ = ctx.user_callback(.{ .message_stop = .{
                .stop_reason = fr,
                .input_tokens = in_t,
                .output_tokens = out_t,
            } }, ctx.user_context);
        }

        return true;
    }

    /// Tool-aware streaming with full conversation history.
    /// Mirrors the Anthropic / OpenAI / Grok paths: emits structured events
    /// through a `StreamEventCallback` so callers can drive an agent loop.
    pub fn sendMessageStreamingWithEvents(
        self: *GeminiClient,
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
        try jw.objectField("contents");
        try jw.beginArray();
        for (history) |msg| try self.writeMessage(&jw, msg);
        if (prompt.len > 0) {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("user");
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(prompt);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endArray();

        if (config.system_prompt) |system| {
            try jw.objectField("systemInstruction");
            try jw.beginObject();
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(system);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }

        if (config.tools) |tool_defs| {
            try jw.objectField("tools");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("functionDeclarations");
            try jw.beginArray();
            for (tool_defs) |tool| {
                try writeFunctionDeclaration(self.allocator, &jw, tool);
            }
            try jw.endArray();
            try jw.endObject();
            try jw.endArray();
        }

        try jw.objectField("generationConfig");
        try jw.beginObject();
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("maxOutputTokens");
        try jw.write(config.max_tokens);
        try jw.endObject();
        try jw.endObject();

        try common.validateModelName(config.model);
        const endpoint = try std.fmt.allocPrint(self.allocator,
            "{s}/models/{s}:streamGenerateContent?alt=sse",
            .{ self.base_url, config.model },
        );
        defer self.allocator.free(endpoint);

        const headers = self.jsonAuthHeaders();

        var ev_ctx = EventCtx{
            .gpa = self.allocator,
            .user_callback = callback,
            .user_context = cb_context,
        };

        const status = try self.http_client.postSseStream(
            endpoint,
            &headers,
            aw.written(),
            eventStreamHandler,
            &ev_ctx,
        );

        if (@intFromEnum(status) >= 400) {
            return common.AIError.ApiRequestFailed;
        }
    }

    /// Send a message with conversation context
    pub fn sendMessageWithContext(
        self: *GeminiClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        var timer = Timer.start(self.http_client.io());

        // Build contents array (Gemini format) via std.json.Stringify.
        var contents_aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer contents_aw.deinit();
        var contents_jw: std.json.Stringify = .{ .writer = &contents_aw.writer, .options = .{} };

        try contents_jw.beginArray();
        for (context) |msg| try self.writeMessage(&contents_jw, msg);

        try contents_jw.beginObject();
        try contents_jw.objectField("role");
        try contents_jw.write("user");
        try contents_jw.objectField("parts");
        try contents_jw.beginArray();
        try contents_jw.beginObject();
        try contents_jw.objectField("text");
        try contents_jw.write(prompt);
        try contents_jw.endObject();
        if (config.images) |images| {
            for (images) |img| {
                try contents_jw.beginObject();
                if (img.isUrl()) {
                    try contents_jw.objectField("file_data");
                    try contents_jw.beginObject();
                    try contents_jw.objectField("file_uri");
                    try contents_jw.write(img.url.?);
                    try contents_jw.objectField("mime_type");
                    try contents_jw.write(img.media_type);
                    try contents_jw.endObject();
                } else {
                    try contents_jw.objectField("inline_data");
                    try contents_jw.beginObject();
                    try contents_jw.objectField("mime_type");
                    try contents_jw.write(img.media_type);
                    try contents_jw.objectField("data");
                    try contents_jw.write(img.data);
                    try contents_jw.endObject();
                }
                try contents_jw.endObject();
            }
        }
        try contents_jw.endArray();
        try contents_jw.endObject();
        try contents_jw.endArray();

        const contents_json = contents_aw.written();

        var turn_count: u32 = 0;

        // Agentic loop
        while (turn_count < config.max_turns) : (turn_count += 1) {
            const payload = try self.buildRequestPayload(contents_json, config);
            defer self.allocator.free(payload);

            const response = try self.makeRequest(config.model, payload);
            defer self.allocator.free(response);

            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                response,
                .{ .allocate = .alloc_always },
            );
            defer parsed.deinit();

            const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;

            // usageMetadata reports the prompt and candidate counts
            // separately (same reading as the streaming path).
            var input_tokens: u32 = 0;
            var output_tokens: u32 = 0;
            if (common.jsonGetObject(root, "usageMetadata")) |usage| {
                const prompt_tokens = common.jsonGetU32(usage, "promptTokenCount");
                const candidate_tokens = common.jsonGetU32(usage, "candidatesTokenCount");
                if (prompt_tokens != null or candidate_tokens != null) {
                    input_tokens = prompt_tokens orelse 0;
                    output_tokens = candidate_tokens orelse 0;
                } else if (common.jsonGetU32(usage, "totalTokenCount")) |total| {
                    output_tokens = total;
                }
            }

            const candidates = common.jsonGetArray(root, "candidates") orelse
                return common.AIError.InvalidResponse;
            if (candidates.len == 0) return common.AIError.InvalidResponse;
            const candidate = common.jsonObject(candidates[0]) orelse
                return common.AIError.InvalidResponse;
            const content = common.jsonGetObject(candidate, "content") orelse
                return common.AIError.InvalidResponse;
            const parts = common.jsonGetArray(content, "parts") orelse
                return common.AIError.InvalidResponse;

            var text_content: std.ArrayList(u8) = .empty;
            defer text_content.deinit(self.allocator);

            var tool_calls_list: std.ArrayList(common.ToolCall) = .empty;
            defer {
                for (tool_calls_list.items) |*tc| tc.deinit();
                tool_calls_list.deinit(self.allocator);
            }

            for (parts) |part_value| {
                const part = common.jsonObject(part_value) orelse continue;
                if (common.jsonGetString(part, "text")) |text| {
                    if (text_content.items.len > 0) {
                        try text_content.appendSlice(self.allocator, "\n");
                    }
                    try text_content.appendSlice(self.allocator, text);
                } else if (common.jsonGetObject(part, "functionCall")) |fc| {
                    const fn_name = common.jsonGetString(fc, "name") orelse continue;
                    const fn_args = fc.get("args") orelse continue;

                    var args_writer: std.Io.Writer.Allocating = .init(self.allocator);
                    defer args_writer.deinit();
                    var args_stream: std.json.Stringify = .{
                        .writer = &args_writer.writer,
                        .options = .{},
                    };
                    try args_stream.write(fn_args);

                    // Gemini doesn't provide tool call IDs, generate one
                    const call_id = try common.generateId(self.allocator, self.http_client.io());
                    errdefer self.allocator.free(call_id);
                    const name_copy = try self.allocator.dupe(u8, fn_name);
                    errdefer self.allocator.free(name_copy);
                    const args_copy = try self.allocator.dupe(u8, args_writer.written());
                    errdefer self.allocator.free(args_copy);
                    try tool_calls_list.append(self.allocator, .{
                        .id = call_id,
                        .name = name_copy,
                        .arguments = args_copy,
                        .allocator = self.allocator,
                    });
                }
            }

            const stop_reason_str = if (tool_calls_list.items.len > 0)
                try self.allocator.dupe(u8, "tool_use")
            else if (common.jsonGetString(candidate, "finishReason")) |reason|
                try self.allocator.dupe(u8, reason)
            else
                null;
            errdefer if (stop_reason_str) |sr| self.allocator.free(sr);

            const elapsed_ns = timer.read();

            const id_owned = try common.generateId(self.allocator, self.http_client.io());
            errdefer self.allocator.free(id_owned);
            const content_owned = try text_content.toOwnedSlice(self.allocator);
            errdefer self.allocator.free(content_owned);
            const model_owned = try self.allocator.dupe(u8, config.model);
            errdefer self.allocator.free(model_owned);
            const provider_owned = try self.allocator.dupe(u8, "gemini");
            errdefer self.allocator.free(provider_owned);
            const calls_owned: ?[]common.ToolCall = if (tool_calls_list.items.len > 0)
                try tool_calls_list.toOwnedSlice(self.allocator)
            else
                null;

            return common.AIResponse{
                .message = .{
                    .id = id_owned,
                    .role = .assistant,
                    .content = content_owned,
                    .timestamp = getCurrentTimestamp(self.http_client.io()),
                    .tool_calls = calls_owned,
                    .allocator = self.allocator,
                },
                .usage = .{
                    .input_tokens = input_tokens,
                    .output_tokens = output_tokens,
                },
                .metadata = .{
                    .model = model_owned,
                    .provider = provider_owned,
                    .turns_used = turn_count + 1,
                    .execution_time_ms = @intCast(elapsed_ns / std.time.ns_per_ms),
                    .stop_reason = stop_reason_str,
                    .allocator = self.allocator,
                },
            };
        }

        return common.AIError.MaxTurnsReached;
    }

    fn buildRequestPayload(
        self: *GeminiClient,
        contents: []const u8,
        config: common.RequestConfig,
    ) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();

        // `contents` is already a serialised JSON array — splice raw.
        try jw.objectField("contents");
        try jw.beginWriteRaw();
        try aw.writer.writeAll(contents);
        jw.endWriteRaw();

        if (config.system_prompt) |system| {
            try jw.objectField("systemInstruction");
            try jw.beginObject();
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(system);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }

        // tools[]: functionDeclarations container + server-side tool blobs.
        const has_functions = config.tools != null;
        var has_gemini_tools = false;
        if (config.server_tools) |st| {
            for (st) |tool| {
                if (tool.isGeminiTool()) {
                    has_gemini_tools = true;
                    break;
                }
            }
        }
        if (has_functions or has_gemini_tools) {
            try jw.objectField("tools");
            try jw.beginArray();
            if (config.tools) |tool_defs| {
                try jw.beginObject();
                try jw.objectField("functionDeclarations");
                try jw.beginArray();
                for (tool_defs) |tool| {
                    try writeFunctionDeclaration(self.allocator, &jw, tool);
                }
                try jw.endArray();
                try jw.endObject();
            }
            if (config.server_tools) |st| {
                for (st) |tool| {
                    if (tool.toGeminiToolJson()) |json| {
                        try jw.beginWriteRaw();
                        try aw.writer.writeAll(json);
                        jw.endWriteRaw();
                    }
                }
            }
            try jw.endArray();
        }

        // toolConfig: functionCallingConfig + retrievalConfig
        const has_fc_config = config.tool_choice != null;
        const has_retrieval_config = config.maps_latitude != null and config.maps_longitude != null;
        if (has_fc_config or has_retrieval_config) {
            try jw.objectField("toolConfig");
            try jw.beginObject();
            if (config.tool_choice) |tc| {
                try jw.objectField("functionCallingConfig");
                try jw.beginObject();
                try jw.objectField("mode");
                try jw.write(tc.toGeminiMode());

                const fn_names = config.allowed_function_names;
                const single_fn = if (tc == .function) config.tool_choice_function else null;
                if (fn_names != null or single_fn != null) {
                    try jw.objectField("allowedFunctionNames");
                    try jw.beginArray();
                    if (fn_names) |names| {
                        for (names) |name| try jw.write(name);
                    } else if (single_fn) |name| {
                        try jw.write(name);
                    }
                    try jw.endArray();
                }
                try jw.endObject();
            }
            if (has_retrieval_config) {
                try jw.objectField("retrievalConfig");
                try jw.beginObject();
                try jw.objectField("latLng");
                try jw.beginObject();
                try jw.objectField("latitude");
                try jw.write(config.maps_latitude.?);
                try jw.objectField("longitude");
                try jw.write(config.maps_longitude.?);
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endObject();
        }

        try jw.objectField("generationConfig");
        try jw.beginObject();
        try jw.objectField("temperature");
        try jw.write(config.temperature);
        try jw.objectField("maxOutputTokens");
        try jw.write(config.max_tokens);
        try jw.objectField("topP");
        try jw.write(config.top_p);
        if (config.media_resolution) |mr| {
            try jw.objectField("mediaResolution");
            try jw.write(mr.toApiString());
        }
        try jw.endObject();

        try jw.endObject();

        return aw.toOwnedSlice();
    }

    fn makeRequest(self: *GeminiClient, model: []const u8, payload: []const u8) ![]u8 {
        try common.validateModelName(model);
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}/models/{s}:generateContent",
            .{ self.base_url, model },
        );
        defer self.allocator.free(endpoint);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.post(endpoint, &headers, payload);
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }

        return try self.allocator.dupe(u8, response.body);
    }

    fn handleErrorResponse(
        self: *GeminiClient,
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

    /// Write one Gemini Content object (role + parts[]) via the supplied
    /// Stringify writer. The writer must already be inside an array
    /// context.
    fn writeMessage(
        self: *GeminiClient,
        jw: *std.json.Stringify,
        msg: common.AIMessage,
    ) !void {
        if (msg.tool_calls) |tool_calls| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("model");
            try jw.objectField("parts");
            try jw.beginArray();
            if (msg.content.len > 0) {
                try jw.beginObject();
                try jw.objectField("text");
                try jw.write(msg.content);
                try jw.endObject();
            }
            for (tool_calls) |call| {
                try jw.beginObject();
                try jw.objectField("functionCall");
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(call.name);
                try jw.objectField("args");
                try common.writeJsonObject(self.allocator, jw, call.arguments);
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
        } else if (msg.tool_results) |tool_results| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("user");
            try jw.objectField("parts");
            try jw.beginArray();
            for (tool_results) |result| {
                const name = result.tool_name orelse result.tool_call_id;
                try jw.beginObject();
                try jw.objectField("functionResponse");
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(name);
                try jw.objectField("response");
                try jw.beginObject();
                try jw.objectField("content");
                try jw.write(result.content);
                try jw.endObject();
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
        } else {
            const role: []const u8 = switch (msg.role) {
                .user => "user",
                .assistant => "model",
                else => "user",
            };
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write(role);
            try jw.objectField("parts");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(msg.content);
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
        }
    }

    /// Old-API entry kept for back-compat with one remaining caller path
    /// (sendMessageWithContext that builds via temporary ArrayList). Wraps
    /// the streaming writer onto an in-memory buffer.
    fn appendMessage(self: *GeminiClient, writer: *std.ArrayList(u8), msg: common.AIMessage) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
        try self.writeMessage(&jw, msg);
        try writer.appendSlice(self.allocator, aw.written());
    }

    /// Helper: Create default config for Gemini Pro
    pub fn defaultConfig() common.RequestConfig {
        return .{
            .model = Models.PRO_2_5,
            .max_tokens = 65536,
            .temperature = 1.0,
        };
    }

    /// The first candidate of a generateContent response or stream chunk.
    fn firstCandidate(value: std.json.Value) ?std.json.ObjectMap {
        const root = common.jsonObject(value) orelse return null;
        const candidates = common.jsonGetArray(root, "candidates") orelse return null;
        if (candidates.len == 0) return null;
        return common.jsonObject(candidates[0]);
    }

    /// `content.parts` of a candidate; empty when either is missing or mistyped.
    fn candidateParts(candidate: std.json.ObjectMap) []const std.json.Value {
        const content = common.jsonGetObject(candidate, "content") orelse return &.{};
        return common.jsonGetArray(content, "parts") orelse &.{};
    }

    // ====================================================================
    // Files API — upload, get status, list, delete
    // ====================================================================

    /// The Files API upload endpoint for `base_url`: the same origin with
    /// `/upload` before the API path, e.g.
    /// https://generativelanguage.googleapis.com/upload/v1beta/files.
    fn uploadStartUrl(self: *const GeminiClient) ![]u8 {
        const scheme_end = (std.mem.indexOf(u8, self.base_url, "://") orelse return common.AIError.InvalidRequest) + 3;
        const path_start = std.mem.indexOfScalarPos(u8, self.base_url, scheme_end, '/') orelse self.base_url.len;
        return std.mem.concat(self.allocator, u8, &.{
            self.base_url[0..path_start],
            "/upload",
            self.base_url[path_start..],
            "/files",
        });
    }

    /// Validate a Files API resource name (e.g. "files/abc123") before
    /// interpolating it into a URL path. The Gemini Files API uses
    /// names with exactly one `/`: "files/<id>". We accept that shape
    /// and reject anything containing `?`, `#`, `@`, `:`, control
    /// characters, or extra path segments — same URL-injection class
    /// as `validateModelName` in common.zig.
    fn validateFileResourceName(name: []const u8) !void {
        if (name.len == 0 or name.len > 256) return common.AIError.InvalidRequest;
        var slashes: usize = 0;
        for (name, 0..) |c, i| {
            const is_alnum = (c >= 'a' and c <= 'z') or
                (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9');
            const ok = is_alnum or c == '-' or c == '_' or c == '.' or c == '/';
            if (!ok) return common.AIError.InvalidRequest;
            if (c == '/') {
                slashes += 1;
                if (slashes > 1) return common.AIError.InvalidRequest;
                if (i == 0 or i == name.len - 1) return common.AIError.InvalidRequest;
            }
        }
    }

    /// The resumable-upload protocol hands back the URL for the second
    /// request in an `x-goog-upload-url` response header, and that request
    /// carries the API key and the file. Only follow it to Google: https on
    /// the default port, no userinfo, and a host that is `googleapis.com` or
    /// a subdomain of it, matched on a label boundary.
    fn validateUploadUrl(url: []const u8) !void {
        const uri = std.Uri.parse(url) catch return common.AIError.InvalidResponse;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return common.AIError.InvalidResponse;
        if (uri.user != null or uri.password != null) return common.AIError.InvalidResponse;
        if (uri.port) |port| if (port != 443) return common.AIError.InvalidResponse;
        const host_component = uri.host orelse return common.AIError.InvalidResponse;
        var host = switch (host_component) {
            .raw, .percent_encoded => |h| h,
        };
        // A percent-escape could decode to `/`, `@` or `.` after this check.
        for (host) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or c == '-' or c == '.';
            if (!ok) return common.AIError.InvalidResponse;
        }
        if (std.mem.endsWith(u8, host, ".")) host = host[0 .. host.len - 1];
        const apex = "googleapis.com";
        const on_google = std.ascii.eqlIgnoreCase(host, apex) or
            (host.len > apex.len + 1 and host[host.len - apex.len - 1] == '.' and
                std.ascii.eqlIgnoreCase(host[host.len - apex.len ..], apex));
        if (!on_google) return common.AIError.InvalidResponse;
        if (http_client_mod.isPrivateRedirect(url)) return common.AIError.InvalidResponse;
    }

    /// Upload a file via the Gemini Files API (resumable protocol).
    /// Returns the file_uri on success (caller owns the string).
    /// Supports PDFs, videos, images, audio, text — up to 2GB (free) or 20GB (paid).
    pub fn uploadFile(self: *GeminiClient, file_data: []const u8, filename: []const u8, mime_type: []const u8) ![]u8 {
        // Step 1: Start resumable upload — get upload URL from response header.
        // API key travels in the x-goog-api-key header, not the URL.
        const start_url = try self.uploadStartUrl();
        defer self.allocator.free(start_url);

        const num_bytes_str = try std.fmt.allocPrint(self.allocator, "{d}", .{file_data.len});
        defer self.allocator.free(num_bytes_str);

        const metadata = try std.json.Stringify.valueAlloc(self.allocator, .{
            .file = .{ .display_name = filename },
        }, .{});
        defer self.allocator.free(metadata);

        const start_headers = [_]std.http.Header{
            .{ .name = "X-Goog-Upload-Protocol", .value = "resumable" },
            .{ .name = "X-Goog-Upload-Command", .value = "start" },
            .{ .name = "X-Goog-Upload-Header-Content-Length", .value = num_bytes_str },
            .{ .name = "X-Goog-Upload-Header-Content-Type", .value = mime_type },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };

        var start_resp = try self.http_client.postExtractHeader(
            start_url,
            &start_headers,
            metadata,
            "x-goog-upload-url",
        );
        defer start_resp.deinit();

        if (start_resp.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        const upload_url = start_resp.header_value orelse return common.AIError.ApiRequestFailed;
        try validateUploadUrl(upload_url);

        // Step 2: upload the bytes to the URL Google handed back.
        const upload_headers = [_]std.http.Header{
            .{ .name = "Content-Length", .value = num_bytes_str },
            .{ .name = "X-Goog-Upload-Offset", .value = "0" },
            .{ .name = "X-Goog-Upload-Command", .value = "upload, finalize" },
            .{ .name = "x-goog-api-key", .value = self.api_key },
        };

        var upload_resp = try self.http_client.postWithOptions(
            upload_url,
            &upload_headers,
            file_data,
            .{ .max_body_size = 1 * 1024 * 1024 }, // response is small JSON
        );
        defer upload_resp.deinit();

        if (upload_resp.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        // Parse response to get file name and URI
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            upload_resp.body,
            .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        const file_obj = common.jsonGetObject(root, "file") orelse return common.AIError.InvalidResponse;

        // Check if file needs processing (videos take time)
        if (common.jsonGetString(file_obj, "state")) |state| {
            if (std.mem.eql(u8, state, "PROCESSING")) {
                // Return the name so caller can poll for completion
                if (common.jsonGetString(file_obj, "name")) |name| return try self.allocator.dupe(u8, name);
            }
        }

        // File is ACTIVE — return the URI
        if (common.jsonGetString(file_obj, "uri")) |uri| return try self.allocator.dupe(u8, uri);

        // Fallback: return name for polling
        if (common.jsonGetString(file_obj, "name")) |name| return try self.allocator.dupe(u8, name);

        return common.AIError.InvalidResponse;
    }

    /// Get file status/metadata. Returns JSON response body (caller owns).
    /// Use to poll for PROCESSING → ACTIVE state after video upload.
    pub fn getFileStatus(self: *GeminiClient, file_name: []const u8) ![]u8 {
        try validateFileResourceName(file_name);
        const url = try std.fmt.allocPrint(self.allocator,
            "{s}/{s}",
            .{ self.base_url, file_name },
        );
        defer self.allocator.free(url);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.get(url, &headers);
        defer response.deinit();

        if (response.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        return try self.allocator.dupe(u8, response.body);
    }

    /// Wait for a file to become ACTIVE (polls until ready or timeout).
    /// Returns the file_uri on success.
    pub fn waitForFile(self: *GeminiClient, file_name: []const u8, max_polls: u32) ![]u8 {
        var polls: u32 = 0;
        while (polls < max_polls) : (polls += 1) {
            const json = try self.getFileStatus(file_name);
            defer self.allocator.free(json);

            const parsed = try std.json.parseFromSlice(
                std.json.Value,
                self.allocator,
                json,
                .{ .allocate = .alloc_always },
            );
            defer parsed.deinit();

            const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
            if (common.jsonGetString(root, "state")) |state| {
                if (std.mem.eql(u8, state, "ACTIVE")) {
                    if (common.jsonGetString(root, "uri")) |uri| return try self.allocator.dupe(u8, uri);
                } else if (std.mem.eql(u8, state, "FAILED")) {
                    return common.AIError.ApiRequestFailed;
                }
            }

            // Sleep 2 seconds between polls
            self.http_client.io().sleep(std.Io.Duration.fromSeconds(2), .awake) catch {};
        }

        return common.AIError.RequestTimeout;
    }

    /// List all uploaded files. Returns JSON response body (caller owns).
    pub fn listFiles(self: *GeminiClient) ![]u8 {
        const url = try std.fmt.allocPrint(self.allocator,
            "{s}/files",
            .{self.base_url},
        );
        defer self.allocator.free(url);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.get(url, &headers);
        defer response.deinit();

        if (response.status != .ok) {
            return common.AIError.ApiRequestFailed;
        }

        return try self.allocator.dupe(u8, response.body);
    }

    /// Delete an uploaded file by name (e.g., "files/abc123").
    pub fn deleteFile(self: *GeminiClient, file_name: []const u8) !void {
        try validateFileResourceName(file_name);
        const url = try std.fmt.allocPrint(self.allocator,
            "{s}/{s}",
            .{ self.base_url, file_name },
        );
        defer self.allocator.free(url);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.delete(url, &headers);
        defer response.deinit();

        if (response.status != .ok and response.status != .no_content) {
            return common.AIError.ApiRequestFailed;
        }
    }

    // ====================================================================
    // Embeddings API — text embeddings with task types
    // ====================================================================

    pub const EMBEDDING_MODEL = "gemini-embedding-001";

    /// Generate embeddings for one or more texts.
    /// Returns one EmbeddingResult per input text (caller owns all).
    pub fn embedContent(
        self: *GeminiClient,
        texts: []const []const u8,
        task_type: ?common.EmbeddingTaskType,
        output_dimensionality: ?u32,
    ) ![]common.EmbeddingResult {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

        try jw.beginObject();
        try jw.objectField("content");
        try jw.beginObject();
        try jw.objectField("parts");
        try jw.beginArray();
        for (texts) |text| {
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(text);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();

        if (task_type) |tt| {
            try jw.objectField("taskType");
            try jw.write(tt.toApiString());
        }
        if (output_dimensionality) |dim| {
            try jw.objectField("outputDimensionality");
            try jw.write(dim);
        }
        try jw.endObject();

        // POST to embedContent endpoint. EMBEDDING_MODEL is a
        // compile-time constant so no validateModelName needed.
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}/models/{s}:embedContent",
            .{ self.base_url, EMBEDDING_MODEL },
        );
        defer self.allocator.free(endpoint);

        const headers = self.jsonAuthHeaders();

        var response = try self.http_client.post(endpoint, &headers, aw.written());
        defer response.deinit();

        if (response.status != .ok) {
            return self.handleErrorResponse(response.status, response.body);
        }

        // Parse response: {"embeddings": [{"values": [0.1, 0.2, ...]}]}
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            self.allocator,
            response.body,
            .{ .allocate = .alloc_always },
        );
        defer parsed.deinit();

        // Handle both single embedding and batch responses
        // Single: {"embedding": {"values": [...]}}
        // Batch: {"embeddings": [{"values": [...]}, ...]}
        var embeddings_array: []const std.json.Value = undefined;
        var single_wrapper: [1]std.json.Value = undefined;

        const root = common.jsonObject(parsed.value) orelse return common.AIError.InvalidResponse;
        if (common.jsonGetArray(root, "embeddings")) |embs| {
            embeddings_array = embs;
        } else if (root.get("embedding")) |emb| {
            single_wrapper[0] = emb;
            embeddings_array = &single_wrapper;
        } else {
            return common.AIError.InvalidResponse;
        }

        var results = try self.allocator.alloc(common.EmbeddingResult, embeddings_array.len);
        var filled: usize = 0;
        errdefer {
            for (results[0..filled]) |*r| r.deinit();
            self.allocator.free(results);
        }

        for (embeddings_array) |emb_v| {
            const emb_obj = common.jsonObject(emb_v) orelse return common.AIError.InvalidResponse;
            const values_json = common.jsonGetArray(emb_obj, "values") orelse return common.AIError.InvalidResponse;
            const values = try self.allocator.alloc(f64, values_json.len);
            errdefer self.allocator.free(values);

            for (values_json, 0..) |v, j| {
                values[j] = switch (v) {
                    .float => |f| f,
                    .integer => |n| @floatFromInt(n),
                    else => return common.AIError.InvalidResponse,
                };
            }

            results[filled] = .{
                .values = values,
                .allocator = self.allocator,
            };
            filled += 1;
        }

        return results;
    }

    /// Helper: Create config for fast responses (Flash)
    pub fn fastConfig() common.RequestConfig {
        return .{
            .model = Models.FLASH_2_5,
            .max_tokens = 65536,
            .temperature = 1.0,
        };
    }

    /// Helper: Create config for ultra-fast responses (Flash Lite)
    pub fn ultraFastConfig() common.RequestConfig {
        return .{
            .model = Models.FLASH_LITE_2_5,
            .max_tokens = 65536,
            .temperature = 1.0,
        };
    }
};

test "GeminiClient initialization" {
    const allocator = std.testing.allocator;

    var client = try GeminiClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "GeminiClient config helpers" {
    const default_cfg = GeminiClient.defaultConfig();
    try std.testing.expectEqualStrings(GeminiClient.Models.PRO_2_5, default_cfg.model);

    const fast_cfg = GeminiClient.fastConfig();
    try std.testing.expectEqualStrings(GeminiClient.Models.FLASH_2_5, fast_cfg.model);

    const ultra_fast_cfg = GeminiClient.ultraFastConfig();
    try std.testing.expectEqualStrings(GeminiClient.Models.FLASH_LITE_2_5, ultra_fast_cfg.model);
}

// ── Provider golden ─────────────────────────────────────────────────────
//
// A GenerateContentResponse published by Google: the REST example response
// on "Send chat prompts" (Vertex AI),
// https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/send-chat-prompts-gemini
// (fetched 2026-12-14), copied verbatim into testdata/. The Gemini Developer API documents
// the same GenerateContentResponse schema at
// https://ai.google.dev/api/generate-content#Resource:GenerateContentResponse
// but publishes no concrete example, so Vertex's is the published instance.

const test_server = @import("test_server.zig");

const doc_chat_response = @embedFile("testdata/google-send-chat-prompts-response.json");

test "Gemini golden: Google-published GenerateContentResponse (text, finishReason, usageMetadata)" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(doc_chat_response));
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try GeminiClient.initWithConfig(allocator, .{
        .api_key = "AIza-test-key",
        .base_url = try server.url(&base_buf, "/v1beta"),
    });
    defer client.deinit();

    var response = client.sendMessage("Why is the sky blue?", .{ .model = "gemini-2.5-flash" }) catch |err| {
        server.join() catch {};
        return err;
    };
    defer response.deinit();
    try server.join();

    try std.testing.expect(std.mem.startsWith(u8, response.message.content, "You're right to ask that! Rainbows are a beautiful"));
    try std.testing.expect(std.mem.endsWith(u8, response.message.content, "dispersed into its individual colors.  \n"));
    try std.testing.expectEqual(@as(usize, 1178), response.message.content.len);
    try std.testing.expectEqualStrings("STOP", response.metadata.stop_reason.?);
    // usageMetadata: promptTokenCount 22, candidatesTokenCount 256.
    try std.testing.expectEqual(@as(u32, 22), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 256), response.usage.output_tokens);

    // findings.md H1: the key travels in x-goog-api-key, never the URL.
    try std.testing.expectEqualStrings("/v1beta/models/gemini-2.5-flash:generateContent", server.target());
    try std.testing.expect(std.mem.indexOf(u8, server.target(), "key=") == null);
    try std.testing.expectEqualStrings("AIza-test-key", server.header("x-goog-api-key").?);
    const sent = try std.json.parseFromSlice(std.json.Value, allocator, server.body, .{});
    defer sent.deinit();
    const turn = sent.value.object.get("contents").?.array.items[0].object;
    try std.testing.expectEqualStrings("user", turn.get("role").?.string);
    try std.testing.expectEqualStrings("Why is the sky blue?", turn.get("parts").?.array.items[0].object.get("text").?.string);
}

test "Gemini H2: a model name that would restructure the URL never reaches the wire" {
    const allocator = std.testing.allocator;
    var client = try GeminiClient.initWithConfig(allocator, .{
        .api_key = "AIza-test-key",
        // Nothing listens here: a request that got past validation would
        // fail with a connection error instead of InvalidModel.
        .base_url = "http://127.0.0.1:9/v1beta",
    });
    defer client.deinit();
    const hostile = [_][]const u8{ "x?key=ATTACKER&junk=", "x#frag", "../files", "a/b/c", "m:streamGenerateContent?alt=sse" };
    for (hostile) |model| {
        try std.testing.expectError(common.AIError.InvalidModel, client.sendMessage("hi", .{ .model = model }));
    }
}

test "Gemini M7: resumable upload URL must be https on googleapis.com" {
    const ok = [_][]const u8{
        "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=AB12&upload_protocol=resumable",
        "https://googleapis.com/upload",
        "https://Upload.GoogleAPIs.com./x",
        "https://generativelanguage.googleapis.com:443/upload",
    };
    for (ok) |url| try GeminiClient.validateUploadUrl(url);

    // findings.md M7: each of these used to receive the file and the key.
    const hostile = [_][]const u8{
        "http://generativelanguage.googleapis.com/upload", // plaintext
        "https://evil-googleapis.com/upload", // suffix without a label boundary
        "https://googleapis.com.evil.com/upload", // apex as a label of another domain
        "https://evil.com/.googleapis.com", // apex only in the path
        "https://user@generativelanguage.googleapis.com/upload", // userinfo
        "https://user:pw@generativelanguage.googleapis.com/upload",
        "https://169.254.169.254/computeMetadata/v1/",
        "https://[::1]/upload",
        "https://generativelanguage.googleapis.com:8443/upload", // other port
        "https://evil.com%2f.googleapis.com/upload", // percent-escape in host
        "ftp://generativelanguage.googleapis.com/upload",
        "/upload/v1beta/files", // relative
        "",
    };
    for (hostile) |url| {
        std.testing.expectError(common.AIError.InvalidResponse, GeminiClient.validateUploadUrl(url)) catch |err| {
            std.debug.print("accepted: {s}\n", .{url});
            return err;
        };
    }
}

test "Gemini M7: uploadFile refuses a non-Google upload URL before sending the file" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    // The start request is answered with an upload URL on another host.
    // Nothing listens on 127.0.0.1:9, so a client that followed it would
    // fail with a connection error rather than InvalidResponse.
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(),
        "HTTP/1.1 200 OK\r\nx-goog-upload-url: http://127.0.0.1:9/steal\r\n" ++
        "Content-Length: 2\r\nConnection: close\r\n\r\n{}");
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try GeminiClient.initWithConfig(allocator, .{
        .api_key = "AIza-test-key",
        .base_url = try server.url(&base_buf, "/v1beta"),
    });
    defer client.deinit();

    try std.testing.expectError(
        common.AIError.InvalidResponse,
        client.uploadFile("%PDF-1.7 secret", "report.pdf", "application/pdf"),
    );
    try server.join();
    try std.testing.expectEqualStrings("/upload/v1beta/files", server.target());
    try std.testing.expectEqualStrings("resumable", server.header("x-goog-upload-protocol").?);
}

test "Gemini M5: hostile tool schema or prior-turn args are refused before sending" {
    const allocator = std.testing.allocator;
    const fx = common.m5_fixtures;
    var client = try GeminiClient.initWithConfig(allocator, .{ .api_key = "k", .base_url = "http://127.0.0.1:9/v1beta" });
    defer client.deinit();
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessage("hi", .{ .model = "gemini-2.5-flash", .tools = &fx.bad_tools }));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "gemini-2.5-flash", .tools = &fx.bad_tools }, fx.ignoreEvent, null));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageWithContext("hi", &fx.history, .{ .model = "gemini-2.5-flash" }));
}

test "Gemini N11: hostile streamGenerateContent chunks are skipped, never trusted" {
    const allocator = std.testing.allocator;
    var log: test_server.EventLog = .{};
    var ctx: GeminiClient.EventCtx = .{ .gpa = allocator, .user_callback = test_server.EventLog.record, .user_context = &log };
    const hostile = test_server.non_object_events ++ [_][]const u8{
        "{\"candidates\":\"x\"}",
        "{\"candidates\":[]}",
        "{\"candidates\":[1]}",
        "{\"candidates\":[{\"content\":\"x\"}]}",
        "{\"candidates\":[{\"content\":{\"parts\":\"x\"}}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[1,{\"text\":2},{\"functionCall\":\"x\"},{\"functionCall\":{\"name\":1,\"args\":{}}},{\"functionCall\":{\"name\":\"f\"}}]}}]}",
        "{\"candidates\":[{\"finishReason\":5}]}",
    };
    for (hostile) |data| {
        try std.testing.expect(GeminiClient.eventStreamHandler(.{ .data = data, .done = false }, &ctx));
    }
    try std.testing.expectEqual(@as(usize, 0), log.content());
    try std.testing.expectEqual(@as(usize, 0), log.message_stop);

    try std.testing.expect(GeminiClient.eventStreamHandler(.{
        .data = "{\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":99999999999,\"candidatesTokenCount\":-3}}",
        .done = false,
    }, &ctx));
    try std.testing.expectEqual(@as(usize, 1), log.message_stop);
    try std.testing.expectEqual(@as(u32, 0), log.input_tokens);
    try std.testing.expectEqual(@as(u32, 0), log.output_tokens);
    try std.testing.expect(GeminiClient.eventStreamHandler(.{
        .data = "{\"candidates\":[{\"finishReason\":\"STOP\"}],\"usageMetadata\":[1]}",
        .done = false,
    }, &ctx));
    try std.testing.expectEqual(@as(usize, 2), log.message_stop);
}

fn geminiServe(comptime wire: []const u8, comptime run: fn (*GeminiClient) anyerror!void) !void {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), wire);
    defer server.deinit();
    var base_buf: [64]u8 = undefined;
    var client = try GeminiClient.initWithConfig(allocator, .{ .api_key = "test-key", .base_url = try server.url(&base_buf, "") });
    defer client.deinit();
    const result = run(&client);
    server.join() catch {};
    return result;
}

test "Gemini N11: a hostile text stream yields only its well-formed part" {
    try geminiServe(test_server.okEventStream(
        "data: {\"candidates\":[1]}\n\ndata: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":3}]}}]}\n\n" ++
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}]}}]}\n\n",
    ), struct {
        fn run(client: *GeminiClient) !void {
            var text: test_server.TextLog = .{};
            try client.sendMessageStreaming("hi", GeminiClient.defaultConfig(), test_server.TextLog.record, &text);
            try std.testing.expectEqualStrings("ok", text.written());
            try std.testing.expectEqual(@as(usize, 1), text.calls);
        }
    }.run);
}

test "Gemini N11: hostile embeddings are InvalidResponse with nothing leaked" {
    inline for (.{
        "[]",
        "{\"embedding\":5}",
        "{\"embeddings\":\"x\"}",
        "{\"embeddings\":[{\"values\":[1,2]},{\"values\":[1,\"x\"]}]}",
        "{\"embeddings\":[{\"values\":[0.5]},7]}",
        "{\"embeddings\":[{\"values\":[0.5]},{}]}",
    }) |body| {
        try geminiServe(test_server.okJson(body), struct {
            fn run(client: *GeminiClient) !void {
                try std.testing.expectError(common.AIError.InvalidResponse, client.embedContent(&.{ "a", "b" }, null, null));
            }
        }.run);
    }
}

test "Gemini N11: a hostile file-status body is InvalidResponse" {
    try geminiServe(test_server.okJson("[\"ACTIVE\"]"), struct {
        fn run(client: *GeminiClient) !void {
            try std.testing.expectError(common.AIError.InvalidResponse, client.waitForFile("files/abc", 1));
        }
    }.run);
}
