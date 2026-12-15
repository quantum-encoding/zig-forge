//! The ADK layer (spec 02): engine events → ADK events (the translator),
//! the per-call record, the spans behind a Traces tab, and the stored-session
//! projection. Pure over engine events plus the host's clock and ids; a host
//! serves them (the CLI writes them to files).

const std = @import("std");
const json = @import("json.zig");
const events = @import("events.zig");
const host_mod = @import("host.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;
const Out = json.Out;

pub const CallRecord = struct {
    model: []const u8,
    prompt: u64,
    cached: u64,
    cache_write: u64,
    output: u64,
    reasoning: ?u64,
    cost_usd: f64,
    cost: []const u8,
    duration_ms: u64,
    ttft_ms: ?u64,
    stop_reason: ?[]const u8,
};

fn finishReason(ar: Allocator, s: []const u8) ![]const u8 {
    const eql = std.mem.eql;
    for ([_][]const u8{ "end_turn", "tool_use", "stop_sequence", "pause_turn", "stop" }) |x| if (eql(u8, s, x)) return "STOP";
    if (eql(u8, s, "max_tokens") or eql(u8, s, "length")) return "MAX_TOKENS";
    if (eql(u8, s, "refusal") or eql(u8, s, "content_filter")) return "SAFETY";
    return std.ascii.allocUpperString(ar, s);
}

/// The four per-call keys, appended after whatever the event already has.
fn writeCall(o: *Out, ar: Allocator, c: CallRecord) !void {
    const reasoning = c.reasoning orelse 0;
    try o.raw(",\"usageMetadata\":{\"promptTokenCount\":");
    try o.int(c.prompt);
    try o.raw(",\"candidatesTokenCount\":");
    try o.int(c.output -| reasoning);
    try o.raw(",\"totalTokenCount\":");
    try o.int(c.prompt + c.output);
    if (c.cached > 0) {
        try o.raw(",\"cachedContentTokenCount\":");
        try o.int(c.cached);
    }
    if (c.reasoning) |r| {
        try o.raw(",\"thoughtsTokenCount\":");
        try o.int(r);
    }
    try o.raw("},\"modelVersion\":");
    try o.str(c.model);
    if (c.stop_reason) |s| {
        try o.raw(",\"finishReason\":");
        try o.str(try finishReason(ar, s));
    }
    try o.raw(",\"customMetadata\":{\"call\":{\"model\":");
    try o.str(c.model);
    try o.raw(",\"durationMs\":");
    try o.int(c.duration_ms);
    try o.raw(",\"costUsd\":");
    try o.float(c.cost_usd);
    try o.raw(",\"cost\":");
    try o.str(c.cost);
    if (c.ttft_ms) |t| {
        try o.raw(",\"ttftMs\":");
        try o.int(t);
    }
    if (c.stop_reason) |s| {
        try o.raw(",\"stopReason\":");
        try o.str(s);
    }
    if (c.cache_write > 0) {
        try o.raw(",\"cacheWriteTokens\":");
        try o.int(c.cache_write);
    }
    try o.raw("}}");
}

const Span = struct { text: []const u8 };

pub const Translator = struct {
    ar: Allocator,
    app: []const u8,
    host: host_mod.Host,
    inv: []const u8,
    trace_id: []const u8,
    root_span: []const u8,
    start_ns: u64,
    session_id: []const u8 = "",
    text: std.ArrayList(u8) = .empty,
    thought: std.ArrayList(u8) = .empty,
    pending: ?struct { rec: CallRecord, at_ns: u64 } = null,
    tool_starts: std.StringHashMapUnmanaged(struct { at: u64, name: []const u8 }) = .empty,
    staged: std.StringHashMapUnmanaged([]const u8) = .empty,
    spans: std.ArrayList([]const u8) = .empty,
    sse: std.ArrayList(u8) = .empty,
    done_seen: bool = false,
    finished: bool = false,
    last_event_id: []const u8 = "",

    pub fn init(ar: Allocator, app: []const u8, host: host_mod.Host) Translator {
        var u: [36]u8 = undefined;
        host.uuid(&u);
        var t: [36]u8 = undefined;
        host.uuid(&t);
        var s: [36]u8 = undefined;
        host.uuid(&s);
        return .{
            .ar = ar,
            .app = app,
            .host = host,
            .inv = std.fmt.allocPrint(ar, "inv-{s}", .{u}) catch "inv-",
            .trace_id = hex32(ar, t),
            .root_span = hex32(ar, s)[0..16],
            .start_ns = host.clock.wall_ns(host.clock.ctx),
        };
    }

    fn hex32(ar: Allocator, u: [36]u8) []const u8 {
        var out = ar.alloc(u8, 32) catch return "";
        var n: usize = 0;
        for (u) |ch| if (ch != '-') {
            out[n] = ch;
            n += 1;
        };
        return out;
    }

    fn now(t: *Translator) u64 {
        return t.host.clock.wall_ns(t.host.clock.ctx);
    }

    fn newSpanId(t: *Translator) []const u8 {
        var u: [36]u8 = undefined;
        t.host.uuid(&u);
        return hex32(t.ar, u)[0..16];
    }

    /// Emit one ADK event. `body` is the rest of the object after
    /// `"content":{…}` (e.g. `,"turnComplete":true`).
    fn emitEvent(t: *Translator, author: []const u8, role: []const u8, partial: bool, parts: []const u8, extra: []const u8) !void {
        var id: [36]u8 = undefined;
        t.host.uuid(&id);
        var o = Out.init(t.ar);
        try o.raw("{\"id\":");
        try o.str(&id);
        try o.raw(",\"invocationId\":");
        try o.str(t.inv);
        try o.raw(",\"author\":");
        try o.str(author);
        try o.raw(",\"timestamp\":");
        try o.float(@as(f64, @floatFromInt(t.now())) / 1e9);
        try o.raw(",\"partial\":");
        try o.boolean(partial);
        try o.raw(",\"content\":{\"role\":");
        try o.str(role);
        try o.raw(",\"parts\":[");
        try o.raw(parts);
        try o.raw("]}");
        try o.raw(extra);
        if (!partial and !std.mem.eql(u8, author, "user")) if (t.pending) |p| {
            try writeCall(&o, t.ar, p.rec);
            t.pending = null;
            const start = p.at_ns -| p.rec.duration_ms * std.time.ns_per_ms;
            const fr = if (p.rec.stop_reason) |s| try finishReason(t.ar, s) else "";
            try t.addSpan(try std.fmt.allocPrint(t.ar, "generate_content {s}", .{p.rec.model}), start, p.at_ns, &.{
                .{ "gen_ai.operation.name", "generate_content" },
                .{ "gen_ai.request.model", p.rec.model },
                .{ "gen_ai.usage.input_tokens", try std.fmt.allocPrint(t.ar, "{d}", .{p.rec.prompt}) },
                .{ "gen_ai.usage.output_tokens", try std.fmt.allocPrint(t.ar, "{d}", .{p.rec.output}) },
                .{ "gen_ai.response.finish_reasons", fr },
                .{ "gcp.vertex.agent.event_id", try t.ar.dupe(u8, &id) },
            });
        };
        try o.byte('}');
        try t.sse.appendSlice(t.ar, "data: ");
        try t.sse.appendSlice(t.ar, o.items());
        try t.sse.appendSlice(t.ar, "\n\n");
        t.last_event_id = try t.ar.dupe(u8, &id);
    }

    fn addSpan(t: *Translator, name: []const u8, start: u64, end: u64, attrs: []const [2][]const u8) !void {
        var o = Out.init(t.ar);
        try o.raw("{\"name\":");
        try o.str(name);
        try o.raw(",\"start_time\":");
        try o.int(start);
        try o.raw(",\"end_time\":");
        try o.int(@max(start, end));
        try o.raw(",\"span_id\":");
        try o.str(t.newSpanId());
        try o.raw(",\"trace_id\":");
        try o.str(t.trace_id);
        try o.raw(",\"parent_span_id\":");
        try o.str(t.root_span);
        try o.raw(",\"attributes\":{\"gcp.vertex.agent.invocation_id\":");
        try o.str(t.inv);
        try o.raw(",\"gcp.vertex.agent.session_id\":");
        try o.str(t.session_id);
        for (attrs) |a| {
            try o.byte(',');
            try o.str(a[0]);
            try o.byte(':');
            try o.str(a[1]);
        }
        try o.raw("}}");
        try t.spans.append(t.ar, o.items());
    }

    fn flush(t: *Translator, turn_complete: bool) !void {
        var parts = Out.init(t.ar);
        if (t.thought.items.len > 0) {
            try parts.raw("{\"text\":");
            try parts.str(t.thought.items);
            try parts.raw(",\"thought\":true}");
        }
        if (t.text.items.len > 0) {
            if (parts.items().len > 0) try parts.byte(',');
            try parts.raw("{\"text\":");
            try parts.str(t.text.items);
            try parts.byte('}');
        }
        t.text = .empty;
        t.thought = .empty;
        if (parts.items().len == 0 and !turn_complete) return;
        try t.emitEvent(t.app, "model", false, parts.items(), if (turn_complete) ",\"turnComplete\":true" else "");
    }

    pub fn absorb(t: *Translator, ev: *const events.Event) !void {
        const ar = t.ar;
        switch (ev.*) {
            .session => |e| {
                if (t.session_id.len == 0) t.session_id = try ar.dupe(u8, e.id);
            },
            .text => |e| {
                try t.text.appendSlice(ar, e.content);
                var p = Out.init(ar);
                try p.raw("{\"text\":");
                try p.str(e.content);
                try p.byte('}');
                try t.emitEvent(t.app, "model", true, p.items(), "");
            },
            .thinking => |e| {
                try t.thought.appendSlice(ar, e.content);
                var p = Out.init(ar);
                try p.raw("{\"text\":");
                try p.str(e.content);
                try p.raw(",\"thought\":true}");
                try t.emitEvent(t.app, "model", true, p.items(), "");
            },
            .usage => |e| {
                if (t.pending != null) {
                    try t.flush(false);
                    if (t.pending != null) try t.emitEvent(t.app, "model", false, "", "");
                }
                const c = e.call;
                t.pending = .{ .rec = .{
                    .model = try ar.dupe(u8, c.model),
                    .prompt = c.input_tokens + c.cache_read + c.cache_write,
                    .cached = c.cache_read,
                    .cache_write = c.cache_write,
                    .output = c.output_tokens,
                    .reasoning = c.reasoning_tokens,
                    .cost_usd = c.cost_usd,
                    .cost = if (e.cost_unpriced) "unpriced" else if (e.cost_is_estimate) "estimate" else "provider",
                    .duration_ms = c.duration_ms,
                    .ttft_ms = e.ttft_ms,
                    .stop_reason = if (c.stop_reason) |s| try ar.dupe(u8, s) else null,
                }, .at_ns = t.now() };
            },
            .tool_executing => |e| {
                try t.flush(false);
                try t.tool_starts.put(ar, try ar.dupe(u8, e.id), .{ .at = t.now(), .name = try ar.dupe(u8, e.name) });
                var p = Out.init(ar);
                try p.raw("{\"functionCall\":{\"id\":");
                try p.str(e.id);
                try p.raw(",\"name\":");
                try p.str(e.name);
                try p.raw(",\"args\":");
                try p.value(e.input);
                try p.raw("}}");
                try t.emitEvent(t.app, "model", false, p.items(), "");
            },
            .tool_result => |e| {
                try t.flush(false);
                var p = Out.init(ar);
                try p.raw("{\"functionResponse\":{\"id\":");
                try p.str(e.id);
                try p.raw(",\"name\":");
                try p.str(e.name);
                try p.raw(",\"response\":");
                if (e.data == .null) {
                    try p.raw("{\"result\":");
                    try p.str(e.preview);
                    try p.byte('}');
                } else {
                    try p.raw("{\"result\":");
                    try p.value(e.data);
                    try p.raw(",\"preview\":");
                    try p.str(e.preview);
                    try p.byte('}');
                }
                try p.raw("}}");
                try t.emitEvent(t.app, "model", false, p.items(), "");
                if (t.tool_starts.get(e.id)) |s| {
                    try t.addSpan(try std.fmt.allocPrint(ar, "execute_tool {s}", .{s.name}), s.at, t.now(), &.{
                        .{ "gen_ai.operation.name", "execute_tool" },
                        .{ "gen_ai.tool.name", s.name },
                        .{ "gen_ai.tool.call.id", try ar.dupe(u8, e.id) },
                        .{ "gcp.vertex.agent.event_id", t.last_event_id },
                    });
                    _ = t.tool_starts.remove(e.id);
                }
            },
            .action_staged => |e| {
                try t.staged.put(ar, try ar.dupe(u8, e.id), try ar.dupe(u8, e.tool));
                try t.flush(false);
                var p = Out.init(ar);
                try p.raw("{\"functionCall\":{\"id\":");
                try p.str(e.id);
                try p.raw(",\"name\":\"adk_request_confirmation\",\"args\":{\"hint\":");
                try p.str(e.description);
                try p.raw(",\"originalFunctionCall\":{\"name\":");
                try p.str(e.tool);
                try p.raw(",\"args\":");
                try p.value(e.input);
                try p.raw("}}}}");
                try t.emitEvent(t.app, "model", false, p.items(), "");
            },
            .action_resolved => |e| {
                const tool = if (t.staged.fetchRemove(e.id)) |kv| kv.value else "";
                try t.flush(false);
                var p = Out.init(ar);
                try p.raw("{\"functionResponse\":{\"id\":");
                try p.str(e.id);
                try p.raw(",\"name\":");
                try p.str(tool);
                try p.raw(",\"response\":{\"result\":");
                try p.value(e.result);
                try p.raw("}}}");
                try t.emitEvent(t.app, "model", false, p.items(), "");
            },
            .client_tool => |e| {
                var p = Out.init(ar);
                try p.raw("{\"functionCall\":{\"id\":");
                try p.str(e.id);
                try p.raw(",\"name\":");
                try p.str(e.tool);
                try p.raw(",\"args\":");
                try p.value(e.input);
                try p.raw("}}");
                try t.emitEvent(t.app, "model", false, p.items(), "");
            },
            .refusal => |e| {
                var x = Out.init(ar);
                try x.raw(",\"errorCode\":");
                try x.str(e.category orelse "REFUSAL");
                try x.raw(",\"errorMessage\":");
                try x.str(e.message);
                try t.emitEvent(t.app, "model", false, "", x.items());
            },
            .@"error" => |e| {
                var x = Out.init(ar);
                try x.raw(",\"errorCode\":\"RUN_ERROR\",\"errorMessage\":");
                try x.str(e.message);
                try t.emitEvent(t.app, "model", false, "", x.items());
            },
            .retry => |e| {
                if (std.mem.eql(u8, e.phase, "stream_replay") or std.mem.eql(u8, e.phase, "reasoning_loop")) {
                    t.text = .empty;
                    t.thought = .empty;
                }
            },
            .done => {
                if (!t.done_seen) {
                    t.done_seen = true;
                    try t.flush(true);
                }
            },
            else => {},
        }
    }

    /// End of the run: a turn-complete event if `done` never came, and the
    /// root span.
    pub fn finish(t: *Translator) void {
        if (t.finished) return;
        t.finished = true;
        if (!t.done_seen) t.flush(true) catch {};
    }

    pub fn traceJson(t: *Translator, ar: Allocator) ![]const u8 {
        if (t.session_id.len == 0) return "[]";
        var o = Out.init(ar);
        try o.raw("[{\"name\":");
        try o.strCat(&.{ "invoke_agent ", t.app });
        try o.raw(",\"start_time\":");
        try o.int(t.start_ns);
        try o.raw(",\"end_time\":");
        try o.int(@max(t.start_ns, t.now()));
        try o.raw(",\"span_id\":");
        try o.str(t.root_span);
        try o.raw(",\"trace_id\":");
        try o.str(t.trace_id);
        try o.raw(",\"parent_span_id\":\"\",\"attributes\":{\"gcp.vertex.agent.invocation_id\":");
        try o.str(t.inv);
        try o.raw(",\"gcp.vertex.agent.session_id\":");
        try o.str(t.session_id);
        try o.raw(",\"gen_ai.operation.name\":\"invoke_agent\",\"gen_ai.agent.name\":");
        try o.str(t.app);
        try o.raw("}}");
        for (t.spans.items) |s| {
            try o.byte(',');
            // spans recorded before the session id was known carry it now
            try o.raw(s);
        }
        try o.byte(']');
        return o.items();
    }
};

fn seqId(ar: Allocator, seq: f64) ![]const u8 {
    var o = Out.init(ar);
    try session.writeSeq(&o, seq);
    return std.fmt.allocPrint(ar, "row-{s}", .{o.items()});
}

/// The stored-session projection (spec 02 §1.7).
pub fn sessionJson(ar: Allocator, s: *const session.Session, registry: *const tools.Registry, app: []const u8, user: []const u8, host: host_mod.Host) ![]const u8 {
    var o = Out.init(ar);
    var last_ms: u64 = 0;
    for (s.rows.items) |r| last_ms = @max(last_ms, r.at_ms);
    try o.raw("{\"id\":");
    try o.str(s.id);
    try o.raw(",\"appName\":");
    try o.str(app);
    try o.raw(",\"userId\":");
    try o.str(user);
    try o.raw(",\"lastUpdateTime\":");
    if (s.rows.items.len == 0) try o.float(0) else try o.float(@as(f64, @floatFromInt(if (last_ms > 0) last_ms else host.wallMs())) / 1000.0);
    try o.raw(",\"events\":[");
    var first = true;
    for (s.rows.items) |r| {
        if (!first) try o.byte(',');
        first = false;
        const has_fr = types.hasToolResult(r.content);
        const author = if (r.role == .assistant or has_fr) app else "user";
        const role = if (r.role == .assistant) "model" else "user";
        try o.raw("{\"id\":");
        try o.str(try seqId(ar, r.seq));
        try o.raw(",\"invocationId\":\"\",\"author\":");
        try o.str(author);
        try o.raw(",\"timestamp\":");
        try o.float(@as(f64, @floatFromInt(r.at_ms)) / 1000.0);
        try o.raw(",\"partial\":false,\"content\":{\"role\":");
        try o.str(role);
        try o.raw(",\"parts\":[");
        for (r.content, 0..) |b, i| {
            if (i > 0) try o.byte(',');
            switch (b) {
                .text => |t| {
                    try o.raw("{\"text\":");
                    try o.str(t.text);
                    try o.byte('}');
                },
                .thinking => |t| {
                    try o.raw("{\"text\":");
                    try o.str(t.thinking);
                    try o.raw(",\"thought\":true}");
                },
                .tool_use => |t| {
                    try o.raw("{\"functionCall\":{\"id\":");
                    try o.str(t.id);
                    try o.raw(",\"name\":");
                    try o.str(t.name);
                    try o.raw(",\"args\":");
                    try o.value(t.input);
                    try o.raw("}}");
                },
                .tool_result => |t| {
                    try o.raw("{\"functionResponse\":{\"id\":");
                    try o.str(t.tool_use_id);
                    try o.raw(",\"name\":\"\",\"response\":{\"result\":");
                    try o.str(t.content);
                    try o.raw("}},\"isError\":");
                    try o.boolean(t.is_error);
                    try o.byte('}');
                },
                .other => |v| {
                    try o.raw("{\"raw\":");
                    try o.value(v);
                    try o.byte('}');
                },
            }
        }
        try o.raw("]}");
        if (r.role == .assistant) for (s.usage.items) |u| if (u.row_seq) |rs| if (rs == r.seq) {
            try writeCall(&o, ar, .{
                .model = u.model,
                .prompt = u.input_tokens + u.cache_read_tokens + u.cache_write_tokens,
                .cached = u.cache_read_tokens,
                .cache_write = u.cache_write_tokens,
                .output = u.output_tokens,
                .reasoning = u.reasoning_tokens,
                .cost_usd = u.cost_usd,
                .cost = if (u.unpriced) "unpriced" else if (u.estimated) "estimate" else "provider",
                .duration_ms = u.duration_ms,
                .ttft_ms = u.ttft_ms,
                .stop_reason = u.stop_reason,
            });
        };
        if (has_fr) {
            var marks = Out.init(ar);
            var n: usize = 0;
            for (r.content) |b| if (b == .tool_result) {
                const act = s.actions.get(b.tool_result.tool_use_id) orelse continue;
                const mark: ?[]const u8 = switch (act.status) {
                    .confirmed => "approved",
                    .rejected => blk: {
                        const res = act.result orelse break :blk null;
                        const v = json.parse(ar, res) catch break :blk null;
                        break :blk if (json.getBool(v, "rejected") orelse false) "declined" else null;
                    },
                    else => null,
                };
                if (mark) |m| {
                    if (n > 0) try marks.byte(',');
                    n += 1;
                    try marks.str(b.tool_result.tool_use_id);
                    try marks.byte(':');
                    try marks.str(m);
                }
            };
            if (n > 0) {
                try o.raw(",\"customMetadata\":{\"approvals\":{");
                try o.raw(marks.items());
                try o.raw("}}");
            }
        }
        try o.byte('}');
    }
    // waiting cards
    const pend = try s.pending(ar);
    for (pend) |p| {
        const t = registry.get(p.tool) orelse continue;
        if (t.class == .client and !t.client_confirm) continue;
        if (!first) try o.byte(',');
        first = false;
        try o.raw("{\"id\":");
        try o.strCat(&.{ "staged-", p.id });
        try o.raw(",\"invocationId\":\"\",\"author\":");
        try o.str(app);
        try o.raw(",\"timestamp\":");
        try o.float(@as(f64, @floatFromInt(host.wallMs())) / 1000.0);
        try o.raw(",\"partial\":false,\"content\":{\"role\":\"model\",\"parts\":[{\"functionCall\":{\"id\":");
        try o.str(p.id);
        try o.raw(",\"name\":\"adk_request_confirmation\",\"args\":{\"hint\":");
        try o.str(try tools.describe(ar, t, p.input));
        try o.raw(",\"originalFunctionCall\":{\"name\":");
        try o.str(p.tool);
        try o.raw(",\"args\":");
        try o.value(p.input);
        try o.raw("}}}}]}}");
    }
    try o.raw("],\"state\":{}}");
    return o.items();
}
