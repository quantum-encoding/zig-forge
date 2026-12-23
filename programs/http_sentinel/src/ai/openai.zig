// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! OpenAI client, on the Responses API.
//!
//! Models: https://developers.openai.com/api/docs/models

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");
const responses = @import("responses.zig");

fn jsonHeaders(auth: []const u8) [2]std.http.Header {
    return .{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth },
    };
}

pub const OpenAIClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    base_url: []const u8,
    allocator: std.mem.Allocator,

    pub const DEFAULT_BASE_URL = "https://api.openai.com/v1";

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// OpenAI models. Any other id can be passed in `RequestConfig.model`.
    pub const Models = struct {
        /// Flagship: the hardest reasoning and coding.
        pub const GPT_6_3_ASTRA = "gpt-6.3-astra";
        pub const GPT_6_2_ASTRA = "gpt-6.2-astra";
        pub const GPT_6_ASTRA = "gpt-6-astra";
        /// Everyday work, from coding to agents at scale.
        pub const GPT_6_2_SOL = "gpt-6.2-sol";
        pub const GPT_6_1_SOL = "gpt-6.1-sol";
        pub const GPT_6_SOL = "gpt-6-sol";
        /// Visual reasoning and computer use.
        pub const GPT_6_1_TERRA = "gpt-6.1-terra";
        /// High volume at the lowest cost.
        pub const GPT_6_LUNA = "gpt-6-luna";
        // Previous generation, still served.
        pub const GPT_5_6_SOL = "gpt-5.6-sol";
        pub const GPT_5_6_TERRA = "gpt-5.6-terra";
        pub const GPT_5_6_LUNA = "gpt-5.6-luna";
    };

    pub fn init(allocator: std.mem.Allocator, api_key: []const u8) !OpenAIClient {
        return initWithConfig(allocator, .{ .api_key = api_key });
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: Config) !OpenAIClient {
        return .{
            .http_client = try HttpClient.init(allocator),
            .api_key = config.api_key,
            .base_url = config.base_url,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *OpenAIClient) void {
        self.http_client.deinit();
    }

    /// Send a single message
    pub fn sendMessage(
        self: *OpenAIClient,
        prompt: []const u8,
        config: common.RequestConfig,
    ) !common.AIResponse {
        return self.sendMessageWithContext(prompt, &.{}, config);
    }

    /// Send a message after the conversation in `context`. An empty `prompt`
    /// adds nothing: the context already ends with the user's turn, as after
    /// tool results.
    pub fn sendMessageWithContext(
        self: *OpenAIClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        const started = std.Io.Timestamp.now(self.http_client.io(), .awake);
        const payload = try responses.buildPayload(self.allocator, .openai, prompt, context, config, false);
        defer self.allocator.free(payload);
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{self.base_url});
        defer self.allocator.free(endpoint);
        const auth = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth);
        const body = try exchange.postJson(&self.http_client, config, endpoint, &jsonHeaders(auth), payload);
        defer self.allocator.free(body);

        const parsed = try exchange.parseObject(self.allocator, body);
        defer parsed.deinit();
        var reply = responses.parseReply(self.allocator, parsed.value.object) catch |err| {
            // The body says why, for a response that failed upstream.
            self.http_client.captureError(body);
            return err;
        };
        defer reply.deinit();
        return reply.finish(self.http_client.io(), started, config.model, "openai");
    }

    /// Stream the reply's text to `callback`.
    pub fn sendMessageStreaming(
        self: *OpenAIClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        return self.sendMessageStreamingWithContext(prompt, &.{}, config, callback, cb_context);
    }

    /// Stream the reply's text to `callback`, after a conversation.
    pub fn sendMessageStreamingWithContext(
        self: *OpenAIClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        var text: exchange.TextOnly = .{ .callback = callback, .context = cb_context };
        return self.sendMessageStreamingWithEvents(prompt, context, config, exchange.TextOnly.onEvent, &text);
    }

    /// Stream the reply as structured events, for an agent loop. See
    /// `common.StreamEvent`; slices inside events are transient.
    pub fn sendMessageStreamingWithEvents(
        self: *OpenAIClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        const payload = try responses.buildPayload(self.allocator, .openai, prompt, context, config, true);
        defer self.allocator.free(payload);
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{self.base_url});
        defer self.allocator.free(endpoint);
        const auth = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth);
        var reader: responses.StreamReader = .init(self.allocator, .openai, callback, cb_context);
        defer reader.deinit();
        return exchange.streamEvents(&self.http_client, config, endpoint, &jsonHeaders(auth), payload, &reader);
    }

    /// Everyday work, at the model's own reasoning effort.
    pub fn defaultConfig() common.RequestConfig {
        return .{ .model = Models.GPT_6_2_SOL, .max_tokens = 65536 };
    }

    /// Hard problems.
    pub fn reasoningConfig() common.RequestConfig {
        return .{ .model = Models.GPT_6_3_ASTRA, .max_tokens = 65536, .reasoning_effort = .high };
    }

    /// The hardest problems, where time and cost do not matter.
    pub fn maxReasoningConfig() common.RequestConfig {
        return .{ .model = Models.GPT_6_3_ASTRA, .max_tokens = 128000, .reasoning_effort = .max };
    }

    /// Coding, with terse prose.
    pub fn codexConfig() common.RequestConfig {
        return .{ .model = Models.GPT_6_3_ASTRA, .max_tokens = 65536, .verbosity = .low };
    }

    /// High volume at the lowest cost, without reasoning.
    pub fn nanoConfig() common.RequestConfig {
        return .{ .model = Models.GPT_6_LUNA, .max_tokens = 65536, .reasoning_effort = .none, .verbosity = .low };
    }
};

