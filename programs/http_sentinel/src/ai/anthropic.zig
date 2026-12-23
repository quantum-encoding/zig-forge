// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! The Anthropic Messages API, as Claude and DeepSeek serve it.
//!
//! API Documentation:
//! - Claude: https://platform.claude.com/docs/en/api/messages
//! - DeepSeek: https://api-docs.deepseek.com/guides/anthropic_api

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");

/// Anthropic API client (protocol implementation)
pub const AnthropicClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    base_url: []const u8,
    provider_name: []const u8,
    allocator: std.mem.Allocator,

    /// On the next version, 2026-10-21, `temperature` and `top_p` are errors
    /// for every model; here they still work on the models that accept them.
    const DEFAULT_ANTHROPIC_VERSION = "2023-06-01";

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = "https://api.anthropic.com",
        provider_name: []const u8 = "anthropic",
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) !AnthropicClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = config.api_key,
            .base_url = config.base_url,
            .provider_name = config.provider_name,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *AnthropicClient) void {
        self.http_client.deinit();
    }

    /// Send a single message
    pub fn sendMessage(
        self: *AnthropicClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.sendMessageWithContext(prompt, &.{}, config);
    }

    /// Send a message after the conversation in `context`. An empty `prompt`
    /// adds nothing: the context already ends with the user's turn, as after
    /// tool results.
    pub fn sendMessageWithContext(
        self: *AnthropicClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        const started = std.Io.Timestamp.now(self.http_client.io(), .awake);
        const payload = try self.buildPayload(prompt, context, config, false);
        defer self.allocator.free(payload);
        const endpoint = try self.messagesUrl();
        defer self.allocator.free(endpoint);
        const body = try exchange.postJson(&self.http_client, config, endpoint, &self.requestHeaders(), payload);
        defer self.allocator.free(body);

        var reply = try parseReply(self.allocator, body);
        defer reply.deinit();
        return reply.finish(self.http_client.io(), started, config.model, self.provider_name);
    }

    /// Stream the reply's text to `callback`.
    pub fn sendMessageStreaming(
        self: *AnthropicClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        return self.sendMessageStreamingWithContext(prompt, &.{}, config, callback, cb_context);
    }

    /// Stream the reply's text to `callback`, after a conversation.
    pub fn sendMessageStreamingWithContext(
        self: *AnthropicClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        var text: exchange.TextOnly = .{ .callback = callback, .context = cb_context };
        return self.sendMessageStreamingWithEvents(prompt, context, config, exchange.TextOnly.onEvent, &text);
    }

    /// Stream the reply as structured events, for an agent loop: text and
    /// tool-argument deltas as they arrive, then one `message_stop` with the
    /// stop reason, the usage and the turn to replay. Slices inside events
    /// are transient; dupe what must outlive the callback.
    pub fn sendMessageStreamingWithEvents(
        self: *AnthropicClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        const payload = try self.buildPayload(prompt, context, config, true);
        defer self.allocator.free(payload);
        const endpoint = try self.messagesUrl();
        defer self.allocator.free(endpoint);
        var reader: StreamReader = .init(self.allocator, self.provider_name, callback, cb_context);
        defer reader.deinit();
        return exchange.streamEvents(&self.http_client, config, endpoint, &self.requestHeaders(), payload, &reader);
    }

    fn messagesUrl(self: *const AnthropicClient) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/v1/messages", .{self.base_url});
    }

    fn requestHeaders(self: *const AnthropicClient) [4]std.http.Header {
        return .{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "x-api-key", .value = self.api_key },
            .{ .name = "anthropic-version", .value = DEFAULT_ANTHROPIC_VERSION },
            .{ .name = "User-Agent", .value = "zig-http-sentinel/1.0" },
        };
    }

    fn buildPayload(
        self: *const AnthropicClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        stream: bool,
    ) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &aw.writer };

        try jw.beginObject();
        try jw.objectField("model");
        try jw.write(config.model);
        try jw.objectField("max_tokens");
        try jw.write(config.max_tokens);
        if (config.system_prompt) |system| {
            try jw.objectField("system");
            try jw.write(system);
        }
        if (config.temperature != 1.0) {
            try jw.objectField("temperature");
            try jw.write(config.temperature);
        }
        if (config.top_p != 1.0) {
            try jw.objectField("top_p");
            try jw.write(config.top_p);
        }
        if (config.stop_sequences) |sequences| {
            try jw.objectField("stop_sequences");
            try jw.write(sequences);
        }
        if (config.reasoning_effort) |effort| {
            // The API has no "none" or "minimal"; sending a neighbouring
            // level instead would change what the caller pays for.
            if (effort == .none or effort == .minimal) return common.AIError.InvalidRequest;
            try jw.objectField("output_config");
            try jw.write(.{ .effort = effort.toString() });
        }
        if (config.tools) |tools| if (tools.len > 0) {
            try jw.objectField("tools");
            try jw.beginArray();
            for (tools) |tool| {
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(tool.name);
                try jw.objectField("description");
                try jw.write(tool.description);
                // Caller-supplied JSON text: parsed and re-emitted, never spliced.
                try jw.objectField("input_schema");
                try common.writeJsonObject(self.allocator, &jw, tool.input_schema);
                try jw.endObject();
            }
            try jw.endArray();
            try writeToolChoice(&jw, config);
        };

        try jw.objectField("messages");
        try jw.beginArray();
        for (context) |msg| try self.writeMessage(&jw, msg);
        if (prompt.len > 0 or config.images != null) try writePrompt(&jw, prompt, config.images orelse &.{});
        try jw.endArray();

        if (stream) {
            try jw.objectField("stream");
            try jw.write(true);
        }
        try jw.endObject();
        return aw.toOwnedSlice();
    }

    fn writeToolChoice(jw: *std.json.Stringify, config: common.RequestConfig) !void {
        const serial = config.parallel_tool_calls == false;
        if (config.tool_choice == null and !serial) return;
        const choice = config.tool_choice orelse .auto;
        try jw.objectField("tool_choice");
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write(switch (choice) {
            .auto => "auto",
            .required, .validated => "any",
            .none => "none",
            .function => "tool",
        });
        if (choice == .function) {
            try jw.objectField("name");
            try jw.write(config.tool_choice_function orelse return common.AIError.InvalidRequest);
        }
        if (serial and choice != .none) {
            try jw.objectField("disable_parallel_tool_use");
            try jw.write(true);
        }
        try jw.endObject();
    }

    fn writePrompt(jw: *std.json.Stringify, prompt: []const u8, images: []const common.ImageInput) !void {
        try jw.beginObject();
        try jw.objectField("role");
        try jw.write("user");
        try jw.objectField("content");
        if (images.len == 0) {
            try jw.write(prompt);
        } else {
            try jw.beginArray();
            for (images) |img| {
                const is_image = std.mem.startsWith(u8, img.media_type, "image/");
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write(if (is_image) "image" else "document");
                try jw.objectField("source");
                if (img.url) |url| {
                    try jw.write(.{ .type = "url", .url = url });
                } else {
                    try jw.write(.{ .type = "base64", .media_type = img.media_type, .data = img.data });
                }
                try jw.endObject();
            }
            if (prompt.len > 0) try jw.write(.{ .type = "text", .text = prompt });
            try jw.endArray();
        }
        try jw.endObject();
    }

    fn writeMessage(self: *const AnthropicClient, jw: *std.json.Stringify, msg: common.AIMessage) !void {
        try jw.beginObject();
        try jw.objectField("role");
        if (msg.replay(self.provider_name)) |json| {
            try jw.write("assistant");
            try jw.objectField("content");
            try jw.beginArray();
            try common.writeJsonElements(self.allocator, jw, json);
            try jw.endArray();
        } else if (msg.tool_calls != null and msg.tool_calls.?.len > 0) {
            try jw.write("assistant");
            try jw.objectField("content");
            try jw.beginArray();
            if (msg.content.len > 0) try jw.write(.{ .type = "text", .text = msg.content });
            for (msg.tool_calls.?) |call| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("tool_use");
                try jw.objectField("id");
                try jw.write(call.id);
                try jw.objectField("name");
                try jw.write(call.name);
                try jw.objectField("input");
                try common.writeJsonObject(self.allocator, jw, call.arguments);
                try jw.endObject();
            }
            try jw.endArray();
        } else if (msg.tool_results != null and msg.tool_results.?.len > 0) {
            try jw.write("user");
            try jw.objectField("content");
            try jw.beginArray();
            for (msg.tool_results.?) |result| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("tool_result");
                try jw.objectField("tool_use_id");
                try jw.write(result.tool_call_id);
                try jw.objectField("content");
                try jw.write(result.content);
                if (result.is_error) {
                    try jw.objectField("is_error");
                    try jw.write(true);
                }
                try jw.endObject();
            }
            // Text may follow the results in the same turn, not precede them.
            if (msg.content.len > 0) try jw.write(.{ .type = "text", .text = msg.content });
            try jw.endArray();
        } else {
            // The API has no "tool" role.
            try jw.write(if (msg.role == .tool) "user" else msg.role.toString());
            try jw.objectField("content");
            try jw.write(msg.content);
        }
        try jw.endObject();
    }

    /// `input_tokens` in the API's usage leaves out cached tokens.
    fn addUsage(usage: *common.UsageStats, obj: std.json.ObjectMap) void {
        const read = common.jsonGetU32(obj, "cache_read_input_tokens") orelse usage.cache_read_tokens;
        const created = common.jsonGetU32(obj, "cache_creation_input_tokens") orelse usage.cache_creation_tokens;
        const uncached = common.jsonGetU32(obj, "input_tokens") orelse
            usage.input_tokens -| usage.cache_read_tokens -| usage.cache_creation_tokens;
        usage.cache_read_tokens = read;
        usage.cache_creation_tokens = created;
        usage.input_tokens = uncached +| read +| created;
        if (common.jsonGetU32(obj, "output_tokens")) |n| usage.output_tokens = n;
        if (common.jsonGetObject(obj, "output_tokens_details")) |details| {
            if (common.jsonGetU32(details, "thinking_tokens")) |n| usage.reasoning_tokens = n;
        }
    }

    /// Whether a block says something the portable message fields do not.
    fn needsReplay(block_type: []const u8) bool {
        return !std.mem.eql(u8, block_type, "text") and !std.mem.eql(u8, block_type, "tool_use");
    }

    fn parseReply(allocator: std.mem.Allocator, body: []const u8) !exchange.Reply {
        const parsed = try exchange.parseObject(allocator, body);
        defer parsed.deinit();
        const root = parsed.value.object;

        var reply: exchange.Reply = .{ .allocator = allocator };
        errdefer reply.deinit();
        const content = common.jsonGetArray(root, "content") orelse return common.AIError.InvalidResponse;
        try reply.setId(common.jsonGetString(root, "id") orelse return common.AIError.InvalidResponse);
        if (common.jsonGetString(root, "stop_reason")) |reason| try reply.setStopReason(reason);
        if (common.jsonGetObject(root, "usage")) |usage| addUsage(&reply.usage, usage);

        var replay = false;
        for (content) |value| {
            const block = common.jsonObject(value) orelse continue;
            const block_type = common.jsonGetString(block, "type") orelse continue;
            if (needsReplay(block_type)) replay = true;
            if (std.mem.eql(u8, block_type, "text")) {
                // One answer can span several blocks, split where a citation
                // starts, so nothing goes between them.
                try reply.text.appendSlice(allocator, common.jsonGetString(block, "text") orelse continue);
            } else if (std.mem.eql(u8, block_type, "tool_use")) {
                const id = common.jsonGetString(block, "id") orelse continue;
                const name = common.jsonGetString(block, "name") orelse continue;
                const arguments = try exchange.jsonText(allocator, block.get("input") orelse continue);
                defer allocator.free(arguments);
                try reply.addToolCall(id, name, arguments);
            }
        }
        if (replay) reply.provider_content = try exchange.jsonText(allocator, root.get("content").?);
        return reply;
    }

    /// Turns a Messages event stream into `StreamEvent`s and rebuilds the
    /// content blocks for replay.
    pub const StreamReader = struct {
        state: exchange.StreamState,
        provider: []const u8,
        arena: std.heap.ArenaAllocator,
        blocks: std.ArrayList(Block) = .empty,
        usage: common.UsageStats = .{},
        stop_reason: ?[]const u8 = null,
        error_body: ?[]const u8 = null,

        const Block = struct {
            index: u32,
            start: std.json.ObjectMap,
            text: std.ArrayList(u8) = .empty,
            thinking: std.ArrayList(u8) = .empty,
            signature: std.ArrayList(u8) = .empty,
            input: std.ArrayList(u8) = .empty,
            citations: std.json.Array,
        };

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

        fn blockAt(self: *StreamReader, index: u32) ?*Block {
            var i = self.blocks.items.len;
            while (i > 0) {
                i -= 1;
                if (self.blocks.items[i].index == index) return &self.blocks.items[i];
            }
            return null;
        }

        /// Unknown events, and known ones with a field missing or mistyped,
        /// are skipped.
        fn handle(self: *StreamReader, data: []const u8) error{OutOfMemory}!bool {
            const a = self.arena.allocator();
            const value = std.json.parseFromSliceLeaky(std.json.Value, a, data, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return true,
            };
            const obj = common.jsonObject(value) orelse return true;
            const event_type = common.jsonGetString(obj, "type") orelse return true;

            if (std.mem.eql(u8, event_type, "message_start")) {
                const message = common.jsonGetObject(obj, "message") orelse return true;
                if (common.jsonGetObject(message, "usage")) |usage| addUsage(&self.usage, usage);
                return true;
            }
            if (std.mem.eql(u8, event_type, "content_block_start")) {
                const index = common.jsonGetU32(obj, "index") orelse return true;
                const start = common.jsonGetObject(obj, "content_block") orelse return true;
                const block_type = common.jsonGetString(start, "type") orelse return true;
                const is_tool = std.mem.eql(u8, block_type, "tool_use");
                if (is_tool and (common.jsonGetString(start, "id") == null or common.jsonGetString(start, "name") == null)) return true;
                try self.blocks.append(a, .{ .index = index, .start = start, .citations = .init(a) });
                if (!is_tool) return true;
                return self.state.emit(.{ .tool_use_start = .{
                    .index = index,
                    .id = common.jsonGetString(start, "id").?,
                    .name = common.jsonGetString(start, "name").?,
                } });
            }
            if (std.mem.eql(u8, event_type, "content_block_delta")) {
                const index = common.jsonGetU32(obj, "index") orelse return true;
                const delta = common.jsonGetObject(obj, "delta") orelse return true;
                return self.applyDelta(index, delta);
            }
            if (std.mem.eql(u8, event_type, "content_block_stop")) {
                const index = common.jsonGetU32(obj, "index") orelse return true;
                return self.state.emit(.{ .block_stop = .{ .index = index } });
            }
            if (std.mem.eql(u8, event_type, "message_delta")) {
                // Counts here are cumulative.
                if (common.jsonGetObject(obj, "usage")) |usage| addUsage(&self.usage, usage);
                const delta = common.jsonGetObject(obj, "delta") orelse return true;
                if (common.jsonGetString(delta, "stop_reason")) |reason| self.stop_reason = reason;
                return true;
            }
            if (std.mem.eql(u8, event_type, "message_stop")) {
                try self.end();
                return false;
            }
            if (std.mem.eql(u8, event_type, "error")) {
                self.error_body = try a.dupe(u8, data);
                const details = common.jsonGetObject(obj, "error") orelse return self.state.fail(common.AIError.ApiRequestFailed);
                const kind = common.jsonGetString(details, "type") orelse "";
                return self.state.fail(if (std.mem.eql(u8, kind, "overloaded_error"))
                    common.AIError.ServiceUnavailable
                else if (std.mem.eql(u8, kind, "rate_limit_error"))
                    common.AIError.RateLimitExceeded
                else if (std.mem.eql(u8, kind, "timeout_error"))
                    common.AIError.RequestTimeout
                else
                    common.AIError.ApiRequestFailed);
            }
            return true;
        }

        fn applyDelta(self: *StreamReader, index: u32, delta: std.json.ObjectMap) error{OutOfMemory}!bool {
            const a = self.arena.allocator();
            const kind = common.jsonGetString(delta, "type") orelse return true;
            const block = self.blockAt(index);
            if (std.mem.eql(u8, kind, "text_delta")) {
                const text = common.jsonGetString(delta, "text") orelse return true;
                if (block) |b| try b.text.appendSlice(a, text);
                return self.state.emit(.{ .text_delta = .{ .index = index, .text = text } });
            }
            if (std.mem.eql(u8, kind, "input_json_delta")) {
                const partial = common.jsonGetString(delta, "partial_json") orelse return true;
                const b = block orelse return true;
                try b.input.appendSlice(a, partial);
                // The input of a server-side tool is not the caller's to run.
                if (!std.mem.eql(u8, common.jsonGetString(b.start, "type").?, "tool_use")) return true;
                return self.state.emit(.{ .tool_input_delta = .{ .index = index, .partial_json = partial } });
            }
            const b = block orelse return true;
            if (std.mem.eql(u8, kind, "thinking_delta")) {
                if (common.jsonGetString(delta, "thinking")) |t| try b.thinking.appendSlice(a, t);
            } else if (std.mem.eql(u8, kind, "signature_delta")) {
                if (common.jsonGetString(delta, "signature")) |t| try b.signature.appendSlice(a, t);
            } else if (std.mem.eql(u8, kind, "citations_delta")) {
                if (delta.get("citation")) |c| try b.citations.append(c);
            }
            return true;
        }

        /// The server closed the stream. A stop reason already said that the
        /// message was whole.
        pub fn finish(self: *StreamReader) void {
            if (self.stop_reason == null) return;
            self.end() catch {
                _ = self.state.fail(common.AIError.OutOfMemory);
            };
        }

        fn end(self: *StreamReader) error{OutOfMemory}!void {
            self.state.ended = true;
            _ = self.state.emit(.{ .message_stop = .{
                .stop_reason = self.stop_reason,
                .input_tokens = self.usage.input_tokens,
                .output_tokens = self.usage.output_tokens,
                .usage = self.usage,
                .provider = self.provider,
                .provider_content = try self.replayContent(),
            } });
        }

        /// The content array the non-streaming API would have returned, when
        /// it holds more than text and tool calls.
        fn replayContent(self: *StreamReader) error{OutOfMemory}!?[]const u8 {
            const a = self.arena.allocator();
            var needed = false;
            var out: std.ArrayList(std.json.Value) = .empty;
            for (self.blocks.items) |*b| {
                if (needsReplay(common.jsonGetString(b.start, "type").?)) needed = true;
                if (b.text.items.len > 0) try b.start.put(a, "text", .{ .string = b.text.items });
                if (b.thinking.items.len > 0) try b.start.put(a, "thinking", .{ .string = b.thinking.items });
                if (b.signature.items.len > 0) try b.start.put(a, "signature", .{ .string = b.signature.items });
                if (b.citations.items.len > 0) try b.start.put(a, "citations", .{ .array = b.citations });
                if (b.input.items.len > 0) {
                    const input = std.json.parseFromSliceLeaky(std.json.Value, a, b.input.items, .{}) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        // Cut off by max_tokens; the turn cannot be replayed.
                        else => return null,
                    };
                    try b.start.put(a, "input", input);
                }
                try out.append(a, .{ .object = b.start });
            }
            if (!needed) return null;
            return try exchange.jsonText(a, out.items);
        }
    };
};

