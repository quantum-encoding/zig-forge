//! The wires (spec 05): request bodies, headers and stream decoding.
//! `openai_chat`, `quantum` and `generate_content` are here; `messages`,
//! `responses` and `interactions` have a file each. Nothing else knows which
//! wire is in use.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const stream = @import("stream.zig");
const messages = @import("messages.zig");
const responses = @import("responses.zig");
const interactions = @import("interactions.zig");
const endpoint = @import("endpoint.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;
const Out = json.Out;

pub const Dialect = enum {
    openai_chat,
    quantum,
    generate_content,
    messages,
    responses,
    interactions,

    /// What `parse` takes, for error texts.
    pub const names = "openai, responses, anthropic, interactions, gemini, quantum";

    pub fn parse(s: []const u8) ?Dialect {
        if (std.mem.eql(u8, s, "openai_chat") or std.mem.eql(u8, s, "openai")) return .openai_chat;
        if (std.mem.eql(u8, s, "quantum")) return .quantum;
        if (std.mem.eql(u8, s, "generate_content") or std.mem.eql(u8, s, "gemini")) return .generate_content;
        if (std.mem.eql(u8, s, "messages") or std.mem.eql(u8, s, "anthropic")) return .messages;
        if (std.mem.eql(u8, s, "responses") or std.mem.eql(u8, s, "openai-responses")) return .responses;
        if (std.mem.eql(u8, s, "interactions")) return .interactions;
        return null;
    }
};

pub const ToolSpec = struct { name: []const u8, description: []const u8, schema: Value };

pub const Request = struct {
    model: []const u8,
    system: ?[]const u8 = null,
    messages: []const types.Message,
    tools: []const ToolSpec = &.{},
    tool_choice_none: bool = false,
    max_tokens: u64,
    effort: ?[]const u8 = null,
    /// `endpoint.origin` of the provider this goes to.
    origin: []const u8 = "",
    /// The model maker's own API rather than a compatible server.
    first_party: bool = false,
    /// False sends the history without signed reasoning.
    replay_reasoning: bool = true,

    /// Whether what `from` signed may go back with this request.
    pub fn owns(r: Request, from: ?[]const u8) bool {
        return r.replay_reasoning and std.mem.eql(u8, from orelse return false, r.origin);
    }

    /// A signature to replay; one with no recorded origin came from a log
    /// written before origins were.
    fn sig(r: Request, s: ?[]const u8, from: ?[]const u8) ?[]const u8 {
        return if (from == null or r.owns(from)) s else null;
    }
};

/// The model id without a vendor prefix (`anthropic/claude-…`).
pub fn bareModel(model: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, model, '/')) |i| model[i + 1 ..] else model;
}

/// A call id every wire takes: `[A-Za-z0-9_-]`, at most 64 long. Another
/// provider's id that is not one becomes a stable hash of itself.
pub fn safeId(arena: Allocator, id: []const u8) ![]const u8 {
    const ok = id.len > 0 and id.len <= 64 and for (id) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') break false;
    } else true;
    if (ok) return id;
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &h, .{});
    return std.fmt.allocPrint(arena, "call_{s}", .{std.fmt.bytesToHex(h[0..16].*, .lower)});
}

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Endpoint = struct {
    dialect: Dialect,
    base_url: []const u8,
    key: ?[]const u8 = null,
};

/// The URL a model call goes to.
pub fn url(arena: Allocator, ep: Endpoint, model: []const u8) ![]const u8 {
    const base = std.mem.trimEnd(u8, ep.base_url, "/");
    return switch (ep.dialect) {
        .openai_chat => std.fmt.allocPrint(arena, "{s}/chat/completions", .{base}),
        .quantum => std.fmt.allocPrint(arena, "{s}/qai/v1/chat", .{base}),
        .generate_content => std.fmt.allocPrint(arena, "{s}/models/{s}:streamGenerateContent?alt=sse", .{ base, model }),
        .messages => std.fmt.allocPrint(arena, "{s}{s}/messages", .{ base, if (std.mem.endsWith(u8, base, "/v1")) "" else "/v1" }),
        .responses => std.fmt.allocPrint(arena, "{s}/responses", .{base}),
        .interactions => std.fmt.allocPrint(arena, "{s}/interactions", .{base}),
    };
}

/// Request headers in the wire's order. `idempotency_key` is fresh per send.
pub fn headers(arena: Allocator, ep: Endpoint, idempotency_key: []const u8) ![]Header {
    var h: std.ArrayList(Header) = .empty;
    try h.append(arena, .{ .name = "content-type", .value = "application/json" });
    switch (ep.dialect) {
        .openai_chat, .responses => if (ep.key) |k| try h.append(arena, .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{k}) }),
        .quantum => {
            try h.append(arena, .{ .name = "accept", .value = "text/event-stream" });
            try h.append(arena, .{ .name = "idempotency-key", .value = idempotency_key });
            if (ep.key) |k| {
                try h.append(arena, .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{k}) });
                try h.append(arena, .{ .name = "x-api-key", .value = k });
            }
        },
        .generate_content, .interactions => if (ep.key) |k| try h.append(arena, .{ .name = "x-goog-api-key", .value = k }),
        .messages => {
            try h.append(arena, .{ .name = "anthropic-version", .value = messages.version });
            if (endpoint.isAnthropic(ep.base_url)) try h.append(arena, .{ .name = "anthropic-beta", .value = messages.binding_beta });
            if (ep.key) |k| try h.append(arena, .{ .name = "x-api-key", .value = k });
        },
    }
    return h.toOwnedSlice(arena);
}

