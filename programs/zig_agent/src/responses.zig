//! The Responses wire (spec 05 §10): OpenAI's `POST /v1/responses`, used
//! statelessly: `store` is false and the whole history goes with each call.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const stream = @import("stream.zig");
const dialects = @import("dialects.zig");
const Value = json.Value;
const Out = json.Out;
const eql = std.mem.eql;

const Family = enum { openai_reasoning, grok, other };

fn family(model: []const u8) Family {
    const m = dialects.bareModel(model);
    if (std.mem.startsWith(u8, m, "grok-")) return .grok;
    if (std.mem.startsWith(u8, m, "gpt-") and m.len > 4 and m[4] >= '5' and m[4] <= '9') return .openai_reasoning;
    if (m.len > 1 and m[0] == 'o' and std.ascii.isDigit(m[1])) return .openai_reasoning;
    return .other;
}

pub fn encode(o: *Out, req: dialects.Request) !void {
    const a = o.gpa;
    try o.raw("{\"model\":");
    try o.str(req.model);
    try o.raw(",\"stream\":true,\"store\":false,\"max_output_tokens\":");
    try o.int(req.max_tokens);
    const fam = family(req.model);
    if (fam != .other) try o.raw(",\"include\":[\"reasoning.encrypted_content\"]");
    if (fam == .openai_reasoning or req.effort != null) {
        try o.raw(",\"reasoning\":{");
        if (req.effort) |e| {
            try o.raw("\"effort\":");
            try o.str(e);
        }
        if (fam == .openai_reasoning) {
            if (req.effort != null) try o.byte(',');
            try o.raw("\"summary\":\"auto\"");
        }
        try o.byte('}');
    }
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
            // Left out, the API rewrites the schema into its strict form.
            try o.raw(",\"strict\":false}");
        }
        try o.byte(']');
        if (req.tool_choice_none) try o.raw(",\"tool_choice\":\"none\"");
    }
    try o.raw(",\"input\":[");
    var first = true;
    // As a message, not `instructions`, which newer models place after the
    // input and never cache.
    if (req.system) |s| if (s.len > 0) try message(o, &first, if (fam == .openai_reasoning) "developer" else "system", s, null);
    for (req.messages) |m| switch (m.role) {
        .system, .user => {
            for (m.content) |b| if (b == .tool_result) {
                try sep(o, &first);
                try o.raw("{\"type\":\"function_call_output\",\"call_id\":");
                try o.str(try dialects.safeId(a, b.tool_result.tool_use_id));
                try o.raw(",\"output\":");
                try o.str(b.tool_result.content);
                try o.byte('}');
            };
            const t = try types.joinText(a, m.content);
            if (t.len > 0) try message(o, &first, m.role.name(), t, null);
        },
        .assistant => {
            // A reasoning item is refused without the item it led to.
            var held: std.ArrayList(Value) = .empty;
            for (m.content) |b| switch (b) {
                .thinking => |t| if (t.item) |item| {
                    if (req.owns(t.origin)) try held.append(a, item);
                },
                .text => |t| if (t.text.len > 0) {
                    try flush(o, &first, &held);
                    try message(o, &first, "assistant", t.text, t.phase);
                },
                .tool_use => |t| {
                    try flush(o, &first, &held);
                    try sep(o, &first);
                    try o.raw("{\"type\":\"function_call\",\"call_id\":");
                    try o.str(try dialects.safeId(a, t.id));
                    try o.raw(",\"name\":");
                    try o.str(t.name);
                    try o.raw(",\"arguments\":");
                    try o.str(try json.stringify(a, t.input));
                    try o.byte('}');
                },
                else => {},
            };
        },
    };
    try o.raw("]}");
}

fn sep(o: *Out, first: *bool) !void {
    if (!first.*) try o.byte(',');
    first.* = false;
}

fn flush(o: *Out, first: *bool, held: *std.ArrayList(Value)) !void {
    for (held.items) |item| {
        try sep(o, first);
        try o.value(item);
    }
    held.clearRetainingCapacity();
}

fn message(o: *Out, first: *bool, role: []const u8, text: []const u8, phase: ?[]const u8) !void {
    try sep(o, first);
    try o.raw("{\"role\":");
    try o.str(role);
    try o.raw(",\"content\":");
    try o.str(text);
    if (phase) |p| {
        try o.raw(",\"phase\":");
        try o.str(p);
    }
    try o.byte('}');
}