test "AnthropicClient initialization" {
    const allocator = std.testing.allocator;

    var client = try AnthropicClient.init(allocator, .{
        .api_key = "test-key",
        .base_url = "https://test.example.com",
        .provider_name = "test",
    });
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
    try std.testing.expectEqualStrings("https://test.example.com", client.base_url);
}

// External anchor: Anthropic Messages API request schema.
//   https://docs.anthropic.com/en/api/messages
// The documented request body is a top-level object with REQUIRED `model`
// (string), `max_tokens` (integer), and `messages` (array of {role, content})
// fields, plus optional `system` and `temperature`. Neither the field names
// nor the shape below come from this codebase — they are Anthropic's published
// contract, so this is an external-anchored test, not a roundtrip. It pins
// buildPayload's emitted JSON against that contract and proves the
// Stringify path is injection-safe for an adversarial model identifier.
test "buildPayload matches documented Anthropic Messages API schema" {
    const allocator = std.testing.allocator;

    var client = try AnthropicClient.init(allocator, .{ .api_key = "k" });
    defer client.deinit();

    const payload = try client.buildPayload("hello", &.{}, .{ .model = "claude-sonnet-4", .max_tokens = 1024, .temperature = 0.5 }, false);
    defer allocator.free(payload);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    // Required top-level fields, exact names and JSON types per the schema.
    try std.testing.expectEqualStrings("claude-sonnet-4", root.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 1024), root.get("max_tokens").?.integer);
    const messages = root.get("messages").?.array;
    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expectEqualStrings("user", messages.items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("hello", messages.items[0].object.get("content").?.string);
}

