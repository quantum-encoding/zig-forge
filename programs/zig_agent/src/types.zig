//! The canonical conversation: messages of content blocks, and the
//! per-call usage every dialect reduces its provider's usage to.

const std = @import("std");
const json = @import("json.zig");
const Value = json.Value;
const Allocator = std.mem.Allocator;

pub const Role = enum {
    user,
    assistant,
    system,

    pub fn name(r: Role) []const u8 {
        return @tagName(r);
    }
};

pub const ToolUse = struct {
    id: []const u8,
    name: []const u8,
    input: Value,
    /// Thought signature riding on the call (quantum `thought_signature`,
    /// generate_content `thoughtSignature`).
    signature: ?[]const u8 = null,
    /// generate_content: the id was minted locally, so it is not replayed.
    local_id: bool = false,
    /// `endpoint.origin` of the provider that signed the call.
    origin: ?[]const u8 = null,
};

pub const Block = union(enum) {
    text: struct {
        text: []const u8,
        signature: ?[]const u8 = null,
        origin: ?[]const u8 = null,
        /// Responses: `commentary` or `final_answer`, replayed as given.
        phase: ?[]const u8 = null,
    },
    thinking: struct {
        thinking: []const u8,
        signature: ?[]const u8 = null,
        origin: ?[]const u8 = null,
        /// The provider's own item, replayed verbatim where the wire needs it
        /// (a Responses reasoning item, a Messages redacted_thinking block).
        item: ?Value = null,
    },
    tool_use: ToolUse,
    tool_result: struct { tool_use_id: []const u8, content: []const u8, is_error: bool = false },
    /// A block kind v1 does not model, stored and replayed verbatim.
    other: Value,
};

pub const Message = struct {
    role: Role,
    content: []Block,
};

/// One model call's tokens in four disjoint bands (spec 09 §1.1).
pub const Usage = struct {
    fresh_input: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    output: u64 = 0,
    reasoning: ?u64 = null,
    /// The wire's own prompt count with any cached prefix (meter anchor).
    prompt_count: u64 = 0,
    /// Provider-reported money, in gateway ticks (1e10 per USD).
    cost_ticks: ?f64 = null,
    prefill_tokens: ?u64 = null,
    prefill_ms: ?u64 = null,
    gen_tokens: ?u64 = null,
    gen_ms: ?u64 = null,

    pub fn promptSize(u: Usage) u64 {
        return u.fresh_input + u.cache_read + u.cache_write;
    }
};

pub fn writeBlock(o: *json.Out, b: Block) !void {
    switch (b) {
        .text => |t| {
            try o.raw("{\"type\":\"text\",\"text\":");
            try o.str(t.text);
            if (t.signature) |s| {
                try o.raw(",\"thought_signature\":");
                try o.str(s);
            }
            if (t.origin) |s| {
                try o.raw(",\"origin\":");
                try o.str(s);
            }
            if (t.phase) |s| {
                try o.raw(",\"phase\":");
                try o.str(s);
            }
            try o.byte('}');
        },
        .thinking => |t| {
            try o.raw("{\"type\":\"thinking\",\"thinking\":");
            try o.str(t.thinking);
            if (t.signature) |s| {
                try o.raw(",\"signature\":");
                try o.str(s);
            }
            if (t.origin) |s| {
                try o.raw(",\"origin\":");
                try o.str(s);
            }
            if (t.item) |v| {
                try o.raw(",\"item\":");
                try o.value(v);
            }
            try o.byte('}');
        },
        .tool_use => |t| {
            try o.raw("{\"type\":\"tool_use\",\"id\":");
            try o.str(t.id);
            try o.raw(",\"name\":");
            try o.str(t.name);
            try o.raw(",\"input\":");
            try o.value(t.input);
            if (t.signature) |s| {
                try o.raw(",\"thought_signature\":");
                try o.str(s);
            }
            if (t.local_id) try o.raw(",\"local_id\":true");
            if (t.origin) |s| {
                try o.raw(",\"origin\":");
                try o.str(s);
            }
            try o.byte('}');
        },
        .tool_result => |t| {
            try o.raw("{\"type\":\"tool_result\",\"tool_use_id\":");
            try o.str(t.tool_use_id);
            try o.raw(",\"content\":");
            try o.str(t.content);
            if (t.is_error) try o.raw(",\"is_error\":true");
            try o.byte('}');
        },
        .other => |v| try o.value(v),
    }
}

