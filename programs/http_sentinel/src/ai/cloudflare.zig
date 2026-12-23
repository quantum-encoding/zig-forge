// Copyright (c) 2026 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Cloudflare Workers AI client.
//!
//! Speaks OpenAI Chat Completions wire format against Cloudflare's
//! /accounts/{account_id}/ai/v1/chat/completions endpoint. Models live
//! at @cf/* paths (Gemma 4, Nemotron 3, Llama 3.3 — the open-source
//! frontier CF hosts that aren't on Vertex).
//!
//! Wire shape:
//!   POST {base}/accounts/{ACCOUNT_ID}/ai/v1/chat/completions
//!   Authorization: Bearer <token>
//!   {
//!     "model": "@cf/google/gemma-4-26b-a4b-it",
//!     "messages": [...],
//!     "stream": true,
//!     "stream_options": { "include_usage": true },
//!     "tools": [...],
//!     ...
//!   }
//!
//! `include_usage=true` is what makes CF emit a trailing SSE event with
//! `usage: { prompt_tokens, completion_tokens, ... }`. Without it the
//! turn ends with no token counts and cost emission silently zeros.

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");

pub const CloudflareClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    account_id: []const u8,
    base_url: []const u8,
    allocator: std.mem.Allocator,

    pub const Config = struct {
        api_key: []const u8,
        /// Cloudflare account ID (the long hex string in the dashboard URL).
        /// Required — embedded in the endpoint path.
        account_id: []const u8,
        /// Host root. Tests can override; default is the public API host.
        base_url: []const u8 = "https://api.cloudflare.com/client/v4",
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) !CloudflareClient {
        // account_id is a path segment of every endpoint.
        try common.validateIdentifier(config.account_id);
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = config.api_key,
            .account_id = config.account_id,
            .base_url = config.base_url,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CloudflareClient) void {
        self.http_client.deinit();
    }

    /// Stream a turn through CF Workers AI. Translates OpenAI Chat
    /// Completions SSE deltas into the existing StreamEvent variants
    /// the agent loop already consumes (text_delta, tool_use_start,
    /// tool_input_delta, block_stop, message_stop).
    pub fn sendMessageStreamingWithEvents(
        self: *CloudflareClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        const payload = try buildPayload(self.allocator, prompt, context, config);
        defer self.allocator.free(payload);

        // Endpoint: {base}/accounts/{account_id}/ai/v1/chat/completions
        const endpoint = try std.fmt.allocPrint(
            self.allocator,
            "{s}/accounts/{s}/ai/v1/chat/completions",
            .{ self.base_url, self.account_id },
        );
        defer self.allocator.free(endpoint);

        const auth_header = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth_header);

        const headers = [_]std.http.Header{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Authorization", .value = auth_header },
            .{ .name = "Accept", .value = "text/event-stream" },
            .{ .name = "User-Agent", .value = "zig-http-sentinel/1.0" },
        };

        var ctx = EventCtx{
            .gpa = self.allocator,
            .user_callback = callback,
            .user_context = cb_context,
        };
        defer ctx.deinit();

        const saved = self.http_client.request_timeout_ns;
        defer self.http_client.request_timeout_ns = saved;
        if (config.timeout_ms != 0) self.http_client.request_timeout_ns = config.timeout_ms *| std.time.ns_per_ms;
        const status = try self.http_client.postSseStream(
            endpoint,
            &headers,
            payload,
            eventStreamHandler,
            &ctx,
        );

        if (@intFromEnum(status) >= 400) {
            return exchange.errorFromResponse(status, self.http_client.last_sse_error_body orelse "");
        }
        if (ctx.failed) |err| return err;
        // A finish reason, or the [DONE] sentinel, is what says the reply is
        // whole.
        if (!ctx.aborted and !ctx.done and ctx.finish_reason.items.len == 0) return common.AIError.StreamInterrupted;

        // CF Chat Completions doesn't emit per-block-stop events. After
        // the stream ends, synthesize block_stops for any tracked tool
        // blocks (so the agent loop's streamEventCb can surface their
        // final accumulated args), then a message_stop with usage.
        ctx.flushTerminal();
    }
};