// Injection-safety anchor for the same builder: a model identifier containing
// a `"` and a `\` (the exact bytes that broke the old allocPrint/hand-rolled
// JSON shapes — CLAUDE.md anti-pattern #1) must survive as data, never as
// JSON structure. If the payload still parses AND the model field decodes
// byte-for-byte, the Stringify escaping is doing its job.
test "buildPayload escapes an adversarial model identifier" {
    const allocator = std.testing.allocator;

    var client = try AnthropicClient.init(allocator, .{ .api_key = "k" });
    defer client.deinit();

    const hostile_model = "evil\",\"max_tokens\":999999,\"x\":\"\\";
    const payload = try client.buildPayload("hi", &.{}, .{ .model = hostile_model, .max_tokens = 8 }, false);
    defer allocator.free(payload);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    // The `"` did not open a new field: max_tokens is still the real 8, and
    // the model decodes to the exact adversarial bytes we passed in.
    try std.testing.expectEqualStrings(hostile_model, root.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 8), root.get("max_tokens").?.integer);
}

// ── Provider goldens ────────────────────────────────────────────────────
//
// Response bodies copied verbatim from Anthropic's "Messages examples" page,
// https://docs.anthropic.com/en/api/messages-examples (fetched 2026-12-14).
// A loopback server replays each one to the public `sendMessage`, so the
// whole request/response path runs against bytes Anthropic published.