pub fn writeBlocks(o: *json.Out, blocks: []const Block) !void {
    try o.byte('[');
    for (blocks, 0..) |b, i| {
        if (i > 0) try o.byte(',');
        try writeBlock(o, b);
    }
    try o.byte(']');
}

/// Read a stored block back (the shape `writeBlock` writes).
pub fn readBlock(arena: Allocator, v: Value) !Block {
    const ty = json.getStr(v, "type") orelse return .{ .other = v };
    if (std.mem.eql(u8, ty, "text")) {
        return .{ .text = .{ .text = json.getStr(v, "text") orelse "", .signature = json.getStr(v, "thought_signature"), .origin = json.getStr(v, "origin"), .phase = json.getStr(v, "phase") } };
    } else if (std.mem.eql(u8, ty, "thinking")) {
        return .{ .thinking = .{ .thinking = json.getStr(v, "thinking") orelse "", .signature = json.getStr(v, "signature"), .origin = json.getStr(v, "origin"), .item = json.get(v, "item") } };
    } else if (std.mem.eql(u8, ty, "tool_use")) {
        return .{ .tool_use = .{
            .id = json.getStr(v, "id") orelse "",
            .name = json.getStr(v, "name") orelse "",
            .input = json.get(v, "input") orelse json.emptyObject(arena),
            .signature = json.getStr(v, "thought_signature"),
            .local_id = json.getBool(v, "local_id") orelse false,
            .origin = json.getStr(v, "origin"),
        } };
    } else if (std.mem.eql(u8, ty, "tool_result")) {
        const content: []const u8 = blk: {
            const cv = json.get(v, "content") orelse break :blk "";
            break :blk switch (cv) {
                .string => |s| s,
                else => try json.stringify(arena, cv),
            };
        };
        return .{ .tool_result = .{
            .tool_use_id = json.getStr(v, "tool_use_id") orelse "",
            .content = content,
            .is_error = json.getBool(v, "is_error") orelse false,
        } };
    }
    return .{ .other = v };
}

/// Compact JSON of a message's content blocks (for estimates and storage).
pub fn blocksJson(gpa: Allocator, blocks: []const Block) ![]u8 {
    var o = json.Out.init(gpa);
    errdefer o.deinit();
    try writeBlocks(&o, blocks);
    return o.toOwned();
}

pub fn hasToolUse(blocks: []const Block) bool {
    for (blocks) |b| if (b == .tool_use) return true;
    return false;
}
pub fn hasToolResult(blocks: []const Block) bool {
    for (blocks) |b| if (b == .tool_result) return true;
    return false;
}

/// Text blocks joined with `\n`.
pub fn joinText(gpa: Allocator, blocks: []const Block) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    var first = true;
    for (blocks) |b| if (b == .text) {
        if (!first) try o.append(gpa, '\n');
        first = false;
        try o.appendSlice(gpa, b.text.text);
    };
    return o.toOwnedSlice(gpa);
}

pub fn joinThinking(gpa: Allocator, blocks: []const Block) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    var first = true;
    for (blocks) |b| if (b == .thinking) {
        if (!first) try o.append(gpa, '\n');
        first = false;
        try o.appendSlice(gpa, b.thinking.thinking);
    };
    return o.toOwnedSlice(gpa);
}

/// An operator message: a user row with no tool result and some text not
/// starting `<system-context>`, or only non-text blocks.
pub fn isOperatorMessage(m: Message) bool {
    if (m.role != .user) return false;
    if (hasToolResult(m.content)) return false;
    var any_text = false;
    for (m.content) |b| switch (b) {
        .text => |t| {
            any_text = true;
            if (!std.mem.startsWith(u8, t.text, "<system-context>")) return true;
        },
        else => {},
    };
    return !any_text and m.content.len > 0;
}