// ------------------------------------------------------------------ encoding

pub fn encode(arena: Allocator, d: Dialect, req: Request) ![]u8 {
    var o = Out.init(arena);
    switch (d) {
        .openai_chat => try encodeOpenAI(&o, req),
        .quantum => try encodeQuantum(&o, req),
        .generate_content => try encodeGemini(&o, arena, req),
        .messages => try messages.encode(&o, req),
        .responses => try responses.encode(&o, req),
        .interactions => try interactions.encode(&o, req),
    }
    return o.toOwned();
}

fn systemOf(arena: Allocator, m: types.Message) ![]u8 {
    return types.joinText(arena, m.content);
}

fn encodeOpenAI(o: *Out, req: Request) !void {
    const a = o.gpa;
    try o.raw("{\"model\":");
    try o.str(req.model);
    try o.raw(",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"max_tokens\":");
    try o.int(req.max_tokens);
    try o.raw(",\"messages\":[");
    var first = true;
    if (req.system) |s| {
        try o.raw("{\"role\":\"system\",\"content\":");
        try o.str(s);
        try o.byte('}');
        first = false;
    }
    for (req.messages) |m| switch (m.role) {
        .system => {
            const t = try systemOf(a, m);
            if (t.len == 0) continue;
            if (!first) try o.byte(',');
            first = false;
            try o.raw("{\"role\":\"system\",\"content\":");
            try o.str(t);
            try o.byte('}');
        },
        .assistant => {
            const text = try types.joinText(a, m.content);
            const thinking = try types.joinThinking(a, m.content);
            const calls = types.hasToolUse(m.content);
            if (text.len == 0 and !calls and thinking.len == 0) continue;
            if (!first) try o.byte(',');
            first = false;
            try o.raw("{\"role\":\"assistant\",\"content\":");
            if (text.len > 0) try o.str(text) else if (calls) try o.raw("null") else try o.raw("\"\"");
            if (thinking.len > 0) {
                try o.raw(",\"reasoning_content\":");
                try o.str(thinking);
            }
            if (calls) {
                try o.raw(",\"tool_calls\":[");
                var n: usize = 0;
                for (m.content) |b| if (b == .tool_use) {
                    if (n > 0) try o.byte(',');
                    n += 1;
                    try o.raw("{\"id\":");
                    try o.str(b.tool_use.id);
                    try o.raw(",\"type\":\"function\",\"function\":{\"name\":");
                    try o.str(b.tool_use.name);
                    try o.raw(",\"arguments\":");
                    try o.str(try json.stringify(a, b.tool_use.input));
                    try o.raw("}}");
                };
                try o.byte(']');
            }
            try o.byte('}');
        },
        .user => {
            for (m.content) |b| if (b == .tool_result) {
                if (!first) try o.byte(',');
                first = false;
                try o.raw("{\"role\":\"tool\",\"tool_call_id\":");
                try o.str(b.tool_result.tool_use_id);
                try o.raw(",\"content\":");
                try o.str(b.tool_result.content);
                try o.byte('}');
            };
            const text = try types.joinText(a, m.content);
            if (text.len > 0) {
                if (!first) try o.byte(',');
                first = false;
                try o.raw("{\"role\":\"user\",\"content\":");
                try o.str(text);
                try o.byte('}');
            }
        },
    };
    try o.byte(']');
    if (req.effort) |e| {
        try o.raw(",\"reasoning_effort\":");
        try o.str(e);
    }
    if (req.tools.len > 0) {
        try o.raw(",\"tools\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try o.byte(',');
            try o.raw("{\"type\":\"function\",\"function\":{\"name\":");
            try o.str(t.name);
            try o.raw(",\"description\":");
            try o.str(t.description);
            try o.raw(",\"parameters\":");
            try o.value(t.schema);
            try o.raw("}}");
        }
        try o.byte(']');
        if (req.tool_choice_none) try o.raw(",\"tool_choice\":\"none\"");
    }
    try o.byte('}');
}

fn hasText(blocks: []const types.Block) bool {
    for (blocks) |b| if (b == .text) return true;
    return false;
}

