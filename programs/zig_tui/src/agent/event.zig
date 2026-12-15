//! The agent's event stream as a host receives it (zig_agent spec `01-events.md`): one
//! compact JSON object per event, `type` first. Decoding is lenient the way the spec's
//! consumers are: an unknown `type` is `.unknown`, an absent optional field is null, and a
//! value of the wrong JSON kind reads as absent (the recorded goldens mask timings as
//! strings such as `"<MS>"`; those read as "not reported", never as a number).

const std = @import("std");

const Value = std.json.Value;

pub const Usage = struct {
    /// Session-cumulative prompt tokens.
    tokens_in: u64 = 0,
    /// Session-cumulative output tokens.
    tokens_out: u64 = 0,
    /// This call's prompt: fresh + cache read + cache write.
    context_tokens: u64 = 0,
    /// This call's cache-read tokens.
    cache_read: u64 = 0,
    /// Session-cumulative cost.
    cost_usd: f64 = 0,
    cost_is_estimate: bool = true,
    cost_unpriced: bool = false,
    ttft_ms: ?u64 = null,
    call: ?Call = null,
};

/// One model call on its own (`usage.call`).
pub const Call = struct {
    model: []const u8 = "",
    input_tokens: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    /// Output tokens, reasoning included.
    output_tokens: u64 = 0,
    /// Present only when the provider reported it.
    reasoning_tokens: ?u64 = null,
    cost_usd: f64 = 0,
    duration_ms: ?u64 = null,
    stop_reason: ?[]const u8 = null,
};

pub const Event = union(enum) {
    session: struct { id: []const u8, model: []const u8 },
    estimate: struct { input_tokens: u64, approx_cost: f64 },
    text: []const u8,
    thinking: []const u8,
    steered: []const u8,
    retry: struct { phase: []const u8, attempt: u64, reason: []const u8 },
    tool_start: struct { id: []const u8, name: []const u8 },
    tool_input_progress: struct { id: []const u8, name: []const u8, chars: u64, est_tokens: u64, path: ?[]const u8 },
    generating: struct { quiet_ms: u64, after: []const u8, est_tokens: u64 },
    tool_executing: struct { id: []const u8, name: []const u8, input: Value },
    tool_progress: struct { id: []const u8, payload: Value },
    tool_result: struct { id: []const u8, name: []const u8, preview: []const u8, data: Value },
    action_staged: struct { id: []const u8, tool: []const u8, input: Value, description: []const u8 },
    client_tool: struct { id: []const u8, tool: []const u8, input: Value },
    action_resolved: struct { id: []const u8, decision: []const u8, result: Value },
    context_window: struct { model: []const u8, tokens: u64, previous: u64, source: []const u8 },
    tool_results_cleared: struct { cleared: usize, tokens_before: u64, tokens_after: u64, context_window: ?u64 },
    compaction: struct { dropped_units: u64, tokens_before: u64, tokens_after: u64, context_window: ?u64 },
    usage: Usage,
    refusal: struct { message: []const u8, category: ?[]const u8 },
    @"error": []const u8,
    done: []const u8,
    unknown: []const u8,
};

pub const ParseError = error{ InvalidEvent, OutOfMemory };

/// Decode one event line. Strings and JSON values point into `arena`.
pub fn parse(arena: std.mem.Allocator, line: []const u8) ParseError!Event {
    const root = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch return error.InvalidEvent;
    const obj = switch (root) {
        .object => |o| o,
        else => return error.InvalidEvent,
    };
    const ty = str(obj, "type") orelse return error.InvalidEvent;
    const T = std.meta.Tag(Event);
    const tag = std.meta.stringToEnum(T, ty) orelse return .{ .unknown = ty };
    return switch (tag) {
        .session => .{ .session = .{ .id = str(obj, "id") orelse "", .model = str(obj, "model") orelse "" } },
        .estimate => .{ .estimate = .{ .input_tokens = int(obj, "input_tokens") orelse 0, .approx_cost = float(obj, "approx_cost") orelse 0 } },
        .text => .{ .text = str(obj, "content") orelse "" },
        .thinking => .{ .thinking = str(obj, "content") orelse "" },
        .steered => .{ .steered = str(obj, "content") orelse "" },
        .retry => .{ .retry = .{ .phase = str(obj, "phase") orelse "", .attempt = int(obj, "attempt") orelse 0, .reason = str(obj, "reason") orelse "" } },
        .tool_start => .{ .tool_start = .{ .id = str(obj, "id") orelse "", .name = str(obj, "name") orelse "" } },
        .tool_input_progress => .{ .tool_input_progress = .{
            .id = str(obj, "id") orelse "",
            .name = str(obj, "name") orelse "",
            .chars = int(obj, "chars") orelse 0,
            .est_tokens = int(obj, "est_tokens") orelse 0,
            .path = str(obj, "path"),
        } },
        .generating => .{ .generating = .{
            .quiet_ms = int(obj, "quiet_ms") orelse 0,
            .after = str(obj, "after") orelse "",
            .est_tokens = int(obj, "est_tokens") orelse 0,
        } },
        .tool_executing => .{ .tool_executing = .{ .id = str(obj, "id") orelse "", .name = str(obj, "name") orelse "", .input = obj.get("input") orelse .null } },
        .tool_progress => .{ .tool_progress = .{ .id = str(obj, "id") orelse "", .payload = root } },
        .tool_result => .{ .tool_result = .{
            .id = str(obj, "id") orelse "",
            .name = str(obj, "name") orelse "",
            .preview = str(obj, "preview") orelse "",
            .data = obj.get("data") orelse .null,
        } },
        .action_staged => .{ .action_staged = .{
            .id = str(obj, "id") orelse "",
            .tool = str(obj, "tool") orelse "",
            .input = obj.get("input") orelse .null,
            .description = str(obj, "description") orelse "",
        } },
        .client_tool => .{ .client_tool = .{ .id = str(obj, "id") orelse "", .tool = str(obj, "tool") orelse "", .input = obj.get("input") orelse .null } },
        .action_resolved => .{ .action_resolved = .{
            .id = str(obj, "id") orelse "",
            .decision = str(obj, "decision") orelse "",
            .result = obj.get("result") orelse .null,
        } },
        .context_window => .{ .context_window = .{
            .model = str(obj, "model") orelse "",
            .tokens = int(obj, "tokens") orelse 0,
            .previous = int(obj, "previous") orelse 0,
            .source = str(obj, "source") orelse "",
        } },
        .tool_results_cleared => .{ .tool_results_cleared = .{
            .cleared = if (obj.get("cleared_ids")) |v| switch (v) {
                .array => |a| a.items.len,
                else => 0,
            } else 0,
            .tokens_before = int(obj, "tokens_before") orelse 0,
            .tokens_after = int(obj, "tokens_after") orelse 0,
            .context_window = int(obj, "context_window"),
        } },
        .compaction => .{ .compaction = .{
            .dropped_units = int(obj, "dropped_units") orelse 0,
            .tokens_before = int(obj, "tokens_before") orelse 0,
            .tokens_after = int(obj, "tokens_after") orelse 0,
            .context_window = int(obj, "context_window"),
        } },
        .usage => .{ .usage = parseUsage(obj) },
        .refusal => .{ .refusal = .{ .message = str(obj, "message") orelse "", .category = str(obj, "category") } },
        .@"error" => .{ .@"error" = str(obj, "message") orelse "" },
        .done => .{ .done = str(obj, "reason") orelse "" },
        .unknown => .{ .unknown = ty },
    };
}

