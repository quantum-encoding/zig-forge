//! The Messages wire (spec 05 §9): Anthropic's `POST /v1/messages` and the
//! servers that speak it.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const stream = @import("stream.zig");
const dialects = @import("dialects.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;
const Out = json.Out;
const eql = std.mem.eql;

pub const version = "2026-10-21";
pub const binding_beta = "thinking-binding-controls-2026-08-01";

/// Claude models that take adaptive thinking and `output_config.effort`.
/// The older ones are a closed list; a name not on it is a later model.
pub fn adaptive(model: []const u8) bool {
    const m = dialects.bareModel(model);
    if (!std.mem.startsWith(u8, m, "claude-")) return false;
    const older = [_][]const u8{
        "claude-2",        "claude-3",          "claude-instant",   "claude-opus-4-0",  "claude-opus-4-1",
        "claude-opus-4-2", "claude-opus-4-5",   "claude-sonnet-4-0", "claude-sonnet-4-2", "claude-sonnet-4-5",
        "claude-haiku-4",
    };
    for (older) |p| if (std.mem.startsWith(u8, m, p)) return false;
    return true;
}

/// `thinking.block_binding` is sent to the models whose blocks are tied to
/// their conversation; the ones before them have no such check.
pub fn bound(model: []const u8) bool {
    if (!adaptive(model)) return false;
    const m = dialects.bareModel(model);
    for ([_][]const u8{ "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8", "claude-sonnet-4-6" }) |p| if (std.mem.startsWith(u8, m, p)) return false;
    for ([_][]const u8{ "claude-opus-5", "claude-sonnet-5", "claude-fable-5", "claude-mythos-5", "claude-mythos-preview" }) |p| if (eql(u8, m, p)) return false;
    return true;
}

pub fn encode(o: *Out, req: dialects.Request) !void {
    const a = o.gpa;
    try o.raw("{\"model\":");
    try o.str(req.model);
    try o.raw(",\"max_tokens\":");
    try o.int(req.max_tokens);
    try o.raw(",\"stream\":true");
    if (req.first_party) try o.raw(",\"cache_control\":{\"type\":\"ephemeral\"}");
    if (adaptive(req.model)) {
        try o.raw(",\"thinking\":{\"type\":\"adaptive\",\"display\":\"summarized\"");
        // Compaction rewrites earlier messages, which the blocks after them are bound to.
        if (req.first_party and bound(req.model)) try o.raw(",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}");
        try o.byte('}');
        if (req.effort) |e| {
            try o.raw(",\"output_config\":{\"effort\":");
            try o.str(e);
            try o.byte('}');
        }
    }
    if (req.system) |s| if (s.len > 0) {
        try o.raw(",\"system\":");
        try o.str(s);
    };
    if (req.tools.len > 0) {
        try o.raw(",\"tools\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try o.byte(',');
            try o.raw("{\"name\":");
            try o.str(t.name);
            try o.raw(",\"description\":");
            try o.str(t.description);
            if (req.first_party) try o.raw(",\"eager_input_streaming\":true");
            try o.raw(",\"input_schema\":");
            try o.value(t.schema);
            try o.byte('}');
        }
        try o.byte(']');
        if (req.tool_choice_none) try o.raw(",\"tool_choice\":{\"type\":\"none\"}");
    }
    try o.raw(",\"messages\":[");
    var open: ?[]const u8 = null; // role of the message being written
    for (req.messages) |m| {
        var parts: std.ArrayList([]const u8) = .empty;
        const role: []const u8 = if (m.role == .assistant) "assistant" else "user";
        switch (m.role) {
            .system => {
                const t = try types.joinText(a, m.content);
                if (!blank(t)) try parts.append(a, try text(a, try std.fmt.allocPrint(a, "<system-context>{s}</system-context>", .{t})));
            },
            .assistant => for (m.content) |b| switch (b) {
                .text => |t| if (!blank(t.text)) try parts.append(a, try text(a, t.text)),
                .thinking => |t| {
                    if (!req.owns(t.origin)) continue;
                    var p = Out.init(a);
                    if (t.item) |item| {
                        try p.value(item);
                    } else {
                        try p.raw("{\"type\":\"thinking\",\"thinking\":");
                        try p.str(t.thinking);
                        try p.raw(",\"signature\":");
                        try p.str(t.signature orelse "");
                        try p.byte('}');
                    }
                    try parts.append(a, p.items());
                },
                .tool_use => |t| {
                    var p = Out.init(a);
                    try p.raw("{\"type\":\"tool_use\",\"id\":");
                    try p.str(try dialects.safeId(a, t.id));
                    try p.raw(",\"name\":");
                    try p.str(t.name);
                    try p.raw(",\"input\":");
                    if (t.input == .object) try p.value(t.input) else try p.raw("{}");
                    try p.byte('}');
                    try parts.append(a, p.items());
                },
                else => {},
            },
            .user => {
                for (m.content) |b| if (b == .tool_result) {
                    const r = b.tool_result;
                    var p = Out.init(a);
                    try p.raw("{\"type\":\"tool_result\",\"tool_use_id\":");
                    try p.str(try dialects.safeId(a, r.tool_use_id));
                    try p.raw(",\"content\":");
                    try p.str(r.content);
                    if (r.is_error) try p.raw(",\"is_error\":true");
                    try p.byte('}');
                    try parts.append(a, p.items());
                };
                for (m.content) |b| if (b == .text and !blank(b.text.text)) try parts.append(a, try text(a, b.text.text));
            },
        }
        if (parts.items.len == 0) continue;
        const joined = if (open) |r| eql(u8, r, role) else false;
        if (!joined) {
            if (open != null) try o.raw("]},");
            try o.raw("{\"role\":");
            try o.str(role);
            try o.raw(",\"content\":[");
            open = role;
        }
        for (parts.items, 0..) |p, i| {
            if (i > 0 or joined) try o.byte(',');
            try o.raw(p);
        }
    }
    if (open != null) try o.raw("]}");
    try o.raw("]}");
}

fn blank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

fn text(a: Allocator, s: []const u8) ![]const u8 {
    var p = Out.init(a);
    try p.raw("{\"type\":\"text\",\"text\":");
    try p.str(s);
    try p.byte('}');
    return p.items();
}

pub const Decoder = struct {
    acc: *stream.Accumulator,
    framer: stream.Framer = .{},
    /// Wire block index -> accumulator slot; a block kind not read here has none.
    slots: std.AutoArrayHashMapUnmanaged(i64, usize) = .empty,
    usage: types.Usage = .{},
    usage_seen: bool = false,
    stop: ?[]const u8 = null,
    done: bool = false,

    pub fn feed(s: *Decoder, bytes: []const u8) !void {
        if (s.done) return;
        try s.framer.feed(s.acc.arena, bytes, s, onFrame);
    }

    fn slot(s: *Decoder, v: Value) ?usize {
        const ix = json.get(v, "index") orelse return null;
        return if (ix == .integer) s.slots.get(ix.integer) else null;
    }

    fn onFrame(s: *Decoder, data: []const u8) !void {
        if (s.done) return;
        const a = s.acc.arena;
        const v = json.parse(a, try json.lossy(a, data)) catch return;
        const ty = json.getStr(v, "type") orelse return;
        if (eql(u8, ty, "message_start")) {
            s.acc.messageStart();
            if (json.get(v, "message")) |m| if (json.get(m, "usage")) |u| s.readUsage(u);
        } else if (eql(u8, ty, "content_block_start")) {
            s.acc.messageStart();
            const ix = json.get(v, "index") orelse return;
            const b = json.get(v, "content_block") orelse return;
            const kind = json.getStr(b, "type") orelse return;
            if (ix != .integer) return;
            if (eql(u8, kind, "text")) {
                const n = try s.acc.blockStart(.text, "", "", null, false);
                try s.slots.put(a, ix.integer, n);
                if (json.getStr(b, "text")) |t| if (t.len > 0) try s.acc.textDelta(n, t);
            } else if (eql(u8, kind, "thinking")) {
                const n = try s.acc.blockStart(.thinking, "", "", null, false);
                try s.slots.put(a, ix.integer, n);
                if (json.getStr(b, "thinking")) |t| if (t.len > 0) try s.acc.textDelta(n, t);
                if (json.getStr(b, "signature")) |g| if (g.len > 0) try s.acc.signatureDelta(n, g);
            } else if (eql(u8, kind, "redacted_thinking")) {
                const n = try s.acc.blockStart(.thinking, "", "", null, false);
                try s.slots.put(a, ix.integer, n);
                s.acc.slots.items[n].item = b;
            } else if (eql(u8, kind, "tool_use")) {
                const n = try s.acc.blockStart(.tool_use, json.getStr(b, "id") orelse "", json.getStr(b, "name") orelse "", json.get(b, "input"), false);
                try s.slots.put(a, ix.integer, n);
            }
        } else if (eql(u8, ty, "content_block_delta")) {
            const n = s.slot(v) orelse return;
            const d = json.get(v, "delta") orelse return;
            const kind = json.getStr(d, "type") orelse return;
            if (eql(u8, kind, "text_delta")) {
                if (json.getStr(d, "text")) |t| if (t.len > 0) try s.acc.textDelta(n, t);
            } else if (eql(u8, kind, "thinking_delta")) {
                if (json.getStr(d, "thinking")) |t| if (t.len > 0) try s.acc.textDelta(n, t);
            } else if (eql(u8, kind, "signature_delta")) {
                if (json.getStr(d, "signature")) |g| try s.acc.signatureDelta(n, g);
            } else if (eql(u8, kind, "input_json_delta")) {
                if (json.getStr(d, "partial_json")) |p| try s.acc.inputDelta(n, p);
            }
        } else if (eql(u8, ty, "content_block_stop")) {
            if (s.slot(v)) |n| try s.acc.blockStop(n);
        } else if (eql(u8, ty, "message_delta")) {
            if (json.get(v, "delta")) |d| if (json.getStr(d, "stop_reason")) |r| {
                s.stop = r;
            };
            if (json.get(v, "usage")) |u| s.readUsage(u);
        } else if (eql(u8, ty, "message_stop")) {
            s.acc.messageStart();
            s.done = true;
            s.acc.messageDelta(s.stop orelse "end_turn", if (s.usage_seen) s.usage else null);
            try s.acc.messageStop();
        } else if (eql(u8, ty, "error")) {
            s.acc.messageStart();
            s.acc.fail(dialects.streamErrorText(a, json.get(v, "error") orelse v));
            return error.StreamError;
        }
    }

    /// Counts are cumulative and a later event may carry only some of them.
    fn readUsage(s: *Decoder, u: Value) void {
        if (u != .object) return;
        s.usage_seen = true;
        if (json.getU64(u, "input_tokens")) |n| s.usage.fresh_input = n;
        if (json.getU64(u, "cache_read_input_tokens")) |n| s.usage.cache_read = n;
        if (json.getU64(u, "cache_creation_input_tokens")) |n| s.usage.cache_write = n;
        if (json.getU64(u, "output_tokens")) |n| s.usage.output = n;
        if (json.get(u, "output_tokens_details")) |d| if (json.getU64(d, "thinking_tokens")) |n| {
            s.usage.reasoning = if (n > 0) n else null;
        };
        s.usage.prompt_count = s.usage.promptSize();
    }

    /// Only `message_stop` completes a message; a body that ends before it was cut.
    pub fn end(_: *Decoder) !void {}
};