fn encodeQuantum(o: *Out, req: Request) !void {
    const a = o.gpa;
    try o.raw("{\"model\":");
    try o.str(req.model);
    try o.raw(",\"messages\":[");
    var first = true;
    if (req.system) |s| {
        try o.raw("{\"role\":\"system\",\"content\":");
        try o.str(s);
        try o.byte('}');
        first = false;
    }
    for (req.messages) |m| switch (m.role) {
        .system => {
            const t = try systemOf(a, m);
            if (t.len == 0) continue;
            if (!first) try o.byte(',');
            first = false;
            try o.raw("{\"role\":\"user\",\"content\":");
            try o.str(try std.fmt.allocPrint(a, "<system-context>{s}</system-context>", .{t}));
            try o.byte('}');
        },
        .assistant => {
            const text = try types.joinText(a, m.content);
            const calls = types.hasToolUse(m.content);
            if (!calls) {
                if (text.len == 0) continue;
                if (!first) try o.byte(',');
                first = false;
                try o.raw("{\"role\":\"assistant\",\"content\":");
                try o.str(text);
                try o.byte('}');
                continue;
            }
            if (!first) try o.byte(',');
            first = false;
            try o.raw("{\"role\":\"assistant\",\"content_blocks\":[");
            var n: usize = 0;
            if (text.len > 0) {
                try o.raw("{\"type\":\"text\",\"text\":");
                try o.str(text);
                try o.byte('}');
                n += 1;
            }
            for (m.content) |b| if (b == .tool_use) {
                if (n > 0) try o.byte(',');
                n += 1;
                try o.raw("{\"type\":\"tool_use\",\"id\":");
                try o.str(b.tool_use.id);
                try o.raw(",\"name\":");
                try o.str(b.tool_use.name);
                try o.raw(",\"input\":");
                try o.value(b.tool_use.input);
                if (req.sig(b.tool_use.signature, b.tool_use.origin)) |s| {
                    try o.raw(",\"thought_signature\":");
                    try o.str(s);
                }
                try o.byte('}');
            };
            try o.raw("]}");
        },
        .user => {
            for (m.content) |b| if (b == .tool_result) {
                if (!first) try o.byte(',');
                first = false;
                try o.raw("{\"role\":\"tool\",\"content\":");
                try o.str(b.tool_result.content);
                try o.raw(",\"tool_call_id\":");
                try o.str(b.tool_result.tool_use_id);
                if (b.tool_result.is_error) try o.raw(",\"is_error\":true");
                try o.byte('}');
            };
            const text = try types.joinText(a, m.content);
            if (text.len > 0) {
                if (!first) try o.byte(',');
                first = false;
                try o.raw("{\"role\":\"user\",\"content\":");
                try o.str(text);
                try o.byte('}');
            }
        },
    };
    try o.byte(']');
    if (req.tools.len > 0) {
        try o.raw(",\"tools\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try o.byte(',');
            try o.raw("{\"name\":");
            try o.str(t.name);
            try o.raw(",\"description\":");
            try o.str(t.description);
            try o.raw(",\"parameters\":");
            try o.value(t.schema);
            try o.byte('}');
        }
        try o.byte(']');
        if (req.tool_choice_none) try o.raw(",\"tool_choice\":\"none\"");
    }
    try o.raw(",\"stream\":true,\"max_tokens\":");
    try o.int(req.max_tokens);
    if (req.effort) |e| {
        try o.raw(",\"reasoning_effort\":");
        try o.str(e);
    }
    try o.byte('}');
}

const GPart = struct { role: []const u8, parts: std.ArrayList([]const u8) };