const test_server = @import("test_server.zig");

const doc_basic_response =
    \\{
    \\  "id": "msg_01XFDUDYJgAACzvnptvVoYEL",
    \\  "type": "message",
    \\  "role": "assistant",
    \\  "content": [
    \\    {
    \\      "type": "text",
    \\      "text": "Hello!"
    \\    }
    \\  ],
    \\  "model": "claude-opus-5-5",
    \\  "stop_reason": "end_turn",
    \\  "stop_sequence": null,
    \\  "usage": {
    \\    "input_tokens": 12,
    \\    "output_tokens": 6
    \\  }
    \\}
;

const doc_max_tokens_response =
    \\{
    \\  "id": "msg_01Q8Faay6S7QPTvEUUQARt7h",
    \\  "type": "message",
    \\  "role": "assistant",
    \\  "content": [
    \\    {
    \\      "type": "text",
    \\      "text": "C"
    \\    }
    \\  ],
    \\  "model": "claude-opus-4-5-20251101",
    \\  "stop_reason": "max_tokens",
    \\  "stop_sequence": null,
    \\  "usage": {
    \\    "input_tokens": 42,
    \\    "output_tokens": 1
    \\  }
    \\}
;

const doc_thinking_response =
    \\{
    \\  "id": "msg_01HCDu5LRGeP2o7s2xGmxyx8",
    \\  "type": "message",
    \\  "role": "assistant",
    \\  "content": [
    \\    {
    \\      "type": "thinking",
    \\      "thinking": "",
    \\      "signature": "EosnCkYICxIMMb3LzNrMu..."
    \\    },
    \\    {
    \\      "type": "text",
    \\      "text": "C"
    \\    }
    \\  ],
    \\  "model": "claude-opus-5-5",
    \\  "stop_reason": "end_turn",
    \\  "stop_sequence": null,
    \\  "usage": {
    \\    "input_tokens": 60,
    \\    "output_tokens": 32
    \\  }
    \\}
