// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! The provider clients over loopback: streams, tool loops, usage and request
//! bodies. Replies marked "published" are copied from the provider's own
//! documentation (`ai/testdata/README.md` lists the pages); what is sent is
//! checked against the documented request fields.

const std = @import("std");
const ai = @import("ai.zig");
const common = @import("ai/common.zig");
const script = @import("testing/script_server.zig");

const gpa = std.testing.allocator;

/// A server that answers each request with the next of `bodies`, each on its
/// own connection.
const Provider = struct {
    threaded: std.Io.Threaded,
    server: *script.Server,
    wires: std.ArrayList([]u8) = .empty,
    steps: std.ArrayList([1]script.Step) = .empty,
    scripts: std.ArrayList([]const script.Step) = .empty,
    base: [64]u8 = undefined,

    const Kind = enum { json, events };

    fn init(self: *Provider, kind: Kind, bodies: []const []const u8) !void {
        self.* = .{ .threaded = .init(gpa, .{}), .server = undefined };
        for (bodies) |body| {
            const wire = try std.fmt.allocPrint(gpa, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
                if (kind == .json) "application/json" else "text/event-stream", body.len, body,
            });
            try self.wires.append(gpa, wire);
            try self.steps.append(gpa, .{.{ .respond = wire }});
        }
        for (self.steps.items) |*s| try self.scripts.append(gpa, s);
        self.server = try script.Server.start(gpa, self.threaded.io(), self.scripts.items);
    }
    fn deinit(self: *Provider) void {
        self.server.finish();
        for (self.wires.items) |w| gpa.free(w);
        self.wires.deinit(gpa);
        self.steps.deinit(gpa);
        self.scripts.deinit(gpa);
        self.threaded.deinit();
    }
    fn url(self: *Provider) []const u8 {
        return std.fmt.bufPrint(&self.base, "http://127.0.0.1:{d}", .{self.server.port}) catch "";
    }
    /// The body of request `i`, parsed.
    fn sent(self: *Provider, i: usize) !std.json.Parsed(std.json.Value) {
        const bytes = self.server.request(i).bytes;
        const at = std.mem.indexOf(u8, bytes, "\r\n\r\n").? + 4;
        return std.json.parseFromSlice(std.json.Value, gpa, bytes[at..], .{});
    }
};

/// Everything a stream delivered.
const Recorder = struct {
    text: std.ArrayList(u8) = .empty,
    tool_id: [64]u8 = undefined,
    tool_id_len: usize = 0,
    tool_name: [64]u8 = undefined,
    tool_name_len: usize = 0,
    starts: usize = 0,
    input: std.ArrayList(u8) = .empty,
    stops: usize = 0,
    stop_reason: [32]u8 = undefined,
    stop_reason_len: usize = 0,
    usage: common.UsageStats = .{},
    content: ?common.ProviderContent = null,

    fn deinit(self: *Recorder) void {
        self.text.deinit(gpa);
        self.input.deinit(gpa);
        if (self.content) |c| {
            gpa.free(c.provider);
            gpa.free(c.json);
        }
    }
    fn keep(buffer: []u8, len: *usize, text: []const u8) void {
        len.* = @min(buffer.len, text.len);
        @memcpy(buffer[0..len.*], text[0..len.*]);
    }
    fn record(self: *Recorder, event: common.StreamEvent) !void {
        switch (event) {
            .text_delta => |d| try self.text.appendSlice(gpa, d.text),
            .tool_use_start => |t| {
                self.starts += 1;
                keep(&self.tool_id, &self.tool_id_len, t.id);
                keep(&self.tool_name, &self.tool_name_len, t.name);
            },
            .tool_input_delta => |d| try self.input.appendSlice(gpa, d.partial_json),
            .block_stop => {},
            .message_stop => |m| {
                self.stops += 1;
                keep(&self.stop_reason, &self.stop_reason_len, m.stop_reason orelse "");
                self.usage = m.usage;
                try std.testing.expectEqual(m.usage.input_tokens, m.input_tokens);
                try std.testing.expectEqual(m.usage.output_tokens, m.output_tokens);
                if (m.provider_content) |json| self.content = .{ .provider = try gpa.dupe(u8, m.provider), .json = try gpa.dupe(u8, json) };
            },
        }
    }
    fn onEvent(event: common.StreamEvent, raw: ?*anyopaque) bool {
        const self: *Recorder = @ptrCast(@alignCast(raw.?));
        self.record(event) catch return false;
        return true;
    }
    fn expectTool(self: *const Recorder, id: []const u8, name: []const u8, input: []const u8) !void {
        try std.testing.expectEqual(@as(usize, 1), self.starts);
        try std.testing.expectEqualStrings(id, self.tool_id[0..self.tool_id_len]);
        try std.testing.expectEqualStrings(name, self.tool_name[0..self.tool_name_len]);
        try std.testing.expectEqualStrings(input, self.input.items);
    }
    fn expectStop(self: *const Recorder, reason: []const u8) !void {
        try std.testing.expectEqual(@as(usize, 1), self.stops);
        try std.testing.expectEqualStrings(reason, self.stop_reason[0..self.stop_reason_len]);
    }
};

fn message(role: common.MessageRole, content: []const u8) common.AIMessage {
    return .{ .id = "", .role = role, .content = content, .timestamp = 0, .allocator = gpa };
}

fn toolResult(id: []const u8, content: []const u8) common.ToolResult {
    return .{ .tool_call_id = id, .content = content, .allocator = gpa };
}

const weather_tool = [_]common.ToolDefinition{.{
    .name = "get_weather",
    .description = "Get the current weather in a given location",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"location\":{\"type\":\"string\"}},\"required\":[\"location\"]}",
}};

fn expectJson(expected: []const u8, actual: std.json.Value) !void {
    const text = try std.json.Stringify.valueAlloc(gpa, actual, .{});
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

// ---------------------------------------------------------------------------
// Anthropic Messages (Claude, DeepSeek)
// ---------------------------------------------------------------------------

test "Anthropic stream, published: text, one tool call, one message_stop with the usage of both events" {
    var p: Provider = undefined;
    try p.init(.events, &.{@embedFile("ai/testdata/anthropic-stream-tool-use.sse")});
    defer p.deinit();
    var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try client.client.sendMessageStreamingWithEvents("What is the weather like in San Francisco?", &.{}, .{ .model = "claude-opus-5", .tools = &weather_tool }, Recorder.onEvent, &r);
    try std.testing.expectEqualStrings("Okay, let's check the weather for San Francisco, CA:", r.text.items);
    try r.expectTool("toolu_01T1x1fJ34qAmk2tNTrN7Up6", "get_weather", "{\"location\": \"San Francisco, CA\"}");
    try r.expectStop("tool_use");
    // message_start: 472 in; message_delta, cumulative: 89 out.
    try std.testing.expectEqual(@as(u32, 472), r.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 89), r.usage.output_tokens);
    try std.testing.expectEqual(null, r.content);
}