fn encodeGemini(o: *Out, a: Allocator, req: Request) !void {
    var contents: std.ArrayList(GPart) = .empty;
    // call id -> name, for functionResponse
    var names = std.StringHashMap([]const u8).init(a);
    var local_ids = std.StringHashMap(bool).init(a);
    for (req.messages) |m| {
        var parts: std.ArrayList([]const u8) = .empty;
        var role: []const u8 = "user";
        switch (m.role) {
            .system => {
                const t = try systemOf(a, m);
                if (t.len > 0) try parts.append(a, try partText(a, try std.fmt.allocPrint(a, "<system-context>{s}</system-context>", .{t}), null, false));
            },
            .assistant => {
                role = "model";
                var first_call = true;
                for (m.content) |b| switch (b) {
                    .text => |t| {
                        const sig = req.sig(t.signature, t.origin);
                        if (t.text.len == 0 and sig == null) continue;
                        try parts.append(a, try partText(a, t.text, sig, false));
                    },
                    .thinking => |t| {
                        const sig = req.sig(t.signature, t.origin) orelse continue;
                        try parts.append(a, try partText(a, t.thinking, sig, true));
                    },
                    .tool_use => |t| {
                        try names.put(t.id, t.name);
                        try local_ids.put(t.id, t.local_id);
                        var p = Out.init(a);
                        try p.raw("{\"functionCall\":{\"name\":");
                        try p.str(t.name);
                        try p.raw(",\"args\":");
                        if (t.input == .object) try p.value(t.input) else try p.raw("{}");
                        if (!t.local_id) {
                            try p.raw(",\"id\":");
                            try p.str(t.id);
                        }
                        try p.byte('}');
                        const skip: ?[]const u8 = if (first_call) "skip_thought_signature_validator" else null;
                        const sig = req.sig(t.signature, t.origin) orelse skip;
                        if (sig) |s| {
                            try p.raw(",\"thoughtSignature\":");
                            try p.str(s);
                        }
                        try p.byte('}');
                        first_call = false;
                        try parts.append(a, p.items());
                    },
                    else => {},
                };
            },
            .user => {
                for (m.content) |b| if (b == .tool_result) {
                    const r = b.tool_result;
                    var p = Out.init(a);
                    try p.raw("{\"functionResponse\":{\"name\":");
                    try p.str(names.get(r.tool_use_id) orelse "");
                    try p.raw(",\"response\":{");
                    try p.str(if (r.is_error) "error" else "output");
                    try p.byte(':');
                    try p.str(r.content);
                    try p.byte('}');
                    if (!(local_ids.get(r.tool_use_id) orelse true)) {
                        try p.raw(",\"id\":");
                        try p.str(r.tool_use_id);
                    }
                    try p.raw("}}");
                    try parts.append(a, p.items());
                };
                for (m.content) |b| if (b == .text) try parts.append(a, try partText(a, b.text.text, null, false));
            },
        }
        if (parts.items.len == 0) continue;
        if (contents.items.len > 0 and std.mem.eql(u8, contents.items[contents.items.len - 1].role, role)) {
            try contents.items[contents.items.len - 1].parts.appendSlice(a, parts.items);
        } else {
            try contents.append(a, .{ .role = role, .parts = parts });
        }
    }
    try o.byte('{');
    if (req.system) |s| {
        try o.raw("\"systemInstruction\":{\"parts\":[{\"text\":");
        try o.str(s);
        try o.raw("}]},");
    }
    try o.raw("\"contents\":[");
    for (contents.items, 0..) |cnt, i| {
        if (i > 0) try o.byte(',');
        try o.raw("{\"role\":");
        try o.str(cnt.role);
        try o.raw(",\"parts\":[");
        for (cnt.parts.items, 0..) |p, j| {
            if (j > 0) try o.byte(',');
            try o.raw(p);
        }
        try o.raw("]}");
    }
    try o.byte(']');
    if (req.tools.len > 0) {
        try o.raw(",\"tools\":[{\"functionDeclarations\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try o.byte(',');
            try o.raw("{\"name\":");
            try o.str(t.name);
            try o.raw(",\"description\":");
            try o.str(t.description);
            try o.raw(",\"parametersJsonSchema\":");
            try o.value(t.schema);
            try o.byte('}');
        }
        try o.raw("]}]");
        if (req.tool_choice_none) try o.raw(",\"toolConfig\":{\"functionCallingConfig\":{\"mode\":\"NONE\"}}");
    }
    try o.raw(",\"generationConfig\":{\"maxOutputTokens\":");
    try o.int(req.max_tokens);
    const bare = bareModel(req.model);
    if (!std.mem.startsWith(u8, bare, "gemini-1") and !std.mem.startsWith(u8, bare, "gemini-2.0")) {
        try o.raw(",\"thinkingConfig\":{\"includeThoughts\":true");
        if (req.effort) |e| {
            try o.raw(",\"thinkingLevel\":");
            try o.str(try std.ascii.allocUpperString(a, e));
        }
        try o.byte('}');
    }
    try o.raw("}}");
}

fn partText(a: Allocator, text: []const u8, sig: ?[]const u8, thought: bool) ![]const u8 {
    var p = Out.init(a);
    try p.raw("{\"text\":");
    try p.str(text);
    if (thought) try p.raw(",\"thought\":true");
    if (sig) |s| {
        try p.raw(",\"thoughtSignature\":");
        try p.str(s);
    }
    try p.byte('}');
    return p.items();
}

// ------------------------------------------------------------------ decoding

/// Error text for a refused HTTP status.
pub fn apiError(arena: Allocator, d: Dialect, status: u16, reason: []const u8, body: []const u8, request_id: ?[]const u8) ![]const u8 {
    if (d != .quantum) {
        return std.fmt.allocPrint(arena, "api error {d}: {s}", .{ status, json.prefixChars(body, 2000) });
    }
    var code: []const u8 = reason;
    var message: []const u8 = body;
    if (json.parse(arena, body)) |v| {
        if (json.get(v, "error")) |e| switch (e) {
            .object => {
                message = json.getStr(e, "message") orelse body;
                code = json.getStr(e, "code") orelse json.getStr(e, "type") orelse reason;
            },
            .string => |s| {
                code = s;
                message = json.getStr(v, "message") orelse body;
            },
            else => {},
        };
    } else |_| {}
    const rid = if (request_id) |r| try std.fmt.allocPrint(arena, " (request_id={s})", .{r}) else "";
    return std.fmt.allocPrint(arena, "api error {d}: qai: {d} {s}: {s}{s}", .{ status, status, code, message, rid });
}

