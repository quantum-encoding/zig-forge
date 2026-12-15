//! The engine's event stream (spec 01). Each event serialises to one compact
//! JSON object, `type` first, fields in the spec's order.

const std = @import("std");
const json = @import("json.zig");
const Value = json.Value;

pub const CallUsage = struct {
    model: []const u8,
    input_tokens: u64,
    cache_read: u64,
    cache_write: u64,
    output_tokens: u64,
    reasoning_tokens: ?u64 = null,
    cost_usd: f64,
    duration_ms: u64,
    stop_reason: ?[]const u8 = null,
    prefill_tokens: ?u64 = null,
    prefill_ms: ?u64 = null,
    gen_tokens: ?u64 = null,
    gen_ms: ?u64 = null,
    model_memory_bytes: ?u64 = null,
};

pub const UsageEvent = struct {
    tokens_in: u64,
    tokens_out: u64,
    context_tokens: u64,
    cache_read: u64,
    cost_usd: f64,
    cost_is_estimate: bool,
    cost_unpriced: bool,
    ttft_ms: ?u64 = null,
    call: CallUsage,
};

pub const Event = union(enum) {
    session: struct { id: []const u8, model: []const u8 },
    estimate: struct { input_tokens: u64, approx_cost: f64 },
    text: struct { content: []const u8 },
    thinking: struct { content: []const u8 },
    steered: struct { content: []const u8 },
    retry: struct { phase: []const u8, attempt: u32, reason: []const u8 },
    tool_start: struct { id: []const u8, name: []const u8 },
    tool_input_progress: struct { id: []const u8, name: []const u8, chars: u64, est_tokens: u64, path: ?[]const u8 = null },
    generating: struct { quiet_ms: u64, after: []const u8, est_tokens: u64 },
    tool_executing: struct { id: []const u8, name: []const u8, input: Value },
    tool_progress: struct { id: []const u8, progress: Value },
    tool_result: struct { id: []const u8, name: []const u8, preview: []const u8, data: Value },
    action_staged: struct { id: []const u8, tool: []const u8, input: Value, description: []const u8 },
    client_tool: struct { id: []const u8, tool: []const u8, input: Value },
    action_resolved: struct { id: []const u8, decision: []const u8, result: Value },
    context_window: struct { model: []const u8, tokens: u64, previous: u64, source: []const u8 },
    tool_results_cleared: struct { cleared_ids: []const []const u8, kept_recent: u64, tokens_before: u64, tokens_after: u64, context_window: u64 },
    compaction: struct { dropped_units: u64, tokens_before: u64, tokens_after: u64, handoff: bool, context_window: u64 },
    usage: UsageEvent,
    refusal: struct { message: []const u8, category: ?[]const u8 = null },
    @"error": struct { message: []const u8 },
    done: struct { reason: []const u8 },
};

pub fn serialize(o: *json.Out, ev: Event) !void {
    try o.raw("{\"type\":");
    try o.str(@tagName(ev));
    switch (ev) {
        .session => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("model", false);
            try o.str(e.model);
        },
        .estimate => |e| {
            try o.key("input_tokens", false);
            try o.int(e.input_tokens);
            try o.key("approx_cost", false);
            try o.float(e.approx_cost);
        },
        .text => |e| {
            try o.key("content", false);
            try o.str(e.content);
        },
        .thinking => |e| {
            try o.key("content", false);
            try o.str(e.content);
        },
        .steered => |e| {
            try o.key("content", false);
            try o.str(e.content);
        },
        .retry => |e| {
            try o.key("phase", false);
            try o.str(e.phase);
            try o.key("attempt", false);
            try o.int(e.attempt);
            try o.key("reason", false);
            try o.str(e.reason);
        },
        .tool_start => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("name", false);
            try o.str(e.name);
        },
        .tool_input_progress => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("name", false);
            try o.str(e.name);
            try o.key("chars", false);
            try o.int(e.chars);
            try o.key("est_tokens", false);
            try o.int(e.est_tokens);
            if (e.path) |p| {
                try o.key("path", false);
                try o.str(p);
            }
        },
        .generating => |e| {
            try o.key("quiet_ms", false);
            try o.int(e.quiet_ms);
            try o.key("after", false);
            try o.str(e.after);
            try o.key("est_tokens", false);
            try o.int(e.est_tokens);
        },
        .tool_executing => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("name", false);
            try o.str(e.name);
            try o.key("input", false);
            try o.value(e.input);
        },
        .tool_progress => |e| {
            try o.key("id", false);
            try o.str(e.id);
            switch (e.progress) {
                .object => |obj| {
                    var it = obj.iterator();
                    while (it.next()) |kv| {
                        try o.key(kv.key_ptr.*, false);
                        try o.value(kv.value_ptr.*);
                    }
                },
                else => {
                    try o.key("value", false);
                    try o.value(e.progress);
                },
            }
        },
        .tool_result => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("name", false);
            try o.str(e.name);
            try o.key("preview", false);
            try o.str(e.preview);
            try o.key("data", false);
            try o.value(e.data);
        },
        .action_staged => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("tool", false);
            try o.str(e.tool);
            try o.key("input", false);
            try o.value(e.input);
            try o.key("description", false);
            try o.str(e.description);
        },
        .client_tool => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("tool", false);
            try o.str(e.tool);
            try o.key("input", false);
            try o.value(e.input);
        },
        .action_resolved => |e| {
            try o.key("id", false);
            try o.str(e.id);
            try o.key("decision", false);
            try o.str(e.decision);
            try o.key("result", false);
            try o.value(e.result);
        },
        .context_window => |e| {
            try o.key("model", false);
            try o.str(e.model);
            try o.key("tokens", false);
            try o.int(e.tokens);
            try o.key("previous", false);
            try o.int(e.previous);
            try o.key("source", false);
            try o.str(e.source);
        },
        .tool_results_cleared => |e| {
            try o.key("cleared_ids", false);
            try o.byte('[');
            for (e.cleared_ids, 0..) |id, i| {
                if (i > 0) try o.byte(',');
                try o.str(id);
            }
            try o.byte(']');
            try o.key("kept_recent", false);
            try o.int(e.kept_recent);
            try o.key("tokens_before", false);
            try o.int(e.tokens_before);
            try o.key("tokens_after", false);
            try o.int(e.tokens_after);
            try o.key("context_window", false);
            try o.int(e.context_window);
        },
        .compaction => |e| {
            try o.key("dropped_units", false);
            try o.int(e.dropped_units);
            try o.key("tokens_before", false);
            try o.int(e.tokens_before);
            try o.key("tokens_after", false);
            try o.int(e.tokens_after);
            try o.key("handoff", false);
            try o.boolean(e.handoff);
            try o.key("context_window", false);
            try o.int(e.context_window);
        },
        .usage => |e| try writeUsage(o, e),
        .refusal => |e| {
            try o.key("message", false);
            try o.str(e.message);
            try o.key("category", false);
            try o.optStr(e.category);
        },
        .@"error" => |e| {
            try o.key("message", false);
            try o.str(e.message);
        },
        .done => |e| {
            try o.key("reason", false);
            try o.str(e.reason);
        },
    }
    try o.byte('}');
}