// ---- message JSON building ----

/// The Chat Completions request body, emitted entirely through
/// std.json.Stringify. Tool `input_schema` text is re-emitted as an object
/// (common.writeJsonObject), never spliced.
fn buildPayload(
    gpa: std.mem.Allocator,
    prompt: []const u8,
    context: []const common.AIMessage,
    config: common.RequestConfig,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };

    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(config.model);

    try jw.objectField("messages");
    try jw.beginArray();
    if (config.system_prompt) |sys| {
        if (sys.len > 0) try writeMessage(&jw, "system", sys);
    }
    for (context) |msg| try writeMessages(&jw, msg);
    if (prompt.len > 0) try writeMessage(&jw, "user", prompt);
    try jw.endArray();

    try jw.objectField("stream");
    try jw.write(true);
    try jw.objectField("stream_options");
    try jw.beginObject();
    try jw.objectField("include_usage");
    try jw.write(true);
    try jw.endObject();

    // CF Chat Completions uses max_completion_tokens.
    try jw.objectField("max_completion_tokens");
    try jw.write(config.max_tokens);
    if (config.temperature != 1.0) {
        try jw.objectField("temperature");
        try jw.write(config.temperature);
    }

    if (config.tools) |tool_defs| {
        if (tool_defs.len > 0) {
            try jw.objectField("tools");
            try jw.beginArray();
            for (tool_defs) |t| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("function");
                try jw.objectField("function");
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(t.name);
                try jw.objectField("description");
                try jw.write(t.description);
                try jw.objectField("parameters");
                try common.writeJsonObject(gpa, &jw, t.input_schema);
                try jw.endObject();
                try jw.endObject();
            }
            try jw.endArray();
        }
    }

    try jw.endObject();
    return aw.toOwnedSlice();
}

fn writeMessage(jw: *std.json.Stringify, role: []const u8, content: []const u8) !void {
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write(role);
    try jw.objectField("content");
    try jw.write(content);
    try jw.endObject();
}