test "OpenAIClient initialization" {
    const allocator = std.testing.allocator;

    var client = try OpenAIClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "OpenAI config helpers name models and efforts the model pages list" {
    // https://developers.openai.com/api/docs/models/gpt-6.3-astra: low, medium,
    // high, xhigh or max. gpt-6-luna: none to max.
    try std.testing.expectEqualStrings("gpt-6.2-sol", OpenAIClient.defaultConfig().model);
    try std.testing.expectEqual(null, OpenAIClient.defaultConfig().reasoning_effort);
    try std.testing.expectEqualStrings("gpt-6.3-astra", OpenAIClient.reasoningConfig().model);
    try std.testing.expectEqual(common.ReasoningEffort.max, OpenAIClient.maxReasoningConfig().reasoning_effort.?);
    try std.testing.expectEqualStrings("gpt-6.3-astra", OpenAIClient.codexConfig().model);
    try std.testing.expectEqualStrings("gpt-6-luna", OpenAIClient.nanoConfig().model);
    try std.testing.expectEqual(common.ReasoningEffort.none, OpenAIClient.nanoConfig().reasoning_effort.?);
}

// ── Provider goldens ────────────────────────────────────────────────────
//
// Response bodies copied verbatim from OpenAI's API reference, "Create a
// model response", https://platform.openai.com/docs/api-reference/responses/create
// (fetched 2026-12-14): the "Text input" and "Web search" examples. A
// loopback server replays each to the public `sendMessage`.

const test_server = @import("test_server.zig");

const doc_text_input_response =
    \\{
    \\  "id": "resp_67ccd2bed1ec8190b14f964abc0542670bb6a6b452d3795b",
    \\  "object": "response",
    \\  "access_programs": null,
    \\  "created_at": 1741476542,
    \\  "status": "completed",
    \\  "completed_at": 1741476543,
    \\  "error": null,
    \\  "incomplete_details": null,
    \\  "instructions": null,
    \\  "max_output_tokens": null,
    \\  "model": "gpt-6.3-astra",
    \\  "output": [
    \\    {
    \\      "type": "message",
    \\      "id": "msg_67ccd2bf17f0819081ff3bb2cf6508e60bb6a6b452d3795b",
    \\      "status": "completed",
    \\      "role": "assistant",
    \\      "content": [
    \\        {
    \\          "type": "output_text",
    \\          "text": "In a peaceful grove beneath a silver moon, a unicorn named Lumina discovered a hidden pool that reflected the stars. As she dipped her horn into the water, the pool began to shimmer, revealing a pathway to a magical realm of endless night skies. Filled with wonder, Lumina whispered a wish for all who dream to find their own hidden magic, and as she glanced back, her hoofprints sparkled like stardust.",
    \\          "annotations": [],
    \\          "logprobs": []
    \\        }
    \\      ]
    \\    }
    \\  ],
    \\  "parallel_tool_calls": true,
    \\  "previous_response_id": null,
    \\  "reasoning": {
    \\    "effort": null,
    \\    "summary": null
    \\  },
    \\  "store": true,
    \\  "temperature": 1.0,
    \\  "text": {
    \\    "format": {
    \\      "type": "text"
    \\    }
    \\  },
    \\  "tool_choice": "auto",
    \\  "tools": [],
    \\  "top_p": 1.0,
    \\  "truncation": "disabled",
    \\  "usage": {
    \\    "input_tokens": 36,
    \\    "input_tokens_details": {
    \\      "cached_tokens": 0,
    \\      "cache_write_tokens": 0
    \\    },
    \\    "output_tokens": 87,
    \\    "output_tokens_details": {
    \\      "reasoning_tokens": 0
    \\    },
    \\    "total_tokens": 123
    \\  },
    \\  "user": null,
    \\  "metadata": {}
    \\}
;

const doc_web_search_response =
    \\{
    \\  "id": "resp_67ccf18ef5fc8190b16dbee19bc54e5f087bb177ab789d5c",
    \\  "object": "response",
    \\  "access_programs": null,
    \\  "created_at": 1741484430,
    \\  "status": "completed",
    \\  "completed_at": 1741484431,
    \\  "error": null,
    \\  "incomplete_details": null,
    \\  "instructions": null,
    \\  "max_output_tokens": null,
    \\  "model": "gpt-6.3-astra",
    \\  "output": [
    \\    {
    \\      "type": "web_search_call",
    \\      "id": "ws_67ccf18f64008190a39b619f4c8455ef087bb177ab789d5c",
    \\      "status": "completed"
    \\    },
    \\    {
    \\      "type": "message",
    \\      "id": "msg_67ccf190ca3881909d433c50b1f6357e087bb177ab789d5c",
    \\      "status": "completed",
    \\      "role": "assistant",
    \\      "content": [
    \\        {
    \\          "type": "output_text",
    \\          "text": "As of today, March 9, 2025, one notable positive news story...",
    \\          "annotations": [
    \\            {
    \\              "type": "url_citation",
    \\              "start_index": 442,
    \\              "end_index": 557,
    \\              "url": "https://.../?utm_source=chatgpt.com",
    \\              "title": "..."
    \\            },
    \\            {
    \\              "type": "url_citation",
    \\              "start_index": 962,
    \\              "end_index": 1077,
    \\              "url": "https://.../?utm_source=chatgpt.com",
    \\              "title": "..."
    \\            },
    \\            {
    \\              "type": "url_citation",
    \\              "start_index": 1336,
    \\              "end_index": 1451,
    \\              "url": "https://.../?utm_source=chatgpt.com",
    \\              "title": "..."
    \\            }
    \\          ],
    \\          "logprobs": []
    \\        }
    \\      ]
    \\    }
    \\  ],
    \\  "parallel_tool_calls": true,
    \\  "previous_response_id": null,
    \\  "reasoning": {
    \\    "effort": null,
    \\    "summary": null
    \\  },
    \\  "store": true,
    \\  "temperature": 1.0,
    \\  "text": {
    \\    "format": {
    \\      "type": "text"
    \\    }
    \\  },
    \\  "tool_choice": "auto",
    \\  "tools": [
    \\    {
    \\      "type": "web_search_preview",
    \\      "domains": [],
    \\      "search_context_size": "medium",
    \\      "user_location": {
    \\        "type": "approximate",
    \\        "city": null,
    \\        "country": "US",
    \\        "region": null,
    \\        "timezone": null
    \\      }
    \\    }
    \\  ],
    \\  "top_p": 1.0,
    \\  "truncation": "disabled",
    \\  "usage": {
    \\    "input_tokens": 328,
    \\    "input_tokens_details": {
    \\      "cached_tokens": 0,
    \\      "cache_write_tokens": 0
    \\    },
    \\    "output_tokens": 356,
    \\    "output_tokens_details": {
    \\      "reasoning_tokens": 0
    \\    },
    \\    "total_tokens": 684
    \\  },
    \\  "user": null,
    \\  "metadata": {}
    \\}
;

const OpenAIGolden = struct {
    body: []const u8,
    prompt: []const u8,
    id: []const u8,
    text: []const u8,
    input_tokens: u32,
    output_tokens: u32,
};

fn expectOpenAIGolden(comptime golden: OpenAIGolden) !void {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();

    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okJson(golden.body));
    defer server.deinit();

    var base_buf: [64]u8 = undefined;
    var client = try OpenAIClient.initWithConfig(allocator, .{
        .api_key = "sk-test",
        .base_url = try server.url(&base_buf, "/v1"),
    });
    defer client.deinit();

    var response = client.sendMessage(golden.prompt, .{ .model = "gpt-6.3-astra" }) catch |err| {
        server.join() catch {};
        return err;
    };
    defer response.deinit();
    try server.join();

    try std.testing.expectEqualStrings(golden.id, response.message.id);
    try std.testing.expectEqualStrings(golden.text, response.message.content);
    try std.testing.expectEqualStrings("completed", response.metadata.stop_reason.?);
    try std.testing.expectEqual(golden.input_tokens, response.usage.input_tokens);
    try std.testing.expectEqual(golden.output_tokens, response.usage.output_tokens);

    // Documented request: POST /v1/responses, bearer key, {model, input}.
    try std.testing.expectEqualStrings("/v1/responses", server.target());
    try std.testing.expectEqualStrings("Bearer sk-test", server.header("authorization").?);
    const sent = try std.json.parseFromSlice(std.json.Value, allocator, server.body, .{});
    defer sent.deinit();
    try std.testing.expectEqualStrings("gpt-6.3-astra", sent.value.object.get("model").?.string);
    try std.testing.expectEqualStrings(golden.prompt, sent.value.object.get("input").?.string);
}

