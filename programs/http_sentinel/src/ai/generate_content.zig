// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Google's `generateContent`, as the Gemini Developer API and Vertex AI
//! serve it: request bodies, reply parsing and the event stream.
//!
//! https://ai.google.dev/api/generate-content

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");

/// Marks tool-call ids made here because the model sent none. They match a
/// result to its call on this side and are never sent.
const local_id_prefix = "local-";

fn wireId(id: []const u8) ?[]const u8 {
    return if (id.len == 0 or std.mem.startsWith(u8, id, local_id_prefix)) null else id;
}

/// The request body (caller frees). `provider` names who will read replayed
/// turns. An empty `prompt` with no attachments adds nothing after `context`.
pub fn buildPayload(
    allocator: std.mem.Allocator,
    provider: []const u8,
    prompt: []const u8,
    context: []const common.AIMessage,
    config: common.RequestConfig,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };

    try jw.beginObject();
    try jw.objectField("contents");
    try jw.beginArray();
    for (context, 0..) |msg, i| try writeMessage(allocator, &jw, provider, context[0..i], msg);
    const images = config.images orelse &.{};
    if (prompt.len > 0 or images.len > 0) {
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write("user");
        try jw.objectField("parts");
        try jw.beginArray();
        if (prompt.len > 0) try jw.write(.{ .text = prompt });
        for (images) |img| {
            if (img.url) |url| {
                try jw.write(.{ .file_data = .{ .file_uri = url, .mime_type = img.media_type } });
            } else {
                try jw.write(.{ .inline_data = .{ .mime_type = img.media_type, .data = img.data } });
            }
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();

    if (config.system_prompt) |system| {
        try jw.objectField("systemInstruction");
        try jw.write(.{ .parts = .{.{ .text = system }} });
    }
    try writeTools(allocator, &jw, config);

    try jw.objectField("generationConfig");
    try jw.beginObject();
    try jw.objectField("maxOutputTokens");
    try jw.write(config.max_tokens);
    if (config.temperature != 1.0) {
        try jw.objectField("temperature");
        try jw.write(config.temperature);
    }
    if (config.top_p != 1.0) {
        try jw.objectField("topP");
        try jw.write(config.top_p);
    }
    if (config.stop_sequences) |sequences| {
        try jw.objectField("stopSequences");
        try jw.write(sequences);
    }
    if (config.reasoning_effort) |effort| {
        try jw.objectField("thinkingConfig");
        try jw.write(.{ .thinkingLevel = switch (effort) {
            .minimal => "MINIMAL",
            .low => "LOW",
            .medium => "MEDIUM",
            .high => "HIGH",
            .xhigh => "XHIGH",
            // The API has neither level.
            .none, .max => return common.AIError.InvalidRequest,
        } });
    }
    if (config.media_resolution) |resolution| {
        try jw.objectField("mediaResolution");
        try jw.write(resolution.toApiString());
    }
    try jw.endObject();
    try jw.endObject();
    return aw.toOwnedSlice();
}

fn writeTools(allocator: std.mem.Allocator, jw: *std.json.Stringify, config: common.RequestConfig) !void {
    const functions = config.tools orelse &.{};
    const server = config.server_tools orelse &.{};
    if (functions.len + server.len > 0) {
        try jw.objectField("tools");
        try jw.beginArray();
        if (functions.len > 0) {
            try jw.beginObject();
            try jw.objectField("functionDeclarations");
            try jw.beginArray();
            for (functions) |tool| {
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(tool.name);
                try jw.objectField("description");
                try jw.write(tool.description);
                // Caller-supplied JSON text: parsed and re-emitted, never
                // spliced.
                try jw.objectField("parameters");
                try common.writeJsonObject(allocator, jw, tool.input_schema);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
        }
        const empty: struct {} = .{};
        for (server) |tool| switch (tool) {
            .google_search, .web_search => try jw.write(.{ .google_search = empty }),
            .url_context => try jw.write(.{ .url_context = empty }),
            .google_maps => try jw.write(.{ .googleMaps = empty }),
            .code_interpreter => try jw.write(.{ .code_execution = empty }),
            .x_search => return common.AIError.InvalidRequest,
        };
        try jw.endArray();
    }

    const located = config.maps_latitude != null and config.maps_longitude != null;
    if (config.tool_choice == null and !located) return;
    try jw.objectField("toolConfig");
    try jw.beginObject();
    if (config.tool_choice) |choice| {
        try jw.objectField("functionCallingConfig");
        try jw.beginObject();
        try jw.objectField("mode");
        try jw.write(choice.toGeminiMode());
        if (config.allowed_function_names) |names| {
            try jw.objectField("allowedFunctionNames");
            try jw.write(names);
        } else if (choice == .function) {
            try jw.objectField("allowedFunctionNames");
            try jw.write(.{config.tool_choice_function orelse return common.AIError.InvalidRequest});
        }
        try jw.endObject();
    }
    if (located) {
        try jw.objectField("retrievalConfig");
        try jw.write(.{ .latLng = .{ .latitude = config.maps_latitude.?, .longitude = config.maps_longitude.? } });
    }
    try jw.endObject();
}

/// The function a result answers: its own `tool_name`, else the call with
/// the same id earlier in the conversation.
fn functionName(earlier: []const common.AIMessage, result: common.ToolResult) ?[]const u8 {
    if (result.tool_name) |name| return name;
    var i = earlier.len;
    while (i > 0) {
        i -= 1;
        for (earlier[i].tool_calls orelse continue) |call| {
            if (std.mem.eql(u8, call.id, result.tool_call_id)) return call.name;
        }
    }
    return null;
}

fn writeMessage(
    allocator: std.mem.Allocator,
    jw: *std.json.Stringify,
    provider: []const u8,
    earlier: []const common.AIMessage,
    msg: common.AIMessage,
) !void {
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write(if (msg.role == .assistant) "model" else "user");
    try jw.objectField("parts");
    try jw.beginArray();
    if (msg.replay(provider)) |json| {
        try common.writeJsonElements(allocator, jw, json);
    } else if (msg.tool_calls != null and msg.tool_calls.?.len > 0) {
        if (msg.content.len > 0) try jw.write(.{ .text = msg.content });
        for (msg.tool_calls.?) |call| {
            try jw.beginObject();
            try jw.objectField("functionCall");
            try jw.beginObject();
            if (wireId(call.id)) |id| {
                try jw.objectField("id");
                try jw.write(id);
            }
            try jw.objectField("name");
            try jw.write(call.name);
            try jw.objectField("args");
            try common.writeJsonObject(allocator, jw, call.arguments);
            try jw.endObject();
            try jw.endObject();
        }
    } else if (msg.tool_results != null and msg.tool_results.?.len > 0) {
        for (msg.tool_results.?) |result| {
            try jw.beginObject();
            try jw.objectField("functionResponse");
            try jw.beginObject();
            if (wireId(result.tool_call_id)) |id| {
                try jw.objectField("id");
                try jw.write(id);
            }
            try jw.objectField("name");
            try jw.write(functionName(earlier, result) orelse result.tool_call_id);
            // "output" and "error" are the keys the API gives a meaning.
            try jw.objectField("response");
            try jw.beginObject();
            try jw.objectField(if (result.is_error) "error" else "output");
            try jw.write(result.content);
            try jw.endObject();
            try jw.endObject();
            try jw.endObject();
        }
        if (msg.content.len > 0) try jw.write(.{ .text = msg.content });
    } else {
        try jw.write(.{ .text = msg.content });
    }
    try jw.endArray();
    try jw.endObject();
}

// ---------------------------------------------------------------------------
// Reply
// ---------------------------------------------------------------------------

/// `candidatesTokenCount` leaves out thoughts, which are billed as output,
/// and `promptTokenCount` leaves out what tools put in the prompt.
fn readUsage(root: std.json.ObjectMap) ?common.UsageStats {
    const meta = common.jsonGetObject(root, "usageMetadata") orelse return null;
    const prompt = common.jsonGetU32(meta, "promptTokenCount");
    const candidates = common.jsonGetU32(meta, "candidatesTokenCount");
    const thoughts = common.jsonGetU32(meta, "thoughtsTokenCount") orelse 0;
    if (prompt == null and candidates == null) {
        return .{ .output_tokens = common.jsonGetU32(meta, "totalTokenCount") orelse 0 };
    }
    return .{
        .input_tokens = (prompt orelse 0) +| (common.jsonGetU32(meta, "toolUsePromptTokenCount") orelse 0),
        .output_tokens = (candidates orelse 0) +| thoughts,
        .cache_read_tokens = common.jsonGetU32(meta, "cachedContentTokenCount") orelse 0,
        .reasoning_tokens = thoughts,
    };
}

fn firstCandidate(root: std.json.ObjectMap) ?std.json.ObjectMap {
    const candidates = common.jsonGetArray(root, "candidates") orelse return null;
    if (candidates.len == 0) return null;
    return common.jsonObject(candidates[0]);
}

fn candidateParts(candidate: std.json.ObjectMap) ?[]const std.json.Value {
    const content = common.jsonGetObject(candidate, "content") orelse return null;
    return common.jsonGetArray(content, "parts");
}

/// What a part contributes to the portable reply.
const Part = union(enum) {
    text: []const u8,
    call: struct { id: ?[]const u8, name: []const u8, args: std.json.Value },
    /// Thought summaries, server-side tool traffic, unknown parts.
    other,

    fn read(part: std.json.ObjectMap) Part {
        if (part.get("thought")) |t| if (t == .bool and t.bool) return .other;
        if (common.jsonGetObject(part, "functionCall")) |call| {
            const name = common.jsonGetString(call, "name") orelse return .other;
            return .{ .call = .{ .id = common.jsonGetString(call, "id"), .name = name, .args = call.get("args") orelse return .other } };
        }
        return if (common.jsonGetString(part, "text")) |text| .{ .text = text } else .other;
    }
};

/// Whether a part must go back as it came: it is signed (Gemini 3 and later
/// refuse a function call whose signature is missing) or has no portable form.
fn needsReplay(part: std.json.ObjectMap) bool {
    return part.get("thoughtSignature") != null or part.get("thought_signature") != null or
        (Part.read(part) == .other);
}

/// Parse a response object. A candidate that says why it stopped may have no
/// content: a safety stop, or a budget spent on thinking.
pub fn parseReply(allocator: std.mem.Allocator, root: std.json.ObjectMap) !exchange.Reply {
    const candidate = firstCandidate(root) orelse return common.AIError.InvalidResponse;
    const finish_reason = common.jsonGetString(candidate, "finishReason");
    const parts = candidateParts(candidate) orelse
        if (finish_reason != null) @as([]const std.json.Value, &.{}) else return common.AIError.InvalidResponse;

    var reply: exchange.Reply = .{ .allocator = allocator, .usage = readUsage(root) orelse .{} };
    errdefer reply.deinit();
    if (common.jsonGetString(root, "responseId")) |id| try reply.setId(id);
    var replay = false;
    for (parts) |value| {
        const part = common.jsonObject(value) orelse continue;
        if (needsReplay(part)) replay = true;
        switch (Part.read(part)) {
            .text => |text| try reply.text.appendSlice(allocator, text),
            .call => |call| {
                const arguments = try exchange.jsonText(allocator, call.args);
                defer allocator.free(arguments);
                var id_buffer: [32]u8 = undefined;
                const id = call.id orelse localId(&id_buffer, reply.tool_calls.items.len);
                try reply.addToolCall(id, call.name, arguments);
            },
            .other => {},
        }
    }
    if (reply.tool_calls.items.len > 0) {
        try reply.setStopReason("tool_use");
    } else if (finish_reason) |reason| {
        try reply.setStopReason(reason);
    }
    if (replay) reply.provider_content = try exchange.jsonText(allocator, parts);
    return reply;
}

fn localId(buffer: []u8, n: usize) []const u8 {
    return std.fmt.bufPrint(buffer, local_id_prefix ++ "{d}", .{n}) catch local_id_prefix;
}

// ---------------------------------------------------------------------------
// Stream
// ---------------------------------------------------------------------------

/// Turns `streamGenerateContent` chunks into `StreamEvent`s. Text has block
/// index 0; each function call, which always arrives whole, has its own.
pub const StreamReader = struct {
    state: exchange.StreamState,
    provider: []const u8,
    arena: std.heap.ArenaAllocator,
    parts: std.ArrayList(std.json.Value) = .empty,
    replay: bool = false,
    calls: u32 = 0,
    usage: common.UsageStats = .{},
    finish_reason: ?[]const u8 = null,
    error_body: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, provider: []const u8, callback: common.StreamEventCallback, context: ?*anyopaque) StreamReader {
        return .{
            .state = .{ .callback = callback, .context = context },
            .provider = provider,
            .arena = .init(allocator),
        };
    }

    pub fn deinit(self: *StreamReader) void {
        self.arena.deinit();
    }

    pub fn onEvent(event: HttpClient.SseEvent, raw: ?*anyopaque) bool {
        const self: *StreamReader = @ptrCast(@alignCast(raw orelse return false));
        if (event.done) return false;
        return self.handle(event.data) catch self.state.fail(common.AIError.OutOfMemory);
    }

    /// Chunks with a field missing or mistyped are skipped.
    fn handle(self: *StreamReader, data: []const u8) error{OutOfMemory}!bool {
        const a = self.arena.allocator();
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return true,
        };
        const root = common.jsonObject(value) orelse return true;
        if (common.jsonGetObject(root, "error")) |details| {
            self.error_body = try a.dupe(u8, data);
            return self.state.fail(switch (common.jsonGetU32(details, "code") orelse 0) {
                429 => common.AIError.RateLimitExceeded,
                503 => common.AIError.ServiceUnavailable,
                504 => common.AIError.RequestTimeout,
                else => common.AIError.ApiRequestFailed,
            });
        }
        if (readUsage(root)) |usage| self.usage = usage;
        if (common.jsonGetObject(root, "promptFeedback")) |feedback| {
            if (common.jsonGetString(feedback, "blockReason")) |reason| self.finish_reason = reason;
        }
        const candidate = firstCandidate(root) orelse return true;
        for (candidateParts(candidate) orelse &.{}) |part_value| {
            const part = common.jsonObject(part_value) orelse continue;
            if (needsReplay(part)) self.replay = true;
            try self.parts.append(a, part_value);
            switch (Part.read(part)) {
                .text => |text| if (!self.state.emit(.{ .text_delta = .{ .index = 0, .text = text } })) return false,
                .call => |call| {
                    var id_buffer: [32]u8 = undefined;
                    const id = call.id orelse localId(&id_buffer, self.calls);
                    self.calls += 1;
                    const arguments = try exchange.jsonText(a, call.args);
                    if (!self.state.emit(.{ .tool_use_start = .{ .index = self.calls, .id = id, .name = call.name } })) return false;
                    if (!self.state.emit(.{ .tool_input_delta = .{ .index = self.calls, .partial_json = arguments } })) return false;
                    if (!self.state.emit(.{ .block_stop = .{ .index = self.calls } })) return false;
                },
                .other => {},
            }
        }
        if (common.jsonGetString(candidate, "finishReason")) |reason| self.finish_reason = reason;
        return true;
    }

    /// The API has no closing event: the stream is whole when a chunk gave
    /// the finish reason. Usage can come after it.
    pub fn finish(self: *StreamReader) void {
        const reason = self.finish_reason orelse return;
        self.state.ended = true;
        const content = if (self.replay)
            exchange.jsonText(self.arena.allocator(), self.parts.items) catch {
                _ = self.state.fail(common.AIError.OutOfMemory);
                return;
            }
        else
            null;
        _ = self.state.emit(.{ .message_stop = .{
            .stop_reason = if (self.calls > 0) "tool_use" else reason,
            .input_tokens = self.usage.input_tokens,
            .output_tokens = self.usage.output_tokens,
            .usage = self.usage,
            .provider = self.provider,
            .provider_content = content,
        } });
    }
};