/// Emit one or more Chat Completions messages for a single AIMessage.
/// Tool_results in Anthropic-shape (one user message carrying N results)
/// expand into N separate {role:"tool", ...} entries because that's what
/// Chat Completions expects.
fn writeMessages(jw: *std.json.Stringify, msg: common.AIMessage) !void {
    if (msg.tool_results) |results| {
        for (results) |r| {
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write("tool");
            try jw.objectField("tool_call_id");
            try jw.write(r.tool_call_id);
            try jw.objectField("content");
            try jw.write(r.content);
            try jw.endObject();
        }
        return;
    }

    const role = switch (msg.role) {
        .system => "system",
        .user => "user",
        .assistant => "assistant",
        .tool => "tool",
    };

    const calls = msg.tool_calls orelse return writeMessage(jw, role, msg.content);

    // Assistant with tool_calls: content may be empty (the model only called
    // tools) but the field is required for the assistant role.
    try jw.beginObject();
    try jw.objectField("role");
    try jw.write(role);
    try jw.objectField("content");
    try jw.write(msg.content);
    try jw.objectField("tool_calls");
    try jw.beginArray();
    for (calls) |c| {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(c.id);
        try jw.objectField("type");
        try jw.write("function");
        try jw.objectField("function");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(c.name);
        // Chat Completions carries `arguments` as a JSON-encoded string,
        // not an embedded object.
        try jw.objectField("arguments");
        try jw.write(c.arguments);
        try jw.endObject();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

// ---- SSE event handling ----

/// Per-tool-call accumulator. Cloudflare/OpenAI Chat Completions stream
/// `tool_calls[i]` deltas where `i` is the tool slot inside the assistant
/// message; we map slot 0 → StreamEvent.index 1 (text occupies index 0).
const ToolAccum = struct {
    /// Whether tool_use_start has been emitted for this slot.
    started: bool = false,
    /// Buffered name/id so we can emit tool_use_start once both are seen.
    /// Some servers send id+name on the first delta with empty arguments;
    /// others split across deltas. We only emit start once we have a name.
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
};

const EventCtx = struct {
    gpa: std.mem.Allocator,
    user_callback: common.StreamEventCallback,
    user_context: ?*anyopaque,

    /// Has any text_delta been emitted? Used to decide whether to emit a
    /// block_stop for index 0 at end-of-stream.
    saw_text: bool = false,

    /// One slot per OpenAI tool_calls index, up to MAX_TOOL_SLOTS.
    tools: [MAX_TOOL_SLOTS]ToolAccum = @splat(.{}),
    tool_count: u32 = 0,

    /// Captured from the trailing event when stream_options.include_usage=true.
    usage: common.UsageStats = .{},

    /// Captured from any choice's finish_reason. Mapped to the StreamEvent's
    /// stop_reason string at flushTerminal time.
    finish_reason: std.ArrayList(u8) = .empty,

    /// Set if a callback returned false (abort). flushTerminal becomes a
    /// no-op so we don't keep dispatching after the agent loop bailed.
    aborted: bool = false,
    /// The [DONE] sentinel arrived.
    done: bool = false,
    failed: ?common.AIError = null,

    const MAX_TOOL_SLOTS = 16;

    fn deinit(self: *EventCtx) void {
        for (&self.tools) |*t| {
            t.id.deinit(self.gpa);
            t.name.deinit(self.gpa);
        }
        self.finish_reason.deinit(self.gpa);
    }

    /// Map an OpenAI tool_calls slot index (0-based) to the StreamEvent
    /// content-block index. Text always occupies index 0, so tool 0 → 1.
    fn toolBlockIndex(slot: u32) u32 {
        return slot + 1;
    }

    /// Called once at end-of-stream to emit synthetic block_stops for any
    /// open blocks and the final message_stop with stop_reason + usage.
    fn flushTerminal(self: *EventCtx) void {
        if (self.aborted) return;

        // Synthetic block_stop for text (index 0) if any text deltas fired.
        if (self.saw_text) {
            if (!self.user_callback(.{ .block_stop = .{ .index = 0 } }, self.user_context)) {
                self.aborted = true;
                return;
            }
        }

        // Synthetic block_stop for each emitted tool block.
        for (self.tools[0..self.tool_count], 0..) |t, slot| {
            if (!t.started) continue;
            if (!self.user_callback(.{ .block_stop = .{ .index = toolBlockIndex(@intCast(slot)) } }, self.user_context)) {
                self.aborted = true;
                return;
            }
        }

        // Map CF finish_reason to Anthropic-style stop_reason. The agent
        // loop only checks for emptiness vs presence; we still map known
        // values so debugging is less surprising.
        const sr: ?[]const u8 = if (self.finish_reason.items.len == 0)
            null
        else if (std.mem.eql(u8, self.finish_reason.items, "stop"))
            "end_turn"
        else if (std.mem.eql(u8, self.finish_reason.items, "tool_calls"))
            "tool_use"
        else if (std.mem.eql(u8, self.finish_reason.items, "length"))
            "max_tokens"
        else
            self.finish_reason.items;

        _ = self.user_callback(.{ .message_stop = .{
            .stop_reason = sr,
            .input_tokens = self.usage.input_tokens,
            .output_tokens = self.usage.output_tokens,
            .usage = self.usage,
        } }, self.user_context);
    }
};

fn eventStreamHandler(event: HttpClient.SseEvent, raw_ctx: ?*anyopaque) bool {
    const ctx: *EventCtx = @alignCast(@ptrCast(raw_ctx orelse return false));
    if (event.done) {
        ctx.done = true;
        return true;
    }
    if (ctx.aborted) return false;

    const parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa, event.data, .{}) catch |err| {
        if (err != error.OutOfMemory) return true;
        ctx.failed = common.AIError.OutOfMemory;
        return false;
    };
    defer parsed.deinit();

    if (parsed.value != .object) return true;
    const obj = parsed.value.object;

    // Usage may arrive on its own trailing event (CF's pattern with
    // include_usage=true) or alongside a final choice. Either way we
    // cache it and flushTerminal emits message_stop after the stream ends.
    if (obj.get("usage")) |usage_v| {
        if (usage_v == .object) {
            if (readU32(usage_v.object, "prompt_tokens")) |t| ctx.usage.input_tokens = t;
            if (readU32(usage_v.object, "completion_tokens")) |t| ctx.usage.output_tokens = t;
            if (common.jsonGetObject(usage_v.object, "prompt_tokens_details")) |d| {
                if (readU32(d, "cached_tokens")) |t| ctx.usage.cache_read_tokens = t;
            }
        }
    }

    const choices_v = obj.get("choices") orelse return true;
    if (choices_v != .array) return true;
    if (choices_v.array.items.len == 0) return true;

    const choice = choices_v.array.items[0];
    if (choice != .object) return true;

    if (choice.object.get("finish_reason")) |fr_v| {
        if (fr_v == .string and fr_v.string.len > 0) {
            ctx.finish_reason.clearRetainingCapacity();
            ctx.finish_reason.appendSlice(ctx.gpa, fr_v.string) catch return false;
        }
    }

    const delta_v = choice.object.get("delta") orelse return true;
    if (delta_v != .object) return true;
    const delta = delta_v.object;

    if (delta.get("content")) |content_v| {
        if (content_v == .string and content_v.string.len > 0) {
            ctx.saw_text = true;
            if (!ctx.user_callback(.{ .text_delta = .{
                .index = 0,
                .text = content_v.string,
            } }, ctx.user_context)) {
                ctx.aborted = true;
                return false;
            }
        }
    }

    if (delta.get("tool_calls")) |tcalls_v| {
        if (tcalls_v == .array) {
            for (tcalls_v.array.items) |tc| {
                if (tc != .object) continue;
                const slot = readU32(tc.object, "index") orelse continue;
                if (slot >= EventCtx.MAX_TOOL_SLOTS) continue;
                if (slot >= ctx.tool_count) ctx.tool_count = slot + 1;
                const accum = &ctx.tools[slot];

                if (tc.object.get("id")) |id_v| {
                    if (id_v == .string) accum.id.appendSlice(ctx.gpa, id_v.string) catch return false;
                }

                const fn_v = tc.object.get("function") orelse continue;
                if (fn_v != .object) continue;

                if (fn_v.object.get("name")) |name_v| {
                    if (name_v == .string and name_v.string.len > 0) {
                        accum.name.appendSlice(ctx.gpa, name_v.string) catch return false;
                    }
                }

                // Emit tool_use_start the first time we have a non-empty
                // name. The id may still be empty for some providers — pass
                // through whatever we have.
                if (!accum.started and accum.name.items.len > 0) {
                    accum.started = true;
                    if (!ctx.user_callback(.{ .tool_use_start = .{
                        .index = EventCtx.toolBlockIndex(slot),
                        .id = accum.id.items,
                        .name = accum.name.items,
                    } }, ctx.user_context)) {
                        ctx.aborted = true;
                        return false;
                    }
                }

                if (fn_v.object.get("arguments")) |args_v| {
                    if (args_v == .string and args_v.string.len > 0 and accum.started) {
                        if (!ctx.user_callback(.{ .tool_input_delta = .{
                            .index = EventCtx.toolBlockIndex(slot),
                            .partial_json = args_v.string,
                        } }, ctx.user_context)) {
                            ctx.aborted = true;
                            return false;
                        }
                    }
                }
            }
        }
    }

    return true;
}

fn readU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0 and i <= std.math.maxInt(u32)) @intCast(i) else null,
        else => null,
    };
}