test "OpenAI golden: documented text-input response (resp_67ccd2be…)" {
    try expectOpenAIGolden(.{
        .body = doc_text_input_response,
        .prompt = "Tell me a three sentence bedtime story about a unicorn.",
        .id = "resp_67ccd2bed1ec8190b14f964abc0542670bb6a6b452d3795b",
        .text = "In a peaceful grove beneath a silver moon, a unicorn named Lumina discovered a hidden pool that reflected the stars. As she dipped her horn into the water, the pool began to shimmer, revealing a pathway to a magical realm of endless night skies. Filled with wonder, Lumina whispered a wish for all who dream to find their own hidden magic, and as she glanced back, her hoofprints sparkled like stardust.",
        .input_tokens = 36,
        .output_tokens = 87,
    });
}

test "OpenAI golden: documented web-search response skips the web_search_call item (resp_67ccf18e…)" {
    try expectOpenAIGolden(.{
        .body = doc_web_search_response,
        .prompt = "What was a positive news story from today?",
        .id = "resp_67ccf18ef5fc8190b16dbee19bc54e5f087bb177ab789d5c",
        .text = "As of today, March 9, 2025, one notable positive news story...",
        .input_tokens = 328,
        .output_tokens = 356,
    });
}

test "OpenAI M5: hostile tool schema is refused on the tools and streaming paths" {
    const allocator = std.testing.allocator;
    const fx = common.m5_fixtures;
    var client = try OpenAIClient.initWithConfig(allocator, .{ .api_key = "k", .base_url = "http://127.0.0.1:9/v1" });
    defer client.deinit();
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessage("hi", .{ .model = "gpt-5", .tools = &fx.bad_tools }));
    try std.testing.expectError(common.AIError.InvalidRequest, client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "gpt-5", .tools = &fx.bad_tools }, fx.ignoreEvent, null));
}