test "Anthropic stream, published: the thinking block is kept out of the text and goes back unchanged" {
    var p: Provider = undefined;
    try p.init(.events, &.{ @embedFile("ai/testdata/anthropic-stream-thinking.sse"), @embedFile("ai/testdata/anthropic-stream-thinking.sse") });
    defer p.deinit();
    var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try client.client.sendMessageStreamingWithEvents("Plan a no-downtime move of a 2 TB orders table.", &.{}, .{ .model = "claude-opus-5-6" }, Recorder.onEvent, &r);
    const text = "# No-downtime move of a 2 TB orders table\n\nI'm assuming Postgres or MySQL...";
    try std.testing.expectEqualStrings(text, r.text.items);
    try r.expectStop("end_turn");

    var history = [_]common.AIMessage{ message(.user, "Plan a no-downtime move of a 2 TB orders table."), message(.assistant, r.text.items) };
    history[1].provider_content = r.content.?;
    var second: Recorder = .{};
    defer second.deinit();
    try client.client.sendMessageStreamingWithEvents("Go on.", &history, .{ .model = "claude-opus-5-6" }, Recorder.onEvent, &second);
    const body = try p.sent(1);
    defer body.deinit();
    const turn = body.value.object.get("messages").?.array.items[1].object;
    try std.testing.expectEqualStrings("assistant", turn.get("role").?.string);
    const blocks = turn.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqualStrings("thinking", blocks[0].object.get("type").?.string);
    try std.testing.expect(std.mem.startsWith(u8, blocks[0].object.get("thinking").?.string, "I need to plan a zero-downtime move"));
    try std.testing.expectEqualStrings("EqQBCgIYAhIM1gbcDa9GJwZA2b3hGgxBdjrkzLoky3dl1pkiMOYds...", blocks[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings(text, blocks[1].object.get("text").?.string);
}

test "a buffered reply with reasoning keeps the whole turn; one without keeps none" {
    const thinking =
        \\[{"type":"thinking","thinking":"","signature":"EqQB"},{"type":"text","text":"C"}]
    ;
    var p: Provider = undefined;
    try p.init(.json, &.{
        "{\"id\":\"m1\",\"content\":" ++ thinking ++ ",\"stop_reason\":\"end_turn\"}",
        \\{"id":"m2","content":[{"type":"text","text":"C"}],"stop_reason":"end_turn"}
        ,
        \\{"id":"r1","status":"completed","output":[{"id":"rs_1","type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"C"}]}]}
    });
    defer p.deinit();
    var claude = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer claude.deinit();
    var first = try claude.sendMessage("a", .{ .model = "claude-opus-5-6" });
    defer first.deinit();
    try std.testing.expectEqualStrings("C", first.message.content);
    try std.testing.expectEqualStrings(thinking, first.message.provider_content.?.json);
    var second = try claude.sendMessage("b", .{ .model = "claude-opus-5-6" });
    defer second.deinit();
    try std.testing.expectEqual(null, second.message.provider_content);

    var openai = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer openai.deinit();
    var third = try openai.sendMessage("c", .{ .model = "gpt-6.2-sol" });
    defer third.deinit();
    try std.testing.expect(std.mem.startsWith(u8, third.message.provider_content.?.json, "[{\"id\":\"rs_1\",\"type\":\"reasoning\""));
}

test "a turn is replayed only to the provider that wrote it" {
    var p: Provider = undefined;
    try p.init(.json, &.{@embedFile("ai/testdata/openai-function-call-response.json")});
    defer p.deinit();
    var client = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var history = [_]common.AIMessage{message(.assistant, "portable text")};
    history[0].provider_content = .{ .provider = "claude", .json = "[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"s\"}]" };
    var response = try client.sendMessageWithContext("next", &history, .{ .model = "gpt-6.3-astra" });
    defer response.deinit();
    const body = try p.sent(0);
    defer body.deinit();
    try expectJson("[{\"role\":\"assistant\",\"content\":\"portable text\"},{\"role\":\"user\",\"content\":\"next\"}]", body.value.object.get("input").?);
}

test "Anthropic usage, published: cached tokens are part of the input" {
    // The web-search usage example of
    // https://platform.claude.com/docs/en/about-claude/pricing
    var p: Provider = undefined;
    try p.init(.json, &.{
        \\{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"text","text":"a"},{"type":"text","text":"b"}],"stop_reason":"end_turn","usage":{"input_tokens":105,"output_tokens":6039,"cache_read_input_tokens":7123,"cache_creation_input_tokens":7345,"server_tool_use":{"web_search_requests":1}}}
    });
    defer p.deinit();
    var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var response = try client.sendMessage("hi", .{ .model = "claude-opus-5-6" });
    defer response.deinit();
    try std.testing.expectEqualStrings("ab", response.message.content);
    try std.testing.expectEqual(@as(u32, 105 + 7123 + 7345), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 7123), response.usage.cache_read_tokens);
    try std.testing.expectEqual(@as(u32, 7345), response.usage.cache_creation_tokens);
    try std.testing.expectEqual(@as(u32, 6039), response.usage.output_tokens);
}

test "Anthropic stream, published error event: the call fails and the reason is kept" {
    var p: Provider = undefined;
    const overloaded = "event: error\ndata: {\"type\": \"error\", \"error\": {\"type\": \"overloaded_error\", \"message\": \"Overloaded\"}}\n\n";
    try p.init(.events, &.{overloaded});
    defer p.deinit();
    var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try std.testing.expectError(error.ServiceUnavailable, client.client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "claude-opus-5-6" }, Recorder.onEvent, &r));
    try std.testing.expectEqual(@as(usize, 0), r.stops);
    try std.testing.expect(std.mem.indexOf(u8, client.client.http_client.last_sse_error_body.?, "Overloaded") != null);
}

