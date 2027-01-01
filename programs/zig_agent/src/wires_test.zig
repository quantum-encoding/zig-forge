//! The `messages`, `responses` and `interactions` wires against the vendors'
//! own streamed examples (src/testdata/README.md) and documented request shapes.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const stream = @import("stream.zig");
const events = @import("events.zig");
const dialects = @import("dialects.zig");
const messages = @import("messages.zig");
const t = std.testing;
const Value = json.Value;

fn noEmit(_: *anyopaque, _: events.Event) void {}
fn zero(_: *anyopaque) u64 {
    return 0;
}
fn noRandom(_: *anyopaque, b: []u8) void {
    @memset(b, 0);
}
var nothing: u8 = 0;

const Decoded = struct { final: stream.Final, err: ?[]const u8, complete: bool };

fn decode(ar: std.mem.Allocator, d: dialects.Dialect, body: []const u8, chunk: usize) !Decoded {
    var acc = stream.Accumulator.init(ar, .{ .ctx = &nothing, .emit = noEmit, .now_ns = zero, .random = noRandom });
    acc.origin = "here";
    var dec = dialects.Decoder.init(d, &acc, 0);
    var i: usize = 0;
    while (i < body.len) : (i += chunk) {
        const more = dec.feed(body[i..@min(body.len, i + chunk)]) catch break;
        if (!more) break;
    }
    if (acc.err == null) try dec.end();
    return .{ .final = try acc.finish(), .err = acc.err, .complete = acc.complete };
}

/// Lines of a JSONL file as an event stream.
fn sse(ar: std.mem.Allocator, lines: []const []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try o.appendSlice(ar, "data: ");
        try o.appendSlice(ar, l);
        try o.appendSlice(ar, "\n\n");
    }
    return o.toOwnedSlice(ar);
}

fn event(comptime name: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, @embedFile("testdata/responses_events.jsonl"), '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "{\"type\":\"" ++ name ++ "\"")) return l;
    unreachable;
}

fn expectJson(ar: std.mem.Allocator, want: []const u8, got: Value) !void {
    try t.expectEqualStrings(try json.stringify(ar, try json.parse(ar, want)), try json.stringify(ar, got));
}

fn encoded(ar: std.mem.Allocator, d: dialects.Dialect, req: dialects.Request) !Value {
    return json.parse(ar, try dialects.encode(ar, d, req));
}

const weather_schema = "{\"type\":\"object\",\"properties\":{\"location\":{\"type\":\"string\"}},\"required\":[\"location\"]}";

test "messages: text, tool call and thinking examples, for any split" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    for ([_]usize{ 1, 7, 1 << 20 }) |chunk| {
        const x = try decode(ar, .messages, @embedFile("testdata/messages_text.sse"), chunk);
        try t.expect(x.complete);
        try t.expectEqualStrings("Hello!", x.final.blocks[0].text.text);
        try t.expectEqualStrings("end_turn", x.final.stop_reason.?);
        try t.expectEqual(@as(u64, 25), x.final.usage.fresh_input);
        try t.expectEqual(@as(u64, 15), x.final.usage.output);

        const y = try decode(ar, .messages, @embedFile("testdata/messages_tool.sse"), chunk);
        try t.expectEqualStrings("Okay, let's check the weather for San Francisco, CA:", y.final.blocks[0].text.text);
        const call = y.final.blocks[1].tool_use;
        try t.expectEqualStrings("toolu_01T1x1fJ34qAmk2tNTrN7Up6", call.id);
        try t.expectEqualStrings("San Francisco, CA", json.getStr(call.input, "location").?);
        try t.expectEqualStrings("tool_use", y.final.stop_reason.?);
        try t.expectEqual(@as(u64, 472), y.final.usage.prompt_count);

        const z = try decode(ar, .messages, @embedFile("testdata/messages_thinking.sse"), chunk);
        const th = z.final.blocks[0].thinking;
        try t.expect(std.mem.startsWith(u8, th.thinking, "I need to plan a zero-downtime move"));
        try t.expectEqualStrings("EqQBCgIYAhIM1gbcDa9GJwZA2b3hGgxBdjrkzLoky3dl1pkiMOYds...", th.signature.?);
        try t.expectEqualStrings("here", th.origin.?);
    }
}

test "messages: an error event fails, a cut stream is not complete" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const e = try decode(ar, .messages, "event: error\ndata: {\"type\": \"error\", \"error\": {\"type\": \"overloaded_error\", \"message\": \"Overloaded\"}}\n\n", 9);
    try t.expect(std.mem.indexOf(u8, e.err.?, "overloaded_error") != null);
    const body = @embedFile("testdata/messages_tool.sse");
    const cut = try decode(ar, .messages, body[0..std.mem.indexOf(u8, body, "event: message_stop").?], 64);
    try t.expect(!cut.complete);
}