fn writeUsage(o: *json.Out, e: UsageEvent) !void {
    try o.key("tokens_in", false);
    try o.int(e.tokens_in);
    try o.key("tokens_out", false);
    try o.int(e.tokens_out);
    try o.key("context_tokens", false);
    try o.int(e.context_tokens);
    try o.key("cache_read", false);
    try o.int(e.cache_read);
    try o.key("cost_usd", false);
    try o.float(e.cost_usd);
    try o.key("cost_is_estimate", false);
    try o.boolean(e.cost_is_estimate);
    try o.key("cost_unpriced", false);
    try o.boolean(e.cost_unpriced);
    if (e.ttft_ms) |t| {
        try o.key("ttft_ms", false);
        try o.int(t);
    }
    const c = e.call;
    try o.raw(",\"call\":{\"model\":");
    try o.str(c.model);
    try o.key("input_tokens", false);
    try o.int(c.input_tokens);
    try o.key("cache_read", false);
    try o.int(c.cache_read);
    try o.key("cache_write", false);
    try o.int(c.cache_write);
    try o.key("output_tokens", false);
    try o.int(c.output_tokens);
    if (c.reasoning_tokens) |r| {
        try o.key("reasoning_tokens", false);
        try o.int(r);
    }
    try o.key("cost_usd", false);
    try o.float(c.cost_usd);
    try o.key("duration_ms", false);
    try o.int(c.duration_ms);
    if (c.stop_reason) |s| {
        try o.key("stop_reason", false);
        try o.str(s);
    }
    inline for (.{ "prefill_tokens", "prefill_ms", "gen_tokens", "gen_ms", "model_memory_bytes" }) |f| {
        if (@field(c, f)) |v| {
            try o.key(f, false);
            try o.int(v);
        }
    }
    try o.byte('}');
}

/// Where events go. `deliver` must not block; a gone consumer drops events.
pub const Sink = struct {
    ctx: ?*anyopaque,
    deliver: *const fn (ctx: ?*anyopaque, ev: *const Event, line: []const u8) void,
};

test "usage event field order" {
    const gpa = std.testing.allocator;
    var o = json.Out.init(gpa);
    defer o.deinit();
    try serialize(&o, .{ .usage = .{
        .tokens_in = 120, .tokens_out = 3, .context_tokens = 120, .cache_read = 0, .cost_usd = 0, .cost_is_estimate = true, .cost_unpriced = true, .ttft_ms = 5,
        .call = .{ .model = "conf-model", .input_tokens = 120, .cache_read = 0, .cache_write = 0, .output_tokens = 3, .cost_usd = 0, .duration_ms = 7, .stop_reason = "end_turn" },
    } });
    try std.testing.expectEqualStrings(
        "{\"type\":\"usage\",\"tokens_in\":120,\"tokens_out\":3,\"context_tokens\":120,\"cache_read\":0,\"cost_usd\":0.0,\"cost_is_estimate\":true,\"cost_unpriced\":true,\"ttft_ms\":5,\"call\":{\"model\":\"conf-model\",\"input_tokens\":120,\"cache_read\":0,\"cache_write\":0,\"output_tokens\":3,\"cost_usd\":0.0,\"duration_ms\":7,\"stop_reason\":\"end_turn\"}}",
        o.items(),
    );
}