test "Messages request: tool choice, effort, failed results and only the settings the caller changed" {
    var p: Provider = undefined;
    const reply =
        \\{"id":"m","content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn"}
    ;
    try p.init(.json, &.{ reply, reply });
    defer p.deinit();
    var client = try ai.DeepSeekClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();

    var plain = try client.sendMessage("hi", ai.DeepSeekClient.defaultConfig());
    defer plain.deinit();
    const first = try p.sent(0);
    defer first.deinit();
    // Claude 4.7 and later answer 400 to a sampling setting, so a default
    // request must not carry one.
    try expectJson("{\"model\":\"deepseek-flash\",\"max_tokens\":65536,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}", first.value);

    var calls = [_]common.ToolCall{.{ .id = "toolu_1", .name = "get_weather", .arguments = "{\"location\":\"Paris\"}", .allocator = gpa }};
    var results = [_]common.ToolResult{toolResult("toolu_1", "no such city")};
    results[0].is_error = true;
    var history = [_]common.AIMessage{ message(.user, "Weather?"), message(.assistant, "Checking."), message(.tool, "") };
    history[1].tool_calls = &calls;
    history[2].tool_results = &results;
    var second = try client.sendMessageWithContext("", &history, .{
        .model = "deepseek-flash",
        .max_tokens = 100,
        .temperature = 0.5,
        .stop_sequences = &.{"END"},
        .reasoning_effort = .high,
        .tools = &weather_tool,
        .tool_choice = .required,
        .parallel_tool_calls = false,
    });
    defer second.deinit();
    // The API has neither level; a neighbouring one would be billed differently.
    for ([_]common.ReasoningEffort{ .none, .minimal }) |effort| {
        try std.testing.expectError(error.InvalidRequest, client.sendMessage("hi", .{ .model = "deepseek-flash", .reasoning_effort = effort }));
    }
    const body = try p.sent(1);
    defer body.deinit();
    const root = body.value.object;
    try expectJson("{\"effort\":\"high\"}", root.get("output_config").?);
    try expectJson("{\"type\":\"any\",\"disable_parallel_tool_use\":true}", root.get("tool_choice").?);
    try expectJson("[\"END\"]", root.get("stop_sequences").?);
    try expectJson("0.5", root.get("temperature").?);
    try expectJson(
        \\[{"role":"user","content":"Weather?"},{"role":"assistant","content":[{"type":"text","text":"Checking."},{"type":"tool_use","id":"toolu_1","name":"get_weather","input":{"location":"Paris"}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"no such city","is_error":true}]}]
    , root.get("messages").?);
}

// ---------------------------------------------------------------------------
// Responses (OpenAI, xAI)
// ---------------------------------------------------------------------------

test "OpenAI stream, published: text arrives once and the message ends once" {
    var p: Provider = undefined;
    try p.init(.events, &.{@embedFile("ai/testdata/openai-stream-text.sse")});
    defer p.deinit();
    var client = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try client.sendMessageStreamingWithEvents("Hello!", &.{}, .{ .model = "gpt-6.2-sol", .system_prompt = "You are a helpful assistant." }, Recorder.onEvent, &r);
    // The page leaves out the deltas after the first.
    try std.testing.expectEqualStrings("Hi", r.text.items);
    try r.expectStop("completed");
    try std.testing.expectEqual(@as(u32, 37), r.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 11), r.usage.output_tokens);
}

test "OpenAI stream, published function call: the arguments arrive once" {
    var p: Provider = undefined;
    const completed = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    try p.init(.events, &.{@embedFile("ai/testdata/openai-stream-function-call.sse") ++ completed});
    defer p.deinit();
    var client = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try client.sendMessageStreamingWithEvents("Weather in Paris?", &.{}, .{ .model = "gpt-6.3-astra", .tools = &weather_tool }, Recorder.onEvent, &r);
    try r.expectTool("call_1234xyz", "get_weather", "{\"location\":\"Paris, France\"}");
    try r.expectStop("completed");
}

test "Responses stream: a call that comes only as a finished item is still delivered, and reasoning goes back" {
    const events =
        \\data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","type":"reasoning","summary":[],"encrypted_content":"gAAA"}}
        \\
        \\data: {"type":"response.output_item.done","output_index":1,"item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"get_weather","arguments":"{\"location\":\"Oslo\"}"}}
        \\
        \\data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15}}}
        \\
        \\
    ;
    var p: Provider = undefined;
    try p.init(.events, &.{ events, events });
    defer p.deinit();
    var client = try ai.GrokClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try client.sendMessageStreamingWithEvents("Weather in Oslo?", &.{}, .{ .model = "grok-4.7", .tools = &weather_tool }, Recorder.onEvent, &r);
    try r.expectTool("call_1", "get_weather", "{\"location\":\"Oslo\"}");

    var results = [_]common.ToolResult{toolResult("call_1", "-3 C")};
    var history = [_]common.AIMessage{ message(.user, "Weather in Oslo?"), message(.assistant, ""), message(.tool, "") };
    history[1].provider_content = r.content.?;
    history[2].tool_results = &results;
    var second: Recorder = .{};
    defer second.deinit();
    try client.sendMessageStreamingWithEvents("", &history, .{ .model = "grok-4.7", .system_prompt = "Be brief." }, Recorder.onEvent, &second);
    const body = try p.sent(1);
    defer body.deinit();
    try expectJson(
        \\[{"role":"system","content":"Be brief."},{"role":"user","content":"Weather in Oslo?"},{"id":"rs_1","type":"reasoning","summary":[],"encrypted_content":"gAAA"},{"id":"fc_1","type":"function_call","call_id":"call_1","name":"get_weather","arguments":"{\"location\":\"Oslo\"}"},{"type":"function_call_output","call_id":"call_1","output":"-3 C"}]
    , body.value.object.get("input").?);
}

test "OpenAI function call, published: id, name and arguments" {
    var p: Provider = undefined;
    try p.init(.json, &.{@embedFile("ai/testdata/openai-function-call-response.json")});
    defer p.deinit();
    var client = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var response = try client.sendMessage("What is the weather like in Boston today?", .{ .model = "gpt-6.3-astra", .tools = &weather_tool });
    defer response.deinit();
    const calls = response.message.tool_calls.?;
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("call_unLAR8MvFNptuiZK6K6HCy5k", calls[0].id);
    try std.testing.expectEqualStrings("get_current_weather", calls[0].name);
    try std.testing.expectEqualStrings("{\"location\":\"Boston, MA\",\"unit\":\"celsius\"}", calls[0].arguments);
}