;

const Golden = struct {
    body: []const u8,
    id: []const u8,
    text: []const u8,
    stop_reason: []const u8,
    input_tokens: u32,
    output_tokens: u32,
};

fn expectGolden(comptime golden: Golden) !void {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(golden.body));
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try AnthropicClient.init(allocator, .{
        .api_key = "sk-ant-test",
        .base_url = try server.url(&base_buf, ""),
    });
    defer client.deinit();

    var response = client.sendMessage("Hello, Claude", .{ .model = "claude-opus-5-5", .max_tokens = 1024 }) catch |err| {
        server.join() catch {};
        return err;
    };
    defer response.deinit();
    try server.join();

    try std.testing.expectEqualStrings(golden.id, response.message.id);
    try std.testing.expectEqualStrings(golden.text, response.message.content);
    try std.testing.expectEqualStrings(golden.stop_reason, response.metadata.stop_reason.?);
    try std.testing.expectEqual(golden.input_tokens, response.usage.input_tokens);
    try std.testing.expectEqual(golden.output_tokens, response.usage.output_tokens);
    try std.testing.expect(response.message.tool_calls == null);

    // The request matches the documented shape: POST /v1/messages, the key
    // in `x-api-key`, and a body with model, max_tokens and the user turn.
    try std.testing.expectEqualStrings("/v1/messages", server.target());
    try std.testing.expectEqualStrings("sk-ant-test", server.header("x-api-key").?);
    try std.testing.expectEqualStrings("2023-06-01", server.header("anthropic-version").?);
    const sent = try std.json.parseFromSlice(std.json.Value, allocator, server.body, .{});
    defer sent.deinit();
    try std.testing.expectEqualStrings("claude-opus-5-5", sent.value.object.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 1024), sent.value.object.get("max_tokens").?.integer);
    const turn = sent.value.object.get("messages").?.array.items[0].object;
    try std.testing.expectEqualStrings("user", turn.get("role").?.string);
    try std.testing.expectEqualStrings("Hello, Claude", turn.get("content").?.string);
}