fn parseUsage(obj: std.json.ObjectMap) Usage {
    var u = Usage{
        .tokens_in = int(obj, "tokens_in") orelse 0,
        .tokens_out = int(obj, "tokens_out") orelse 0,
        .context_tokens = int(obj, "context_tokens") orelse 0,
        .cache_read = int(obj, "cache_read") orelse 0,
        .cost_usd = float(obj, "cost_usd") orelse 0,
        .cost_is_estimate = boolean(obj, "cost_is_estimate") orelse true,
        .cost_unpriced = boolean(obj, "cost_unpriced") orelse false,
        .ttft_ms = int(obj, "ttft_ms"),
    };
    if (obj.get("call")) |cv| switch (cv) {
        .object => |c| u.call = .{
            .model = str(c, "model") orelse "",
            .input_tokens = int(c, "input_tokens") orelse 0,
            .cache_read = int(c, "cache_read") orelse 0,
            .cache_write = int(c, "cache_write") orelse 0,
            .output_tokens = int(c, "output_tokens") orelse 0,
            .reasoning_tokens = int(c, "reasoning_tokens"),
            .cost_usd = float(c, "cost_usd") orelse 0,
            .duration_ms = int(c, "duration_ms"),
            .stop_reason = str(c, "stop_reason"),
        },
        else => {},
    };
    return u;
}

pub fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn int(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

pub fn float(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn boolean(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// Compact JSON of a value (for showing a tool's input or result data).
pub fn compactJson(allocator: std.mem.Allocator, v: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, v, .{});
}

test "decode the usage_cache recording's usage line, masks read as absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line =
        \\{"type":"usage","tokens_in":5600,"tokens_out":7,"context_tokens":5600,"cache_read":4000,"cost_usd":0.0005574,"cost_is_estimate":true,"cost_unpriced":false,"ttft_ms":"<MS>","call":{"model":"deepseek-chat","input_tokens":1000,"cache_read":4000,"cache_write":600,"output_tokens":7,"cost_usd":0.0005574,"duration_ms":"<MS>","stop_reason":"end_turn"}}
    ;
    const ev = try parse(arena.allocator(), line);
    const u = ev.usage;
    try std.testing.expectEqual(@as(u64, 5600), u.context_tokens);
    try std.testing.expectEqual(@as(u64, 4000), u.cache_read);
    try std.testing.expectEqual(@as(f64, 0.0005574), u.cost_usd);
    try std.testing.expect(u.ttft_ms == null);
    try std.testing.expectEqual(@as(u64, 600), u.call.?.cache_write);
    try std.testing.expect(u.call.?.reasoning_tokens == null);
    try std.testing.expect(u.call.?.duration_ms == null);
}

test "decode cards, results and unknown types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const staged = try parse(a, "{\"type\":\"action_staged\",\"id\":\"call_r\",\"tool\":\"run_command\",\"input\":{\"argv\":[\"python3\",\"-c\",\"print(1)\"]},\"description\":\"d\"}");
    try std.testing.expectEqualStrings("run_command", staged.action_staged.tool);
    try std.testing.expect(staged.action_staged.input == .object);
    const unk = try parse(a, "{\"type\":\"chronos_tick\",\"tick\":1}");
    try std.testing.expectEqualStrings("chronos_tick", unk.unknown);
    try std.testing.expectError(error.InvalidEvent, parse(a, "[1]"));
    const err = try parse(a, "{\"type\":\"error\",\"message\":\"Cancelled.\"}");
    try std.testing.expectEqualStrings("Cancelled.", err.@"error");
}
