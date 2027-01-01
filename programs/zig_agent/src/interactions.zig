//! The Interactions wire (spec 05 §11): Google's `POST /v1beta/interactions`,
//! used statelessly: `store` is false and the steps go back with each call.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const stream = @import("stream.zig");
const dialects = @import("dialects.zig");
const Value = json.Value;
const Out = json.Out;
const eql = std.mem.eql;

pub fn encode(o: *Out, req: dialects.Request) !void {
    const a = o.gpa;
    try o.raw("{\"model\":");
    try o.str(req.model);
    try o.raw(",\"stream\":true,\"store\":false");
    if (req.system) |s| if (s.len > 0) {
        try o.raw(",\"system_instruction\":");
        try o.str(s);
    };
    if (req.tools.len > 0) {
        try o.raw(",\"tools\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try o.byte(',');
            try o.raw("{\"type\":\"function\",\"name\":");
            try o.str(t.name);
            try o.raw(",\"description\":");
            try o.str(t.description);
            try o.raw(",\"parameters\":");
            try o.value(t.schema);
            try o.byte('}');
        }
        try o.byte(']');
    }
    try o.raw(",\"generation_config\":{\"max_output_tokens\":");
    try o.int(req.max_tokens);
    try o.raw(",\"thinking_summaries\":\"auto\"");
    if (req.effort) |e| {
        try o.raw(",\"thinking_level\":");
        try o.str(level(e));
    }
    if (req.tools.len > 0 and req.tool_choice_none) try o.raw(",\"tool_choice\":\"none\"");
    try o.raw("},\"input\":[");
    var names = std.StringHashMap([]const u8).init(a);
    var first = true;
    for (req.messages) |m| switch (m.role) {
        .system => {
            const t = try types.joinText(a, m.content);
            if (t.len > 0) try textStep(o, &first, "user_input", try std.fmt.allocPrint(a, "<system-context>{s}</system-context>", .{t}));
        },
        .user => {
            for (m.content) |b| if (b == .tool_result) {
                const r = b.tool_result;
                try sep(o, &first);
                try o.raw("{\"type\":\"function_result\",\"call_id\":");
                try o.str(r.tool_use_id);
                if (names.get(r.tool_use_id)) |n| {
                    try o.raw(",\"name\":");
                    try o.str(n);
                }
                if (r.is_error) try o.raw(",\"is_error\":true");
                try o.raw(",\"result\":[{\"type\":\"text\",\"text\":");
                try o.str(r.content);
                try o.raw("}]}");
            };
            const t = try types.joinText(a, m.content);
            if (t.len > 0) try textStep(o, &first, "user_input", t);
        },
        .assistant => for (m.content) |b| switch (b) {
            .thinking => |t| {
                const sig = t.signature orelse continue;
                if (!req.owns(t.origin)) continue;
                try sep(o, &first);
                try o.raw("{\"type\":\"thought\",\"signature\":");
                try o.str(sig);
                if (t.thinking.len > 0) {
                    try o.raw(",\"summary\":[{\"type\":\"text\",\"text\":");
                    try o.str(t.thinking);
                    try o.raw("}]");
                }
                try o.byte('}');
            },
            .text => |t| if (t.text.len > 0) try textStep(o, &first, "model_output", t.text),
            .tool_use => |t| {
                try names.put(t.id, t.name);
                try sep(o, &first);
                try o.raw("{\"type\":\"function_call\",\"id\":");
                try o.str(t.id);
                try o.raw(",\"name\":");
                try o.str(t.name);
                try o.raw(",\"arguments\":");
                if (t.input == .object) try o.value(t.input) else try o.raw("{}");
                if (t.signature) |sig| if (req.owns(t.origin)) {
                    try o.raw(",\"signature\":");
                    try o.str(sig);
                };
                try o.byte('}');
            },
            else => {},
        },
    };
    try o.raw("]}");
}

/// Effort names the wire does not have go to the nearest level it has.
fn level(effort: []const u8) []const u8 {
    if (eql(u8, effort, "max")) return "xhigh";
    if (eql(u8, effort, "none")) return "minimal";
    return effort;
}

fn sep(o: *Out, first: *bool) !void {
    if (!first.*) try o.byte(',');
    first.* = false;
}

fn textStep(o: *Out, first: *bool, kind: []const u8, text: []const u8) !void {
    try sep(o, first);
    try o.raw("{\"type\":");
    try o.str(kind);
    try o.raw(",\"content\":[{\"type\":\"text\",\"text\":");
    try o.str(text);
    try o.raw("}]}");
}