fn present(v: Value, k: []const u8) ?u64 {
    const x = json.get(v, k) orelse return null;
    return json.asU64(x);
}

pub fn streamErrorText(arena: Allocator, obj: Value) []const u8 {
    const s = json.stringify(arena, obj) catch return "stream: error";
    return std.fmt.allocPrint(arena, "stream: {s}", .{s}) catch "stream: error";
}

pub const Decoder = union(Dialect) {
    openai_chat: OpenAI,
    quantum: Quantum,
    generate_content: Gemini,
    messages: messages.Decoder,
    responses: responses.Decoder,
    interactions: interactions.Decoder,

    pub fn init(d: Dialect, acc: *stream.Accumulator, now_ns: u64) Decoder {
        return switch (d) {
            .openai_chat => .{ .openai_chat = .{ .acc = acc } },
            .quantum => .{ .quantum = .{ .acc = acc } },
            .generate_content => .{ .generate_content = .{ .acc = acc, .now_ns = now_ns } },
            .messages => .{ .messages = .{ .acc = acc } },
            .responses => .{ .responses = .{ .acc = acc } },
            .interactions => .{ .interactions = .{ .acc = acc } },
        };
    }

    /// Feed response body bytes. Returns false once the stream says it is done.
    pub fn feed(d: *Decoder, bytes: []const u8) !bool {
        switch (d.*) {
            inline else => |*x| {
                try x.feed(bytes);
                return !x.done;
            },
        }
    }

    pub fn end(d: *Decoder) !void {
        switch (d.*) {
            inline else => |*x| try x.end(),
        }
    }
};