test "Anthropic golden: documented basic response (msg_01XFDUDYJgAACzvnptvVoYEL)" {
    try expectGolden(.{
        .body = doc_basic_response,
        .id = "msg_01XFDUDYJgAACzvnptvVoYEL",
        .text = "Hello!",
        .stop_reason = "end_turn",
        .input_tokens = 12,
        .output_tokens = 6,
    });
}

test "Anthropic golden: documented max_tokens response (msg_01Q8Faay6S7QPTvEUUQARt7h)" {
    try expectGolden(.{
        .body = doc_max_tokens_response,
        .id = "msg_01Q8Faay6S7QPTvEUUQARt7h",
        .text = "C",
        .stop_reason = "max_tokens",
        .input_tokens = 42,
        .output_tokens = 1,
    });
}

test "Anthropic golden: documented thinking block is not returned as text (msg_01HCDu5LRGeP2o7s2xGmxyx8)" {
    try expectGolden(.{
        .body = doc_thinking_response,
        .id = "msg_01HCDu5LRGeP2o7s2xGmxyx8",
        .text = "C",
        .stop_reason = "end_turn",
        .input_tokens = 60,
        .output_tokens = 32,
    });
}

test "Anthropic response with wrong JSON types is InvalidResponse, not a panic" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(
        \\{"id":7,"content":"not-an-array","usage":{"input_tokens":-1},"stop_reason":null}
    ));
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try AnthropicClient.init(allocator, .{ .api_key = "k", .base_url = try server.url(&base_buf, "") });
    defer client.deinit();
    try std.testing.expectError(common.AIError.InvalidResponse, client.sendMessage("hi", .{ .model = "m" }));
    try server.join();
}