pub const Decoder = struct {
    acc: *stream.Accumulator,
    framer: stream.Framer = .{},
    /// Step index -> accumulator slot; a step kind not read here has none.
    slots: std.AutoArrayHashMapUnmanaged(i64, usize) = .empty,
    any_tool: bool = false,
    done: bool = false,

    pub fn feed(s: *Decoder, bytes: []const u8) !void {
        if (s.done) return;
        try s.framer.feed(s.acc.arena, bytes, s, onFrame);
    }

    fn summary(s: *Decoder, n: usize, content: Value) !void {
        const t = json.getStr(content, "text") orelse return;
        if (t.len > 0) try s.acc.textDelta(n, t);
    }

    fn onFrame(s: *Decoder, data: []const u8) !void {
        if (s.done) return;
        const a = s.acc.arena;
        const v = json.parse(a, try json.lossy(a, data)) catch return;
        const ty = json.getStr(v, "event_type") orelse return;
        s.acc.messageStart();
        if (eql(u8, ty, "error")) {
            s.acc.fail(dialects.streamErrorText(a, json.get(v, "error") orelse v));
            return error.StreamError;
        }
        if (eql(u8, ty, "interaction.completed") or eql(u8, ty, "interaction.incomplete")) return s.finish(ty, json.get(v, "interaction") orelse v);
        const ixv = json.get(v, "index") orelse return;
        if (ixv != .integer) return;
        const ix = ixv.integer;
        if (eql(u8, ty, "step.start")) {
            const step = json.get(v, "step") orelse return;
            const kind = json.getStr(step, "type") orelse return;
            if (eql(u8, kind, "model_output")) {
                const n = try s.acc.blockStart(.text, "", "", null, false);
                try s.slots.put(a, ix, n);
                if (json.getArr(step, "content")) |parts| for (parts) |p| try s.summary(n, p);
            } else if (eql(u8, kind, "thought")) {
                const n = try s.acc.blockStart(.thinking, "", "", null, false);
                try s.slots.put(a, ix, n);
                if (json.getArr(step, "summary")) |parts| for (parts) |p| try s.summary(n, p);
                try s.sign(n, step);
            } else if (eql(u8, kind, "function_call")) {
                const n = try s.acc.blockStart(.tool_use, json.getStr(step, "id") orelse "", json.getStr(step, "name") orelse "", json.get(step, "arguments"), false);
                try s.slots.put(a, ix, n);
                s.any_tool = true;
                try s.sign(n, step);
            }
        } else if (eql(u8, ty, "step.delta")) {
            const n = s.slots.get(ix) orelse return;
            const d = json.get(v, "delta") orelse return;
            const kind = json.getStr(d, "type") orelse return;
            if (eql(u8, kind, "text")) {
                try s.summary(n, d);
            } else if (eql(u8, kind, "thought_summary")) {
                if (json.get(d, "content")) |cnt| try s.summary(n, cnt);
            } else if (eql(u8, kind, "thought_signature")) {
                try s.sign(n, d);
            } else if (eql(u8, kind, "arguments_delta")) {
                try s.acc.inputDelta(n, json.getStr(d, "arguments") orelse "");
            }
        } else if (eql(u8, ty, "step.stop")) {
            if (s.slots.get(ix)) |n| try s.acc.blockStop(n);
        }
    }

    fn sign(s: *Decoder, n: usize, v: Value) !void {
        if (json.getStr(v, "signature")) |g| if (g.len > 0) try s.acc.signatureDelta(n, g);
    }

    fn finish(s: *Decoder, ty: []const u8, i: Value) !void {
        const status = json.getStr(i, "status") orelse "";
        if (eql(u8, status, "failed") or eql(u8, status, "cancelled")) {
            s.acc.fail(dialects.streamErrorText(s.acc.arena, json.get(i, "error") orelse i));
            return error.StreamError;
        }
        s.done = true;
        const stop: []const u8 = if (eql(u8, status, "incomplete") or eql(u8, ty, "interaction.incomplete")) "max_tokens" else if (s.any_tool) "tool_use" else "end_turn";
        s.acc.messageDelta(stop, if (json.get(i, "usage")) |u| (if (u == .object) usageOf(u) else null) else null);
        try s.acc.messageStop();
    }

    /// Thought tokens are counted beside the output, not in it.
    fn usageOf(u: Value) types.Usage {
        const input = json.getU64(u, "total_input_tokens") orelse 0;
        const cached = json.getU64(u, "total_cached_tokens") orelse 0;
        const thoughts = json.getU64(u, "total_thought_tokens") orelse 0;
        return .{
            .fresh_input = input -| cached,
            .cache_read = cached,
            .output = (json.getU64(u, "total_output_tokens") orelse 0) + thoughts,
            .reasoning = if (thoughts > 0) thoughts else null,
            .prompt_count = input,
        };
    }

    /// Only `interaction.completed` or `.incomplete` completes a message.
    pub fn end(_: *Decoder) !void {}
};