test "messages: a finished turn goes back in the documented shape" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    var call = [_]types.Block{
        .{ .thinking = .{ .thinking = "", .signature = "sig", .origin = "here" } },
        .{ .thinking = .{ .thinking = "", .origin = "here", .item = try json.parse(ar, "{\"type\":\"redacted_thinking\",\"data\":\"xyz\"}") } },
        .{ .text = .{ .text = "Let me check the weather." } },
        .{ .tool_use = .{ .id = "toolu_abc123", .name = "get_weather", .input = try json.parse(ar, "{\"location\":\"Paris\"}") } },
    };
    var q = [_]types.Block{.{ .text = .{ .text = "What is the weather in Paris?" } }};
    var res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "toolu_abc123", .content = "72F and sunny" } }};
    var note = [_]types.Block{.{ .text = .{ .text = "be brief" } }};
    const msgs = [_]types.Message{
        .{ .role = .user, .content = &q },
        .{ .role = .assistant, .content = &call },
        .{ .role = .user, .content = &res },
        .{ .role = .system, .content = &note },
    };
    const tool = [_]dialects.ToolSpec{.{ .name = "get_weather", .description = "Get current weather", .schema = try json.parse(ar, weather_schema) }};
    var req: dialects.Request = .{ .model = "claude-opus-5-6", .system = "Be exact.", .messages = &msgs, .tools = &tool, .max_tokens = 16000, .effort = "high", .origin = "here", .first_party = true };
    const v = try encoded(ar, .messages, req);
    try expectJson(ar,
        \\[{"role":"user","content":[{"type":"text","text":"What is the weather in Paris?"}]},
        \\ {"role":"assistant","content":[{"type":"thinking","thinking":"","signature":"sig"},{"type":"redacted_thinking","data":"xyz"},
        \\  {"type":"text","text":"Let me check the weather."},{"type":"tool_use","id":"toolu_abc123","name":"get_weather","input":{"location":"Paris"}}]},
        \\ {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_abc123","content":"72F and sunny"},
        \\  {"type":"text","text":"<system-context>be brief</system-context>"}]}]
    , json.get(v, "messages").?);
    try expectJson(ar, "{\"type\":\"adaptive\",\"display\":\"summarized\",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}}", json.get(v, "thinking").?);
    try expectJson(ar, "{\"effort\":\"high\"}", json.get(v, "output_config").?);
    try expectJson(ar, "{\"type\":\"ephemeral\"}", json.get(v, "cache_control").?);
    try t.expect(json.getBool(json.getArr(v, "tools").?[0], "eager_input_streaming").?);
    // the API version in use refuses sampling parameters
    for ([_][]const u8{ "temperature", "top_p", "top_k" }) |k| try t.expect(json.get(v, k) == null);

    // a compatible server gets none of the fields only Anthropic takes
    req.first_party = false;
    const plain = try encoded(ar, .messages, req);
    try t.expect(json.get(plain, "cache_control") == null);
    try t.expect(json.get(json.get(plain, "thinking").?, "block_binding") == null);
    try t.expect(json.get(json.getArr(plain, "tools").?[0], "eager_input_streaming") == null);
}

test "messages: which Claude models think adaptively" {
    for ([_][]const u8{ "claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5", "claude-opus-4-6", "anthropic/claude-fable-5-2" }) |m| try t.expect(messages.adaptive(m));
    for ([_][]const u8{ "claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-opus-4-5-20251101", "claude-opus-4-1", "claude-3-7-sonnet", "deepseek-flash" }) |m| try t.expect(!messages.adaptive(m));
    for ([_][]const u8{ "claude-opus-5-6", "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-1", "claude-haiku-5-5" }) |m| try t.expect(messages.bound(m));
    for ([_][]const u8{ "claude-opus-5", "claude-opus-4-8", "claude-sonnet-5", "claude-fable-5" }) |m| try t.expect(!messages.bound(m));
}