pub const OpenAI = struct {
    acc: *stream.Accumulator,
    framer: stream.Framer = .{},
    text_ix: ?usize = null,
    think_ix: ?usize = null,
    tools: std.AutoArrayHashMapUnmanaged(i64, usize) = .empty,
    last_tool: ?usize = null,
    any_tool: bool = false,
    finish: ?[]const u8 = null,
    usage: ?types.Usage = null,
    done: bool = false,
    ended: bool = false,

    fn feed(s: *OpenAI, bytes: []const u8) !void {
        if (s.done) return;
        try s.framer.feed(s.acc.arena, bytes, s, onFrame);
    }

    fn onFrame(s: *OpenAI, data_in: []const u8) !void {
        if (s.done) return;
        const a = s.acc.arena;
        const data = std.mem.trim(u8, data_in, " \t\r\n");
        if (std.mem.eql(u8, data, "[DONE]")) {
            s.done = true;
            return s.end();
        }
        const fixed = try json.lossy(a, data);
        const v = json.parse(a, fixed) catch return;
        if (v != .object) return;
        s.acc.messageStart();
        if (json.get(v, "error")) |e| if (e != .null) {
            s.acc.fail(streamErrorText(a, e));
            return error.StreamError;
        };
        if (json.get(v, "usage")) |u| if (u == .object) {
            s.usage = usageOpenAI(u);
        };
        if (json.getObj(v, "timings")) |_| {
            const t = json.get(v, "timings").?;
            var u = s.usage orelse types.Usage{};
            u.prefill_tokens = present(t, "prompt_n");
            u.prefill_ms = if (json.get(t, "prompt_ms")) |x| if (json.asF64(x)) |f| @intFromFloat(@max(0, @round(f))) else null else null;
            u.gen_tokens = present(t, "predicted_n");
            u.gen_ms = if (json.get(t, "predicted_ms")) |x| if (json.asF64(x)) |f| @intFromFloat(@max(0, @round(f))) else null else null;
            s.usage = u;
        }
        const choices = json.getArr(v, "choices") orelse return;
        if (choices.len == 0) return;
        const ch = choices[0];
        if (json.getStr(ch, "finish_reason")) |f| s.finish = f;
        const delta = json.get(ch, "delta") orelse return;
        if (delta != .object) return;
        const reasoning: ?[]const u8 = if (delta.object.get("reasoning_content")) |rc|
            (if (rc == .string) rc.string else null)
        else
            json.getStr(delta, "reasoning");
        if (reasoning) |r| if (r.len > 0) {
            if (s.think_ix == null) s.think_ix = try s.acc.blockStart(.thinking, "", "", null, false);
            try s.acc.textDelta(s.think_ix.?, r);
        };
        if (json.getStr(delta, "content")) |c| if (c.len > 0) {
            if (s.text_ix == null) s.text_ix = try s.acc.blockStart(.text, "", "", null, false);
            try s.acc.textDelta(s.text_ix.?, c);
        };
        if (json.getArr(delta, "tool_calls")) |calls| for (calls) |tc| {
            const func = json.get(tc, "function");
            const name = if (func) |f| json.getStr(f, "name") orelse "" else "";
            const args = if (func) |f| json.getStr(f, "arguments") else null;
            var slot: ?usize = null;
            if (json.get(tc, "index")) |ixv| if (ixv == .integer) {
                const ix = ixv.integer;
                if (s.tools.get(ix)) |existing| {
                    slot = existing;
                } else {
                    const id = json.getStr(tc, "id") orelse try std.fmt.allocPrint(a, "call_{d}", .{ix});
                    slot = try s.acc.blockStart(.tool_use, id, name, null, false);
                    try s.tools.put(a, ix, slot.?);
                    s.any_tool = true;
                }
            };
            if (slot == null) {
                if (json.getStr(tc, "id")) |id| {
                    slot = try s.acc.blockStart(.tool_use, id, name, null, false);
                    s.any_tool = true;
                } else slot = s.last_tool;
            }
            const ix = slot orelse continue;
            s.last_tool = ix;
            if (args) |frag| try s.acc.inputDelta(ix, frag);
        };
    }

    fn end(s: *OpenAI) !void {
        if (s.ended) return;
        s.ended = true;
        if (!s.acc.started) return;
        for (s.acc.slots.items, 0..) |sl, i| if (sl.open) try s.acc.blockStop(i);
        const stop: []const u8 = if (s.finish) |f| blk: {
            if (eql(f, "tool_calls") or eql(f, "function_call")) break :blk "tool_use";
            if (eql(f, "length") or eql(f, "max_output_tokens")) break :blk "max_tokens";
            if (eql(f, "content_filter")) break :blk "refusal";
            break :blk if (s.any_tool) "tool_use" else "end_turn";
        } else if (s.any_tool) "tool_use" else "end_turn";
        s.acc.messageDelta(stop, s.usage);
        try s.acc.messageStop();
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn usageOpenAI(u: Value) types.Usage {
    const wire_in = present(u, "prompt_tokens") orelse present(u, "input_tokens");
    const wire_out = present(u, "completion_tokens") orelse present(u, "output_tokens");
    const in_details: ?Value = json.get(u, "prompt_tokens_details") orelse json.get(u, "input_tokens_details");
    const out_details: ?Value = json.get(u, "completion_tokens_details") orelse json.get(u, "output_tokens_details");
    const cache_read = if (in_details) |d| present(d, "cached_tokens") orelse 0 else 0;
    const cache_write = present(u, "cache_creation_input_tokens") orelse
        (if (in_details) |d| present(d, "cache_creation_tokens") orelse 0 else 0);
    const reasoning = if (out_details) |d| present(d, "reasoning_tokens") else null;
    const total = present(u, "total_tokens");
    var output = wire_out orelse 0;
    if (total != null and (wire_in != null or wire_out != null) and (reasoning orelse 0) > 0) {
        const sum = (wire_in orelse 0) + (wire_out orelse 0);
        if (total.? >= sum and total.? - sum == reasoning.?) output += reasoning.?;
    }
    return .{
        .fresh_input = (wire_in orelse 0) -| cache_read,
        .cache_read = cache_read,
        .cache_write = cache_write,
        .output = output,
        .reasoning = reasoning,
        .prompt_count = wire_in orelse 0,
    };
}

pub const Quantum = struct {
    acc: *stream.Accumulator,
    lines: stream.LineReader = .{},
    text_ix: ?usize = null,
    think_ix: ?usize = null,
    ids: std.StringArrayHashMapUnmanaged(usize) = .empty,
    held: std.AutoHashMapUnmanaged(usize, Value) = .empty,
    any_tool: bool = false,
    usage: ?types.Usage = null,
    done: bool = false,
    ended: bool = false,

    fn feed(s: *Quantum, bytes: []const u8) !void {
        if (s.done) return;
        try s.lines.feed(s.acc.arena, bytes, s, onData);
    }

    fn slotFor(s: *Quantum, id: []const u8, name: []const u8) !usize {
        if (s.ids.get(id)) |ix| return ix;
        const ix = try s.acc.blockStart(.tool_use, id, name, null, false);
        try s.ids.put(s.acc.arena, id, ix);
        s.any_tool = true;
        return ix;
    }

    fn onData(s: *Quantum, data: []const u8) !void {
        if (s.done) return;
        const a = s.acc.arena;
        s.acc.messageStart();
        if (std.mem.eql(u8, std.mem.trim(u8, data, " \t"), "[DONE]")) {
            s.done = true;
            return s.end();
        }
        const v = json.parse(a, try json.lossy(a, data)) catch |e| {
            s.acc.fail(try std.fmt.allocPrint(a, "stream: parse SSE: {s}", .{@errorName(e)}));
            return error.StreamError;
        };
        const ty = json.getStr(v, "type") orelse return;
        if (eql(ty, "content_delta")) {
            const t = if (json.get(v, "delta")) |d| json.getStr(d, "text") orelse "" else "";
            if (t.len == 0) return;
            if (s.text_ix == null) s.text_ix = try s.acc.blockStart(.text, "", "", null, false);
            try s.acc.textDelta(s.text_ix.?, t);
        } else if (eql(ty, "thinking_delta")) {
            const t = if (json.get(v, "delta")) |d| json.getStr(d, "text") orelse "" else "";
            if (t.len == 0) return;
            if (s.think_ix == null) s.think_ix = try s.acc.blockStart(.thinking, "", "", null, false);
            try s.acc.textDelta(s.think_ix.?, t);
        } else if (eql(ty, "tool_use_start")) {
            _ = try s.slotFor(json.getStr(v, "id") orelse "", json.getStr(v, "name") orelse "");
        } else if (eql(ty, "tool_use_input_delta")) {
            const ix = try s.slotFor(json.getStr(v, "id") orelse "", "");
            try s.acc.inputDelta(ix, json.getStr(v, "partial_json") orelse "");
        } else if (eql(ty, "tool_use_complete")) {
            const ix = try s.slotFor(json.getStr(v, "id") orelse "", json.getStr(v, "name") orelse "");
            const input = json.get(v, "input") orelse json.emptyObject(a);
            const sig = json.getStr(v, "thought_signature");
            const slot = &s.acc.slots.items[ix];
            if (!slot.open) return;
            const parsed = json.parseSequenceLast(a, std.mem.trim(u8, slot.args.items, " \t\r\n"));
            const same = if (parsed) |p| std.mem.eql(u8, try json.stringify(a, p), try json.stringify(a, input)) else false;
            const signed = if (sig) |x| x.len > 0 else false;
            if (!same or signed) s.acc.restart(ix, input, sig);
            if (signed) {
                try s.acc.blockStop(ix);
            } else {
                try s.held.put(a, ix, input);
            }
        } else if (eql(ty, "tool_use")) {
            const id = json.getStr(v, "id") orelse "";
            const input = json.get(v, "input") orelse json.emptyObject(a);
            const sig = json.getStr(v, "thought_signature");
            if (s.ids.get(id)) |ix| {
                if (!s.acc.slots.items[ix].open) return;
                s.acc.restart(ix, input, sig);
                _ = s.held.remove(ix);
                try s.acc.blockStop(ix);
            } else {
                const ix = try s.slotFor(id, json.getStr(v, "name") orelse "");
                s.acc.restart(ix, input, sig);
                try s.acc.blockStop(ix);
            }
        } else if (eql(ty, "usage")) {
            const input = present(v, "input_tokens") orelse 0;
            const cached = present(v, "cached_tokens") orelse 0;
            const cw = present(v, "cache_write_tokens") orelse 0;
            const out = present(v, "output_tokens") orelse 0;
            const reasoning = present(v, "reasoning_tokens") orelse 0;
            s.usage = .{
                .fresh_input = input -| cw,
                .cache_read = cached,
                .cache_write = cw,
                .output = out + reasoning,
                .reasoning = if (reasoning > 0) reasoning else null,
                .prompt_count = input + cached,
                .cost_ticks = if (json.get(v, "cost_ticks")) |t| json.asF64(t) else null,
            };
        } else if (eql(ty, "error") or eql(ty, "invalid_request") or eql(ty, "rate_limit")) {
            var o = json.obj(a);
            try json.put(&o, a, "type", .{ .string = ty });
            try json.put(&o, a, "message", .{ .string = json.getStr(v, "message") orelse "" });
            s.acc.fail(streamErrorText(a, .{ .object = o }));
            return error.StreamError;
        }
    }

    fn end(s: *Quantum) !void {
        if (s.ended) return;
        try s.lines.finish(s, onData);
        if (s.ended) return;
        s.ended = true;
        if (!s.acc.started) return;
        var it = s.held.iterator();
        while (it.next()) |e| {
            const slot = &s.acc.slots.items[e.key_ptr.*];
            if (slot.open) slot.start_input = e.value_ptr.*;
        }
        for (s.acc.slots.items, 0..) |sl, i| if (sl.open) try s.acc.blockStop(i);
        s.acc.messageDelta(if (s.any_tool) "tool_use" else "end_turn", s.usage);
        try s.acc.messageStop();
    }
};

pub const Gemini = struct {
    acc: *stream.Accumulator,
    now_ns: u64,
    framer: stream.Framer = .{},
    response_id: ?[]const u8 = null,
    text_ix: ?usize = null,
    think_ix: ?usize = null,
    calls: u32 = 0,
    finish: ?[]const u8 = null,
    usage: ?types.Usage = null,
    done: bool = false,
    ended: bool = false,

    fn feed(s: *Gemini, bytes: []const u8) !void {
        try s.framer.feed(s.acc.arena, bytes, s, onFrame);
    }

    fn onFrame(s: *Gemini, data: []const u8) !void {
        const a = s.acc.arena;
        const v = json.parse(a, try json.lossy(a, data)) catch return;
        if (v != .object) return;
        if (json.get(v, "error")) |e| if (e != .null) {
            s.acc.messageStart();
            s.acc.fail(streamErrorText(a, e));
            return error.StreamError;
        };
        if (!s.acc.started) {
            s.acc.messageStart();
            s.response_id = json.getStr(v, "responseId") orelse try std.fmt.allocPrint(a, "{x}", .{s.now_ns});
        }
        if (json.get(v, "usageMetadata")) |u| if (u == .object) {
            const prompt = present(u, "promptTokenCount") orelse 0;
            const cached = present(u, "cachedContentTokenCount") orelse 0;
            const cand = present(u, "candidatesTokenCount") orelse 0;
            const thoughts = present(u, "thoughtsTokenCount") orelse 0;
            s.usage = .{
                .fresh_input = prompt -| cached,
                .cache_read = cached,
                .output = cand + thoughts,
                .reasoning = if (thoughts > 0) thoughts else null,
                .prompt_count = prompt,
            };
        };
        if (json.get(v, "promptFeedback")) |pf| if (json.getStr(pf, "blockReason")) |r| {
            s.finish = try std.fmt.allocPrint(a, "PROMPT_{s}", .{r});
        };
        const cands = json.getArr(v, "candidates") orelse return;
        if (cands.len == 0) return;
        const cand = cands[0];
        if (json.get(cand, "content")) |cnt| if (json.getArr(cnt, "parts")) |parts| for (parts) |p| {
            const sig = json.getStr(p, "thoughtSignature");
            if (json.get(p, "functionCall")) |fc| {
                s.calls += 1;
                const server_id = json.getStr(fc, "id");
                const has_id = if (server_id) |x| x.len > 0 else false;
                const id = if (has_id) server_id.? else try std.fmt.allocPrint(a, "call_{s}_{d}", .{ s.response_id orelse "", s.calls });
                const args = json.get(fc, "args") orelse json.emptyObject(a);
                const ix = try s.acc.blockStart(.tool_use, id, json.getStr(fc, "name") orelse "", null, !has_id);
                try s.acc.inputDelta(ix, try json.stringify(a, args));
                if (sig) |x| try s.acc.signatureDelta(ix, x);
                try s.acc.blockStop(ix);
                continue;
            }
            const text = json.getStr(p, "text");
            const thought = json.getBool(p, "thought") orelse false;
            if (text) |t| {
                if (thought) {
                    if (sig != null) {
                        const ix = try s.acc.blockStart(.thinking, "", "", null, false);
                        if (t.len > 0) try s.acc.textDelta(ix, t);
                        try s.acc.signatureDelta(ix, sig.?);
                        try s.acc.blockStop(ix);
                    } else {
                        if (s.think_ix == null or !s.acc.slots.items[s.think_ix.?].open) s.think_ix = try s.acc.blockStart(.thinking, "", "", null, false);
                        if (t.len > 0) try s.acc.textDelta(s.think_ix.?, t);
                    }
                } else {
                    if (s.text_ix == null) s.text_ix = try s.acc.blockStart(.text, "", "", null, false);
                    if (t.len > 0) try s.acc.textDelta(s.text_ix.?, t);
                    if (sig) |x| try s.acc.signatureDelta(s.text_ix.?, x);
                }
            } else if (sig) |x| {
                const ix = try s.acc.blockStart(.text, "", "", null, false);
                try s.acc.signatureDelta(ix, x);
                try s.acc.blockStop(ix);
            }
        };
        if (json.getStr(cand, "finishReason")) |f| {
            if (eql(f, "MALFORMED_FUNCTION_CALL")) {
                s.acc.fail("stream: {\"type\":\"malformed_function_call\",\"message\":\"the model produced a function call the service could not parse\"}");
                return error.StreamError;
            }
            s.finish = f;
        }
    }

    fn end(s: *Gemini) !void {
        if (s.ended) return;
        s.ended = true;
        if (!s.acc.started) return;
        for (s.acc.slots.items, 0..) |sl, i| if (sl.open) try s.acc.blockStop(i);
        const stop: []const u8 = if (s.finish) |f| blk: {
            if (eql(f, "MAX_TOKENS")) break :blk "max_tokens";
            const refusals = [_][]const u8{ "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY" };
            for (refusals) |r| if (eql(f, r)) break :blk "refusal";
            if (std.mem.startsWith(u8, f, "PROMPT_")) break :blk "refusal";
            break :blk if (s.calls > 0) "tool_use" else "end_turn";
        } else if (s.calls > 0) "tool_use" else "end_turn";
        s.acc.messageDelta(stop, s.usage);
        try s.acc.messageStop();
    }
};

test "openai usage: cache write rides on top of prompt_tokens" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const v = try json.parse(a.allocator(), "{\"prompt_tokens\":5000,\"completion_tokens\":7,\"total_tokens\":5007,\"prompt_tokens_details\":{\"cached_tokens\":4000},\"cache_creation_input_tokens\":600}");
    const u = usageOpenAI(v);
    try std.testing.expectEqual(@as(u64, 1000), u.fresh_input);
    try std.testing.expectEqual(@as(u64, 5600), u.promptSize());
    try std.testing.expectEqual(@as(u64, 7), u.output);
}