test "xAI response, published: reasoning tokens left out of output_tokens are counted" {
    var p: Provider = undefined;
    try p.init(.json, &.{@embedFile("ai/testdata/xai-response.json")});
    defer p.deinit();
    var client = try ai.GrokClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var response = try client.sendMessage("What is 101*3?", ai.GrokClient.defaultConfig());
    defer response.deinit();
    try std.testing.expectEqualStrings("101 multiplied by 3 is 303.", response.message.content);
    // 32 in, 9 out, 110 reasoning, 151 in all.
    try std.testing.expectEqual(@as(u32, 32), response.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 119), response.usage.output_tokens);
    try std.testing.expectEqual(@as(u32, 110), response.usage.reasoning_tokens);
    try std.testing.expectEqual(@as(u32, 8), response.usage.cache_read_tokens);
}

test "Responses: an incomplete reply gives its reason, a refusal its words, a failure an error" {
    var p: Provider = undefined;
    try p.init(.json, &.{
        \\{"id":"r1","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"id":"rs_1","type":"reasoning","summary":[]}]}
        ,
        \\{"id":"r2","status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"I can't help with that."}]}]}
        ,
        \\{"id":"r3","status":"failed","error":{"code":"server_error","message":"boom"},"output":[]}
    });
    defer p.deinit();
    var client = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    const config = ai.OpenAIClient.defaultConfig();
    var cut = try client.sendMessage("a", config);
    defer cut.deinit();
    try std.testing.expectEqual(common.StopReason.max_tokens, common.StopReason.fromString(cut.metadata.stop_reason.?));
    var refused = try client.sendMessage("b", config);
    defer refused.deinit();
    try std.testing.expectEqualStrings("I can't help with that.", refused.message.content);
    try std.testing.expectEqualStrings("refusal", refused.metadata.stop_reason.?);
    try std.testing.expectError(error.ApiRequestFailed, client.sendMessage("c", config));
    try std.testing.expect(std.mem.indexOf(u8, client.http_client.last_sse_error_body.?, "boom") != null);
}

test "Responses request: attachments in a user message, and each API's own tool fields" {
    var p: Provider = undefined;
    const reply = @embedFile("ai/testdata/xai-response.json");
    try p.init(.json, &.{ reply, reply });
    defer p.deinit();
    var openai = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer openai.deinit();
    var a = try openai.sendMessage("What is this?", .{
        .model = "gpt-6.2-sol",
        .max_tokens = 100,
        .images = &.{ .{ .url = "https://example.com/a.png" }, .{ .data = "JVBERi0=", .media_type = "application/pdf" } },
        .tools = &weather_tool,
        .server_tools = &.{ .web_search, .code_interpreter },
        .tool_choice = .function,
        .tool_choice_function = "get_weather",
        .reasoning_effort = .max,
    });
    defer a.deinit();
    const first = try p.sent(0);
    defer first.deinit();
    try expectJson(
        \\{"model":"gpt-6.2-sol","input":[{"role":"user","content":[{"type":"input_text","text":"What is this?"},{"type":"input_image","image_url":"https://example.com/a.png"},{"type":"input_file","filename":"attachment","file_data":"data:application/pdf;base64,JVBERi0="}]}],"tools":[{"type":"web_search"},{"type":"code_interpreter","container":{"type":"auto"}},{"type":"function","name":"get_weather","description":"Get the current weather in a given location","parameters":{"type":"object","properties":{"location":{"type":"string"}},"required":["location"]},"strict":false}],"tool_choice":{"type":"function","name":"get_weather"},"reasoning":{"effort":"max"},"max_output_tokens":100}
    , first.value);

    var grok = try ai.GrokClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer grok.deinit();
    var b = try grok.sendMessage("hi", .{
        .model = "grok-4.7",
        .max_tokens = 100,
        .server_tools = &.{ .x_search, .code_interpreter },
        .mcp_tools = &.{.{ .server_url = "https://mcp.example.com", .server_label = "docs", .allowed_tool_names = &.{"search"} }},
    });
    defer b.deinit();
    const second = try p.sent(1);
    defer second.deinit();
    try expectJson(
        \\{"model":"grok-4.7","input":"hi","tools":[{"type":"x_search"},{"type":"code_interpreter"},{"type":"mcp","server_url":"https://mcp.example.com","server_label":"docs","allowed_tools":["search"]}],"max_output_tokens":100}
    , second.value);

    // A tool the provider does not have is refused, not dropped.
    try std.testing.expectError(error.InvalidRequest, openai.sendMessage("hi", .{ .model = "gpt-6.2-sol", .server_tools = &.{.x_search} }));
    try std.testing.expectError(error.InvalidRequest, grok.sendMessage("hi", .{ .model = "grok-4.7", .server_tools = &.{.google_maps} }));
}

// ---------------------------------------------------------------------------
// generateContent (Gemini, Vertex)
// ---------------------------------------------------------------------------

test "Gemini, published: a signed function call goes back with its signature, its result under the function's name" {
    // https://docs.cloud.google.com/vertex-ai/generative-ai/docs/thought-signatures,
    // the check_flight example.
    const model_turn =
        \\{"role":"model","parts":[{"functionCall":{"name":"check_flight","args":{"flight":"AA100"}},"thoughtSignature":"<SIGNATURE_A>"}]}
    ;
    const reply = "{\"candidates\":[{\"content\":" ++ model_turn ++ ",\"finishReason\":\"STOP\"}]}";
    var p: Provider = undefined;
    try p.init(.json, &.{ reply, reply });
    defer p.deinit();
    var client = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var first = try client.sendMessage("Check flight status for AA100 and book a taxi 2 hours before if delayed.", .{ .model = "gemini-4-carbon" });
    defer first.deinit();
    try std.testing.expectEqualStrings("tool_use", first.metadata.stop_reason.?);
    const call = first.message.tool_calls.?[0];
    try std.testing.expectEqualStrings("check_flight", call.name);
    try std.testing.expectEqualStrings("{\"flight\":\"AA100\"}", call.arguments);

    var results = [_]common.ToolResult{toolResult(call.id, "delayed, 12 PM")};
    var history = [_]common.AIMessage{ message(.user, "Check flight status for AA100."), first.message, message(.tool, "") };
    history[2].tool_results = &results;
    var second = try client.sendMessageWithContext("", &history, .{ .model = "gemini-4-carbon" });
    defer second.deinit();
    const body = try p.sent(1);
    defer body.deinit();
    const contents = body.value.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), contents.len);
    try expectJson(model_turn, contents[1]);
    try expectJson(
        \\{"role":"user","parts":[{"functionResponse":{"name":"check_flight","response":{"output":"delayed, 12 PM"}}}]}
    , contents[2]);
}