fn openaiSend(comptime wire: []const u8, config: common.RequestConfig) !common.AIResponse {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), wire);
    defer server.deinit();
    var base_buf: [64]u8 = undefined;
    var client = try OpenAIClient.initWithConfig(allocator, .{ .api_key = "sk-test", .base_url = try server.url(&base_buf, "") });
    defer client.deinit();
    const result = client.sendMessage("hi", config);
    server.join() catch {};
    return result;
}

test "OpenAI N11: hostile Responses API stream events are skipped, never trusted" {
    var log: test_server.EventLog = .{};
    {
        var reader: responses.StreamReader = .init(std.testing.allocator, .openai, test_server.EventLog.record, &log);
        defer reader.deinit();
        for (test_server.non_object_events ++ test_server.responses_hostile_events) |data| {
            try std.testing.expect(responses.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
        }
        try std.testing.expectEqual(@as(usize, 0), log.content());
    }
    for (test_server.responses_completed_hostile) |data| {
        log = .{};
        var reader: responses.StreamReader = .init(std.testing.allocator, .openai, test_server.EventLog.record, &log);
        defer reader.deinit();
        try std.testing.expect(!responses.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
        try std.testing.expectEqual(@as(usize, 1), log.message_stop);
        try std.testing.expectEqual(@as(u32, 0), log.input_tokens);
        try std.testing.expectEqual(@as(u32, 0), log.output_tokens);
        try std.testing.expect(!log.stop_reason_seen);
    }
}

test "OpenAI N11: hostile tool-call bodies give InvalidResponse or the valid call, never a crash" {
    var config = OpenAIClient.defaultConfig();
    config.tools = &.{.{ .name = "h", .description = "d", .input_schema = "{\"type\":\"object\"}" }};
    try std.testing.expectError(common.AIError.InvalidResponse, openaiSend(test_server.okJson("[]"), config));
    try std.testing.expectError(common.AIError.InvalidResponse, openaiSend(test_server.okJson("{\"output\":{}}"), config));

    var response = try openaiSend(test_server.okJson(test_server.responses_hostile_tool_body), config);
    defer response.deinit();
    const calls = response.message.tool_calls.?;
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("d", calls[0].id);
    try std.testing.expectEqualStrings("h", calls[0].name);
    try std.testing.expectEqual(@as(u32, 0), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 0), response.usage.output_tokens);

    var text_response = try openaiSend(test_server.okJson(test_server.responses_hostile_body), config);
    defer text_response.deinit();
    try std.testing.expectEqualStrings("ok", text_response.message.content);
    try std.testing.expect(text_response.metadata.stop_reason == null);
    try std.testing.expect(!std.mem.eql(u8, text_response.message.id, "7"));
}

test "OpenAI N11: a hostile text stream yields only its well-formed delta" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var server: test_server.Server = undefined;
    try server.start(allocator, threaded.io(), test_server.okEventStream(
        "data: [1]\n\ndata: {\"type\":\"response.output_text.delta\",\"delta\":[\"x\"]}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}\n\ndata: [DONE]\n\n",
    ));
    defer server.deinit();
    var base_buf: [64]u8 = undefined;
    var client = try OpenAIClient.initWithConfig(allocator, .{ .api_key = "sk-test", .base_url = try server.url(&base_buf, "") });
    defer client.deinit();
    var text: test_server.TextLog = .{};
    try client.sendMessageStreaming("hi", OpenAIClient.defaultConfig(), test_server.TextLog.record, &text);
    server.join() catch {};
    try std.testing.expectEqualStrings("ok", text.written());
    try std.testing.expectEqual(@as(usize, 1), text.calls);
}
