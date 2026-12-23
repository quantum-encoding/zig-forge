// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! xAI Grok client, on the Responses API.
//!
//! Models: https://docs.grok.com/developers/models

const std = @import("std");
const HttpClient = @import("../http_client.zig").HttpClient;
const common = @import("common.zig");
const exchange = @import("exchange.zig");
const multipart = @import("../multipart.zig");
const responses = @import("responses.zig");

fn jsonHeaders(auth: []const u8) [2]std.http.Header {
    return .{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Authorization", .value = auth },
    };
}

pub const GrokClient = struct {
    http_client: HttpClient,
    api_key: []const u8,
    base_url: []const u8,
    allocator: std.mem.Allocator,

    pub const DEFAULT_BASE_URL = "https://api.grok.com/v1";

    pub const Config = struct {
        api_key: []const u8,
        base_url: []const u8 = DEFAULT_BASE_URL,
    };

    /// Grok models. Any other id can be passed in `RequestConfig.model`.
    pub const Models = struct {
        /// Text, code and everything without a dedicated model.
        pub const GROK_4_7 = "grok-4.7";
        pub const GROK_4_6 = "grok-4.6";
        pub const GROK_4_5 = "grok-4.5";
        /// The only one whose reasoning can be turned off.
        pub const GROK_4_3 = "grok-4.3";
        // Images and video (`/images`, `/videos`; not served by this client)
        pub const IMAGE_2 = "grok-imagine-image-2.0";
        pub const IMAGE = "grok-imagine-image";
        pub const VIDEO_1_5 = "grok-imagine-video-1.5";
        pub const VIDEO_1_5_LITE = "grok-imagine-video-1.5-lite";
        pub const VIDEO = "grok-imagine-video";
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
        return self.sendMessageWithContext(prompt, &.{}, config);
    }

    /// Send a message after the conversation in `context`. An empty `prompt`
    /// adds nothing: the context already ends with the user's turn, as after
    /// tool results.
    pub fn sendMessageWithContext(
        self: *GrokClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
    ) !common.AIResponse {
        const started = std.Io.Timestamp.now(self.http_client.io(), .awake);
        const payload = try responses.buildPayload(self.allocator, .xai, prompt, context, config, false);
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
        const citations = try self.parseCitations(parsed.value);
        errdefer if (citations) |list| {
            for (list) |url| self.allocator.free(url);
            self.allocator.free(list);
        };
        const inline_citations = try self.parseInlineCitations(common.jsonGetArray(parsed.value.object, "output") orelse &.{});
        errdefer if (inline_citations) |list| {
            for (list) |*c| c.deinit();
            self.allocator.free(list);
        };
        var response = try reply.finish(self.http_client.io(), started, config.model, "grok");
        response.citations = citations;
        response.inline_citations = inline_citations;
        return response;
    }

    /// Stream the reply's text to `callback`.
    pub fn sendMessageStreaming(
        self: *GrokClient,
        prompt: []const u8,
        config: common.RequestConfig,
        callback: common.StreamCallback,
        cb_context: ?*anyopaque,
    ) !void {
        return self.sendMessageStreamingWithContext(prompt, &.{}, config, callback, cb_context);
    }

    /// Stream the reply's text to `callback`, after a conversation.
    pub fn sendMessageStreamingWithContext(
        self: *GrokClient,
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
        self: *GrokClient,
        prompt: []const u8,
        context: []const common.AIMessage,
        config: common.RequestConfig,
        callback: common.StreamEventCallback,
        cb_context: ?*anyopaque,
    ) !void {
        const payload = try responses.buildPayload(self.allocator, .xai, prompt, context, config, true);
        defer self.allocator.free(payload);
        const endpoint = try std.fmt.allocPrint(self.allocator, "{s}/responses", .{self.base_url});
        defer self.allocator.free(endpoint);
        const auth = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.api_key});
        defer self.allocator.free(auth);
        var reader: responses.StreamReader = .init(self.allocator, .xai, callback, cb_context);
        defer reader.deinit();
        return exchange.streamEvents(&self.http_client, config, endpoint, &jsonHeaders(auth), payload, &reader);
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
            return exchange.failure(&self.http_client, response.status, response.body);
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
            return exchange.failure(&self.http_client, response.status, response.body);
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
            return exchange.failure(&self.http_client, response.status, response.body);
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

    /// Everyday work, at the model's own reasoning effort.
    pub fn defaultConfig() common.RequestConfig {
        return .{ .model = Models.GROK_4_7, .max_tokens = 65536 };
    }

    /// Hard problems.
    pub fn reasoningConfig() common.RequestConfig {
        return .{ .model = Models.GROK_4_7, .max_tokens = 65536, .reasoning_effort = .xhigh };
    }

    /// Quick answers: the least reasoning the model allows.
    pub fn fastConfig() common.RequestConfig {
        return .{ .model = Models.GROK_4_7, .max_tokens = 65536, .reasoning_effort = .low };
    }
};

test "GrokClient initialization" {
    const allocator = std.testing.allocator;

    var client = try GrokClient.init(allocator, "test-key");
    defer client.deinit();

    try std.testing.expectEqualStrings("test-key", client.api_key);
}

test "Grok config helpers name models and efforts the reasoning guide lists" {
    // https://docs.grok.com/developers/model-capabilities/text/reasoning:
    // grok-4.7 takes low, medium, high or xhigh, and refuses "none".
    try std.testing.expectEqualStrings("grok-4.7", GrokClient.defaultConfig().model);
    try std.testing.expectEqual(null, GrokClient.defaultConfig().reasoning_effort);
    try std.testing.expectEqual(common.ReasoningEffort.xhigh, GrokClient.reasoningConfig().reasoning_effort.?);
    try std.testing.expectEqual(common.ReasoningEffort.low, GrokClient.fastConfig().reasoning_effort.?);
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
    {
        var reader: responses.StreamReader = .init(std.testing.allocator, .xai, test_server.EventLog.record, &log);
        defer reader.deinit();
        for (test_server.non_object_events ++ test_server.responses_hostile_events) |data| {
            try std.testing.expect(responses.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
        }
        try std.testing.expectEqual(@as(usize, 0), log.content());
    }
    for (test_server.responses_completed_hostile) |data| {
        log = .{};
        var reader: responses.StreamReader = .init(std.testing.allocator, .xai, test_server.EventLog.record, &log);
        defer reader.deinit();
        try std.testing.expect(!responses.StreamReader.onEvent(.{ .data = data, .done = false }, &reader));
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