test "Gemini stream: thoughts stay out of the text and in the bill; the call's own id is kept" {
    // Field meanings: https://ai.google.dev/api/generate-content#UsageMetadata
    const events =
        \\data: {"candidates":[{"content":{"role":"model","parts":[{"text":"thinking about it","thought":true}]}}]}
        \\
        \\data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Let me look."}]}}]}
        \\
        \\data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"id":"fc-7","name":"get_weather","args":{"location":"Rome"}},"thoughtSignature":"c2ln"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":100,"cachedContentTokenCount":40,"candidatesTokenCount":20,"thoughtsTokenCount":300,"toolUsePromptTokenCount":5,"totalTokenCount":425}}
        \\
        \\
    ;
    var p: Provider = undefined;
    try p.init(.events, &.{events});
    defer p.deinit();
    var client = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try client.sendMessageStreamingWithEvents("Weather in Rome?", &.{}, .{ .model = "gemini-helium", .reasoning_effort = .xhigh }, Recorder.onEvent, &r);
    try std.testing.expectEqualStrings("Let me look.", r.text.items);
    try r.expectTool("fc-7", "get_weather", "{\"location\":\"Rome\"}");
    try r.expectStop("tool_use");
    try std.testing.expectEqual(@as(u32, 105), r.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 320), r.usage.output_tokens);
    try std.testing.expectEqual(@as(u32, 425), r.usage.total());
    try std.testing.expectEqual(@as(u32, 40), r.usage.cache_read_tokens);
    try std.testing.expect(std.mem.indexOf(u8, r.content.?.json, "\"thoughtSignature\":\"c2ln\"") != null);
    const body = try p.sent(0);
    defer body.deinit();
    try expectJson("{\"maxOutputTokens\":64000,\"thinkingConfig\":{\"thinkingLevel\":\"XHIGH\"}}", body.value.object.get("generationConfig").?);
}

test "Gemini: a reply stopped before any content is a reply, a blocked prompt is not" {
    var p: Provider = undefined;
    try p.init(.json, &.{
        "{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}],\"usageMetadata\":{\"promptTokenCount\":3,\"thoughtsTokenCount\":50}}",
        "{\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}",
    });
    defer p.deinit();
    var client = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var cut = try client.sendMessage("a", ai.GeminiClient.defaultConfig());
    defer cut.deinit();
    try std.testing.expectEqualStrings("", cut.message.content);
    try std.testing.expectEqualStrings("MAX_TOKENS", cut.metadata.stop_reason.?);
    try std.testing.expectEqual(@as(u32, 50), cut.usage.output_tokens);
    try std.testing.expectError(error.InvalidResponse, client.sendMessage("b", ai.GeminiClient.defaultConfig()));
    try std.testing.expect(std.mem.indexOf(u8, client.http_client.last_sse_error_body.?, "SAFETY") != null);
}

test "Gemini embeddings: several texts are a batch, one vector each" {
    var p: Provider = undefined;
    try p.init(.json, &.{"{\"embeddings\":[{\"values\":[0.5,1]},{\"values\":[2]}]}"});
    defer p.deinit();
    var client = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    const vectors = try client.embedContent(&.{ "a", "b" }, .retrieval_query, null);
    defer {
        for (vectors) |*v| v.deinit();
        gpa.free(vectors);
    }
    try std.testing.expectEqual(@as(usize, 2), vectors.len);
    try std.testing.expectEqualSlices(f64, &.{ 0.5, 1 }, vectors[0].values);
    try std.testing.expect(std.mem.startsWith(u8, p.server.request(0).bytes, "POST /models/gemini-embedding-001:batchEmbedContents "));
    const body = try p.sent(0);
    defer body.deinit();
    try expectJson(
        \\{"requests":[{"model":"models/gemini-embedding-001","content":{"parts":[{"text":"a"}]},"taskType":"RETRIEVAL_QUERY"},{"model":"models/gemini-embedding-001","content":{"parts":[{"text":"b"}]},"taskType":"RETRIEVAL_QUERY"}]}
    , body.value);
}

// ---------------------------------------------------------------------------
// Every provider
// ---------------------------------------------------------------------------

const all = [_]ai.Provider{ .claude, .deepseek, .gemini, .grok, .openai };

fn clientFor(provider: ai.Provider, base_url: []const u8) !ai.AIClient {
    var client = try ai.AIClient.init(gpa, provider, .{ .api_key = "k" });
    switch (provider) {
        .claude => client.claude.?.client.base_url = base_url,
        .deepseek => client.deepseek.?.client.base_url = base_url,
        .gemini => client.gemini.?.base_url = base_url,
        .grok => client.grok.?.base_url = base_url,
        .openai => client.openai.?.base_url = base_url,
        .vertex => unreachable,
    }
    return client;
}

/// A text delta in each provider's stream, with no end of message.
fn partialStream(provider: ai.Provider, comptime text: []const u8) []const u8 {
    return switch (provider) {
        .claude, .deepseek => "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n",
        .gemini, .vertex => "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"" ++ text ++ "\"}]}}]}\n\n",
        .grok, .openai => "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"" ++ text ++ "\"}\n\n",
    };
}

fn ignoreText(_: []const u8, _: ?*anyopaque) bool {
    return true;
}

test "every provider: a stream that stops before its message ended is StreamInterrupted" {
    for (all) |provider| {
        var p: Provider = undefined;
        try p.init(.events, &.{partialStream(provider, "half an ans")});
        defer p.deinit();
        var client = try clientFor(provider, p.url());
        defer client.deinit();
        var r: Recorder = .{};
        defer r.deinit();
        try std.testing.expectError(error.StreamInterrupted, client.sendMessageStreamingWithEventsAndContext("hi", &.{}, .{ .model = "m" }, Recorder.onEvent, &r));
        try std.testing.expectEqualStrings("half an ans", r.text.items);
        try std.testing.expectEqual(@as(usize, 0), r.stops);
    }
}

test "Cloudflare: a cut stream is StreamInterrupted, a finished one is not" {
    const half = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"}}]}\n\n";
    const end = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
    var p: Provider = undefined;
    try p.init(.events, &.{ half, half ++ end });
    defer p.deinit();
    var client = try @import("ai/cloudflare.zig").CloudflareClient.init(gpa, .{ .api_key = "k", .account_id = "acc", .base_url = p.url() });
    defer client.deinit();
    var cut: Recorder = .{};
    defer cut.deinit();
    try std.testing.expectError(error.StreamInterrupted, client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "m" }, Recorder.onEvent, &cut));
    try std.testing.expectEqual(@as(usize, 0), cut.stops);
    var whole: Recorder = .{};
    defer whole.deinit();
    try client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "m" }, Recorder.onEvent, &whole);
    try std.testing.expectEqualStrings("half", whole.text.items);
    try whole.expectStop("end_turn");
}