pub const Decoder = struct {
    acc: *stream.Accumulator,
    framer: stream.Framer = .{},
    /// `output_index` -> accumulator slot.
    slots: std.AutoArrayHashMapUnmanaged(i64, usize) = .empty,
    any_tool: bool = false,
    refused: bool = false,
    done: bool = false,

    pub fn feed(s: *Decoder, bytes: []const u8) !void {
        if (s.done) return;
        try s.framer.feed(s.acc.arena, bytes, s, onFrame);
    }

    fn index(v: Value) ?i64 {
        const ix = json.get(v, "output_index") orelse return null;
        return if (ix == .integer) ix.integer else null;
    }

    fn slotOf(s: *Decoder, ix: i64, kind: stream.Kind) !usize {
        if (s.slots.get(ix)) |n| return n;
        const n = try s.acc.blockStart(kind, "", "", null, false);
        try s.slots.put(s.acc.arena, ix, n);
        return n;
    }

    fn call(s: *Decoder, ix: i64, item: Value) !usize {
        if (s.slots.get(ix)) |n| return n;
        const id = json.getStr(item, "call_id") orelse json.getStr(item, "id") orelse "";
        const n = try s.acc.blockStart(.tool_use, id, json.getStr(item, "name") orelse "", null, false);
        try s.slots.put(s.acc.arena, ix, n);
        s.any_tool = true;
        return n;
    }

    fn onFrame(s: *Decoder, data: []const u8) !void {
        if (s.done) return;
        const a = s.acc.arena;
        const v = json.parse(a, try json.lossy(a, data)) catch return;
        const ty = json.getStr(v, "type") orelse return;
        s.acc.messageStart();
        if (eql(u8, ty, "error")) {
            s.acc.fail(dialects.streamErrorText(a, json.get(v, "error") orelse v));
            return error.StreamError;
        }
        if (!std.mem.startsWith(u8, ty, "response.")) return;
        const ev = ty["response.".len..];
        if (eql(u8, ev, "completed") or eql(u8, ev, "incomplete") or eql(u8, ev, "failed")) return s.finish(ev, json.get(v, "response") orelse v);
        const ix = index(v) orelse return;
        if (eql(u8, ev, "output_item.added")) {
            const item = json.get(v, "item") orelse return;
            if (isCall(item)) _ = try s.call(ix, item);
        } else if (eql(u8, ev, "output_text.delta") or eql(u8, ev, "refusal.delta")) {
            if (eql(u8, ev, "refusal.delta")) s.refused = true;
            const t = json.getStr(v, "delta") orelse return;
            if (t.len > 0) try s.acc.textDelta(try s.slotOf(ix, .text), t);
        } else if (eql(u8, ev, "reasoning_summary_part.added")) {
            // Summary parts are separate paragraphs.
            if (s.slots.get(ix)) |n| if (s.acc.slots.items[n].text.items.len > 0) try s.acc.textDelta(n, "\n\n");
        } else if (eql(u8, ev, "reasoning_summary_text.delta") or eql(u8, ev, "reasoning_text.delta")) {
            const t = json.getStr(v, "delta") orelse return;
            if (t.len > 0) try s.acc.textDelta(try s.slotOf(ix, .thinking), t);
        } else if (eql(u8, ev, "function_call_arguments.delta")) {
            const n = s.slots.get(ix) orelse return;
            try s.acc.inputDelta(n, json.getStr(v, "delta") orelse "");
        } else if (eql(u8, ev, "output_item.done")) {
            try s.itemDone(ix, json.get(v, "item") orelse return);
        }
    }

    fn isCall(item: Value) bool {
        return eql(u8, json.getStr(item, "type") orelse "", "function_call");
    }

    /// The finished item is authoritative; the deltas before it may be absent.
    fn itemDone(s: *Decoder, ix: i64, item: Value) !void {
        const kind = json.getStr(item, "type") orelse return;
        if (eql(u8, kind, "function_call")) {
            const n = try s.call(ix, item);
            if (s.acc.slots.items[n].args.items.len == 0) try s.acc.inputDelta(n, json.getStr(item, "arguments") orelse "");
            try s.acc.blockStop(n);
        } else if (eql(u8, kind, "reasoning")) {
            const sealed = if (json.getStr(item, "encrypted_content")) |e| e.len > 0 else false;
            if (!sealed and s.slots.get(ix) == null) return;
            const n = try s.slotOf(ix, .thinking);
            // Without its encrypted content the item names a response nobody stored.
            if (sealed) s.acc.slots.items[n].item = item;
            try s.acc.blockStop(n);
        } else if (eql(u8, kind, "message")) {
            if (s.slots.get(ix) == null) if (json.getArr(item, "content")) |parts| for (parts) |p| {
                const refusal = json.getStr(p, "refusal");
                if (refusal != null) s.refused = true;
                const t = json.getStr(p, "text") orelse refusal orelse continue;
                if (t.len > 0) try s.acc.textDelta(try s.slotOf(ix, .text), t);
            };
            const n = s.slots.get(ix) orelse return;
            s.acc.slots.items[n].phase = json.getStr(item, "phase");
            try s.acc.blockStop(n);
        }
    }

    fn finish(s: *Decoder, ev: []const u8, r: Value) !void {
        const a = s.acc.arena;
        if (eql(u8, ev, "failed")) {
            s.acc.fail(dialects.streamErrorText(a, json.get(r, "error") orelse r));
            return error.StreamError;
        }
        var stop: []const u8 = if (s.refused) "refusal" else if (s.any_tool) "tool_use" else "end_turn";
        if (eql(u8, ev, "incomplete")) {
            const why = if (json.get(r, "incomplete_details")) |d| json.getStr(d, "reason") orelse "" else "";
            stop = if (eql(u8, why, "content_filter")) "refusal" else "max_tokens";
        }
        s.done = true;
        s.acc.messageDelta(stop, if (json.get(r, "usage")) |u| (if (u == .object) usageOf(u) else null) else null);
        try s.acc.messageStop();
    }

    /// Cached, written and fresh tokens all sit inside `input_tokens`.
    fn usageOf(u: Value) types.Usage {
        const input = json.getU64(u, "input_tokens") orelse 0;
        const in = json.get(u, "input_tokens_details");
        const read = if (in) |d| json.getU64(d, "cached_tokens") orelse 0 else 0;
        const written = if (in) |d| json.getU64(d, "cache_write_tokens") orelse 0 else 0;
        const reasoning = if (json.get(u, "output_tokens_details")) |d| json.getU64(d, "reasoning_tokens") orelse 0 else 0;
        return .{
            .fresh_input = input -| read -| written,
            .cache_read = read,
            .cache_write = written,
            .output = json.getU64(u, "output_tokens") orelse 0,
            .reasoning = if (reasoning > 0) reasoning else null,
            .prompt_count = input,
        };
    }

    /// Only a terminal `response.*` event completes a message.
    pub fn end(_: *Decoder) !void {}
};