test "responses: the function-calling example, then the turn goes back" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(ar, event("response.reasoning_summary_text.delta"));
    const reasoning = "{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"gAAA\"}";
    try lines.append(ar, "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ reasoning ++ "}");
    var it = std.mem.tokenizeScalar(u8, @embedFile("testdata/responses_tool_items.jsonl"), '\n');
    while (it.next()) |l| try lines.append(ar, try std.mem.replaceOwned(u8, ar, l, "\"output_index\":0", "\"output_index\":1"));
    try lines.append(ar, "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":12000,\"input_tokens_details\":{\"cached_tokens\":4000,\"cache_write_tokens\":7000},\"output_tokens\":1186,\"output_tokens_details\":{\"reasoning_tokens\":1024}}}}");
    const body = try sse(ar, lines.items);
    for ([_]usize{ 1, 11, 1 << 20 }) |chunk| {
        const d = try decode(ar, .responses, body, chunk);
        try t.expect(d.complete);
        try t.expectEqualStrings("tool_use", d.final.stop_reason.?);
        try t.expect(std.mem.startsWith(u8, d.final.blocks[0].thinking.thinking, "**Responding to a greeting**"));
        const call = d.final.blocks[1].tool_use;
        try t.expectEqualStrings("call_1234xyz", call.id);
        try t.expectEqualStrings("Paris, France", json.getStr(call.input, "location").?);
        // the prompt-caching guide's worked example: 12000 - 4000 - 7000
        try t.expectEqual(@as(u64, 1000), d.final.usage.fresh_input);
        try t.expectEqual(@as(u64, 12000), d.final.usage.promptSize());
        try t.expectEqual(@as(u64, 1186), d.final.usage.output);
        try t.expectEqual(@as(?u64, 1024), d.final.usage.reasoning);

        var q = [_]types.Block{.{ .text = .{ .text = "Weather in Paris?" } }};
        var res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "call_1234xyz", .content = "sunny" } }};
        const msgs = [_]types.Message{ .{ .role = .user, .content = &q }, .{ .role = .assistant, .content = d.final.blocks }, .{ .role = .user, .content = &res } };
        const tool = [_]dialects.ToolSpec{.{ .name = "get_weather", .description = "Weather", .schema = try json.parse(ar, weather_schema) }};
        const v = try encoded(ar, .responses, .{ .model = "gpt-6.3-astra", .system = "Be exact.", .messages = &msgs, .tools = &tool, .max_tokens = 25000, .effort = "medium", .origin = "here" });
        try expectJson(ar, "[{\"role\":\"developer\",\"content\":\"Be exact.\"},{\"role\":\"user\",\"content\":\"Weather in Paris?\"}," ++ reasoning ++
            \\,{"type":"function_call","call_id":"call_1234xyz","name":"get_weather","arguments":"{\"location\":\"Paris, France\"}"},
            \\{"type":"function_call_output","call_id":"call_1234xyz","output":"sunny"}]
        , json.get(v, "input").?);
        try t.expect(!json.getBool(v, "store").?);
        try t.expect(!json.getBool(json.getArr(v, "tools").?[0], "strict").?);
        try expectJson(ar, "{\"effort\":\"medium\",\"summary\":\"auto\"}", json.get(v, "reasoning").?);
    }
}

test "responses: completed, incomplete, failed and error examples" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const full = json.get(json.get(try json.parse(ar, event("response.completed")), "response").?, "output").?.array.items[0];
    const item = try std.fmt.allocPrint(ar, "{{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}", .{try json.stringify(ar, full)});
    const ok = try decode(ar, .responses, try sse(ar, &.{ item, event("response.completed") }), 50);
    try t.expect(std.mem.startsWith(u8, ok.final.blocks[0].text.text, "In a shimmering forest"));
    try t.expectEqualStrings("end_turn", ok.final.stop_reason.?);
    const cut = try decode(ar, .responses, try sse(ar, &.{ event("response.output_text.delta"), event("response.incomplete") }), 50);
    try t.expectEqualStrings("max_tokens", cut.final.stop_reason.?);
    try t.expectEqualStrings("In", cut.final.blocks[0].text.text);
    const failed = try decode(ar, .responses, try sse(ar, &.{event("response.failed")}), 50);
    try t.expect(!failed.complete and std.mem.indexOf(u8, failed.err.?, "The model failed to generate a response.") != null);
    const err = try decode(ar, .responses, try sse(ar, &.{event("error")}), 50);
    try t.expect(std.mem.indexOf(u8, err.err.?, "ERR_SOMETHING") != null);
    const short = try decode(ar, .responses, try sse(ar, &.{event("response.output_text.delta")}), 50);
    try t.expect(!short.complete);
}