test "Gemini stream: an error object in the middle fails the call and is kept" {
    // The google.rpc.Status form: https://ai.google.dev/gemini-api/docs/troubleshooting
    const events = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"half\"}]}}]}\n\n" ++
        "data: {\"error\":{\"code\":503,\"message\":\"The model is overloaded.\",\"status\":\"UNAVAILABLE\"}}\n\n";
    var p: Provider = undefined;
    try p.init(.events, &.{events});
    defer p.deinit();
    var client = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try std.testing.expectError(error.ServiceUnavailable, client.sendMessageStreamingWithEvents("hi", &.{}, .{ .model = "gemini-helium" }, Recorder.onEvent, &r));
    try std.testing.expect(std.mem.indexOf(u8, client.http_client.last_sse_error_body.?, "overloaded") != null);
}

test "every provider: an event larger than any fixed buffer is delivered whole" {
    const big = comptime blk: {
        const run: [200 * 1024]u8 = @splat('x');
        break :blk run;
    };
    for (all) |provider| {
        var p: Provider = undefined;
        try p.init(.events, &.{partialStream(provider, &big)});
        defer p.deinit();
        var client = try clientFor(provider, p.url());
        defer client.deinit();
        var r: Recorder = .{};
        defer r.deinit();
        client.sendMessageStreamingWithEventsAndContext("hi", &.{}, .{ .model = "m" }, Recorder.onEvent, &r) catch {};
        try std.testing.expectEqual(big.len, r.text.items.len);
    }
}

test "every provider: stopping from the callback is not an error, and text streams carry the conversation" {
    const Stop = struct {
        fn cb(_: []const u8, raw: ?*anyopaque) bool {
            const calls: *usize = @ptrCast(@alignCast(raw.?));
            calls.* += 1;
            return false;
        }
    };
    const history = [_]common.AIMessage{ message(.user, "my name is Ada"), message(.assistant, "Hello Ada") };
    for (all) |provider| {
        var p: Provider = undefined;
        const events = partialStream(provider, "x");
        const twice = try std.mem.concat(gpa, u8, &.{ events, events });
        defer gpa.free(twice);
        try p.init(.events, &.{twice});
        defer p.deinit();
        var client = try clientFor(provider, p.url());
        defer client.deinit();
        var calls: usize = 0;
        try client.sendMessageStreamingWithContext("what is it?", &history, .{ .model = "m" }, Stop.cb, &calls);
        try std.testing.expectEqual(@as(usize, 1), calls);
        const sent = p.server.request(0).bytes;
        for ([_][]const u8{ "my name is Ada", "Hello Ada", "what is it?" }) |text|
            try std.testing.expect(std.mem.indexOf(u8, sent, text) != null);
    }
}

test "every provider: an unknown model is InvalidModel or InvalidRequest, with the provider's words kept" {
    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 72\r\nConnection: close\r\n\r\n" ++
        "{\"error\":{\"type\":\"not_found_error\",\"message\":\"model: no-such-model-xx\"}}";
    try std.testing.expectEqual(@as(usize, 72), not_found.len - (std.mem.indexOf(u8, not_found, "\r\n\r\n").? + 4));
    for (all) |provider| {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        const server = try script.Server.startOptions(gpa, threaded.io(), &.{&.{.{ .respond = not_found }}}, true);
        defer server.finish();
        var buffer: [64]u8 = undefined;
        var client = try clientFor(provider, try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{server.port}));
        defer client.deinit();
        try std.testing.expectError(error.InvalidModel, client.sendMessage("hi", .{ .model = "no-such-model-xx" }));
        const http = switch (provider) {
            .claude => &client.claude.?.client.http_client,
            .deepseek => &client.deepseek.?.client.http_client,
            .gemini => &client.gemini.?.http_client,
            .grok => &client.grok.?.http_client,
            .openai => &client.openai.?.http_client,
            .vertex => &client.vertex.?.http_client,
        };
        try std.testing.expect(std.mem.indexOf(u8, http.last_sse_error_body.?, "no-such-model-xx") != null);
        http.clearCapturedError();
        try std.testing.expectError(error.InvalidModel, client.sendMessageStreaming("hi", .{ .model = "no-such-model-xx" }, ignoreText, null));
        try std.testing.expect(std.mem.indexOf(u8, http.last_sse_error_body.?, "no-such-model-xx") != null);
    }
}

test "timeout_ms bounds one call and leaves the client as it was" {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.startOptions(gpa, threaded.io(), &.{&.{.hold}}, true);
    defer server.finish();
    var buffer: [64]u8 = undefined;
    var client = try clientFor(.claude, try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{server.port}));
    defer client.deinit();
    const config: common.RequestConfig = .{ .model = "m", .timeout_ms = 60 };
    try std.testing.expectError(error.Timeout, client.sendMessage("hi", config));
    try std.testing.expectError(error.Timeout, client.sendMessageStreaming("hi", config, ignoreText, null));
    try std.testing.expectEqual(@as(u64, 0), client.claude.?.client.http_client.request_timeout_ns);
}

// ---------------------------------------------------------------------------
// Media
// ---------------------------------------------------------------------------

const heygen = @import("ai/heygen.zig");
const meshy = @import("ai/meshy.zig");
const stt = @import("audio/openai_stt.zig");
const audio = @import("audio/types.zig");