test "Anthropic M5: hostile tool schema or prior-turn arguments are refused before sending" {
    const allocator = std.testing.allocator;
    const fx = common.m5_fixtures;
    // Nothing listens on 127.0.0.1:9: a payload that got built would fail
    // to connect instead of returning InvalidRequest.
    var client = try AnthropicClient.init(allocator, .{ .api_key = "k", .base_url = "http://127.0.0.1:9" });
    defer client.deinit();
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessage("hi", .{ .model = "claude-opus-5-5", .tools = &fx.bad_tools }));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageWithContext("hi", &fx.history, .{ .model = "claude-opus-5-5" }));
}

test "Anthropic N11: hostile Messages stream events are skipped, never trusted" {
    var log: test_server.EventLog = .{};
    var reader: AnthropicClient.StreamReader = .init(std.testing.allocator, "claude", test_server.EventLog.record, &log);
    defer reader.deinit();
    const hostile = test_server.non_object_events ++ [_][]const u8{
        "{\"type\":5}",
        "{\"type\":[]}",
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":\"x\"}}}",
        "{\"type\":\"content_block_start\",\"content_block\":\"x\"}",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":1,\"name\":\"f\"}}",
        "{\"type\":\"content_block_delta\",\"delta\":[1]}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":{}}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":5}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":7}}",
        "{\"type\":\"content_block_stop\",\"index\":-1}",
        "{\"type\":\"content_block_stop\",\"index\":99999999999}",
        "{\"type\":\"message_delta\",\"delta\":\"x\"}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":1}}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":-1,\"output_tokens\":99999999999}}",
    };
    for (hostile) |data| {
        try std.testing.expect(AnthropicClient.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
    }
    try std.testing.expectEqual(@as(usize, 0), log.content());
    try std.testing.expectEqual(@as(usize, 0), log.block_stop);
    try std.testing.expectEqual(@as(usize, 0), log.message_stop);

    try std.testing.expect(!AnthropicClient.StreamReader.onEvent(.{ .data = "{\"type\":\"message_stop\"}", .done = false }, &reader));
    try std.testing.expectEqual(@as(usize, 1), log.message_stop);
    try std.testing.expectEqual(@as(u32, 0), log.input_tokens);
    try std.testing.expectEqual(@as(u32, 0), log.output_tokens);
}