test "interactions: text and function-call examples, then the turn goes back" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    for ([_]usize{ 1, 13, 1 << 20 }) |chunk| {
        const x = try decode(ar, .interactions, @embedFile("testdata/interactions_text.sse"), chunk);
        try t.expect(x.complete);
        try t.expectEqualStrings("1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13,", x.final.blocks[1].text.text);
        try t.expectEqualStrings("end_turn", x.final.stop_reason.?);
        // total_tokens is 346: 11 in, 90 out, 245 thought
        try t.expectEqual(@as(u64, 346), x.final.usage.promptSize() + x.final.usage.output);
        try t.expectEqual(@as(?u64, 245), x.final.usage.reasoning);

        const y = try decode(ar, .interactions, @embedFile("testdata/interactions_tool.sse"), chunk);
        try t.expectEqualStrings("tool_use", y.final.stop_reason.?);
        try t.expectEqual(@as(usize, 2), y.final.blocks.len);
        const call = y.final.blocks[1].tool_use;
        try t.expectEqualStrings("ktr5aysg", call.id);
        try t.expectEqualStrings("Mount Elbrus, Russia", json.getStr(call.input, "location").?);

        var q = [_]types.Block{.{ .text = .{ .text = "Weather?" } }};
        var res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "ktr5aysg", .content = "{\"weather\":\"sunny\"}" } }};
        const msgs = [_]types.Message{ .{ .role = .user, .content = &q }, .{ .role = .assistant, .content = y.final.blocks }, .{ .role = .user, .content = &res } };
        const tool = [_]dialects.ToolSpec{.{ .name = "get_weather", .description = "Weather", .schema = try json.parse(ar, weather_schema) }};
        const v = try encoded(ar, .interactions, .{ .model = "gemini-helium", .system = "Be exact.", .messages = &msgs, .tools = &tool, .tool_choice_none = true, .max_tokens = 1000, .effort = "max", .origin = "here" });
        try expectJson(ar,
            \\[{"type":"user_input","content":[{"type":"text","text":"Weather?"}]},{"type":"thought","signature":"..."},
            \\ {"type":"function_call","id":"ktr5aysg","name":"get_weather","arguments":{"location":"Mount Elbrus, Russia"}},
            \\ {"type":"function_result","call_id":"ktr5aysg","name":"get_weather","result":[{"type":"text","text":"{\"weather\":\"sunny\"}"}]}]
        , json.get(v, "input").?);
        try expectJson(ar, "{\"max_output_tokens\":1000,\"thinking_summaries\":\"auto\",\"thinking_level\":\"xhigh\",\"tool_choice\":\"none\"}", json.get(v, "generation_config").?);
        try t.expect(!json.getBool(v, "store").?);
    }
}

test "reasoning signed by one provider is never sent to another" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const secret = "SIGNED-ELSEWHERE";
    var blocks = [_]types.Block{
        .{ .thinking = .{ .thinking = "", .signature = secret, .origin = "messages:api.anthropic.com", .item = try json.parse(ar, "{\"type\":\"reasoning\",\"encrypted_content\":\"SIGNED-ELSEWHERE\"}") } },
        .{ .text = .{ .text = "Checking.", .signature = secret, .origin = "messages:api.anthropic.com" } },
        .{ .tool_use = .{ .id = "functions.look:0", .name = "look", .input = json.emptyObject(ar), .signature = secret, .origin = "messages:api.anthropic.com" } },
    };
    var res = [_]types.Block{.{ .tool_result = .{ .tool_use_id = "functions.look:0", .content = "ok" } }};
    const msgs = [_]types.Message{ .{ .role = .assistant, .content = &blocks }, .{ .role = .user, .content = &res } };
    for (std.enums.values(dialects.Dialect)) |d| {
        const body = try dialects.encode(ar, d, .{ .model = "m", .messages = &msgs, .max_tokens = 10, .origin = "x:elsewhere" });
        try t.expect(std.mem.indexOf(u8, body, secret) == null);
        try t.expect(std.mem.indexOf(u8, body, "Checking.") != null);
    }
    // its issuer does get it back, unless it refused it
    for ([_]dialects.Dialect{ .messages, .responses, .interactions }) |d| {
        var req: dialects.Request = .{ .model = "m", .messages = &msgs, .max_tokens = 10, .origin = "messages:api.anthropic.com" };
        try t.expect(std.mem.indexOf(u8, try dialects.encode(ar, d, req), secret) != null);
        req.replay_reasoning = false;
        try t.expect(std.mem.indexOf(u8, try dialects.encode(ar, d, req), secret) == null);
    }
    // a call id the wire would refuse is mapped the same way on both sides
    const v = try encoded(ar, .messages, .{ .model = "m", .messages = &msgs, .max_tokens = 10 });
    const m = json.getArr(v, "messages").?;
    const use = json.getStr(json.getArr(m[0], "content").?[1], "id").?;
    try t.expectEqualStrings(use, json.getStr(json.getArr(m[1], "content").?[0], "tool_use_id").?);
    for (use) |ch| try t.expect(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-');
}

test "a stored block reads back with its origin, item and phase" {
    var a = std.heap.ArenaAllocator.init(t.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const line = "{\"type\":\"thinking\",\"thinking\":\"x\",\"origin\":\"responses:h\",\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"e\"}}";
    const b = try types.readBlock(ar, try json.parse(ar, line));
    try t.expectEqualStrings("responses:h", b.thinking.origin.?);
    try t.expectEqualStrings("e", json.getStr(b.thinking.item.?, "encrypted_content").?);
    const text = try types.readBlock(ar, try json.parse(ar, "{\"type\":\"text\",\"text\":\"x\",\"phase\":\"commentary\"}"));
    try t.expectEqualStrings("commentary", text.text.phase.?);
}