test "HeyGen v3: agent session, then its video, then the download URL" {
    // Field names: https://developers.heygen.com/openapi/external-api.json
    var p: Provider = undefined;
    try p.init(.json, &.{
        "{\"data\":{\"session_id\":\"sess_1\",\"status\":\"generating\",\"video_id\":null,\"created_at\":1}}",
        "{\"data\":{\"session_id\":\"sess_1\",\"status\":\"generating\",\"video_id\":\"vid_1\",\"created_at\":1}}",
        "{\"data\":{\"id\":\"vid_1\",\"status\":\"completed\",\"video_url\":\"https://files.example.com/v.mp4\"}}",
        "{\"data\":{\"video_id\":\"vid_2\",\"status\":\"waiting\",\"output_format\":\"mp4\"}}",
        "{\"data\":{\"id\":\"vid_2\",\"status\":\"failed\",\"video_url\":null,\"failure_message\":\"no credits\"}}",
    });
    defer p.deinit();
    var client = try heygen.HeyGenClient.init(gpa, "hg-key");
    defer client.deinit();
    client.base_url = p.url();

    const session = try client.generateVideoAgent("A 20 second product tour");
    defer gpa.free(session);
    const video = try client.waitForAgentVideo(session);
    defer gpa.free(video);
    const url = try client.pollVideo(video);
    defer gpa.free(url);
    try std.testing.expectEqualStrings("https://files.example.com/v.mp4", url);
    const second = try client.generateAvatarVideo(.{ .avatar_id = "Ann", .script = "Hello" });
    defer gpa.free(second);
    try std.testing.expectError(error.ApiRequestFailed, client.pollVideo(second));
    try std.testing.expect(std.mem.indexOf(u8, client.http_client.last_sse_error_body.?, "no credits") != null);

    const lines = [_][]const u8{ "POST /v3/video-agents ", "GET /v3/video-agents/sess_1 ", "GET /v3/videos/vid_1 ", "POST /v3/videos ", "GET /v3/videos/vid_2 " };
    for (lines, 0..) |line, i| try std.testing.expectStringStartsWith(p.server.request(i).bytes, line);
    const body = try p.sent(3);
    defer body.deinit();
    try expectJson(
        \\{"type":"avatar","avatar_id":"Ann","script":"Hello","aspect_ratio":"16:9","resolution":"1080p"}
    , body.value);
}

test "Meshy v2: create gives the task id, polling waits out Retry-After and reads the shared task route" {
    // The task object of https://docs.meshy.ai/api/v2/tasks
    const id = "018a210d-8ba4-705c-b111-1f1776f7f578";
    const created = "{\"id\":\"" ++ id ++ "\",\"type\":\"text-to-3d\",\"status\":\"PENDING\",\"progress\":0}";
    const done = "{\"id\":\"" ++ id ++ "\",\"type\":\"text-to-3d\",\"status\":\"SUCCEEDED\",\"progress\":100,\"output\":{\"model_urls\":{\"glb\":\"https://assets.example.com/m.glb\"}}}";
    const wire = struct {
        fn of(comptime line: []const u8, comptime body: []const u8) script.Step {
            return .{ .respond = std.fmt.comptimePrint("HTTP/1.1 {s}\r\nRetry-After: 0\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ line, body.len, body }) };
        }
    };
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const server = try script.Server.start(gpa, threaded.io(), &.{ &.{wire.of("202 Accepted", created)}, &.{wire.of("200 OK", created)}, &.{wire.of("200 OK", done)} });
    defer server.finish();
    var client = try meshy.MeshyClient.init(gpa, "msy-key");
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    client.base_url = try std.fmt.bufPrint(&buffer, "http://127.0.0.1:{d}", .{server.port});

    const task = try client.textTo3D("a red \"chair\"", .{});
    defer gpa.free(task);
    try std.testing.expectEqualStrings(id, task);
    const result = try client.pollTask(task);
    defer gpa.free(result);
    try std.testing.expectEqualStrings(done, result);
    try std.testing.expectStringStartsWith(server.request(2).bytes, "GET /tasks/" ++ id ++ " ");
    try std.testing.expect(std.mem.endsWith(u8, server.request(0).bytes,
        \\{"prompt":"a red \"chair\"","ai_model":"latest","should_texture":true,"texture_model":"meshy-7"}
    ));
}

test "OpenAI transcription: gpt-transcribe takes languages[], the older models language" {
    // https://developers.openai.com/api/docs/guides/speech-to-text
    var client = try stt.OpenAISTTClient.init(gpa, "k");
    defer client.deinit();
    const cases = [_]struct { model: audio.STTModel, field: []const u8 }{
        .{ .model = .gpt_transcribe, .field = "name=\"languages[]\"\r\n\r\nfr\r\n" },
        .{ .model = .whisper_1, .field = "name=\"language\"\r\n\r\nfr\r\n" },
    };
    for (cases) |c| {
        var body = try client.buildMultipartBody(.{ .audio_data = "RIFF", .model = c.model, .language = "fr" });
        defer body.deinit();
        try std.testing.expect(std.mem.indexOf(u8, body.bytes, c.field) != null);
    }
}

test "Gemini speech: a WAV file from the model is not wrapped in a second header" {
    var wav = "RIFF\x24\x00\x00\x00WAVEfmt ".*;
    const response: audio.GoogleTTSResponse = .{ .audio_data = &wav, .allocator = gpa };
    const out = try response.toWav(gpa);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(&wav, out);
}

// ---------------------------------------------------------------------------
// JSON nested too deep
// ---------------------------------------------------------------------------

/// An object nested `levels` deep.
fn nested(levels: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (1..levels) |_| try out.appendSlice(gpa, "{\"a\":");
    try out.appendSlice(gpa, "{}");
    try out.appendNTimes(gpa, '}', levels - 1);
    return out.toOwnedSlice(gpa);
}

fn joined(parts: []const []const u8) ![]u8 {
    return std.mem.concat(gpa, u8, parts);
}

test "nested too deep: a tool call's input in a Claude reply is InvalidResponse" {
    const deep = try nested(300);
    defer gpa.free(deep);
    const body = try joined(&.{ "{\"id\":\"m\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"f\",\"input\":", deep, "}],\"stop_reason\":\"tool_use\"}" });
    defer gpa.free(body);
    var p: Provider = undefined;
    try p.init(.json, &.{body});
    defer p.deinit();
    var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    try std.testing.expectError(error.InvalidResponse, client.sendMessage("a", ai.ClaudeClient.defaultConfig()));
}

test "nested too deep: a function call's args in a Gemini reply are InvalidResponse" {
    const deep = try nested(300);
    defer gpa.free(deep);
    const body = try joined(&.{ "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"f\",\"args\":", deep, "}}]},\"finishReason\":\"STOP\"}]}" });
    defer gpa.free(body);
    var p: Provider = undefined;
    try p.init(.json, &.{body});
    defer p.deinit();
    var client = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    try std.testing.expectError(error.InvalidResponse, client.sendMessage("a", ai.GeminiClient.defaultConfig()));
}

test "nested too deep: an item kept for replay in a Responses reply is InvalidResponse" {
    const deep = try nested(300);
    defer gpa.free(deep);
    const body = try joined(&.{ "{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"summary\":", deep, "},{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"C\"}]}]}" });
    defer gpa.free(body);
    var p: Provider = undefined;
    try p.init(.json, &.{body});
    defer p.deinit();
    var client = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    try std.testing.expectError(error.InvalidResponse, client.sendMessage("a", ai.OpenAIClient.defaultConfig()));
}

test "nested too deep: a Claude stream whose pieces add up to such an input fails as InvalidResponse" {
    const deep = try nested(300);
    defer gpa.free(deep);
    // The input arrives as text in pieces; the thinking block has the turn rebuilt.
    var pieces: std.ArrayList(u8) = .empty;
    defer pieces.deinit(gpa);
    var at: usize = 0;
    while (at < deep.len) : (at += 100) {
        try pieces.appendSlice(gpa, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":");
        const text = try std.json.Stringify.valueAlloc(gpa, deep[at..@min(at + 100, deep.len)], .{});
        defer gpa.free(text);
        try pieces.appendSlice(gpa, text);
        try pieces.appendSlice(gpa, "}}\n\n");
    }
    const body = try joined(&.{
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"f\",\"input\":{}}}\n\n",
        pieces.items,
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
    });
    defer gpa.free(body);
    var p: Provider = undefined;
    try p.init(.events, &.{body});
    defer p.deinit();
    var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer client.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    try std.testing.expectError(error.InvalidResponse, client.client.sendMessageStreamingWithEvents("a", &.{}, ai.ClaudeClient.defaultConfig(), Recorder.onEvent, &r));
    try std.testing.expectEqual(@as(usize, 0), r.stops);
}

test "nested too deep: a function call in a Gemini stream and an item in a Responses stream fail as InvalidResponse" {
    const deep = try nested(300);
    defer gpa.free(deep);
    const gemini_body = try joined(&.{ "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"f\",\"args\":", deep, "}}]},\"finishReason\":\"STOP\"}]}\n\n" });
    defer gpa.free(gemini_body);
    const signed_body = try joined(&.{ "data: {\"candidates\":[{\"content\":{\"parts\":[{\"thoughtSignature\":\"s\",\"later\":", deep, "}]},\"finishReason\":\"STOP\"}]}\n\n" });
    defer gpa.free(signed_body);
    const responses_body = try joined(&.{ "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"summary\":", deep, "}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n" });
    defer gpa.free(responses_body);
    var p: Provider = undefined;
    try p.init(.events, &.{ gemini_body, signed_body, responses_body });
    defer p.deinit();
    var gemini = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer gemini.deinit();
    var openai = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
    defer openai.deinit();
    var r: Recorder = .{};
    defer r.deinit();
    for (0..2) |_| try std.testing.expectError(error.InvalidResponse, gemini.sendMessageStreamingWithEvents("a", &.{}, ai.GeminiClient.defaultConfig(), Recorder.onEvent, &r));
    try std.testing.expectError(error.InvalidResponse, openai.sendMessageStreamingWithEvents("a", &.{}, ai.OpenAIClient.defaultConfig(), Recorder.onEvent, &r));
    try std.testing.expectEqual(@as(usize, 0), r.stops);
}

test "nested too deep: a tool's schema, a call's arguments and a kept turn are InvalidRequest" {
    const deep = try nested(300);
    defer gpa.free(deep);
    const turn = try joined(&.{ "[", deep, "]" });
    defer gpa.free(turn);
    // Nothing is sent, so nobody needs to listen.
    const base = "http://127.0.0.1:1";
    var claude = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = base });
    defer claude.deinit();
    var gemini = try ai.GeminiClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = base });
    defer gemini.deinit();
    var openai = try ai.OpenAIClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = base });
    defer openai.deinit();
    const tools = [_]common.ToolDefinition{.{ .name = "f", .description = "", .input_schema = deep }};
    // OpenAI's arguments are a string and pass through a reply unread.
    var calls = [_]common.ToolCall{.{ .id = "t", .name = "f", .arguments = deep, .allocator = gpa }};
    var called = [_]common.AIMessage{message(.assistant, "")};
    called[0].tool_calls = &calls;
    inline for (.{ .{ &claude, ai.ClaudeClient, "claude" }, .{ &gemini, ai.GeminiClient, "gemini" }, .{ &openai, ai.OpenAIClient, "openai" } }) |c| {
        var config = c[1].defaultConfig();
        try std.testing.expectError(error.InvalidRequest, c[0].sendMessageWithContext("a", &called, config));
        var kept = [_]common.AIMessage{message(.assistant, "")};
        kept[0].provider_content = .{ .provider = c[2], .json = turn };
        try std.testing.expectError(error.InvalidRequest, c[0].sendMessageWithContext("a", &kept, config));
        config.tools = &tools;
        try std.testing.expectError(error.InvalidRequest, c[0].sendMessage("a", config));
    }
}