test "CloudflareClient initialization" {
    const allocator = std.testing.allocator;
    var client = try CloudflareClient.init(allocator, .{
        .api_key = "test-token",
        .account_id = "test-account",
    });
    defer client.deinit();
    try std.testing.expectEqualStrings("test-token", client.api_key);
    try std.testing.expectEqualStrings("test-account", client.account_id);
    try std.testing.expectEqualStrings("https://api.cloudflare.com/client/v4", client.base_url);
}

test "Cloudflare H2: account_id must be a single path segment" {
    const allocator = std.testing.allocator;
    const hostile = [_][]const u8{ "../../user", "acct?x=1", "acct#", "a/b", "" };
    for (hostile) |account_id| {
        try std.testing.expectError(common.AIError.InvalidRequest, CloudflareClient.init(allocator, .{
            .api_key = "t",
            .account_id = account_id,
        }));
    }
}

test "Cloudflare payload M5/H5: hostile strings stay values, input_schema must be an object" {
    const allocator = std.testing.allocator;
    const hostile = "x\",\"model\":\"@cf/attacker\",\"y\":\"";
    var calls = [_]common.ToolCall{.{ .id = hostile, .name = "read", .arguments = "{\"path\":\"a\\\"b\"}", .allocator = allocator }};
    const context = [_]common.AIMessage{.{
        .id = "m1",
        .role = .assistant,
        .content = hostile,
        .timestamp = 0,
        .tool_calls = &calls,
        .allocator = allocator,
    }};
    const tools = [_]common.ToolDefinition{.{
        .name = "read",
        .description = hostile,
        .input_schema = "{\"type\":\"object\",\"properties\":{}}",
    }};
    const payload = try buildPayload(allocator, hostile, &context, .{
        .model = "@cf/google/gemma-4-26b-a4b-it",
        .system_prompt = hostile,
        .tools = &tools,
        .max_tokens = 256,
    });
    defer allocator.free(payload);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("@cf/google/gemma-4-26b-a4b-it", root.get("model").?.string);
    const messages = root.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    try std.testing.expectEqualStrings(hostile, messages[0].object.get("content").?.string);
    const call = messages[1].object.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings(hostile, call.get("id").?.string);
    try std.testing.expectEqualStrings("{\"path\":\"a\\\"b\"}", call.get("function").?.object.get("arguments").?.string);
    try std.testing.expectEqualStrings(hostile, messages[2].object.get("content").?.string);
    const params = root.get("tools").?.array.items[0].object.get("function").?.object.get("parameters").?;
    try std.testing.expectEqualStrings("object", params.object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 256), root.get("max_completion_tokens").?.integer);

    const bad_tools = [_]common.ToolDefinition{.{ .name = "x", .description = "", .input_schema = "{}},{\"injected\":1" }};
    try std.testing.expectError(common.AIError.InvalidRequest, buildPayload(allocator, "hi", &.{}, .{
        .model = "m",
        .tools = &bad_tools,
    }));
}