test "nested deep: whatever depth a reply is accepted with, it can be sent back" {
    var bodies: std.ArrayList([]const u8) = .empty;
    defer {
        for (bodies.items) |b| gpa.free(b);
        bodies.deinit(gpa);
    }
    const first = 185;
    const last = 260;
    for (first..last) |levels| {
        const input = try nested(levels);
        defer gpa.free(input);
        try bodies.append(gpa, try joined(&.{ "{\"id\":\"m\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"\"},{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"f\",\"input\":", input, "}],\"stop_reason\":\"tool_use\"}" }));
    }
    const plain = "{\"id\":\"m\",\"content\":[{\"type\":\"text\",\"text\":\"C\"}],\"stop_reason\":\"end_turn\"}";
    var accepted: usize = 0;
    for (bodies.items) |body| {
        var p: Provider = undefined;
        try p.init(.json, &.{ body, plain, plain });
        defer p.deinit();
        var client = try ai.ClaudeClient.initWithConfig(gpa, .{ .api_key = "k", .base_url = p.url() });
        defer client.deinit();
        const config = ai.ClaudeClient.defaultConfig();
        var reply = client.sendMessage("a", config) catch |err| {
            try std.testing.expectEqual(error.InvalidResponse, err);
            continue;
        };
        defer reply.deinit();
        accepted += 1;
        // As the provider wrote it, and from the portable fields.
        for ([_]?common.ProviderContent{ reply.message.provider_content, null }) |content| {
            var history = [_]common.AIMessage{reply.message};
            history[0].provider_content = content;
            var next = try client.sendMessageWithContext("b", &history, config);
            next.deinit();
        }
    }
    try std.testing.expect(accepted > 0 and accepted < last - first);
}