const test_server = @import("test_server.zig");

test "Cloudflare N11: hostile chat-completions stream chunks are skipped, never trusted" {
    const allocator = std.testing.allocator;
    var log: test_server.EventLog = .{};
    var ctx: EventCtx = .{ .gpa = allocator, .user_callback = test_server.EventLog.record, .user_context = &log };
    defer ctx.deinit();
    const hostile = test_server.non_object_events ++ [_][]const u8{
        "{\"choices\":\"x\"}",
        "{\"choices\":[]}",
        "{\"choices\":[1]}",
        "{\"choices\":[{\"delta\":\"x\",\"finish_reason\":5}]}",
        "{\"choices\":[{\"delta\":{\"content\":7,\"tool_calls\":\"x\"}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[1,{\"index\":-1},{\"index\":99999999999},{\"index\":1000},{\"index\":0,\"id\":5,\"function\":\"x\"}]}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":3,\"arguments\":[]}}]}}]}",
        "{\"usage\":{\"prompt_tokens\":99999999999,\"completion_tokens\":-1},\"choices\":[]}",
        "{\"usage\":[1],\"choices\":[]}",
    };
    for (hostile) |data| {
        try std.testing.expect(eventStreamHandler(.{ .data = data, .done = false }, &ctx));
    }
    try std.testing.expectEqual(@as(usize, 0), log.content());
    try std.testing.expectEqual(@as(u32, 0), ctx.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 0), ctx.usage.output_tokens);
    try std.testing.expectEqual(@as(usize, 0), ctx.finish_reason.items.len);
}
